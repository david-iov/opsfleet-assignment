# Terraform/OpenTofu version, provider pins, and state backend.

terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }
  }

  # State is local for this POC. For shared or long-lived use, enable the S3
  # backend (see the "Remote state" section of the README).
  # backend "s3" {
  #   region       = "eu-west-1"
  #   bucket       = "<your-tfstate-bucket>"
  #   key          = "opsfleet/eks-karpenter/terraform.tfstate"
  #   encrypt      = true
  #   use_lockfile = true # native S3 state locking (Terraform >= 1.10 / OpenTofu >= 1.10)
  # }
}
