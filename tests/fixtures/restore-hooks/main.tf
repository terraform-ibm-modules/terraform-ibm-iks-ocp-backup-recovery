locals {
  brs_region = element(split(":", var.existing_brs_instance_crn), 5)
}

data "ibm_container_cluster_config" "cluster_config" {
  cluster_name_id   = var.cluster_id
  resource_group_id = var.cluster_resource_group_id
  admin             = true
}

module "brs_instance" {
  source                    = "terraform-ibm-modules/backup-recovery/ibm"
  version                   = "2.0.1"
  region                    = local.brs_region
  resource_group_id         = var.cluster_resource_group_id
  ibmcloud_api_key          = var.ibmcloud_api_key # pragma: allowlist secret
  instance_name             = "${var.prefix}-brs"
  existing_brs_instance_crn = var.existing_brs_instance_crn
  create_new_instance       = false
  connection_name           = "${var.prefix}-rh-conn"
  create_new_connection     = true
  endpoint_type             = "public"
  connection_env_type       = "kRoksVpc"
  policies = [
    {
      name              = "${var.prefix}-rh-policy"
      create_new_policy = true
      schedule = {
        unit         = "Days"
        day_schedule = { frequency = 1 }
      }
      retention = {
        unit     = "Days"
        duration = 2
      }
    }
  ]
}

module "backup_recovery" {
  source                    = "../../.."
  ibmcloud_api_key          = var.ibmcloud_api_key # pragma: allowlist secret
  cluster_id                = var.cluster_id
  cluster_crn               = var.cluster_crn
  cluster_resource_group_id = var.cluster_resource_group_id
  kube_type                 = "openshift"
  add_cluster_tags          = false
  # Intentionally pins the private cluster API endpoint for BRS registration
  # (the default public-with-private-fallback path is tested by local DA E2E
  # tests in tests/other_test.go and da_validations.tftest.hcl).
  use_private_cluster_endpoint = true
  connection_env_type          = "kRoksVpc"
  brs_endpoint_type            = "public"
  brs_tenant_id                = module.brs_instance.tenant_id
  brs_connection_id            = module.brs_instance.connection_id
  brs_registration_token       = module.brs_instance.registration_token
  brs_instance_guid            = module.brs_instance.brs_instance_guid
  brs_instance_crn             = module.brs_instance.brs_instance_crn
  brs_instance_public_url      = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.public"])
  brs_instance_private_url     = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.private"])
  resolved_policy_ids          = module.brs_instance.resolved_policy_ids
  brs_connector_metadata       = module.brs_instance.brs_connector_metadata
  enable_auto_protect          = false
  deployment_mode              = "full_backup_recovery"
  protection_groups = [
    {
      name                  = "${var.prefix}-rh-pg"
      policy_name           = "${var.prefix}-rh-policy"
      leverage_csi_snapshot = true
      delete_snapshots      = true
      objects               = [{ name = var.source_ns }]
    }
  ]
  recoveries = var.recoveries
  depends_on = [data.ibm_container_cluster_config.cluster_config]
}
