locals {
  # --- Environment type detection ---
  is_vpc     = length(regexall("Vpc$", var.source_connection_env_type)) > 0
  is_classic = length(regexall("Classic$", var.source_connection_env_type)) > 0

  # --- Recovery mode detection ---
  is_full_recovery = var.deployment_mode == "full_backup_recovery"

  # --- BRS instance provisioning mode ---
  # Matches module.brs_instance's own inference: when create_new_brs_instance is
  # null, a new BRS instance is created if existing_brs_instance_crn is null/empty.
  has_existing_brs_crn = var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != ""
  is_new_brs_instance  = coalesce(var.create_new_brs_instance, !local.has_existing_brs_crn)

  # --- Cluster API endpoint resolution ---
  # "default" uses whichever endpoint is available (public if enabled, falling back
  # to private for private-only clusters). Explicit "private"/"vpe"/"link" prefers
  # the private service endpoint URL.
  source_cluster_private_endpoint_url = local.is_classic ? try(data.ibm_container_cluster.classic_cluster[0].private_service_endpoint_url, null) : try(data.ibm_container_vpc_cluster.vpc_cluster[0].private_service_endpoint_url, null)
  source_cluster_public_endpoint_url  = local.is_classic ? try(data.ibm_container_cluster.classic_cluster[0].public_service_endpoint_url, null) : try(data.ibm_container_vpc_cluster.vpc_cluster[0].public_service_endpoint_url, null)
  source_cluster_private_available    = local.is_classic ? try(data.ibm_container_cluster.classic_cluster[0].private_service_endpoint, true) : try(data.ibm_container_vpc_cluster.vpc_cluster[0].private_service_endpoint, true)
  source_cluster_endpoint = var.source_cluster_config_endpoint_type != "default" ? (
    try(coalesce(local.source_cluster_private_endpoint_url, local.source_cluster_public_endpoint_url), null)
    ) : (
    try(coalesce(local.source_cluster_public_endpoint_url, local.source_cluster_private_endpoint_url), null)
  )
  # Endpoint registered with BRS for the in-cluster DSC pod — always prefer
  # private_service_endpoint_url (when enabled) so DSC reaches the local cluster
  # API over VPC private routing even when Outbound Traffic Protection blocks
  # public egress from worker pods.
  source_cluster_registration_endpoint = local.source_cluster_private_available != false ? (
    try(coalesce(local.source_cluster_private_endpoint_url, local.source_cluster_public_endpoint_url), null)
    ) : (
    try(coalesce(local.source_cluster_public_endpoint_url, local.source_cluster_private_endpoint_url), null)
  )

  target_cluster_private_endpoint_url = try(data.ibm_container_vpc_cluster.target_cluster[0].private_service_endpoint_url, null)
  target_cluster_public_endpoint_url  = try(data.ibm_container_vpc_cluster.target_cluster[0].public_service_endpoint_url, null)
  target_cluster_private_available    = try(data.ibm_container_vpc_cluster.target_cluster[0].private_service_endpoint, true)
  target_cluster_endpoint = var.target_cluster_config_endpoint_type != "default" ? (
    try(coalesce(local.target_cluster_private_endpoint_url, local.target_cluster_public_endpoint_url), null)
    ) : (
    try(coalesce(local.target_cluster_public_endpoint_url, local.target_cluster_private_endpoint_url), null)
  )
  target_cluster_registration_endpoint = local.target_cluster_private_available != false ? (
    try(coalesce(local.target_cluster_private_endpoint_url, local.target_cluster_public_endpoint_url), null)
    ) : (
    try(coalesce(local.target_cluster_public_endpoint_url, local.target_cluster_private_endpoint_url), null)
  )
}
# Retrieve information about an existing VPC cluster
# Uses ibm.source_cluster provider — source account in cross-account deployments.
data "ibm_container_vpc_cluster" "vpc_cluster" {
  count             = local.is_vpc ? 1 : 0
  provider          = ibm.source_cluster
  name              = var.source_cluster_id
  resource_group_id = var.source_cluster_resource_group_id
  wait_till         = var.wait_till
  wait_till_timeout = var.wait_till_timeout
}

# Retrieve information about an existing Classic cluster
data "ibm_container_cluster" "classic_cluster" {
  count             = local.is_classic ? 1 : 0
  provider          = ibm.source_cluster
  name              = var.source_cluster_id
  resource_group_id = var.source_cluster_resource_group_id
  wait_till         = var.wait_till
  wait_till_timeout = var.wait_till_timeout
}
data "ibm_container_cluster_config" "cluster_config" {
  provider          = ibm.source_cluster
  cluster_name_id   = var.source_cluster_id
  resource_group_id = var.source_cluster_resource_group_id
  config_dir        = "${path.module}/kubeconfig"
  endpoint_type = var.source_cluster_config_endpoint_type != "default" ? var.source_cluster_config_endpoint_type : (
    try(coalesce(local.source_cluster_public_endpoint_url), "") == "" ? "private" : null
  )
  admin = true

  # Wait for cluster to be ready before fetching config
  # This prevents timeouts when cluster is still provisioning
  depends_on = [
    data.ibm_container_vpc_cluster.vpc_cluster,
    data.ibm_container_cluster.classic_cluster
  ]
}

##############################################################################
# VPC Block CSI Driver Addon Upgrade (VPC clusters only, always-on)
##############################################################################

# Drop the legacy full-addon state entry on upgrade without uninstalling
# existing cluster addons (e.g. openshift-data-foundation, vpc-file-csi-driver).
# Shrinking addons in-place on the same resource address causes the IBM provider
# to call ConfigureAddons(Enable=false) on every removed addon.
removed {
  from = ibm_container_addons.source_cluster_addons

  lifecycle {
    destroy = false
  }
}

# Manage only vpc-block-csi-driver with manage_all_addons = false so other
# cluster addons (e.g. openshift-data-foundation, vpc-file-csi-driver) and
# their parameters_json are never modified, drifted, or stripped.
resource "ibm_container_addons" "source_vpc_block_csi_addon" {
  count             = local.is_vpc && var.manage_vpc_block_csi_addon ? 1 : 0
  provider          = ibm.source_cluster
  cluster           = var.source_cluster_id
  manage_all_addons = false

  addons {
    name    = "vpc-block-csi-driver"
    version = var.vpc_block_csi_driver_version
  }

  depends_on = [data.ibm_container_vpc_cluster.vpc_cluster]
}

module "existing_brs_crn_parser" {
  count   = local.has_existing_brs_crn ? 1 : 0
  source  = "terraform-ibm-modules/common-utilities/ibm//modules/crn-parser"
  version = "1.9.0"
  crn     = var.existing_brs_instance_crn
}

locals {
  region = local.has_existing_brs_crn ? module.existing_brs_crn_parser[0].region : var.region

  # Cluster regions — mirror the provider.tf fallback chains so that VPC IS API
  # calls (subnet lookups, security group, VPE gateway) target the right region.
  # Fallback order: explicit cluster region -> var.region -> local.region
  # (CRN-parsed BRS region only when var.region is null).
  # Do NOT fall back to local.region ahead of var.region: callers frequently
  # pass existing_brs_instance_crn in one region (e.g. au-syd) and var.region
  # for the cluster VPC region (e.g. ca-tor, eu-gb, br-sao) without setting
  # source_cluster_region; ibm.source_cluster uses var.region, so brs_vpe must too.
  source_cluster_region_resolved = var.source_cluster_region != null ? var.source_cluster_region : (
    var.region != null ? var.region : local.region
  )
  target_cluster_region_resolved = (
    var.target_cluster_region != null ? var.target_cluster_region : local.source_cluster_region_resolved
  )
}

