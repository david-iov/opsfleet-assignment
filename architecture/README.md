# Innovate Inc. — Cloud Architecture (AWS)

High-level design for Innovate Inc.'s web application on AWS, using managed
Kubernetes (EKS) and AWS-managed data services.

**The application**

| Tier | Technology |
| --- | --- |
| Frontend | React single-page app (SPA) |
| Backend | Python / Flask REST API |
| Database | PostgreSQL |

**Key requirements shaping the design**

- Start small — a few hundred users/day — but **scale to millions** without a
  re-architecture.
- Handles **sensitive user data**, so security and isolation are first-class.
- Wants **CI/CD** from day one.

**Guiding principles:** managed services over self-run where it reduces risk;
isolation by default (accounts, networks, identities); least privilege;
everything as code; pay for what you use (Graviton + Spot + autoscaling).

**Why AWS (not GCP)?** AWS is chosen for its mature managed services (EKS,
Aurora, and fine-grained Organizations/SCP governance) and the Graviton + Spot
cost lever, plus matching the team's existing EKS/Karpenter tooling (see
`../terraform`). GKE would be the comparable GCP choice and this design maps
across cleanly — the reasoning, not the specific service names, is the point.

---

## 1. High-level diagram

```mermaid
flowchart TB
  user([Users])

  subgraph edge[Edge - global]
    cf[CloudFront CDN]
    waf[AWS WAF]
    s3spa[(S3 - React SPA)]
  end

  subgraph prod[Prod account]
    alb[ALB - internet-facing]
    subgraph vpc[Prod VPC - 3 AZs]
      subgraph pub[Public subnets]
        natgw[NAT gateways]
      end
      subgraph priv[Private subnets]
        eks[EKS - Flask API pods<br/>Karpenter: Graviton + Spot]
      end
      subgraph data[Isolated DB subnets]
        proxy[RDS Proxy]
        aurora[(Aurora PostgreSQL<br/>writer + readers, Multi-AZ)]
      end
    end
    secrets[Secrets Manager + KMS]
  end

  user --> cf
  cf --> waf
  waf -->|static SPA| s3spa
  waf -->|/api/*| alb
  alb --> eks
  eks --> proxy --> aurora
  eks -. fetch secrets .-> secrets
  eks -. egress .-> natgw

  subgraph cicd[Shared services account]
    gha[GitHub Actions CI]
    ecr[(ECR - container images)]
    argo[Argo CD - GitOps]
  end
  gha --> ecr
  argo -->|sync manifests| eks
  ecr -.-> eks
```

The React SPA is served as static files from **S3 behind CloudFront** (not from
the cluster). Only `/api/*` traffic reaches the **Flask API on EKS** through an
**ALB**, with **WAF** at the edge. The database lives in **isolated subnets**
with no internet route, reached through **RDS Proxy**. CI/CD lives in a separate
**shared-services** account: GitHub Actions builds images into **ECR**, and
**Argo CD** syncs Kubernetes manifests into the cluster.

---

## 2. Cloud environment structure (AWS Organizations)

A single AWS account does not isolate blast radius, billing, or permissions.
Innovate Inc. uses **AWS Organizations**, bootstrapped with **AWS Control
Tower**, with a small set of purpose-built accounts:

```mermaid
flowchart TD
  org[AWS Organizations - Control Tower]
  org --> mgmt[Management<br/>org root, billing, SCPs]
  org --> sec[Security / Audit<br/>GuardDuty + Security Hub<br/>delegated admin]
  org --> log[Log Archive<br/>central CloudTrail + config logs]
  org --> shared[Shared Services<br/>ECR, Argo CD, CI/CD, DNS]
  org --> dev[Workload: Dev]
  org --> stg[Workload: Staging]
  org --> prod[Workload: Prod]
```

| Account | Purpose | Why separate |
| --- | --- | --- |
| **Management** | Org root, consolidated billing, Service Control Policies (SCPs) | Root of trust; almost nothing runs here. SCPs set org-wide guardrails. |
| **Security / Audit** | Delegated admin for GuardDuty, Security Hub, IAM Access Analyzer | Security team gets visibility without access to workloads. |
| **Log Archive** | Immutable store for org CloudTrail, VPC flow logs, Config | Tamper-resistant audit trail, separate from the accounts it audits. |
| **Shared Services** | ECR, Argo CD, CI runners, Route 53, shared tooling | Build once, deploy to many; one registry and one GitOps control plane. |
| **Dev** | Development workloads | Freedom to break things; no access to prod data. |
| **Staging** | Pre-prod, production-like | Validate releases against prod-like config before promotion. |
| **Prod** | Production workloads + the sensitive database | Tightest controls; blast radius contained; clean cost attribution. |

