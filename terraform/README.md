# EKS + Karpenter POC (Graviton & Spot)

Terraform/OpenTofu that stands up a **first Kubernetes platform on AWS** for a
growing startup:

- a **dedicated VPC** across 3 availability zones,
- an **EKS cluster** (Kubernetes **1.37**, the latest EKS release at the time of writing),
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
- **OpenTofu ≥ 1.10** — built, locked and validated with OpenTofu. The HCL is
  Terraform-compatible, but the committed `.terraform.lock.hcl` is pinned to the
  OpenTofu registry; run `terraform init -upgrade` to regenerate it if you use
  Terraform.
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

- **Karpenter over Cluster Autoscaler** — talks to the EC2 Fleet API directly
  instead of resizing fixed ASGs, so it picks the cheapest instance that fits
  pending pods, launches in seconds, mixes arch + capacity types in one pool, and
  consolidates when demand drops.
- **Graviton + Spot** — arm64 is ~20–40% better price/performance; Spot up to
  ~90% off. Spot-first with on-demand fallback is the cheapest safe default; pin
  `on-demand` with a selector for interruption-sensitive work.
- **One NodePool for both arches** — keeps the model simple (developers choose
  per-workload). Production might split into weighted Spot/on-demand or per-team
  pools.
- **Single NAT gateway** — cost (one, not three). Trade-off: egress depends on one
  AZ; set `single_nat_gateway = false` for one-per-AZ in production.
- **EKS Pod Identity, not IRSA** — AWS's current recommendation; no OIDC provider
  or per-role trust wiring, just an association from the Karpenter submodule.
- **Local Helm chart for the NodePool/EC2NodeClass** — keeps them as first-class
  templated manifests and lets Terraform inject subnet/SG/role IDs. Avoids
  `kubernetes_manifest`, which needs the API reachable at *plan* time (fails on
  first apply).
- **Tainted system node group** — a small always-on group bootstraps Karpenter +
  core add-ons (Karpenter can't schedule its own nodes). Tainted
  `CriticalAddonsOnly` (CoreDNS + Karpenter tolerate it) so all app pods land on
  Karpenter nodes — making the demo deterministic. On arm64 for Graviton
  economics; switch `ami_type`/`system_node_instance_types` for x86.
- **`al2023@latest` AMI** — newest AL2023 at launch (good for patching, but it
  floats); production would pin an AMI and roll it via CI. The 30-day
  `expireAfter` partly bounds drift.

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