##############################################################################
# BRS Instance — owned by the DA, not the root module.
#
# The DA creates the BRS instance here (using the ibm / BRS-account provider)
# and passes the resulting values into module.protect_cluster as prerequisites.
# The root module's internal backup_recovery_instance is skipped when these
# values are provided (brs_tenant_id != null).
##############################################################################

module "brs_instance" {
  source                    = "terraform-ibm-modules/backup-recovery/ibm"
  version                   = "2.0.1"
  providers                 = { ibm = ibm } # always the BRS (target) account
  region                    = local.region
  resource_group_id         = var.brs_resource_group_id != null ? var.brs_resource_group_id : var.source_cluster_resource_group_id
  ibmcloud_api_key          = var.ibmcloud_api_key
  instance_name             = var.brs_instance_name
  service_type              = var.brs_service_type
  existing_brs_instance_crn = var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "" ? var.existing_brs_instance_crn : null
  create_new_instance       = var.create_new_brs_instance
  connection_name           = var.source_brs_connection_name
  create_new_connection     = var.source_brs_create_new_connection
  resource_tags             = var.resource_tags
  access_tags               = var.access_tags
  endpoint_type             = var.brs_endpoint_type
  connection_env_type       = var.source_connection_env_type
  install_required_binaries = var.install_required_binaries
  policies                  = var.policies
}

# Stage 1: Source Cluster Infrastructure & DSC Helm Deployment (Source Account)
module "source_cluster_prep" {
  source = "../.."
  providers = {
    ibm        = ibm.source_cluster
    kubernetes = kubernetes
    helm       = helm
  }

  execution_stage              = "cluster_prep"
  install_required_binaries    = var.install_required_binaries
  cluster_id                   = var.source_cluster_id
  cluster_resource_group_id    = var.source_cluster_resource_group_id
  cluster_config_endpoint_type = var.source_cluster_config_endpoint_type
  kube_type                    = var.source_kube_type
  wait_till                    = var.wait_till
  wait_till_timeout            = var.wait_till_timeout
  connection_env_type          = var.source_connection_env_type
  ibmcloud_api_key             = var.source_ibmcloud_api_key != null ? var.source_ibmcloud_api_key : var.ibmcloud_api_key

  # DSC configuration for source cluster
  dsc_chart_uri           = var.dsc_chart_uri
  dsc_name                = var.dsc_name
  dsc_replicas            = var.dsc_replicas
  dsc_namespace           = var.dsc_namespace
  dsc_helm_timeout        = var.dsc_helm_timeout
  dsc_storage_class       = var.source_dsc_storage_class
  create_dsc_worker_pool  = var.source_create_dsc_worker_pool
  dsc_worker_pool_zones   = var.dsc_worker_pool_zones
  dsc_worker_pool_flavor  = var.source_dsc_worker_pool_flavor
  dsc_pod_cpu_limits      = var.dsc_pod_cpu_limits
  dsc_pod_memory_limits   = var.dsc_pod_memory_limits
  dsc_pod_cpu_requests    = var.dsc_pod_cpu_requests
  dsc_pod_memory_requests = var.dsc_pod_memory_requests
  # BRS prerequisite inputs for DSC metadata discovery and registration
  brs_endpoint_type      = var.brs_endpoint_type
  brs_service_type       = var.brs_service_type
  brs_tenant_id          = module.brs_instance.tenant_id
  brs_instance_guid      = module.brs_instance.brs_instance_guid
  brs_instance_crn       = module.brs_instance.brs_instance_crn
  brs_registration_token = module.brs_instance.registration_token
  # When provisioning a brand-new BRS instance in the same apply, brs_connector_metadata
  # is unknown at plan time, which makes helm_release.version unknown and causes Helm v3
  # OCI chart lookup to fail at plan time. Passing null lets cluster_prep fall back to
  # its plan-time-static default chart version (unless var.dsc_chart_uri is explicitly set).
  brs_connector_metadata = local.is_new_brs_instance ? null : module.brs_instance.brs_connector_metadata
}

# Stage 2: Source Cluster BRS Registration, Protection Groups & Operations (BRS Account)
module "protect_cluster" {
  source = "../.."
  providers = {
    ibm = ibm # target (BRS) account
  }

  execution_stage              = "brs_management"
  install_required_binaries    = var.install_required_binaries
  cluster_id                   = var.source_cluster_id
  cluster_crn                  = local.is_classic ? try(data.ibm_container_cluster.classic_cluster[0].crn, null) : try(data.ibm_container_vpc_cluster.vpc_cluster[0].crn, null)
  cluster_endpoint             = local.source_cluster_registration_endpoint
  kubectl_cluster_endpoint     = local.source_cluster_endpoint
  cluster_resource_group_id    = var.source_cluster_resource_group_id
  cluster_config_endpoint_type = var.source_cluster_config_endpoint_type
  # ibm_resource_tag runs under the BRS-account provider, which cannot tag
  # clusters belonging to another IBM Cloud account (cross-account deployments).
  add_cluster_tags    = var.add_cluster_tags && !local.is_cross_account
  kube_type           = var.source_kube_type
  wait_till           = var.wait_till
  wait_till_timeout   = var.wait_till_timeout
  connection_env_type = var.source_connection_env_type
  deployment_mode     = var.deployment_mode

  # BRS prerequisite inputs (DA owns the BRS instance via module.brs_instance)
  ibmcloud_api_key         = var.ibmcloud_api_key
  brs_endpoint_type        = var.brs_endpoint_type
  brs_service_type         = var.brs_service_type
  brs_tenant_id            = module.brs_instance.tenant_id
  brs_connection_id        = module.brs_instance.connection_id
  brs_registration_token   = module.brs_instance.registration_token
  brs_instance_guid        = module.brs_instance.brs_instance_guid
  brs_instance_crn         = module.brs_instance.brs_instance_crn
  brs_instance_public_url  = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.public"])
  brs_instance_private_url = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.private"])
  brs_connector_metadata   = local.is_new_brs_instance ? null : module.brs_instance.brs_connector_metadata
  resolved_policy_ids      = module.brs_instance.resolved_policy_ids

  # brsagent SA token created by module.source_cluster_prep (cluster_prep stage).
  # The brs_management stage has count=0 for kubernetes_secret_v1.brsagent_token,
  # so the token must be passed in explicitly from the cluster_prep output.
  brsagent_token = module.source_cluster_prep.brsagent_token

  # DSC Settings referenced during registration/discovery
  dsc_chart_uri                        = var.dsc_chart_uri
  dsc_name                             = var.dsc_name
  dsc_namespace                        = var.dsc_namespace
  datamover_service_type               = var.datamover_service_type
  datamover_hostport_number            = var.datamover_hostport_number
  datamover_tolerations                = var.datamover_tolerations
  registration_images                  = var.registration_images
  upgrade_mode                         = var.upgrade_mode
  approve_kubernetes_component_upgrade = var.approve_kubernetes_component_upgrade
  enable_auto_protect                  = var.deployment_mode != "connected_component" && var.enable_auto_protect