**Why this split:** **isolation** (a compromise or runaway cost in Dev cannot
touch Prod), **billing** (per-account cost attribution), and **governance**
(SCPs centrally deny risky actions — e.g. disabling CloudTrail, leaving the
approved regions, creating public S3 buckets — across every account). It starts
lean and leaves room to add accounts (e.g. a dedicated network/transit account,
per-team sandboxes) as the company grows.

---

## 3. Network design

Each workload account runs its **own VPC** across **3 availability zones** (EKS
requires ≥ 2; 3 gives AZ-failure resilience and quorum for stateful services like
Aurora), with a three-tier subnet layout:

```mermaid
flowchart LR
  igw[Internet Gateway]
  subgraph vpc[Workload VPC - per account, 3 AZs]
    subgraph public[Public subnets x3]
      alb[ALB]
      nat[NAT gateway per AZ]
    end
    subgraph private[Private subnets x3]
      nodes[EKS nodes and pods]
      vpce[VPC endpoints<br/>ECR, S3, STS,<br/>Secrets Manager, Logs]
    end
    subgraph isolated[Isolated DB subnets x3]
      db[(Aurora PostgreSQL)]
    end
  end
  igw --- alb
  alb --> nodes
  nodes --> nat --> igw
  nodes --> vpce
  nodes --> db
```

| Tier | Route to internet | Contents |
| --- | --- | --- |
| **Public** | Direct (IGW) | ALB, NAT gateways only |
| **Private** | Outbound via NAT | EKS nodes/pods, VPC endpoints |
| **Isolated** | **None** | Aurora — never reachable from the internet |

**How the network is secured**

- **No database exposure.** Aurora sits in isolated subnets with no route to the
  internet; only the EKS security group (via RDS Proxy) can reach port 5432.
- **Security groups as the primary firewall**, least-privilege and
  reference-based: the DB SG allows ingress *only* from the node/Proxy SG, the
  node SG allows ingress *only* from the ALB SG. NACLs add a coarse subnet-level
  backstop.
- **WAF** on CloudFront and the ALB: managed rule sets (OWASP Top 10, bad
  inputs, IP reputation) plus rate limiting.
- **VPC endpoints** (interface + gateway) for ECR, S3, STS, Secrets Manager,
  CloudWatch Logs so pulling images, reading secrets and shipping logs stays on
  the AWS network — this also cuts NAT data-processing cost.
- **VPC Flow Logs** to the Log Archive account for forensics.
- **Private API endpoint** for EKS in production — public endpoint access is
  disabled; Shared Services (CI/CD, Argo CD) and admins reach the cluster over
  Transit Gateway / VPN, never the public internet.
- **TLS everywhere:** ACM certificates terminate at CloudFront and the ALB;
  in-cluster traffic can use a service mesh/mTLS as the system matures.
- Cross-account/shared connectivity (e.g. Shared Services → workloads) via
  **Transit Gateway** or **VPC peering** with tightly scoped routes, rather than
  opening anything to the internet.

---

## 4. Compute platform (EKS)

### Managed Kubernetes

**Amazon EKS** runs the containerized Flask API. EKS manages the control plane
(multi-AZ, patched by AWS); we manage workloads and nodes-as-code. This mirrors
the Terraform POC in `../terraform`.

**Why EKS (and Kubernetes at all)?** Kubernetes gives a portable, declarative
platform with a rich ecosystem we rely on — Karpenter, the HPA, Argo CD, the AWS
Load Balancer Controller. EKS offloads the control plane (multi-AZ, patched, HA
by AWS) while we keep full control of workloads and nodes, and it unlocks the
Graviton + Spot cost strategy via Karpenter. For a tiny, simple service
ECS/Fargate would be lower-ops; we choose EKS because the app is expected to grow
to millions of users and the team already runs EKS.

### Node groups, scaling, resource allocation

- A **small managed node group** hosts cluster-critical add-ons and the
  **Karpenter** controller (Karpenter cannot schedule the nodes it runs on).
- **Karpenter** provisions everything else, choosing the cheapest instance that
  fits pending pods:
  - **Graviton (arm64) + Spot** for stateless API pods and background workers —
    the cheap, elastic default.
  - **On-demand** (pinned via `nodeSelector: karpenter.sh/capacity-type:
    on-demand`) for anything interruption-sensitive.
  - **Consolidation** on, to bin-pack and scale to zero as load drops.
