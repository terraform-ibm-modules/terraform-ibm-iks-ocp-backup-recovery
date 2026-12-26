##############################################################################
# Outputs
##############################################################################

output "region" {
  value       = var.region
  description = "Region where OCP Cluster is deployed."
}

output "workload_cluster_id" {
  value       = local.cluster_id
  description = "ID of the workload cluster."
}

output "workload_cluster_crn" {
  value       = local.cluster_crn
  description = "CRN of the workload cluster."
}

output "cluster_resource_group_id" {
  value       = module.resource_group.resource_group_id
  description = "Resource group ID of the workload cluster."
}

output "kms_key_crn" {
  value       = var.enable_kms_encryption ? ibm_kms_key.pvc_root_key[0].crn : null
  description = "CRN of the Key Protect root key for KMS-encrypted VPC Block PVC tests (null when enable_kms_encryption is false)."
}

output "kubeconfig_file_path" {
  value       = data.ibm_container_cluster_config.cluster_config.config_file_path
  description = "Local filesystem path to the admin kubeconfig written after cluster and addon provisioning."
}
