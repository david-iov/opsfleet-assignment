# Opsfleet — DevOps Take-Home

Two deliverables for the Opsfleet Senior DevOps assignment, each in its own folder.

## [`terraform/`](./terraform) — Technical task

Terraform/OpenTofu that provisions an **Amazon EKS** cluster (Kubernetes 1.37) in a
dedicated VPC with **Karpenter** autoscaling. A single NodePool launches both
**x86 (amd64)** and **Graviton (arm64)** instances on **Spot or on-demand**; a
developer targets either with a one-line `nodeSelector`. Built with OpenTofu,
validated (`fmt` / `validate` / `tflint` / `helm lint`), and applied + verified
live on AWS, then destroyed.

→ See **[`terraform/README.md`](./terraform/README.md)** for prerequisites, the
`init`/`plan`/`apply`/`destroy` workflow, and how a developer runs a pod on
Graviton vs x86.

## [`architecture/`](./architecture) — Architecture design

A high-level design for "Innovate Inc." (React SPA + Flask API + PostgreSQL) on
AWS, built to scale from a few hundred users to millions: multi-account AWS
Organizations, network, EKS + Karpenter compute, Aurora PostgreSQL, security, and
a GitHub Actions + Argo CD CI/CD pipeline — with diagrams.

→ See **[`architecture/README.md`](./architecture/README.md)**.
