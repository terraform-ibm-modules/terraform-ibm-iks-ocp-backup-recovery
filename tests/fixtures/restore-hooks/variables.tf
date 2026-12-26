variable "ibmcloud_api_key" {
  type        = string
  description = "IBM Cloud API key."
  sensitive   = true
}

variable "region" {
  type        = string
  description = "Region where the target ROKS cluster is deployed."
}

variable "prefix" {
  type        = string
  description = "Prefix used for BRS connection, policy, and protection group names."
}

variable "cluster_id" {
  type        = string
  description = "ID of the existing ROKS cluster."
}

variable "cluster_crn" {
  type        = string
  description = "CRN of the existing ROKS cluster."
}

variable "cluster_resource_group_id" {
  type        = string
  description = "Resource group ID containing the cluster."
}

variable "existing_brs_instance_crn" {
  type        = string
  description = "CRN of the existing IBM Cloud Backup and Recovery instance."
}

variable "source_ns" {
  type        = string
  description = "Namespace to protect and restore with pre/post restore hooks."
}

variable "recoveries" {
  type        = any
  description = "List of recovery specs (empty during Phase 1 backup, populated during Phase 2 restore)."
  default     = []
}