  # Backup Policy & Groups (disabled in connected_component mode, where these
  # inputs are hidden in IBM Cloud Catalog).
  auto_protect_policy_name = var.deployment_mode != "connected_component" ? var.auto_protect_policy_name : null
  protection_groups        = var.deployment_mode != "connected_component" ? var.protection_groups : null

  # Recovery Settings
  recovery_mode                    = var.recovery_type
  target_cluster_id                = var.target_cluster_id
  target_cluster_resource_group_id = var.target_cluster_resource_group_id
  backup_run_poll_timeout_minutes  = var.recovery_wait_timeout_minutes
  backup_run_poll_interval_seconds = var.recovery_poll_interval_seconds

  depends_on = [
    module.source_cluster_prep,
    # Ensure VPE gateway is created before registering the source cluster with BRS
    # so that DSC↔BRS traffic can route over the IBM private backbone from the start.
    terraform_data.brs_vpe,
  ]
}

##############################################################################
# Virtual Private Endpoint Gateway for BRS
##############################################################################

locals {
  # Cross-account detection: S2S policy needed only when the VPC account
  # (ibm.source_cluster) differs from the BRS instance account (ibm).
  tgt_jwt_raw = split(".", data.ibm_iam_auth_token.brs_account.iam_access_token)[1]
  tgt_jwt_padded = format("%s%s",
    local.tgt_jwt_raw,
    substr("====", 0, (4 - (length(local.tgt_jwt_raw) % 4)) % 4)
  )
  brs_account_id = jsondecode(
    base64decode(replace(replace(local.tgt_jwt_padded, "-", "+"), "_", "/"))
  ).account.bss

  src_jwt_raw = split(".", data.ibm_iam_auth_token.cluster_account.iam_access_token)[1]
  src_jwt_padded = format("%s%s",
    local.src_jwt_raw,
    substr("====", 0, (4 - (length(local.src_jwt_raw) % 4)) % 4)
  )
  cluster_account_id = jsondecode(
    base64decode(replace(replace(local.src_jwt_padded, "-", "+"), "_", "/"))
  ).account.bss

  is_cross_account = local.cluster_account_id != local.brs_account_id

  brs_vpe_active = var.create_source_cluster_brs_vpe_gateway && local.is_vpc

  brs_vpe_name_resolved = var.source_brs_vpe_name != null ? var.source_brs_vpe_name : "${lower(var.source_brs_connection_name)}-vpe"

  # Subnet auto-discovery from existing cluster worker pools.
  # When vpc_subnets is supplied explicitly (e.g. new cluster created in the same apply)
  # the lookup is skipped so the count is always plan-time-static.
  cluster_subnet_ids = local.brs_vpe_active && local.is_vpc && length(var.source_vpc_subnets) == 0 ? distinct(flatten(
    data.ibm_container_vpc_cluster.vpc_cluster[*].worker_pools[*].zones[*].subnets[*].id
  )) : []
  cluster_subnet_lookup_count = length(local.cluster_subnet_ids) > 0 ? length(local.cluster_subnet_ids) : 0

  resolved_vpc_id = var.source_vpc_id != null ? var.source_vpc_id : (
    local.cluster_subnet_lookup_count > 0 ? data.ibm_is_subnet.cluster_subnet[0].vpc : null
  )
  resolved_vpc_subnets = length(var.source_vpc_subnets) > 0 ? var.source_vpc_subnets : [
    for s in data.ibm_is_subnet.cluster_subnet : { name = s.name, id = s.id, zone = s.zone }
  ]
}

# IAM tokens used for cross-account detection.
data "ibm_iam_auth_token" "brs_account" {}
data "ibm_iam_auth_token" "cluster_account" {
  provider = ibm.source_cluster
}

# Subnet lookups for VPE auto-discovery (skipped when vpc_subnets supplied).
data "ibm_is_subnet" "cluster_subnet" {
  count      = local.cluster_subnet_lookup_count
  provider   = ibm.source_cluster
  identifier = local.cluster_subnet_ids[count.index]
}

# kube-vpegw security group — created automatically by IKS/ROKS for every VPC cluster.
data "ibm_is_security_group" "kube_vpeg_sg" {
  count    = local.brs_vpe_active ? 1 : 0
  provider = ibm.source_cluster
  name     = "kube-vpegw-${local.resolved_vpc_id}"

  depends_on = [
    data.ibm_container_vpc_cluster.vpc_cluster,
  ]
}

##############################################################################
# S2S IAM Authorization Policy  (cross-account only)
# Created in the BRS (target) account so the source-account VPC endpoint-gateway
# service can resolve the BRS CRN across account boundaries.
##############################################################################

module "brs_s2s_auth" {
  count   = local.brs_vpe_active && local.is_cross_account ? 1 : 0
  source  = "terraform-ibm-modules/s2s-auth/ibm"
  version = "2.3.1"

  enable_cbr = false

  service_map = {
    "brs-vpe-source-to-brs-target" = {
      source_service_name       = "is"
      source_resource_type      = "endpoint-gateway"
      source_service_account_id = local.cluster_account_id
      target_service_name       = var.brs_service_type
      # Use module.brs_instance directly to avoid a circular dependency:
      # brs_s2s_auth → brs_vpe → protect_cluster requires that protect_cluster
      # does NOT feed back into brs_s2s_auth. The value is identical because
      # module.protect_cluster receives brs_instance_guid from module.brs_instance.
      target_resource_instance_id = module.brs_instance.brs_instance_guid
      roles                       = ["Viewer"]
      description                 = "Allow VPC endpoint-gateway in account ${local.cluster_account_id} to target BRS instance ${module.brs_instance.brs_instance_guid}"
    }
  }
}

# VPE Gateway for source cluster — idempotent shell-based creation.
# Uses ensure_vpe.sh so the gateway is never destroyed by terraform destroy.

locals {
  brs_vpe_subnet_ids = local.brs_vpe_active ? join(",", sort([for s in local.resolved_vpc_subnets : s.id])) : ""
}

resource "terraform_data" "brs_vpe" {
  count = local.brs_vpe_active ? 1 : 0

  triggers_replace = {
    vpe_name          = local.brs_vpe_name_resolved
    vpc_id            = local.resolved_vpc_id
    brs_instance_crn  = module.brs_instance.brs_instance_crn
    resource_group_id = var.source_cluster_resource_group_id
    # Use the cluster region (not local.region which is the BRS instance region).
    # The VPC IS endpoint-gateway API must be called against the VPC's region.
    region            = local.source_cluster_region_resolved
    security_group_id = data.ibm_is_security_group.kube_vpeg_sg[0].id
    subnet_ids        = local.brs_vpe_subnet_ids
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = "${path.module}/../../scripts/ensure_vpe.sh '${self.triggers_replace.vpe_name}' '${self.triggers_replace.vpc_id}' '${self.triggers_replace.brs_instance_crn}' '${self.triggers_replace.resource_group_id}' '${self.triggers_replace.region}' '${self.triggers_replace.security_group_id}' '${self.triggers_replace.subnet_ids}'"
    environment = {
      IBMCLOUD_API_KEY    = var.source_ibmcloud_api_key != null ? var.source_ibmcloud_api_key : var.ibmcloud_api_key # pragma: allowlist secret
      PROVIDER_VISIBILITY = var.provider_visibility
    }
  }

  depends_on = [
    module.brs_s2s_auth,
    data.ibm_is_security_group.kube_vpeg_sg,
  ]
}

