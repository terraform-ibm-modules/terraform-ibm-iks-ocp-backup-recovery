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

variable "worker_flavor" {
  type        = string
  description = "Machine type for the default worker pool (e.g. 'bxf.4x16' default, 'bx2.16x64' for ODF, 'bx2.32x128' for OCPVirt)."
  default     = "bxf.4x16"
}

variable "workers_per_zone" {
  type        = number
  description = "Override workers per zone in the default worker pool. When null, defaults to 1 when multi_zone is true (3 nodes total) or 2 when single-zone."
  default     = null
  nullable    = true
}

variable "enable_vpc_file_csi" {
  type        = bool
  description = "When true, install the vpc-file-csi-driver (v2.0) addon on the ROKS/IKS cluster."
  default     = false
}

variable "enable_odf" {
  type        = bool
  description = "When true, install the openshift-data-foundation addon on a 3-zone ROKS cluster (requires multi_zone = true and use_iks = false)."
  default     = false
}

variable "odf_version" {
  type        = string
  description = "Optional openshift-data-foundation addon version. When null, tests/resources derives '<default_openshift_major.minor>.0' (e.g. '4.21.0') from data.ibm_container_cluster_versions because IBM Cloud's openshift-data-foundation addon has no default version."
  default     = null
  nullable    = true
}

variable "network_plugin" {
  type        = string
  description = "CNI network plugin for ROKS clusters (Calico or OVNKubernetes). Passed to base-ocp-vpc only."
  default     = "Calico"
  nullable    = false

  validation {
    condition     = contains(["Calico", "OVNKubernetes"], var.network_plugin)
    error_message = "Invalid network_plugin value. Supported values are 'Calico' and 'OVNKubernetes'."
  }
}
