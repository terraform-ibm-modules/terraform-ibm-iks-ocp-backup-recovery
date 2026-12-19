variable "ibmcloud_api_key" {
  type        = string
  description = "The IBM Cloud API Key."
  sensitive   = true
}

variable "region" {
  type        = string
  description = "Region to provision all resources created by this example."
  default     = "us-east"
}

variable "prefix" {
  type        = string
  description = "Prefix to append to all resources created by this example."
  default     = "brs-da"
}

variable "resource_tags" {
  type        = list(string)
  description = "Optional list of tags to be added to created resources."
  default     = ["brs-ocp"]
}

variable "resource_group" {
  type        = string
  description = "The name of an existing resource group to provision resources in. If not specified, a new resource group is created with the `prefix` variable."
  default     = null
}

variable "multi_zone" {
  type        = bool
  description = "When true, provision subnets and public gateways across 3 zones (1 worker per zone) for multi-zone HA DSC tests."
  default     = false
}

variable "create_tainted_worker_pool" {
  type        = bool
  description = "When true, creates an additional tainted worker pool (workload=dedicated:NoSchedule) to test datamover tolerations."
  default     = false
}

variable "use_iks" {
  type        = bool
  description = "When true, provision an IKS VPC cluster instead of a ROKS VPC cluster (used for heterogeneous ROKS<->IKS tests)."
  default     = false
}

variable "enable_kms_encryption" {
  type        = bool
  description = "When true, provision a Key Protect instance, root key, and server-protect->kms IAM authorization policy for KMS-encrypted VPC Block PVC tests (COV-26)."
  default     = false
}