- Two scaling dimensions work together:
  - **HPA** (Horizontal Pod Autoscaler) scales *pods* on CPU/latency/custom
    metrics.
  - **Karpenter** scales *nodes* to fit those pods.
- **Resource allocation:** every pod sets CPU/memory **requests and limits** (so
  the scheduler and Karpenter can bin-pack correctly), plus
  **PodDisruptionBudgets** and **topologySpreadConstraints** across AZs so Spot
  reclaims and node consolidation never take out all replicas at once.

### Containerization: build → registry → deploy

```mermaid
flowchart LR
  dev[Developer] -->|git push / PR| gh[GitHub]
  gh --> ci[GitHub Actions<br/>test, build, scan]
  ci -->|multi-arch image<br/>+ immutable tag| ecr[(ECR<br/>scan on push)]
  ci -->|bump image tag| cfg[Env config repo<br/>Kustomize/Helm]
  cfg --> argo[Argo CD]
  argo -->|sync| eks[EKS - Dev/Staging/Prod]
  ecr -.image pull.-> eks
```

- **Image building:** multi-stage **Dockerfiles** (small, non-root runtime
  images), built by **GitHub Actions** as **multi-arch** (arm64 + amd64) so the
  same image runs on Graviton or x86 nodes.
- **Registry:** **Amazon ECR**, private, with **scan-on-push** (and/or Inspector)
  for CVEs, **immutable tags** (every build is a unique digest), and lifecycle
  policies to expire old images.
- **Deployment (GitOps):** CI never deploys directly. It pushes the image and
  updates a **config repo**; **Argo CD** (in Shared Services) reconciles the
  cluster to Git. This gives an auditable, revertible deployment history and
  drift detection. Promotion Dev → Staging → Prod is a Git change, gated by
  review/approval. Rollout strategies (rolling / blue-green / canary via Argo
  Rollouts) keep releases safe. Since Argo CD lives in Shared Services and the
  prod EKS API is private, it reaches each cluster via cross-account networking
  (Transit Gateway) plus an **EKS access entry** granting Argo CD's IAM role
  cluster permissions.
- **Frontend (SPA) delivery:** the React app follows a separate, simpler path —
  CI runs the Node build (`npm ci && npm run build`), syncs the static assets to
  **S3**, and invalidates the **CloudFront** cache. No image, container or cluster
  involvement; the SPA runs in the browser. (The pipeline above is the API path.)

---

## 5. Database

### Service choice: Amazon Aurora PostgreSQL

**Aurora PostgreSQL** (wire-compatible with PostgreSQL) is the primary
recommendation over self-managed Postgres or plain RDS:

| Need | Aurora PostgreSQL | Plain RDS PostgreSQL |
| --- | --- | --- |
| HA | Storage replicated **6 ways across 3 AZs**; failover to a reader in seconds | Multi-AZ standby, failover in 1–2 min |
| Read scaling | Up to 15 low-lag **read replicas** sharing the same storage | Replicas each copy storage |
| Storage | **Auto-scaling**, pay-per-use, no pre-provisioning | Pre-provisioned volume |
| Scale ceiling | Comfortably into the "millions of users" range | Fine for mid-scale |

The trade-off is cost and AWS lock-in; for an app that must scale to millions
while holding sensitive data, Aurora's HA and read-scaling story wins. (If cost
dominated and the ceiling were lower, **RDS Multi-AZ** would be the simpler,
cheaper, fully-portable fallback — same backup/PITR story below.)

### Why managed (not Postgres on EKS)

Running the primary datastore on Kubernetes means owning failover, backups,
storage, patching and PITR ourselves — high risk for sensitive data. A managed
service removes that undifferentiated heavy lifting.

### Backups, high availability, disaster recovery

```mermaid
flowchart LR
  subgraph region1[Primary region - eu-west-1]
    w[(Aurora writer<br/>AZ-a)]
    r1[(reader<br/>AZ-b)]
    r2[(reader<br/>AZ-c)]
    w --- r1
    w --- r2
    bk[Automated backups<br/>+ PITR to S3]
    w --> bk
  end
  subgraph region2[DR region - eu-central-1]
    snap[Cross-region<br/>snapshot copies]
  end
  bk -->|copy| snap
```

- **High availability:** writer + ≥1 reader across **different AZs**. On AZ or
  instance failure Aurora promotes a reader automatically (seconds). RDS Proxy
  holds the app's connections steady across the failover.
