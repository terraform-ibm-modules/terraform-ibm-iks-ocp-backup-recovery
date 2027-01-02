output "brs_instance_url" {
  value       = module.backup_recovery.brs_instance_url
  description = "Endpoint URL of the Backup and Recovery instance."
}

output "brs_tenant_id" {
  value       = module.backup_recovery.brs_tenant_id
  description = "Tenant ID of the Backup and Recovery instance."
  sensitive   = true
}

output "brs_instance_guid" {
  value       = module.backup_recovery.brs_instance_guid
  description = "GUID of the Backup and Recovery instance."
}

output "protection_group_ids" {
  value       = module.backup_recovery.protection_group_ids
  description = "Map of protection group names to BRS protection group IDs."
  sensitive   = true
}

output "recovery_ids" {
  value       = module.backup_recovery.recovery_ids
  description = "Map of recovery names to BRS recovery IDs."
}
