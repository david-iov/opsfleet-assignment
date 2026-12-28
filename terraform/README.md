# EKS + Karpenter POC (Graviton & Spot)

Terraform/OpenTofu that stands up a **first Kubernetes platform on AWS** for a
growing startup:

- a **dedicated VPC** across 3 availability zones,
- an **EKS cluster** (Kubernetes **1.37**, the latest EKS release),
- **Karpenter** autoscaling with a single NodePool that can launch **x86
  (amd64)** *and* **Graviton (arm64)** instances, on **Spot** or **on-demand**.

Developers choose the architecture (or capacity type) for a workload with a
one-line `nodeSelector`; Karpenter launches a matching node within seconds and
removes it again when it is no longer needed.

---

## What gets created

```
VPC (10.0.0.0/16, 3 AZs)
├── public subnets   → NAT gateway, public load balancers
├── private subnets  → nodes & pods            (tagged karpenter.sh/discovery)
└── intra subnets    → EKS control-plane ENIs  (no internet route)

EKS cluster (v1.37, public API endpoint)
├── managed node group "system" (2× m7g.large, on-demand, arm64)
│     └── hosts CoreDNS, kube-proxy, VPC CNI, Pod Identity agent, Karpenter
└── Karpenter
      ├── IAM roles (controller + node), SQS interruption queue   [TF submodule]
      ├── Pod Identity association                                [TF submodule]
      ├── karpenter-crd + karpenter Helm releases                 [controller]
      └── EC2NodeClass + NodePool                                 [local chart]
            └── amd64 + arm64 · spot + on-demand · consolidation on
```

### File map

| File | Purpose |
| --- | --- |
| `versions.tf` | Terraform/OpenTofu + provider version constraints and the state backend |
| `variables.tf` | All inputs (every one has a default, so the POC applies as-is) |
| `main.tf` | Everything else top-to-bottom: providers, locals/subnet math, VPC, EKS, Karpenter |
| `outputs.tf` | Cluster name/endpoint and the `kubectl` config command |
| `charts/karpenter-config/` | Local Helm chart holding the `EC2NodeClass` + `NodePool` |
| `examples/` | Sample deployments pinned to arm64 / amd64 / spot |

---

## Prerequisites

- An **AWS account** and credentials with permission to create VPC/EKS/IAM/EC2
  resources (e.g. `export AWS_PROFILE=...` or `aws configure`).
- **OpenTofu ≥ 1.10** (or Terraform ≥ 1.10) — this repo was built and validated
  with OpenTofu.
- **AWS CLI v2**, **kubectl**, and **Helm 3** on your PATH. The Helm provider
  shells out to `aws eks get-token`, so the AWS CLI must be installed even
  though Terraform drives Helm for you.

> **Cost warning:** applying this creates a real EKS cluster, NAT gateway and EC2
> instances. It is **not free**. Run `tofu destroy` when you are done.

---

## Usage

```bash
cd terraform

# (optional) override defaults
cp terraform.tfvars.example terraform.tfvars   # then edit

tofu init
tofu plan
tofu apply
```

`apply` is a **single run** — it creates the VPC, cluster, Karpenter and the
NodePool in one pass. Ordering (cluster → Karpenter controller → NodePool) is
enforced with `depends_on`, so you do not need multiple applies.

### Point kubectl at the cluster

```bash
# Terraform prints this exact command as the `configure_kubectl` output:
aws eks update-kubeconfig --region eu-west-1 --name opsfleet-poc

kubectl get nodes      # you should see the 2 system nodes
kubectl get pods -n karpenter
```

---

## Developer workflow: run a pod on Graviton or x86

The whole point of the NodePool is that a developer picks the architecture with
a **`nodeSelector`**, and Karpenter does the rest.

**Graviton (arm64):**

```yaml
spec:
  nodeSelector:
    kubernetes.io/arch: arm64
```

**x86 (amd64):**

```yaml
spec:
  nodeSelector:
    kubernetes.io/arch: amd64
```

**Prefer Spot (any architecture):**

```yaml
spec:
  nodeSelector:
    karpenter.sh/capacity-type: spot
```

Ready-to-apply examples are in `examples/`:

```bash
kubectl apply -f examples/deployment-arm64.yaml
kubectl apply -f examples/deployment-amd64.yaml

# Watch Karpenter launch nodes to fit the pending pods (~30–60s):
kubectl get pods -o wide -w

# Prove the right node type came up:
kubectl get nodes -L kubernetes.io/arch -L karpenter.sh/capacity-type
```

You should see a fresh `arm64` node and a fresh `amd64` node join, each running
the matching deployment. Delete the deployments and, after the
`consolidateAfter` window, Karpenter removes the now-empty nodes automatically.

