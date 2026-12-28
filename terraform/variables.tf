variable "region" {
  description = "AWS region to deploy the cluster into."
  type        = string
  default     = "eu-west-1"
}

variable "cluster_name" {
  description = "Name of the EKS cluster. Also used to tag and discover related resources."
  type        = string
  default     = "opsfleet-poc"
}

variable "kubernetes_version" {
  description = "Kubernetes minor version for the EKS control plane and managed nodes."
  type        = string
  default     = "1.37"
}

variable "vpc_cidr" {
  description = "IPv4 CIDR block for the VPC. Must be at least a /16 to fit the subnets."
  type        = string
  default     = "10.0.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 65535))
    error_message = "The VPC CIDR must be at least a /16."
  }
}

variable "az_count" {
  description = "Number of availability zones to spread the VPC subnets across."
  type        = number
  default     = 3

  validation {
    condition     = var.az_count >= 2 && var.az_count <= 3
    error_message = "Use 2 or 3 availability zones for this POC."
  }
}

variable "cluster_endpoint_public_access_cidrs" {
  description = "CIDR blocks allowed to reach the public EKS API endpoint. Restrict this in production."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "system_node_instance_types" {
  description = "Instance types for the small managed node group that hosts Karpenter and core add-ons."
  type        = list(string)
  default     = ["m7g.large"]
}

variable "karpenter_version" {
  description = "Version of the Karpenter Helm charts (controller and CRDs). Must be >= 1.15 for Kubernetes 1.37."
  type        = string
  default     = "1.15.1"
}

variable "node_cpu_limit" {
  description = "Upper bound on total vCPUs Karpenter may provision across the default NodePool."
  type        = string
  default     = "100"
}

variable "node_memory_limit" {
  description = "Upper bound on total memory Karpenter may provision across the default NodePool."
  type        = string
  default     = "400Gi"
}
