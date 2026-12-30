##############################################################################
# Outputs
##############################################################################

output "source_cluster_id" {
  description = "ID of the source cluster."
  value       = local.source_cluster_id
}

output "target_cluster_id" {
  description = "ID of the target cluster."
  value       = local.target_cluster_id
}

output "brs_instance_crn" {
  description = "CRN of the shared Backup & Recovery Service instance."
  value       = module.source_backup_recovery.brs_instance_crn
}

output "brs_instance_guid" {
  description = "GUID of the shared Backup & Recovery Service instance."
  value       = module.source_backup_recovery.brs_instance_guid
}

output "brs_instance_url" {
  description = "Public API endpoint URL for the BRS instance."
  value       = module.source_backup_recovery.brs_instance_url
}

output "brs_private_hostname" {
  description = "BRS private hostname that should resolve to the VPEG reserved IP inside each cluster VPC. Run 'getent hosts <value>' from inside a DSC pod to verify VPE routing."
  value       = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.private"])
}

output "source_vpe_ips" {
  description = "Map of VPEG name → list of reserved IP addresses bound to each subnet in the source VPC."
  value = {
    (local.source_vpe_name) = ibm_is_virtual_endpoint_gateway_ip.source_vpe[*].address
  }
}

output "target_vpe_ips" {
  description = "Map of VPEG name → list of reserved IP addresses bound to each subnet in the target VPC."
  value = {
    (local.target_vpe_name) = ibm_is_virtual_endpoint_gateway_ip.target_vpe[*].address
  }
}

output "source_connection_id" {
  description = "Data-source connection ID for the source cluster."
  value       = module.source_backup_recovery.connection_id
  sensitive   = true
}

output "target_connection_id" {
  description = "Data-source connection ID for the target cluster."
  value       = module.target_backup_recovery.connection_id
  sensitive   = true
}

output "source_registration_id" {
  description = "Source registration ID for the source cluster."
  value       = module.source_backup_recovery.source_registration_id
  sensitive   = true
}

output "target_registration_id" {
  description = "Source registration ID for the target cluster."
  value       = module.target_backup_recovery.source_registration_id
  sensitive   = true
}

output "source_protection_group_ids" {
  description = "Map of protection group names to their IDs on the source cluster."
  value       = module.source_backup_recovery.protection_group_ids
  sensitive   = true
}

output "source_workload_namespace" {
  description = "Name of the test workload namespace on the source cluster."
  value       = local.source_namespace
}

output "recovery_snapshot_id" {
  description = "Snapshot ID selected for cross-cluster recovery (null if enable_recovery is false)."
  value       = var.enable_recovery ? try(local.snapshot_data.snapshot_id, null) : null
}

output "cross_cluster_recovery_status" {
  description = "Status of the cross-cluster recovery operation."
  value       = var.enable_recovery ? "Recovery triggered via API — check BRS UI for detailed status" : "Recovery disabled (enable_recovery = false)"
}

output "recovery_command_example" {
  description = "Example command to manually trigger cross-cluster recovery from the command line."
  value = var.enable_recovery ? format(
    "IBMCLOUD_API_KEY=\"$IBMCLOUD_API_KEY\" %s '%s' '%s' 'public' '%s' '%s' '%s' '%s' 'manual-recovery' 'restored-' '/tmp'",
    "${path.module}/../../scripts/trigger_cross_cluster_recovery.sh",
    module.source_backup_recovery.brs_instance_url,
    module.source_backup_recovery.brs_tenant_id,
    module.source_backup_recovery.brs_instance_guid,
    split("::", module.source_backup_recovery.protection_group_ids["${var.prefix}-source-pg"])[1],
    split("::", module.target_backup_recovery.source_registration_id)[1],
    try(local.snapshot_data.snapshot_id, "<snapshot-id>")
  ) : "Recovery disabled"
  sensitive = true
}

output "source_kubeconfig_file_path" {
  description = "Local filesystem path to the source cluster admin kubeconfig."
  value       = data.ibm_container_cluster_config.source_cluster_config.config_file_path
}

output "target_kubeconfig_file_path" {
  description = "Local filesystem path to the target cluster admin kubeconfig."
  value       = data.ibm_container_cluster_config.target_cluster_config.config_file_path
}