- **Backups:** automated daily snapshots + continuous WAL to S3 →
  **point-in-time recovery (PITR)** to any second in the retention window (e.g.
  7–35 days). Backups are encrypted with **KMS**.
- **Disaster recovery:** **cross-region snapshot copies** give a recovery point
  measured in **hours** (snapshots are periodic) — fine early on. As scale grows,
  an **Aurora Global Database** cross-region replica brings **near-real-time DR
  (sub-minute RPO)** with fast promotion. So: snapshot phase → RPO ~hours, RTO
  < 1h; Global Database phase → RPO sub-minute, RTO minutes.
- **Security of data:** encryption **at rest** (KMS) and **in transit** (TLS).
  Credentials live in **Secrets Manager** with automatic rotation; the app reads
  them at runtime via Pod Identity/IRSA — no passwords in images or env files.
  **RDS Proxy** pools connections (so a scaled-out fleet of pods doesn't exhaust
  Postgres connections) and supports IAM auth.

---

## 6. Security (cross-cutting)

- **Identity:** SSO via IAM Identity Center; least-privilege IAM roles per
  account; **no long-lived keys** — workloads use **EKS Pod Identity / IRSA**,
  CI uses **GitHub OIDC** to assume short-lived roles.
- **Guardrails:** **SCPs** deny dangerous actions org-wide; **GuardDuty**
  (threat detection), **Security Hub** (posture/CIS benchmarks) and **IAM Access
  Analyzer** run from the Security account.
- **Audit:** org-wide **CloudTrail** and **AWS Config** stream to the immutable
  Log Archive account.
- **Data protection:** **KMS** for encryption everywhere; **Secrets Manager**
  with rotation; **WAF** at the edge; Macie optional for PII discovery in S3.
- **Supply chain:** image scanning (ECR/Inspector), signed/immutable tags,
  dependency and IaC scanning (e.g. `tflint`, Trivy, `checkov`) in CI.

---

## 7. Observability

- **Metrics:** Amazon Managed Prometheus + Managed Grafana (or CloudWatch
  Container Insights) for cluster, pod and app metrics; HPA scales on these.
- **Logs:** pod logs via Fluent Bit → CloudWatch Logs / OpenSearch.
- **Traces:** OpenTelemetry → AWS X-Ray for request tracing across API → DB.
- **Alerting:** CloudWatch Alarms / Alertmanager → PagerDuty/Slack for SLO
  breaches, Spot interruption spikes, DB failovers, error-rate and latency.

---

## 8. Scaling path: hundreds → millions

| Stage | What changes |
| --- | --- |
| **Hundreds/day** | Single region. CloudFront caches the SPA. Small EKS fleet (Graviton + Spot). Aurora writer + 1 reader. |
| **Growth** | HPA + Karpenter absorb load automatically. Add Aurora **read replicas**; route reads to the reader endpoint. **ElastiCache (Redis)** for hot reads / rate-limit counters (the API stays stateless — JWT, not server sessions). Tune CloudFront caching. |
| **High scale** | More NodePools and higher limits; **RDS Proxy** protects connection counts; consider sharding/partitioning hot tables; async work to **SQS + workers**. |
| **Millions / global** | **Aurora Global Database** for cross-region read-locality and DR; multi-region active-passive (or active-active for the stateless tier) fronted by CloudFront + Route 53 latency routing. |

Because the stateless tier is horizontally scalable and the data tier is managed
Aurora, scaling is mostly **configuration and capacity**, not re-architecture.

---

## 9. Cost awareness

- **Graviton + Spot + Karpenter consolidation** keep compute cheap and elastic —
  pay for pods that exist, on the cheapest nodes that fit.
- **SPA on S3/CloudFront**, not on cluster compute — cheaper and faster, and it
  absorbs read traffic at the edge.
- **Aurora storage auto-scales** (no over-provisioning); **VPC endpoints** cut
  NAT costs; **single NAT** acceptable in lower environments.
- Per-account billing + tagging (`Project`, `Environment`, `IaC`) give clear
  cost attribution and budget alerts.

---

### Summary

Isolated AWS accounts under Organizations; per-account 3-AZ VPCs with a public /
private / isolated-DB tiering and no database internet exposure; EKS + Karpenter
running Graviton/Spot for cost with HPA for responsiveness; containers built by
GitHub Actions into ECR and deployed by Argo CD via GitOps; and Aurora
PostgreSQL providing managed HA, PITR and cross-region DR for the sensitive data
— a lean start that scales to millions without a rebuild.