##############################################################################
# Recovery Configuration (Optional)
##############################################################################

locals {
  # Determine which explicitly Terraform-managed protection group to use for
  # recovery lookup. Only meaningful when protection_groups are defined —
  # auto-protect PGs are BRS-named (e.g. "AutoProtectK8s-060826-0707") and have
  # no relation to auto_protect_policy_name. For auto-protect, the real PG ID
  # comes from the auto_protect_pg_id output directly; recovery_pg_name is only
  # used to look up the protection_group_ids map and to build a label string.
  recovery_pg_name = local.is_full_recovery ? (
    var.recovery_protection_group_name != null ? var.recovery_protection_group_name :
    try(length(var.protection_groups), 0) > 0 ? var.protection_groups[0].name :
    null # auto-protect: no Terraform-managed PG name — pg_id comes from auto_protect_pg_id output
  ) : null

  # Human-readable label used in recovery resource names. Falls back to
  # "auto-protect" so the name is meaningful rather than using the policy name
  # (which has no relation to the BRS-assigned PG name).
  recovery_pg_label = local.recovery_pg_name != null ? local.recovery_pg_name : "auto-protect"

  # Resolved protection-group ID used in all recovery resources (wait, same-cluster,
  # cross-cluster). Prefers the explicitly Terraform-managed PG when recovery_pg_name
  # is set, falls back to the BRS-assigned auto-protect PG ID, then "" as a
  # plan-time placeholder (replaced by the real value at apply).
  # try() wraps coalesce() so that when all arguments are null (e.g. during a
  # plan before the module outputs are known) it gracefully returns "" instead
  # of throwing "no non-null, non-empty-string arguments".
  recovery_pg_id = try(coalesce(
    local.recovery_pg_name != null ? try(module.protect_cluster.protection_group_ids[local.recovery_pg_name], null) : null,
    module.protect_cluster.auto_protect_pg_id,
  ), "")
}

##############################################################################
# Target Cluster Registration
##############################################################################

# Needed for:
# 1. connected_component mode - to register both source and target clusters
# 2. full_backup_recovery mode with cross-cluster recovery
locals {
  deploy_target_cluster = (
    var.deployment_mode == "connected_component" ||
    (local.is_full_recovery && var.recovery_type == "cross-cluster")
  )
}

data "ibm_container_vpc_cluster" "target_cluster" {
  count             = local.deploy_target_cluster ? 1 : 0
  provider          = ibm.target_cluster
  name              = var.target_cluster_id
  resource_group_id = var.target_cluster_resource_group_id
  wait_till         = var.wait_till
  wait_till_timeout = var.wait_till_timeout
}

data "ibm_container_cluster_config" "target_cluster_config" {
  depends_on = [data.ibm_container_vpc_cluster.target_cluster]

  count             = local.deploy_target_cluster ? 1 : 0
  provider          = ibm.target_cluster
  cluster_name_id   = var.target_cluster_id
  resource_group_id = var.target_cluster_resource_group_id
  config_dir        = "${path.module}/kubeconfig"
  endpoint_type = var.target_cluster_config_endpoint_type != "default" ? var.target_cluster_config_endpoint_type : (
    try(coalesce(local.target_cluster_public_endpoint_url), "") == "" ? "private" : null
  )
  admin = true
}

# Target cluster BRS connection — reuses the same BRS instance, creates a
# separate data-source connection for the target cluster.
module "brs_target_connection" {
  count   = local.deploy_target_cluster ? 1 : 0
  source  = "terraform-ibm-modules/backup-recovery/ibm"
  version = "2.0.1"
  providers = {
    ibm = ibm # target (BRS) account
  }

  region                    = local.region
  resource_group_id         = var.brs_resource_group_id != null ? var.brs_resource_group_id : var.source_cluster_resource_group_id
  ibmcloud_api_key          = var.ibmcloud_api_key
  instance_name             = var.brs_instance_name
  existing_brs_instance_crn = module.brs_instance.brs_instance_crn
  create_new_instance       = false
  connection_name           = var.target_brs_connection_name != null ? var.target_brs_connection_name : "${var.target_cluster_id}-target-connection"
  service_type              = var.brs_service_type
  create_new_connection     = var.target_brs_create_new_connection
  resource_tags             = var.resource_tags
  access_tags               = var.access_tags
  endpoint_type             = var.brs_endpoint_type
  connection_env_type       = var.target_connection_env_type != null ? var.target_connection_env_type : var.source_connection_env_type
  install_required_binaries = var.install_required_binaries
  policies                  = []
}

# Stage 1 (Target): Target Cluster Infrastructure & DSC Helm Deployment (Target Account)
module "target_cluster_prep" {
  count  = local.deploy_target_cluster ? 1 : 0
  source = "../.."

  providers = {
    ibm        = ibm.target_cluster
    helm       = helm.target
    kubernetes = kubernetes.target
  }

  execution_stage              = "cluster_prep"
  install_required_binaries    = var.install_required_binaries
  cluster_id                   = var.target_cluster_id
  cluster_resource_group_id    = var.target_cluster_resource_group_id
  cluster_config_endpoint_type = var.target_cluster_config_endpoint_type
  kube_type                    = var.target_kube_type != null ? var.target_kube_type : var.source_kube_type
  wait_till                    = var.wait_till
  wait_till_timeout            = var.wait_till_timeout
  connection_env_type          = var.target_connection_env_type != null ? var.target_connection_env_type : var.source_connection_env_type
  ibmcloud_api_key             = var.target_ibmcloud_api_key != null ? var.target_ibmcloud_api_key : (var.source_ibmcloud_api_key != null ? var.source_ibmcloud_api_key : var.ibmcloud_api_key)

  # DSC configuration for target
  dsc_chart_uri           = var.dsc_chart_uri
  dsc_name                = var.dsc_name
  dsc_replicas            = var.dsc_replicas
  dsc_namespace           = var.dsc_namespace
  dsc_helm_timeout        = var.dsc_helm_timeout
  dsc_storage_class       = var.target_dsc_storage_class
  create_dsc_worker_pool  = var.target_create_dsc_worker_pool
  dsc_worker_pool_zones   = var.dsc_worker_pool_zones
  dsc_worker_pool_flavor  = var.target_dsc_worker_pool_flavor
  dsc_pod_cpu_limits      = var.dsc_pod_cpu_limits
  dsc_pod_memory_limits   = var.dsc_pod_memory_limits
  dsc_pod_cpu_requests    = var.dsc_pod_cpu_requests
  dsc_pod_memory_requests = var.dsc_pod_memory_requests

