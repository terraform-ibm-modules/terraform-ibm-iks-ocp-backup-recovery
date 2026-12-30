##############################################################################
# Outputs
##############################################################################

output "source_registration_id" {
  description = "ID of the registered Kubernetes source."
  value       = try(ibm_backup_recovery_source_registration.source_registration[0].id, null)
}

output "brs_instance_crn" {
  description = "CRN of the Backup & Recovery Service instance"
  value       = var.brs_instance_crn
}

output "brs_instance_guid" {
  description = "GUID of the Backup & Recovery Service instance"
  value       = var.brs_instance_guid
}

output "brs_tenant_id" {
  description = "Tenant ID of the Backup & Recovery Service instance"
  value       = var.brs_tenant_id
  sensitive   = true
}

output "connection_id" {
  description = "ID of the data source connection to the Backup & Recovery Service instance"
  value       = var.brs_connection_id
  sensitive   = true
}

output "protection_group_ids" {
  description = "Map of protection group names to their IDs. Empty if protection groups are not deployed."
  value       = { for k, v in ibm_backup_recovery_protection_group.protection_group : k => v.id }
}

output "auto_protect_pg_id" {
  description = "ID of the auto-protect protection group created by BRS when enable_auto_protect=true. Null when auto-protect is not enabled or the registration has not yet propagated."
  # Two paths to the same ID — top-level attribute auto_protection_group_id
  # is more reliable at plan time; the nested path is the canonical reference.
  # coalesce picks whichever is non-null first.
  value = try(coalesce(
    ibm_backup_recovery_source_registration.source_registration[0].auto_protection_group_id,
    ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].auto_protect_config[0].protection_group_id,
  ), null)
}

output "protection_sources" {
  description = "List of protection sources."
  value       = try(data.ibm_backup_recovery_protection_sources.sources[0], null)
  sensitive   = true
}

output "recovery_ids" {
  description = "Map of recovery operation names to their IDs. Empty if recovery is not enabled."
  value       = { for k, v in ibm_backup_recovery.recover_snapshot : k => v.id }
}

output "recovery_status" {
  description = "Map of recovery operation names to their status information. Empty if recovery is not enabled by the calling module."
  value = {
    for k, v in ibm_backup_recovery.recover_snapshot : k => {
      id     = v.id
      status = v.status
      name   = v.name
    }
  }
}

output "latest_snapshots" {
  description = "Map of protection group names to the most recent successful snapshot ID per protection group. Populated only when recovery is enabled by the calling module, because snapshot discovery relies on the backup-polling infrastructure (`terraform_data.wait_for_backup_run` and `data.ibm_backup_recovery_protection_group_runs`) that is activated when recovery is enabled. Use the snapshot IDs from this output as explicit `snapshot_id` values in a recovery's `kubernetes_params.objects` to target a specific backup rather than always recovering the latest."
  value       = local.latest_snapshots
}

output "target_cluster_id" {
  description = "Target cluster ID for recovery operations. Same as source cluster for `same-cluster` recovery mode."
  value       = local.target_cluster_id
}

output "backup_runs_summary" {
  description = "Summary of backup runs per protection group. Shows run count and latest run status. Empty if recovery is not enabled by the calling module."
  value = {
    for pg_name, runs in data.ibm_backup_recovery_protection_group_runs.backup_runs : pg_name => {
      total_runs    = length(try(runs.runs, []))
      latest_run_id = try(runs.runs[0].id, null)
      latest_status = try(coalesce(
        try(runs.runs[0].local_backup_info[0].status, null),
        try(runs.runs[0].archival_info[0].archival_target_results[0].status, null),
        try(runs.runs[0].objects[0].archival_info[0].archival_target_results[0].status, null),
        try(runs.runs[0].objects[0].local_snapshot_info[0].snapshot_info[0].status, null),
      ), null)
      latest_snapshot_id  = lookup(local.latest_snapshots, pg_name, null)
      polled_backup_ready = contains(keys(terraform_data.wait_for_backup_run), pg_name)
    }
  }
}

output "brs_instance_url" {
  description = "Endpoint URL for the BRS instance, derived from the IBM Cloud resource extensions. Correct for both staging and production environments."
  value       = local.backup_recovery_instance_url != null ? "https://${local.backup_recovery_instance_url}" : null
}

output "brs_tags" {
  description = "BRS tags that should be added to the cluster to prevent tag drift. Include these in your cluster's tags input."
  value       = local.brs_instance_region != null && var.brs_instance_guid != null ? ["brs-region:${local.brs_instance_region}", "brs-guid:${var.brs_instance_guid}"] : []
}

output "brsagent_token" {
  description = "The brsagent service account token. Pass this to a second module invocation with execution_stage='brs_management' as var.brsagent_token so the source registration can authenticate with the cluster using the correct SA token."
  value       = try(kubernetes_secret_v1.brsagent_token[0].data["token"], null)
  sensitive   = true
}

output "kubernetes_component_upgrade_message" {
  description = "Result message from the Kubernetes component upgrade approval action, if `approve_kubernetes_component_upgrade` is enabled."
  value       = try(ibm_backup_recovery_kubernetes_component_upgrade_action.component_upgrade[0].message, null)
}

output "dsc_storage_class" {
  description = "Resolved StorageClass used for Data Source Connector PVCs."
  value       = local.dsc_storage_class
}