---

## Destroy

```bash
# Remove workloads first so Karpenter de-provisions the nodes it created...
kubectl delete -f examples/ --ignore-not-found

# ...then tear down the stack.
tofu destroy
```

> **Why delete workloads first?** Karpenter-launched nodes are created *outside*
> Terraform's state (Karpenter owns them). If you destroy while pods are still
> pending, those EC2 instances can be orphaned and block VPC deletion. Removing
> the workloads lets Karpenter scale to zero before `destroy` removes the
> cluster. If a `destroy` hangs uninstalling `karpenter-config`, delete the
> leftover `NodePool`/`EC2NodeClass` (clearing their finalizers if stuck) and
> re-run `destroy`.

---

## Design decisions & trade-offs

**Why Karpenter over the Cluster Autoscaler?** Karpenter talks directly to the
EC2 fleet API instead of resizing fixed Auto Scaling Groups. It picks the
cheapest instance type/size that fits the *actual* pending pods, launches it in
seconds, mixes architectures and capacity types in one pool, and consolidates
workloads back onto fewer nodes when demand drops. The Cluster Autoscaler needs
a pre-defined ASG per instance shape and only scales those groups up/down.

**Why Graviton + Spot?** Graviton (arm64) gives roughly 20–40% better
price/performance than equivalent x86 for most stateless workloads; Spot gives
up to ~90% off on-demand. Allowing both architectures and `spot` first (with
`on-demand` as fallback) is the cheapest safe default. Stateful or
interruption-sensitive workloads can pin `on-demand` with a selector.

**Why one NodePool allowing both arches?** It keeps the demo and the mental
model simple: one pool, developers choose per-workload with a selector. In
production you might split into multiple NodePools (e.g. a Spot pool and an
on-demand pool with weights, or per-team pools with separate limits).

**Why a single NAT gateway?** Cost — one NAT instead of three. The trade-off is
that NAT egress depends on one AZ. For production set `single_nat_gateway =
false` to get one per AZ.

**Why EKS Pod Identity (not IRSA)?** Pod Identity is the current AWS-recommended
way to give pods IAM permissions. It needs no IAM OIDC provider or per-role
trust-policy wiring — just an association managed by the Karpenter submodule.
IRSA remains the fallback where Pod Identity is unavailable.

**Why a local Helm chart for the NodePool/EC2NodeClass?** It keeps those
manifests as first-class, templated Kubernetes objects (easy to read, lint and
diff) and lets Terraform inject the subnet IDs, security-group ID and node IAM
role from module outputs. The alternative — the `kubernetes_manifest` resource —
requires the cluster API to be reachable at *plan* time, which fails on the
first apply.

**Why a managed system node group?** Karpenter is itself a pod and can't
schedule the nodes it runs on, so a small always-on group bootstraps it plus the
core add-ons (CoreDNS, kube-proxy, CNI). It runs on arm64 because those images
are all multi-arch — even the bootstrap gets Graviton economics; switch
`system_node_instance_types`/`ami_type` for x86.

---

## Remote state

State is kept **local** for this POC so it is trivial to stand up and tear down.
For anything shared or long-lived, use the S3 backend stubbed out in `versions.tf`:

```hcl
terraform {
  backend "s3" {
    region       = "eu-west-1"
    bucket       = "<your-tfstate-bucket>"
    key          = "opsfleet/eks-karpenter/terraform.tfstate"
    encrypt      = true
    use_lockfile = true   # native S3 state locking; no DynamoDB table needed
  }
}
```

S3 gives durable, encrypted, shared state; `use_lockfile = true` (Terraform ≥
1.10 / OpenTofu ≥ 1.8) provides state locking natively, replacing the old
DynamoDB lock table. The bucket must exist before `init` (a one-time bootstrap).

---

## Versions

| Component | Version / constraint |
| --- | --- |
| Kubernetes (EKS) | `1.37` |
| Karpenter (Helm charts) | `1.15.1` (must be ≥ 1.15 for K8s 1.37) |
| `terraform-aws-modules/eks` | `~> 21.0` |
| `terraform-aws-modules/vpc` | `~> 6.0` |
| `hashicorp/aws` provider | `~> 6.0` |
| `hashicorp/helm` provider | `~> 3.0` |
| OpenTofu / Terraform | `>= 1.10` |

Karpenter's chart version tracks its app version and must be compatible with the
cluster's Kubernetes version — see the
[Karpenter compatibility matrix](https://karpenter.sh/docs/upgrading/compatibility/)
before bumping `kubernetes_version`.