  # BRS prerequisite inputs for DSC metadata discovery and registration
  brs_endpoint_type      = var.brs_endpoint_type
  brs_service_type       = var.brs_service_type
  brs_tenant_id          = module.brs_instance.tenant_id
  brs_instance_guid      = module.brs_instance.brs_instance_guid
  brs_instance_crn       = module.brs_instance.brs_instance_crn
  brs_registration_token = module.brs_target_connection[0].registration_token
  brs_connector_metadata = local.is_new_brs_instance ? null : module.brs_instance.brs_connector_metadata
}

# Stage 2 (Target): Register target cluster with BRS (BRS Account)
module "target_cluster_registration" {
  count  = local.deploy_target_cluster ? 1 : 0
  source = "../.."

  providers = {
    ibm = ibm # BRS account
  }

  execution_stage              = "brs_management"
  install_required_binaries    = var.install_required_binaries
  cluster_id                   = var.target_cluster_id
  cluster_crn                  = try(data.ibm_container_vpc_cluster.target_cluster[0].crn, null)
  cluster_endpoint             = local.target_cluster_registration_endpoint
  kubectl_cluster_endpoint     = local.target_cluster_endpoint
  cluster_resource_group_id    = var.target_cluster_resource_group_id
  cluster_config_endpoint_type = var.target_cluster_config_endpoint_type
  # ibm_resource_tag runs under the BRS-account provider, which cannot tag
  # target clusters belonging to another IBM Cloud account.
  add_cluster_tags  = var.add_cluster_tags && !local.target_is_cross_account
  kube_type         = var.target_kube_type != null ? var.target_kube_type : var.source_kube_type
  wait_till         = var.wait_till
  wait_till_timeout = var.wait_till_timeout
  ibmcloud_api_key  = var.ibmcloud_api_key

  # BRS prerequisite inputs — same instance as source, target's own connection
  brs_endpoint_type        = var.brs_endpoint_type
  brs_service_type         = var.brs_service_type
  connection_env_type      = var.target_connection_env_type != null ? var.target_connection_env_type : var.source_connection_env_type
  brs_tenant_id            = module.brs_target_connection[0].tenant_id
  brs_connection_id        = module.brs_target_connection[0].connection_id
  brs_registration_token   = module.brs_target_connection[0].registration_token
  brs_instance_guid        = module.brs_instance.brs_instance_guid
  brs_instance_crn         = module.brs_instance.brs_instance_crn
  brs_instance_public_url  = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.public"])
  brs_instance_private_url = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.private"])
  brs_connector_metadata   = local.is_new_brs_instance ? null : module.brs_instance.brs_connector_metadata
  resolved_policy_ids      = null

  # brsagent SA token created by module.target_cluster_prep (cluster_prep stage).
  # The brs_management stage has count=0 for kubernetes_secret_v1.brsagent_token,
  # so the token must be passed in explicitly from the cluster_prep output.
  brsagent_token = module.target_cluster_prep[0].brsagent_token

  # DSC settings referenced during registration
  dsc_chart_uri                        = var.dsc_chart_uri
  dsc_name                             = var.dsc_name
  dsc_namespace                        = var.dsc_namespace
  datamover_service_type               = var.datamover_service_type
  datamover_hostport_number            = var.datamover_hostport_number
  datamover_tolerations                = var.datamover_tolerations
  registration_images                  = var.registration_images
  upgrade_mode                         = var.upgrade_mode
  approve_kubernetes_component_upgrade = var.approve_kubernetes_component_upgrade
  enable_auto_protect                  = false # Don't auto-protect target cluster

  # No protection groups for target (it's just a recovery destination)
  protection_groups = null

  depends_on = [
    module.target_cluster_prep,
    terraform_data.target_brs_vpe,
  ]
}

# VPE Gateway for target cluster (when create_target_cluster_brs_vpe_gateway = true)
# Routes target cluster's DSC↔BRS traffic over the IBM private backbone.
# Created before module.target_cluster_registration (mirroring source-side brs_vpe).
##############################################################################

data "ibm_iam_auth_token" "target_cluster_account" {
  count    = local.deploy_target_cluster ? 1 : 0
  provider = ibm.target_cluster
}

locals {
  # A VPE is only ever built for a VPC target cluster.
  target_is_vpc         = length(regexall("Vpc$", coalesce(var.target_connection_env_type, var.source_connection_env_type))) > 0
  target_brs_vpe_active = var.create_target_cluster_brs_vpe_gateway && local.target_is_vpc && local.deploy_target_cluster

  target_jwt_raw = local.deploy_target_cluster ? split(".", data.ibm_iam_auth_token.target_cluster_account[0].iam_access_token)[1] : ""
  target_jwt_padded = local.deploy_target_cluster ? format("%s%s",
    local.target_jwt_raw,
    substr("====", 0, (4 - (length(local.target_jwt_raw) % 4)) % 4)
  ) : ""
  target_cluster_account_id = local.deploy_target_cluster ? jsondecode(
    base64decode(replace(replace(local.target_jwt_padded, "-", "+"), "_", "/"))
  ).account.bss : null

  target_is_cross_account = local.deploy_target_cluster && local.target_cluster_account_id != local.brs_account_id
  # Avoid duplicate identical S2S IAM policy when brs_s2s_auth already authorized
  # the same account against the same BRS instance.
  create_target_brs_s2s_auth = (
    local.target_brs_vpe_active &&
    local.target_is_cross_account &&
    !(local.brs_vpe_active && local.is_cross_account && local.target_cluster_account_id == local.cluster_account_id)
  )

  target_brs_connection_name_resolved = var.target_brs_connection_name != null ? var.target_brs_connection_name : "${coalesce(var.target_cluster_id, "unknown")}-target-connection"
  target_brs_vpe_name_resolved        = var.target_brs_vpe_name != null ? var.target_brs_vpe_name : "${lower(local.target_brs_connection_name_resolved)}-vpe"

  # Subnet auto-discovery for target cluster (same pattern as source).
  target_cluster_subnet_ids = local.target_brs_vpe_active && length(var.target_vpc_subnets) == 0 ? distinct(flatten(
    data.ibm_container_vpc_cluster.target_cluster[*].worker_pools[*].zones[*].subnets[*].id
  )) : []
  target_cluster_subnet_lookup_count = length(local.target_cluster_subnet_ids)

  target_resolved_vpc_id = var.target_vpc_id != null ? var.target_vpc_id : (
    local.target_cluster_subnet_lookup_count > 0 ? data.ibm_is_subnet.target_cluster_subnet[0].vpc : null
  )
  target_resolved_vpc_subnets = length(var.target_vpc_subnets) > 0 ? var.target_vpc_subnets : [
    for s in data.ibm_is_subnet.target_cluster_subnet : { name = s.name, id = s.id, zone = s.zone }
  ]
}

data "ibm_is_subnet" "target_cluster_subnet" {
  count      = local.target_cluster_subnet_lookup_count
  provider   = ibm.target_cluster
  identifier = local.target_cluster_subnet_ids[count.index]
}

data "ibm_is_security_group" "target_kube_vpeg_sg" {
  count      = local.target_brs_vpe_active ? 1 : 0
  provider   = ibm.target_cluster
  name       = "kube-vpegw-${local.target_resolved_vpc_id}"
  depends_on = [data.ibm_container_vpc_cluster.target_cluster]
}

# VPE Gateway for target cluster — idempotent shell-based creation.
# Uses ensure_vpe.sh so the gateway is never destroyed by terraform destroy.

locals {
  target_brs_vpe_subnet_ids = local.target_brs_vpe_active ? join(",", sort([for s in local.target_resolved_vpc_subnets : s.id])) : ""
}

module "target_brs_s2s_auth" {
  count   = local.create_target_brs_s2s_auth ? 1 : 0
  source  = "terraform-ibm-modules/s2s-auth/ibm"
  version = "2.3.1"

  enable_cbr = false

  service_map = {
    "brs-vpe-target-to-brs-target" = {
      source_service_name         = "is"
      source_resource_type        = "endpoint-gateway"
      source_service_account_id   = local.target_cluster_account_id
      target_service_name         = var.brs_service_type
      target_resource_instance_id = module.brs_instance.brs_instance_guid
      roles                       = ["Viewer"]
      description                 = "Allow VPC endpoint-gateway in account ${local.target_cluster_account_id} to target BRS instance ${module.brs_instance.brs_instance_guid}"
    }
  }
}

resource "terraform_data" "target_brs_vpe" {
  count = local.target_brs_vpe_active ? 1 : 0

  triggers_replace = {
    vpe_name          = local.target_brs_vpe_name_resolved
    vpc_id            = local.target_resolved_vpc_id
    brs_instance_crn  = module.brs_instance.brs_instance_crn
    resource_group_id = var.target_cluster_resource_group_id
    # Use the resolved target cluster region (not var.target_cluster_region directly,
    # which may be null — null would be passed literally to the shell script).
    region            = local.target_cluster_region_resolved
    security_group_id = data.ibm_is_security_group.target_kube_vpeg_sg[0].id
    subnet_ids        = local.target_brs_vpe_subnet_ids
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = "${path.module}/../../scripts/ensure_vpe.sh '${self.triggers_replace.vpe_name}' '${self.triggers_replace.vpc_id}' '${self.triggers_replace.brs_instance_crn}' '${self.triggers_replace.resource_group_id}' '${self.triggers_replace.region}' '${self.triggers_replace.security_group_id}' '${self.triggers_replace.subnet_ids}'"
    environment = {
      IBMCLOUD_API_KEY    = var.target_ibmcloud_api_key != null ? var.target_ibmcloud_api_key : (var.source_ibmcloud_api_key != null ? var.source_ibmcloud_api_key : var.ibmcloud_api_key) # pragma: allowlist secret
      PROVIDER_VISIBILITY = var.provider_visibility
    }
  }

  depends_on = [
    module.brs_s2s_auth,
    module.target_brs_s2s_auth,
    data.ibm_is_security_group.target_kube_vpeg_sg,
  ]
}

# Wait for target registration to propagate
resource "time_sleep" "wait_for_target_registration" {
  count = local.deploy_target_cluster ? 1 : 0

  depends_on = [module.target_cluster_registration]

  create_duration = "90s"
}

##############################################################################
# Backup Completion Polling
##############################################################################

# module.protect_cluster already triggers an on-demand backup run for every
# protection group when deployment_mode is "full_backup_recovery" (see
# terraform_data.trigger_backup_run in the root module). Triggering a second
# run here would race with that one, so this only polls for the backup that
# module.protect_cluster already started.
resource "terraform_data" "wait_for_backup" {
  count = local.is_full_recovery ? 1 : 0

  # Keep the single existing map key (`protection_group_id`) so existing
  # explicit-PG workspaces upgrading from main see zero replacement diff.
  # In auto-protect mode (recovery_pg_name == null), pin to source_registration_id
  # so an async auto_protect_pg_id populating on Apply #2 refresh does not flip
  # "" -> "<pg_id>" and launch a duplicate recovery.
  triggers_replace = {
    protection_group_id = local.recovery_pg_name != null ? local.recovery_pg_id : module.protect_cluster.source_registration_id
  }

  depends_on = [
    module.protect_cluster,
    time_sleep.wait_for_target_registration
  ]

  input = {
    url                   = module.protect_cluster.brs_instance_url
    tenant                = module.protect_cluster.brs_tenant_id
    endpoint_type         = var.brs_endpoint_type
    instance_id           = module.protect_cluster.brs_instance_guid
    api_key               = sensitive(var.ibmcloud_api_key)
    timeout_minutes       = var.recovery_wait_timeout_minutes
    poll_interval_seconds = var.recovery_poll_interval_seconds
    binaries_path         = "/tmp"
    # protection_group_id is resolved from module outputs after apply.
    # It is passed via environment variable (not interpolated into the command
    # string) so that a null/unknown value at plan time does not cause
    # "Cannot include a null value in a string template".
    protection_group_id = local.recovery_pg_id
    source_id           = try(split("::", module.protect_cluster.source_registration_id)[1], "")
  }

  provisioner "local-exec" {
    command     = "${path.module}/../../scripts/wait_for_backup_run.sh '${self.input.url}' '${self.input.tenant}' '${self.input.endpoint_type}' '${self.input.instance_id}' \"$BRS_PG_ID\" '${self.input.timeout_minutes}' '${self.input.poll_interval_seconds}' '${self.input.binaries_path}' > /tmp/backup_run_out_${self.id}.json"
    interpreter = ["/bin/bash", "-c"]
    environment = {
      IBMCLOUD_API_KEY             = self.input.api_key # pragma: allowlist secret
      BRS_PG_ID                    = self.input.protection_group_id
      BRS_SOURCE_ID                = self.input.source_id
      RETRY_PREEXISTING_FAILED_RUN = "true"
    }
  }

  lifecycle {
    # Replacement is governed by triggers_replace; ignore in-place input drift
    # when an async auto_protect_pg_id populates on Apply #2 refresh.
    ignore_changes = [input]
  }
}

# Read wait_for_backup_run.sh JSON output ({snapshot_id, run_id, protection_group_id})
# into Terraform state using the same file() handoff pattern as recovery_id.
resource "terraform_data" "backup_run_result" {
  count = local.is_full_recovery ? 1 : 0

  triggers_replace = [terraform_data.wait_for_backup[0].id]

  input = try(jsondecode(file("/tmp/backup_run_out_${terraform_data.wait_for_backup[0].id}.json")), {})

  lifecycle {
    ignore_changes = [input]
  }

  depends_on = [terraform_data.wait_for_backup]
}

# Give BRS time to index the snapshot after the backup run completes.
resource "time_sleep" "wait_for_snapshot_visibility" {
  count = local.is_full_recovery ? 1 : 0

  depends_on      = [terraform_data.wait_for_backup]
  create_duration = "60s"
}

# Object ID for the snapshot lookup. Prefer an explicit namespace object from
# the recovery protection group (BRS stores Kubernetes object snapshots on the
# protected namespace/object ID as well as or instead of the cluster node), then
# fall back to the cluster-level node ID using the same IKS/OCP match rule as
# the root module's cluster_nodes local.
locals {
  snapshot_source_id            = tostring(tonumber(split("::", module.protect_cluster.source_registration_id)[1]))
  recovery_pg_obj               = local.recovery_pg_name != null ? try([for pg in coalesce(var.protection_groups, []) : pg if pg.name == local.recovery_pg_name][0], null) : null
  recovery_pg_first_object_id   = try(tonumber(local.recovery_pg_obj.objects[0].id), null)
  recovery_pg_first_object_name = try(local.recovery_pg_obj.objects[0].name, null)

  snapshot_namespace_object_id = local.recovery_pg_first_object_name != null ? try(flatten([
    for env in try(module.protect_cluster.protection_sources.protection_sources, []) : [
      for cluster_node in(env.nodes != null ? env.nodes : []) : [
        for ns_node in(cluster_node.nodes != null ? cluster_node.nodes : []) :
        tonumber(ns_node.protection_source[0].id)
        if ns_node.protection_source != null &&
        length(ns_node.protection_source) > 0 &&
        try(ns_node.protection_source[0].name, "") == local.recovery_pg_first_object_name
      ]
      if(
        # IKS path — source_id is the cluster node's own object ID
        (cluster_node.protection_source != null &&
          length(cluster_node.protection_source) > 0 &&
        tostring(cluster_node.protection_source[0].id) == local.snapshot_source_id) ||
        # OCP path — source_id appears as parent_id on one of the cluster's namespace children
        anytrue([
          for namespace_node in(cluster_node.nodes != null ? cluster_node.nodes : []) :
          namespace_node.protection_source != null &&
          length(namespace_node.protection_source) > 0 &&
          tostring(try(namespace_node.protection_source[0].parent_id, "")) == local.snapshot_source_id
        ])
      )
    ]
  ])[0], null) : null

  snapshot_cluster_object_id = try(flatten([
    for env in try(module.protect_cluster.protection_sources.protection_sources, []) : [
      for cluster_node in(env.nodes != null ? env.nodes : []) :
      tonumber(cluster_node.protection_source[0].id)
      if cluster_node.protection_source != null && length(cluster_node.protection_source) > 0 && (
        # IKS path — source_id is the cluster node's own object ID
        tostring(cluster_node.protection_source[0].id) == local.snapshot_source_id ||
        # OCP path — source_id appears as parent_id on one of the cluster's namespace children
        anytrue([
          for namespace_node in(cluster_node.nodes != null ? cluster_node.nodes : []) :
          namespace_node.protection_source != null &&
          length(namespace_node.protection_source) > 0 &&
          tostring(try(namespace_node.protection_source[0].parent_id, "")) == local.snapshot_source_id
        ])
      )
    ]
  ])[0], null)

  snapshot_object_id = try(coalesce(
    local.recovery_pg_first_object_id,
    local.snapshot_namespace_object_id,
    local.snapshot_cluster_object_id,
    try(tonumber(local.snapshot_source_id), null)
  ), null)

  # Plan-time-static flag: true only when the recovery PG specifies an explicit
  # object ID or name. Must NOT reference protection_sources (known after apply).
  has_explicit_snapshot_object = local.recovery_pg_first_object_id != null || local.recovery_pg_first_object_name != null
}

# Snapshots of the explicitly configured object taken by the backup run that
# wait_for_backup polled. Skipped for Auto-Protect (no explicit object) where
# BRS indexes snapshots on individual namespaces rather than the cluster node;
# those runs read snapshot_id / protection_group_id from backup_run_result.
# No postcondition here: postconditions re-evaluate during refresh/destroy and
# would block teardown if snapshots are empty or already deleted.
data "ibm_backup_recovery_object_snapshots" "latest" {
  count = local.is_full_recovery && local.has_explicit_snapshot_object ? 1 : 0

  object_id            = local.snapshot_object_id
  x_ibm_tenant_id      = module.protect_cluster.brs_tenant_id
  instance_id          = module.protect_cluster.brs_instance_guid
  region               = local.region
  endpoint_type        = var.brs_endpoint_type
  service_name         = var.brs_service_type
  protection_group_ids = local.recovery_pg_id != "" ? [element(split("::", local.recovery_pg_id), -1)] : null

  depends_on = [time_sleep.wait_for_snapshot_visibility]
}

locals {
  snapshot_data = local.is_full_recovery ? {
    snapshot_id = try(coalesce(
      try(data.ibm_backup_recovery_object_snapshots.latest[0].snapshots[0].id, ""),
      try(tostring(terraform_data.backup_run_result[0].output.snapshot_id), "")
    ), "")
  } : null
}

##############################################################################
# Recovery (same-cluster and cross-cluster)
#
# PROVIDER LIMITATION (ibm-cloud/ibm v2.4.0):
#   ibm_backup_recovery has a CustomizeDiff that marks ALL fields immutable.
#   It fires for every plan computation — even with ignore_changes = all and
#   even for create-before-destroy replacements — any time a config attribute
#   differs from state at plan time. Because local.recovery_pg_id is
#   (known after apply) whenever the protection group is being recreated
#   in the same apply, any replace_triggered_by on ibm_backup_recovery
#   consistently triggers this error:
#
#     "[ERROR] Resource ibm_backup_recovery cannot be updated. Field: kubernetes_params"
#
#   The fix: replace ibm_backup_recovery with a script-based approach.
#   terraform_data.recovery_trigger calls scripts/trigger_recovery.sh
#   (which POSTs /v2/data-protect/recoveries directly) and writes the
#   recovery_id to /tmp. terraform_data.recovery_id reads that file and
#   stores the recovery_id in .output for use by wait_for_recovery_completion.
#
#   Legacy state entries for ibm_backup_recovery.recovery are detached without
#   destroying via the `removed { lifecycle { destroy = false } }` block below
#   (BRS API rejects DELETE on recovery records — they are immutable audit history).
##############################################################################

# Step 1 — Trigger the recovery via script and write recovery_id to a file
# keyed by self.id (unknown at plan time → defers file write to apply).
# Triggered on every new backup run or new target registration.
resource "terraform_data" "recovery_trigger" {
  count = local.is_full_recovery ? 1 : 0

  triggers_replace = {
    wait_for_backup     = terraform_data.wait_for_backup[0].id
    target_registration = var.recovery_type == "cross-cluster" ? module.target_cluster_registration[0].source_registration_id : ""
  }

  input = {
    url           = module.protect_cluster.brs_instance_url
    tenant        = module.protect_cluster.brs_tenant_id
    endpoint_type = var.brs_endpoint_type
    instance_id   = module.protect_cluster.brs_instance_guid
    api_key       = sensitive(var.ibmcloud_api_key)
    # When enable_auto_protect = true with no explicit protection_groups, local.recovery_pg_id is ""
    # because BRS creates AutoProtectK8s-* asynchronously. Fall back to the protection_group_id
    # recorded on the latest snapshot or backup_run_result (stripping any "<tenant>::" prefix).
    pg_id = local.recovery_pg_id != "" ? element(split("::", local.recovery_pg_id), -1) : try(coalesce(
      try(reverse(split("::", data.ibm_backup_recovery_object_snapshots.latest[0].snapshots[0].protection_group_id))[0], ""),
      try(reverse(split("::", tostring(terraform_data.backup_run_result[0].output.protection_group_id)))[0], "")
    ), "")
    namespace_prefix  = var.recovery_namespace_prefix
    target_source_id  = var.recovery_type == "cross-cluster" ? tostring(tonumber(split("::", module.target_cluster_registration[0].source_registration_id)[1])) : ""
    binaries_path     = "/tmp"
    recovery_type     = var.recovery_type
    recovery_pg_label = local.recovery_pg_label
    # KubernetesLabel schema: {key: <source_class>, value: <target_class>}
    # Only apply storage class mapping during cross-cluster recovery; applying
    # Classic->VPC defaults on Classic same-cluster recovery would remap valid
    # ibmc-block-* PVCs to nonexistent ibmc-vpc-block-metro-* classes.
    storage_class_mapping_json = var.recovery_type == "cross-cluster" ? jsonencode([for src, tgt in var.recovery_storage_class_mapping : { key = src, value = tgt }]) : "[]"
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    # Capture only the last line of stdout (the recovery_id) so that
    # script progress/info lines written to stdout do not corrupt the file.
    command = <<-EOT
      set -o pipefail
      recovery_prefix=""
      if [ "$${RECOVERY_TYPE}" = "cross-cluster" ]; then
        recovery_prefix="cross-cluster-"
      fi
      recovery_name="$${recovery_prefix}recovery-$${RECOVERY_PG_LABEL}-$(date +%Y%m%d-%H%M)"
      ${path.module}/../../scripts/trigger_recovery.sh \
        '${self.input.url}' \
        '${self.input.tenant}' \
        '${self.input.endpoint_type}' \
        '${self.input.instance_id}' \
        '${self.input.pg_id}' \
        "$${SNAPSHOT_ID}" \
        "$${recovery_name}" \
        '${self.input.namespace_prefix}' \
        '${self.input.target_source_id}' \
        '${self.input.binaries_path}' \
        '${self.input.storage_class_mapping_json}' \
        | tail -n1 > /tmp/recovery_id_out_${self.id}.txt
    EOT
    environment = {
      IBMCLOUD_API_KEY  = self.input.api_key # pragma: allowlist secret
      SNAPSHOT_ID       = local.snapshot_data.snapshot_id
      RECOVERY_PG_LABEL = self.input.recovery_pg_label
      RECOVERY_TYPE     = self.input.recovery_type
    }
  }

  lifecycle {
    # Replacement is governed by triggers_replace; ignore in-place input drift
    # on Apply #2 refresh.
    ignore_changes = [input]
  }

  depends_on = [
    data.ibm_backup_recovery_object_snapshots.latest,
    terraform_data.backup_run_result,
    time_sleep.wait_for_snapshot_visibility,
    terraform_data.wait_for_backup,
    module.target_cluster_registration,
    time_sleep.wait_for_target_registration,
  ]
}

# Step 2 — Read recovery_id written by recovery_trigger into Terraform state.
# Uses the snapshot_id pattern: input uses file() keyed by recovery_trigger[0].id
# which is unknown at plan time on first create → deferred to apply. After first
# apply the id is known and ignore_changes = [input] prevents re-reads.
resource "terraform_data" "recovery_id" {
  count = local.is_full_recovery ? 1 : 0

  triggers_replace = [terraform_data.recovery_trigger[0].id]

  input = try(trimspace(file("/tmp/recovery_id_out_${terraform_data.recovery_trigger[0].id}.txt")), "")

  lifecycle {
    ignore_changes = [input]
  }

  depends_on = [terraform_data.recovery_trigger]
}

# ibm_backup_recovery.recovery existed in older state but cannot be managed
# going forward — the provider's CustomizeDiff marks kubernetes_params
# immutable and fires even on a plan with count=0 when the state record
# still exists.  Using `removed` with destroy=false causes Terraform to
# silently drop the state entry without calling the provider at all.
# BRS rejects DELETE on recovery records anyway (immutable audit history).
removed {
  from = ibm_backup_recovery.recovery

  lifecycle {
    destroy = false
  }
}
##############################################################################
# Wait for Recovery Completion
##############################################################################

# Poll recovery status and wait for completion before refreshing the protection source.
# Recovery operations are asynchronous — this ensures namespaces are fully restored.
# The recovery_id is read from terraform_data.recovery_id[0].output (stored in state
# after recovery_trigger's provisioner runs).
resource "terraform_data" "wait_for_recovery_completion" {
  count = local.is_full_recovery ? 1 : 0

  # Re-run whenever a new recovery is triggered (recovery_trigger replaced).
  triggers_replace = {
    recovery_trigger_id = terraform_data.recovery_trigger[0].id
  }

  input = {
    url                   = module.protect_cluster.brs_instance_url
    tenant                = module.protect_cluster.brs_tenant_id
    endpoint_type         = var.brs_endpoint_type
    instance_id           = module.protect_cluster.brs_instance_guid
    api_key               = sensitive(var.ibmcloud_api_key)
    timeout_minutes       = var.recovery_wait_timeout_minutes
    poll_interval_seconds = var.recovery_poll_interval_seconds
    binaries_path         = "/tmp"
    recovery_id           = tostring(terraform_data.recovery_id[0].output)
  }

  provisioner "local-exec" {
    # Explicit BRS failures (Failed/Canceled/empty recovery_id/API errors) fail
    # apply. ALLOW_TIMEOUT_CONTINUE = "true" lets apply finish gracefully only
    # if polling hits timeout_minutes while recovery is still running in BRS.
    command = <<-EOT
      ${path.module}/../../scripts/wait_for_recovery_completion.sh \
        '${self.input.url}' \
        '${self.input.tenant}' \
        '${self.input.endpoint_type}' \
        '${self.input.instance_id}' \
        '${self.input.recovery_id}' \
        '${self.input.timeout_minutes}' \
        '${self.input.poll_interval_seconds}' \
        '${self.input.binaries_path}'
    EOT
    environment = {
      IBMCLOUD_API_KEY       = self.input.api_key # pragma: allowlist secret
      ALLOW_TIMEOUT_CONTINUE = "true"
    }
  }

  lifecycle {
    # Replacement is governed by triggers_replace; ignore in-place input drift
    # on subsequent plans (consistent with wait_for_backup and recovery_trigger).
    ignore_changes = [input]
  }

  depends_on = [terraform_data.recovery_id]
}

##############################################################################
# Refresh Protection Source After Recovery
##############################################################################

# Refresh the appropriate cluster after recovery to make recovered namespaces
# visible in the protection source UI.
# - For same-cluster recovery: refresh the source cluster (where recovery happened)
# - For cross-cluster recovery: refresh the target cluster (where recovery happened)
resource "ibm_backup_recovery_protection_source_refresh" "post_recovery_refresh" {
  count = local.is_full_recovery ? 1 : 0

  x_ibm_tenant_id                      = module.protect_cluster.brs_tenant_id
  backup_recovery_protection_source_id = var.recovery_type == "cross-cluster" ? tonumber(split("::", module.target_cluster_registration[0].source_registration_id)[1]) : tonumber(split("::", module.protect_cluster.source_registration_id)[1])
  endpoint_type                        = var.brs_endpoint_type
  instance_id                          = module.protect_cluster.brs_instance_guid
  region                               = local.region
  service_name                         = var.brs_service_type

  depends_on = [terraform_data.wait_for_recovery_completion]
}
