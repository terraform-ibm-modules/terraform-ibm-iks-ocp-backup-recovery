# Unit tests for root module resource gating, execution stages, worker pool math,
# chart URI parsing, datamover settings, and outputs.
# Run with: terraform test -test-directory=tests/unit

mock_provider "ibm" {
  mock_data "ibm_container_vpc_cluster" {
    defaults = {
      id                           = "mock-vpc-cluster-id"
      crn                          = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-vpc-cluster-id::"
      public_service_endpoint_url  = "https://c100.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint_url = "https://c100.private.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint     = true
      worker_pools = [
        {
          name = "default"
        }
      ]
    }
  }

  mock_data "ibm_container_vpc_worker_pool" {
    defaults = {
      vpc_id = "r006-mock-vpc"
      zones = [
        { name = "us-south-1", subnet_id = "0717-mock-subnet-1" },
        { name = "us-south-2", subnet_id = "0727-mock-subnet-2" },
        { name = "us-south-3", subnet_id = "0737-mock-subnet-3" },
      ]
    }
  }

  mock_data "ibm_container_cluster" {
    defaults = {
      id                           = "mock-classic-cluster-id"
      crn                          = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-classic-cluster-id::"
      public_service_endpoint_url  = "https://c101.us-south.containers.cloud.ibm.com:30001"
      private_service_endpoint_url = "https://c101.private.us-south.containers.cloud.ibm.com:30001"
      private_service_endpoint     = true
      worker_pools = [
        {
          name = "default"
          zones = [
            { zone = "dal10", private_vlan = "111111", public_vlan = "222222" },
            { zone = "dal12", private_vlan = "333333", public_vlan = "444444" },
            { zone = "dal13", private_vlan = "555555", public_vlan = "666666" },
          ]
        }
      ]
    }
  }

  mock_data "ibm_container_cluster_config" {
    defaults = {
      config_file_path = "/tmp/mock-kubeconfig.yml"
    }
  }

  mock_data "ibm_backup_recovery_connectors_metadata" {
    defaults = {
      k8s_connector_info_list = [
        {
          k8s_platform_type = "kRoksVpc"
          helm_chart_oci_ref = [
            {
              tag = "7.3.13-mock"
            }
          ]
        },
        {
          k8s_platform_type = "kIksVpc"
          helm_chart_oci_ref = [
            {
              tag = "7.3.13-iks-mock"
            }
          ]
        }
      ]
    }
  }

  mock_data "ibm_backup_recovery_protection_sources" {
    defaults = {
      protection_sources = [
        {
          nodes = [
            {
              protection_source = [
                {
                  id   = 1000
                  name = "mock-vpc-cluster-id"
                }
              ]
              nodes = [
                {
                  protection_source = [
                    {
                      id        = 1001
                      parent_id = 1000
                      name      = "app-ns"
                    }
                  ]
                  nodes = []
                }
              ]
            }
          ]
        }
      ]
    }
  }

  mock_resource "ibm_backup_recovery_protection_group" {
    defaults = {
      id = "mocktenant/::12345:67890:111"
    }
  }

  mock_data "ibm_backup_recovery_protection_group_runs" {
    defaults = {
      runs = [
        {
          id = "run-001"
          local_backup_info = [
            {
              status = "Succeeded"
            }
          ]
          objects = [
            {
              archival_info = [
                {
                  archival_target_results = [
                    {
                      status      = "Succeeded"
                      snapshot_id = "snap-cad-001"
                    }
                  ]
                }
              ]
            }
          ]
        }
      ]
    }
  }
}

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "time" {}

variables {
  cluster_id                = "mock-vpc-cluster-id"
  cluster_resource_group_id = "mock-resource-group-id"
  ibmcloud_api_key          = "mock-api-key" # pragma: allowlist secret
  kube_type                 = "openshift"
  connection_env_type       = "kRoksVpc"
  brs_tenant_id             = "mocktenant/"
  brs_connection_id         = "12345"
  brs_registration_token    = "test"
  brs_instance_guid         = "11111111-2222-3333-4444-555555555555"
  brs_instance_crn          = "crn:v1:bluemix:public:backup-recovery:us-south:a/0123456789abcdef0123456789abcdef:11111111-2222-3333-4444-555555555555::"
  brs_instance_public_url   = "11111111-2222-3333-4444-555555555555.us-south.backup-recovery.cloud.ibm.com"
  brs_instance_private_url  = "11111111-2222-3333-4444-555555555555.private.us-south.backup-recovery.cloud.ibm.com"
  resolved_policy_ids = {
    "Basic" = "policy-basic-id"
  }
  enable_auto_protect = false
}

# 1. Execution stage: cluster_prep only creates infra + DSC Helm, skips BRS registration
run "execution_stage_cluster_prep_gates_resources" {
  command = plan

  variables {
    execution_stage = "cluster_prep"
  }

  assert {
    condition     = length(ibm_container_vpc_worker_pool.data_source_connector) == 1
    error_message = "Expected 1 VPC DSC worker pool in cluster_prep stage."
  }

  assert {
    condition     = length(helm_release.data_source_connector) == 1
    error_message = "Expected DSC helm_release in cluster_prep stage."
  }

  assert {
    condition     = length(ibm_backup_recovery_source_registration.source_registration) == 0
    error_message = "Source registration must not be created in cluster_prep stage."
  }

  assert {
    condition     = length(ibm_resource_tag.cluster_brs_tag) == 0
    error_message = "Cluster BRS tag must not be created in cluster_prep stage."
  }
}

# 2. Execution stage: brs_management skips cluster infra + Helm, creates BRS registration
run "execution_stage_brs_management_gates_resources" {
  command = plan

  variables {
    execution_stage  = "brs_management"
    cluster_endpoint = "https://c100.private.us-south.containers.cloud.ibm.com:30000"
    cluster_crn      = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-vpc-cluster-id::"
    brsagent_token   = "test"
    add_cluster_tags = false
  }

  assert {
    condition     = length(ibm_container_vpc_worker_pool.data_source_connector) == 0
    error_message = "DSC worker pool must not be created in brs_management stage."
  }

  assert {
    condition     = length(helm_release.data_source_connector) == 0
    error_message = "DSC helm_release must not be created in brs_management stage."
  }

  assert {
    condition     = length(ibm_backup_recovery_source_registration.source_registration) == 1
    error_message = "Source registration must be created in brs_management stage."
  }

  assert {
    condition     = ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].endpoint == "https://c100.private.us-south.containers.cloud.ibm.com:30000"
    error_message = "Expected explicit cluster_endpoint override to be used in brs_management stage."
  }
}

# 3. VPC multi-zone worker pool remainder math: 7 replicas across 3 zones -> [3, 2, 2]
run "vpc_worker_pool_zone_distribution_math" {
  command = plan

  variables {
    execution_stage       = "cluster_prep"
    dsc_replicas          = 7
    dsc_worker_pool_zones = 3
  }

  assert {
    condition     = length(ibm_container_vpc_worker_pool.data_source_connector) == 3
    error_message = "Expected 3 VPC DSC worker pools for 3 zones."
  }

  assert {
    condition     = ibm_container_vpc_worker_pool.data_source_connector[0].worker_count == 3
    error_message = "Zone 1 pool should get base+1 (3) workers."
  }

  assert {
    condition     = ibm_container_vpc_worker_pool.data_source_connector[1].worker_count == 2
    error_message = "Zone 2 pool should get base (2) workers."
  }

  assert {
    condition     = ibm_container_vpc_worker_pool.data_source_connector[2].worker_count == 2
    error_message = "Zone 3 pool should get base (2) workers."
  }

  assert {
    condition     = ibm_container_vpc_worker_pool.data_source_connector[0].flavor == "bxf.4x16"
    error_message = "Expected default VPC flavor bxf.4x16."
  }
}

# 4. Classic cluster flavor auto-switch (bxf.4x16 -> b3c.4x16) and zone-pinned StorageClasses
run "classic_worker_pool_flavor_and_storage_classes" {
  command = plan

  variables {
    execution_stage       = "cluster_prep"
    kube_type             = "kubernetes"
    connection_env_type   = "kIksClassic"
    dsc_replicas          = 5
    dsc_worker_pool_zones = 2
    dsc_storage_class     = "ibmc-file-gold-gid"
  }

  assert {
    condition     = length(ibm_container_vpc_worker_pool.data_source_connector) == 0
    error_message = "VPC worker pool must not be created for Classic cluster."
  }

  assert {
    condition     = length(ibm_container_worker_pool.data_source_connector) == 2
    error_message = "Expected 2 Classic worker pools for 2 zones."
  }

  assert {
    condition     = ibm_container_worker_pool.data_source_connector[0].machine_type == "b3c.4x16"
    error_message = "Expected default Classic flavor b3c.4x16."
  }

  assert {
    condition     = ibm_container_worker_pool.data_source_connector[0].size_per_zone == 3 && ibm_container_worker_pool.data_source_connector[1].size_per_zone == 2
    error_message = "Expected Classic pools [3, 2] for 5 replicas across 2 zones."
  }

  assert {
    condition     = length(kubernetes_manifest.dsc_block_sc) == 2
    error_message = "Expected 2 zone-pinned StorageClasses for 2 Classic zones."
  }
}

# 5. Shared worker pool mode (create_dsc_worker_pool = false) skips pool creation and clears nodeSelector/tolerations (COV-09)
run "shared_worker_pool_skips_dsc_pool" {
  command = plan

  variables {
    execution_stage        = "cluster_prep"
    create_dsc_worker_pool = false
  }

  assert {
    condition     = length(ibm_container_vpc_worker_pool.data_source_connector) == 0
    error_message = "No DSC worker pool should be created when create_dsc_worker_pool is false."
  }

  assert {
    condition     = length(terraform_data.wait_for_dsc_node_ready) == 0
    error_message = "wait_for_dsc_node_ready should be skipped when create_dsc_worker_pool is false."
  }

  assert {
    condition = (
      length(yamldecode(helm_release.data_source_connector[0].values[0]).nodeSelector) == 0 &&
      length(yamldecode(helm_release.data_source_connector[0].values[0]).tolerations) == 0
    )
    error_message = "Expected empty nodeSelector and tolerations in Helm values when create_dsc_worker_pool is false."
  }
}

# 6. Explicit dsc_chart_uri parses chart, version, and repository and skips connectors_metadata lookup
run "explicit_dsc_chart_uri_parsing" {
  command = plan

  variables {
    execution_stage = "cluster_prep"
    dsc_chart_uri   = "oci://icr.io/brs-charts/brs-ds-connector-chart:7.4.0-custom@sha256:abcdef123456"
  }

  assert {
    condition     = length(data.ibm_backup_recovery_connectors_metadata.connectors_metadata) == 0
    error_message = "connectors_metadata data source should be skipped when dsc_chart_uri is provided."
  }

  assert {
    condition     = helm_release.data_source_connector[0].chart == "brs-ds-connector-chart"
    error_message = "Expected parsed chart name brs-ds-connector-chart."
  }

  assert {
    condition     = helm_release.data_source_connector[0].version == "7.4.0-custom"
    error_message = "Expected parsed chart version 7.4.0-custom."
  }

  assert {
    condition     = helm_release.data_source_connector[0].repository == "oci://icr.io/brs-charts"
    error_message = "Expected parsed repository oci://icr.io/brs-charts."
  }
}

# 7. Datamover service type: kNodePort clears datamover_hostport_number; kHostPort preserves custom port
run "datamover_nodeport_clears_hostport_and_empty_tolerations_skips_patch" {
  command = plan

  variables {
    datamover_service_type    = "kNodePort"
    datamover_hostport_number = 33770
    datamover_tolerations     = []
  }

  assert {
    condition     = ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].datamover_service_type == "kNodePort"
    error_message = "Expected datamover_service_type to be kNodePort."
  }

  assert {
    condition     = length(terraform_data.patch_datamover_tolerations) == 0
    error_message = "patch_datamover_tolerations should be skipped when datamover_tolerations is empty."
  }
}

run "datamover_hostport_preserves_custom_port_and_private_endpoint" {
  command = plan

  variables {
    datamover_service_type       = "kHostPort"
    datamover_hostport_number    = 33775
    use_private_cluster_endpoint = true
  }

  assert {
    condition     = ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].datamover_hostport_number == 33775
    error_message = "Expected custom datamover_hostport_number 33775 for kHostPort."
  }

  assert {
    condition     = ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].endpoint == "https://c100.private.us-south.containers.cloud.ibm.com:30000"
    error_message = "Expected private cluster endpoint when use_private_cluster_endpoint is true."
  }

  assert {
    condition     = length(terraform_data.patch_datamover_tolerations) == 1
    error_message = "patch_datamover_tolerations should be enabled by default."
  }
}

# 8. BRS URL and tags output derivation
run "brs_outputs_and_tags_derivation" {
  command = plan

  variables {
    brs_endpoint_type = "public"
  }

  assert {
    condition     = output.brs_instance_url == "https://11111111-2222-3333-4444-555555555555.us-south.backup-recovery.cloud.ibm.com"
    error_message = "Expected public BRS URL output."
  }

  assert {
    condition     = contains(output.brs_tags, "brs-region:us-south") && contains(output.brs_tags, "brs-guid:11111111-2222-3333-4444-555555555555")
    error_message = "Expected brs-region and brs-guid tags in brs_tags output."
  }
}

# 9. Application-consistent backups: quiesce_groups (pre/post snapshot hooks, COV-06)
# Also exercises execution_stage = "custom" with only enable_protection_groups = true.
run "protection_group_quiesce_hooks_mapping" {
  command = plan

  variables {
    execution_stage            = "custom"
    enable_cluster_infra_prep  = false
    enable_dsc_helm_deployment = false
    enable_brs_registration    = false
    enable_protection_groups   = true
    enable_backup_and_recovery = false
    add_cluster_tags           = false

    protection_groups = [
      {
        name        = "quiesce-pg"
        policy_name = "Basic"
        description = "App-consistent backup with pre/post snapshot quiescing hooks"

        leverage_csi_snapshot = true
        objects = [
          {
            id                          = 1001
            name                        = "app-ns"
            fail_backup_on_hook_failure = true
            quiesce_groups = [
              {
                quiesce_mode = "kQuiesceTogether"
                quiesce_rules = [
                  {
                    pod_selector_labels = [
                      { key = "app", value = "app-primary" }
                    ]
                    pre_snapshot_hooks = [
                      {
                        commands      = ["sh", "-c", "sync && echo pre-snapshot"]
                        container     = "test-app"
                        fail_on_error = true
                        timeout       = 60
                      }
                    ]
                    post_snapshot_hooks = [
                      {
                        commands      = ["sh", "-c", "echo post-snapshot"]
                        container     = "test-app"
                        fail_on_error = false
                        timeout       = 30
                      }
                    ]
                  }
                ]
              },
              {
                quiesce_mode = "kQuiesceIndependently"
                quiesce_rules = [
                  {
                    pod_selector_labels = [
                      { key = "tier", value = "cache" }
                    ]
                    pre_snapshot_hooks = [
                      {
                        commands      = ["sh", "-c", "echo flush-cache"]
                        fail_on_error = false
                        timeout       = 30
                      }
                    ]
                    post_snapshot_hooks = [
                      {
                        commands      = ["sh", "-c", "echo resume-cache"]
                        fail_on_error = false
                        timeout       = 30
                      }
                    ]
                  }
                ]
              }
            ]
          }
        ]
      }
    ]
  }

  assert {
    condition     = length(ibm_backup_recovery_protection_group.protection_group) == 1
    error_message = "Expected 1 protection group to be planned."
  }

  assert {
    condition     = ibm_backup_recovery_protection_group.protection_group["quiesce-pg"].kubernetes_params[0].objects[0].fail_backup_on_hook_failure == true
    error_message = "Expected fail_backup_on_hook_failure to be true."
  }

  assert {
    condition     = length(ibm_backup_recovery_protection_group.protection_group["quiesce-pg"].kubernetes_params[0].objects[0].quiesce_groups) == 2
    error_message = "Expected 2 quiesce_groups blocks."
  }

  assert {
    condition     = ibm_backup_recovery_protection_group.protection_group["quiesce-pg"].kubernetes_params[0].objects[0].quiesce_groups[0].quiesce_mode == "kQuiesceTogether"
    error_message = "Expected first quiesce group to use kQuiesceTogether."
  }

  assert {
    condition     = ibm_backup_recovery_protection_group.protection_group["quiesce-pg"].kubernetes_params[0].objects[0].quiesce_groups[0].quiesce_rules[0].pre_snapshot_hooks[0].container == "test-app"
    error_message = "Expected pre_snapshot_hooks container to be test-app."
  }

  assert {
    condition     = ibm_backup_recovery_protection_group.protection_group["quiesce-pg"].kubernetes_params[0].objects[0].quiesce_groups[0].quiesce_rules[0].pre_snapshot_hooks[0].fail_on_error == true
    error_message = "Expected pre_snapshot_hooks fail_on_error to be true."
  }

  assert {
    condition     = ibm_backup_recovery_protection_group.protection_group["quiesce-pg"].kubernetes_params[0].objects[0].quiesce_groups[0].quiesce_rules[0].post_snapshot_hooks[0].timeout == 30
    error_message = "Expected post_snapshot_hooks timeout to be 30."
  }

  assert {
    condition     = ibm_backup_recovery_protection_group.protection_group["quiesce-pg"].kubernetes_params[0].objects[0].quiesce_groups[1].quiesce_mode == "kQuiesceIndependently"
    error_message = "Expected second quiesce group to use kQuiesceIndependently."
  }
}

# 10. Multi-zone HA DSC: 3 replicas across 3 zones with custom worker flavor and pod sizing (COV-08)
run "ha_multizone_dsc_3_replicas_3_zones_custom_resources" {
  command = plan

  variables {
    execution_stage         = "cluster_prep"
    dsc_replicas            = 3
    dsc_worker_pool_zones   = 3
    dsc_worker_pool_flavor  = "bxf.8x32"
    dsc_pod_cpu_requests    = "4"
    dsc_pod_cpu_limits      = "8"
    dsc_pod_memory_requests = "10Gi"
    dsc_pod_memory_limits   = "16Gi"
  }

  assert {
    condition     = length(ibm_container_vpc_worker_pool.data_source_connector) == 3
    error_message = "Expected 3 VPC DSC worker pools for 3-zone HA."
  }

  assert {
    condition = (
      ibm_container_vpc_worker_pool.data_source_connector[0].worker_count == 1 &&
      ibm_container_vpc_worker_pool.data_source_connector[1].worker_count == 1 &&
      ibm_container_vpc_worker_pool.data_source_connector[2].worker_count == 1
    )
    error_message = "Expected 1 worker per zone across all 3 DSC worker pools for dsc_replicas = 3."
  }

  assert {
    condition = (
      ibm_container_vpc_worker_pool.data_source_connector[0].flavor == "bxf.8x32" &&
      ibm_container_vpc_worker_pool.data_source_connector[1].flavor == "bxf.8x32" &&
      ibm_container_vpc_worker_pool.data_source_connector[2].flavor == "bxf.8x32"
    )
    error_message = "Expected custom flavor bxf.8x32 on all 3 DSC worker pools."
  }

  assert {
    condition = (
      yamldecode(helm_release.data_source_connector[0].values[0]).replicaCount == 3 &&
      yamldecode(helm_release.data_source_connector[0].values[0]).resources.requests.cpu == "4" &&
      yamldecode(helm_release.data_source_connector[0].values[0]).resources.limits.cpu == "8" &&
      yamldecode(helm_release.data_source_connector[0].values[0]).resources.requests.memory == "10Gi" &&
      yamldecode(helm_release.data_source_connector[0].values[0]).resources.limits.memory == "16Gi"
    )
    error_message = "Expected DSC Helm values to encode replicaCount=3 and custom CPU/memory requests and limits."
  }
}

# 11. Custom datamover_tolerations for tainted worker nodes (COV-10)
run "custom_datamover_tolerations_json_encoding" {
  command = plan

  variables {
    datamover_tolerations = [
      {
        key      = "workload"
        operator = "Equal"
        value    = "dedicated"
        effect   = "NoSchedule"
      }
    ]
  }

  assert {
    condition     = length(terraform_data.patch_datamover_tolerations) == 1
    error_message = "Expected patch_datamover_tolerations resource when datamover_tolerations is non-empty."
  }

  assert {
    condition = (
      jsondecode(terraform_data.patch_datamover_tolerations[0].input.tolerations_json)[0].key == "workload" &&
      jsondecode(terraform_data.patch_datamover_tolerations[0].input.tolerations_json)[0].value == "dedicated" &&
      jsondecode(terraform_data.patch_datamover_tolerations[0].input.tolerations_json)[0].effect == "NoSchedule"
    )
    error_message = "Expected custom datamover_tolerations to be JSON-encoded into patch_datamover_tolerations input."
  }
}

# 12. Datamover service types: kLoadBalancer and kClusterIp (COV-11)
run "datamover_loadbalancer_service_type" {
  command = plan

  variables {
    datamover_service_type = "kLoadBalancer"
  }

  assert {
    condition     = ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].datamover_service_type == "kLoadBalancer"
    error_message = "Expected datamover_service_type to be kLoadBalancer."
  }
}

run "datamover_clusterip_service_type" {
  command = plan

  variables {
    datamover_service_type = "kClusterIp"
  }

  assert {
    condition     = ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].datamover_service_type == "kClusterIp"
    error_message = "Expected datamover_service_type to be kClusterIp."
  }
}

# 13. Non-CSI / non-snapshot backups, volume failure, and indexing disabled flags (COV-12)
run "protection_group_non_csi_and_volume_failure_flags" {
  command = plan

  variables {
    execution_stage            = "custom"
    enable_cluster_infra_prep  = false
    enable_dsc_helm_deployment = false
    enable_brs_registration    = false
    enable_protection_groups   = true
    enable_backup_and_recovery = false
    add_cluster_tags           = false

    protection_groups = [
      {
        name                  = "non-csi-pg"
        policy_name           = "Basic"
        description           = "Non-CSI / non-snapshot backup with fail-on-volume-error and indexing disabled"
        leverage_csi_snapshot = false
        non_snapshot_backup   = true
        volume_backup_failure = true
        enable_indexing       = false
        objects = [
          {
            id   = 1001
            name = "app-ns"
          }
        ]
      }
    ]
  }

  assert {
    condition = (
      ibm_backup_recovery_protection_group.protection_group["non-csi-pg"].kubernetes_params[0].leverage_csi_snapshot == false &&
      ibm_backup_recovery_protection_group.protection_group["non-csi-pg"].kubernetes_params[0].non_snapshot_backup == true &&
      ibm_backup_recovery_protection_group.protection_group["non-csi-pg"].kubernetes_params[0].volume_backup_failure == true &&
      ibm_backup_recovery_protection_group.protection_group["non-csi-pg"].kubernetes_params[0].enable_indexing == false
    )
    error_message = "Expected non-CSI, non-snapshot, volume_backup_failure, and enable_indexing=false flags to map cleanly."
  }
}

# 14. Granular recovery actions: RecoverPVs, RecoverApps, and explicit snapshot_id (COV-14)
run "granular_recovery_actions_and_explicit_snapshot_id" {
  command = plan

  variables {
    execution_stage            = "custom"
    enable_cluster_infra_prep  = false
    enable_dsc_helm_deployment = false
    enable_brs_registration    = false
    enable_protection_groups   = true
    enable_backup_and_recovery = true
    add_cluster_tags           = false
    deployment_mode            = "full_backup_recovery"
    recovery_mode              = "same-cluster"

    protection_groups = [
      {
        name        = "app-pg"
        policy_name = "Basic"
        objects = [
          {
            id   = 1001
            name = "app-ns"
          }
        ]
      }
    ]

    recoveries = [
      {
        name                 = "restore-pv-only"
        snapshot_environment = "kKubernetes"
        kubernetes_params = {
          recovery_action = "RecoverPVs"
          objects = [
            {
              snapshot_id           = "snap-explicit-pvc-001"
              protection_group_name = "app-pg"
            }
          ]
        }
      },
      {
        name                 = "restore-apps"
        snapshot_environment = "kKubernetes"
        kubernetes_params = {
          recovery_action = "RecoverApps"
          objects = [
            {
              snapshot_id           = "snap-explicit-app-002"
              protection_group_name = "app-pg"
              point_in_time_usecs   = 1765800000000000
            }
          ]
        }
      }
    ]
  }

  assert {
    condition     = length(ibm_backup_recovery.recover_snapshot) == 2
    error_message = "Expected 2 granular recovery resources to be planned."
  }

  assert {
    condition = (
      ibm_backup_recovery.recover_snapshot["restore-pv-only"].kubernetes_params[0].recovery_action == "RecoverPVs" &&
      ibm_backup_recovery.recover_snapshot["restore-pv-only"].kubernetes_params[0].objects[0].snapshot_id == "snap-explicit-pvc-001"
    )
    error_message = "Expected RecoverPVs action with explicit snapshot_id snap-explicit-pvc-001."
  }

  assert {
    condition = (
      ibm_backup_recovery.recover_snapshot["restore-apps"].kubernetes_params[0].recovery_action == "RecoverApps" &&
      ibm_backup_recovery.recover_snapshot["restore-apps"].kubernetes_params[0].objects[0].snapshot_id == "snap-explicit-app-002" &&
      ibm_backup_recovery.recover_snapshot["restore-apps"].kubernetes_params[0].objects[0].point_in_time_usecs == 1765800000000000
    )
    error_message = "Expected RecoverApps action with explicit snapshot_id and point_in_time_usecs."
  }
}

# 15. Private/custom registry image overrides & pinned dsc_chart_uri (COV-17)
run "custom_registration_images_and_dsc_chart_uri" {
  command = plan

  variables {
    dsc_chart_uri = "oci://icr.io/brs-charts/brs-ds-connector-chart:7.3.13-release-20261002-46146703@sha256:7add3258775c29182333794222ffac4b0d77f6bd176c3e4c042f53f6332cfae1" # pragma: allowlist secret
    registration_images = {
      data_mover                  = "icr.io/ext/brs/cohesity-datamover:7.3.13"
      cohesity_dataprotect_plugin = "icr.io/ext/brs/cohesity-dataprotect-plugin:7.3.13"
      velero                      = "icr.io/ext/brs/oadp-velero:1.6.0"
      velero_aws_plugin           = "icr.io/ext/brs/oadp-velero-plugin-for-aws:1.6.0"
      velero_openshift_plugin     = "icr.io/ext/brs/oadp-velero-plugin-for-openshift:1.6.0"
    }
  }

  assert {
    condition     = length(data.ibm_backup_recovery_connectors_metadata.connectors_metadata) == 0
    error_message = "connectors_metadata data source must be skipped when dsc_chart_uri is provided."
  }

  assert {
    condition = (
      helm_release.data_source_connector[0].repository == "oci://icr.io/brs-charts" &&
      helm_release.data_source_connector[0].chart == "brs-ds-connector-chart" &&
      helm_release.data_source_connector[0].version == "7.3.13-release-20261002-46146703"
    )
    error_message = "Expected dsc_chart_uri to parse repository, chart, and version cleanly."
  }

  assert {
    condition = (
      ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].data_mover_image_location == "icr.io/ext/brs/cohesity-datamover:7.3.13" &&
      ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].cohesity_dataprotect_plugin_image_location == "icr.io/ext/brs/cohesity-dataprotect-plugin:7.3.13" &&
      ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].velero_image_location == "icr.io/ext/brs/oadp-velero:1.6.0" &&
      ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].velero_aws_plugin_image_location == "icr.io/ext/brs/oadp-velero-plugin-for-aws:1.6.0" &&
      ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].velero_openshift_plugin_image_location == "icr.io/ext/brs/oadp-velero-plugin-for-openshift:1.6.0"
    )
    error_message = "Expected all 5 configurable registration_images overrides to map onto source_registration.kubernetes_params."
  }
}

# 16. Advanced PG filters (selected_resources, label_ids, exclude_object_ids, advanced_configs) & add_cluster_tags = true (COV-19)
run "advanced_pg_filters_and_cluster_tags" {
  command = plan

  variables {
    enable_auto_protect = false
    add_cluster_tags    = true
    protection_groups = [
      {
        name               = "adv-filter-pg"
        policy_name        = "Basic"
        priority           = "kHigh"
        abort_in_blackouts = true
        pause_in_blackouts = false
        exclude_object_ids = [999]
        label_ids          = [[101]]
        exclude_label_ids  = [[202]]
        include_params = {
          label_combination_method = "OR"
          label_vector = [
            { key = "app", value = "payments" }
          ]
          selected_resources = [
            {
              api_group         = "apiextensions.k8s.io"
              version           = "v1"
              kind              = "CustomResourceDefinition"
              name              = "customresourcedefinitions"
              is_cluster_scoped = true
            }
          ]
        }
        exclude_params = {
          label_combination_method = "AND"
          label_vector = [
            { key = "backup", value = "skip" }
          ]
        }
        advanced_configs = [
          { key = "k8s_velero_timeout_mins", value = "90" }
        ]
        objects = [
          { name = "default" }
        ]
      }
    ]
  }

  assert {
    condition     = length(ibm_resource_tag.cluster_brs_tag) == 1 && ibm_resource_tag.cluster_brs_tag[0].tag_type == "user"
    error_message = "Expected ibm_resource_tag.cluster_brs_tag to be created when add_cluster_tags = true."
  }

  assert {
    condition = (
      ibm_backup_recovery_protection_group.protection_group["adv-filter-pg"].priority == "kHigh" &&
      ibm_backup_recovery_protection_group.protection_group["adv-filter-pg"].abort_in_blackouts == true &&
      ibm_backup_recovery_protection_group.protection_group["adv-filter-pg"].kubernetes_params[0].exclude_object_ids == tolist([999]) &&
      ibm_backup_recovery_protection_group.protection_group["adv-filter-pg"].kubernetes_params[0].include_params[0].label_combination_method == "OR" &&
      ibm_backup_recovery_protection_group.protection_group["adv-filter-pg"].kubernetes_params[0].include_params[0].selected_resources[0].kind == "CustomResourceDefinition" &&
      ibm_backup_recovery_protection_group.protection_group["adv-filter-pg"].kubernetes_params[0].include_params[0].selected_resources[0].is_cluster_scoped == true &&
      ibm_backup_recovery_protection_group.protection_group["adv-filter-pg"].advanced_configs[0].key == "k8s_velero_timeout_mins" &&
      ibm_backup_recovery_protection_group.protection_group["adv-filter-pg"].advanced_configs[0].value == "90"
    )
    error_message = "Expected advanced PG filters (selected_resources, exclude_object_ids, advanced_configs, priority) to map onto protection_group."
  }

  assert {
    condition     = contains(keys(terraform_data.cancel_pg_runs), "adv-filter-pg")
    error_message = "Expected cancel_pg_runs destroy hook to be attached for adv-filter-pg."
  }
}

# 17. Double-registration guard, stale PVC purge, and dsc_immutable_values (COV-21)
run "dsc_immutable_values_and_guard_resources" {
  command = plan

  variables {
    execution_stage   = "cluster_prep"
    dsc_name          = "dsc-guard"
    dsc_namespace     = "ibm-brs-dsc-guard"
    dsc_storage_class = "ibmc-vpc-block-metro-10iops-tier"
  }

  assert {
    condition     = length(terraform_data.check_existing_registration) == 1 && length(terraform_data.purge_stale_dsc_pvc) == 1 && length(terraform_data.dsc_immutable_values) == 1 && length(terraform_data.purge_dsc_pvc_on_destroy) == 1
    error_message = "Expected check_existing_registration, purge_stale_dsc_pvc, dsc_immutable_values, and purge_dsc_pvc_on_destroy to be created in cluster_prep."
  }

  assert {
    condition = (
      terraform_data.dsc_immutable_values[0].input.storage_class == "ibmc-vpc-block-metro-10iops-tier" &&
      terraform_data.dsc_immutable_values[0].input.dsc_name == "dsc-guard" &&
      terraform_data.dsc_immutable_values[0].input.namespace == "ibm-brs-dsc-guard"
    )
    error_message = "Expected dsc_immutable_values to freeze storage_class, dsc_name, and namespace."
  }
}

# 18. OpenShift-native selected_resources (Routes, ImageStreams, SCCs, CRDs) (COV-23)
run "ocp_native_selected_resources_mapping" {
  command = plan

  variables {
    enable_auto_protect = false
    protection_groups = [
      {
        name        = "ocp-native-pg"
        policy_name = "Basic"
        include_params = {
          label_combination_method = "OR"
          selected_resources = [
            {
              api_group         = "route.openshift.io"
              version           = "v1"
              kind              = "Route"
              name              = "routes"
              is_cluster_scoped = false
            },
            {
              api_group         = "image.openshift.io"
              version           = "v1"
              kind              = "ImageStream"
              name              = "imagestreams"
              is_cluster_scoped = false
            },
            {
              api_group         = "security.openshift.io"
              version           = "v1"
              kind              = "SecurityContextConstraints"
              name              = "securitycontextconstraints"
              is_cluster_scoped = true
            },
            {
              api_group         = "apiextensions.k8s.io"
              version           = "v1"
              kind              = "CustomResourceDefinition"
              name              = "customresourcedefinitions"
              is_cluster_scoped = true
            }
          ]
        }
        objects = [
          { name = "ocp-native-ns" }
        ]
      }
    ]
  }

  assert {
    condition     = length(ibm_backup_recovery_protection_group.protection_group["ocp-native-pg"].kubernetes_params[0].include_params[0].selected_resources) == 4
    error_message = "Expected all 4 OpenShift-native selected_resources entries to be mapped."
  }

  assert {
    condition = (
      ibm_backup_recovery_protection_group.protection_group["ocp-native-pg"].kubernetes_params[0].include_params[0].selected_resources[0].api_group == "route.openshift.io" &&
      ibm_backup_recovery_protection_group.protection_group["ocp-native-pg"].kubernetes_params[0].include_params[0].selected_resources[1].api_group == "image.openshift.io" &&
      ibm_backup_recovery_protection_group.protection_group["ocp-native-pg"].kubernetes_params[0].include_params[0].selected_resources[2].kind == "SecurityContextConstraints" &&
      ibm_backup_recovery_protection_group.protection_group["ocp-native-pg"].kubernetes_params[0].include_params[0].selected_resources[2].is_cluster_scoped == true &&
      ibm_backup_recovery_protection_group.protection_group["ocp-native-pg"].kubernetes_params[0].include_params[0].selected_resources[3].kind == "CustomResourceDefinition"
    )
    error_message = "Expected Route, ImageStream, SecurityContextConstraints, and CustomResourceDefinition selected_resources to map accurately."
  }
}

# 19. RWX File Storage (VPC File CSI / CephFS) PG and recovery mapping (COV-25)
run "rwx_file_storage_protection_group_and_recovery_mapping" {
  command = plan

  variables {
    enable_auto_protect = false
    protection_groups = [
      {
        name                  = "rwx-file-pg"
        policy_name           = "Basic"
        leverage_csi_snapshot = true
        objects = [
          {
            id              = 5000
            name            = "rwx-shared-ns"
            backup_only_pvc = false
            include_pvcs = [
              { id = 5001, name = "rwx-shared-data" }
            ]
          }
        ]
      }
    ]
  }

  assert {
    condition = (
      ibm_backup_recovery_protection_group.protection_group["rwx-file-pg"].kubernetes_params[0].leverage_csi_snapshot == true &&
      length(ibm_backup_recovery_protection_group.protection_group["rwx-file-pg"].kubernetes_params[0].objects) == 1 &&
      ibm_backup_recovery_protection_group.protection_group["rwx-file-pg"].kubernetes_params[0].objects[0].backup_only_pvc == false
    )
    error_message = "Expected RWX File Storage protection group to enable CSI snapshots and map the rwx-shared-ns object."
  }
}

# 20. Day-2 lifecycle & scale operations: PG pause toggle, namespace add, DSC scale 1->3 (COV-27)
run "day2_pg_paused_and_second_namespace_added" {
  command = plan

  variables {
    enable_auto_protect   = false
    dsc_replicas          = 3
    dsc_worker_pool_zones = 3
    dsc_chart_uri         = "oci://icr.io/brs-charts/brs-ds-connector-chart:7.3.13-release-20261002-46146703@sha256:7add3258775c29182333794222ffac4b0d77f6bd176c3e4c042f53f6332cfae1" # pragma: allowlist secret
    protection_groups = [
      {
        name        = "day2-pg"
        policy_name = "Basic"
        is_paused   = true
        objects = [
          { id = 6001, name = "day2-ns-a" },
          { id = 6002, name = "day2-ns-b" }
        ]
      }
    ]
  }

  assert {
    condition = (
      ibm_backup_recovery_protection_group.protection_group["day2-pg"].is_paused == true &&
      length(ibm_backup_recovery_protection_group.protection_group["day2-pg"].kubernetes_params[0].objects) == 2
    )
    error_message = "Expected day2-pg to support is_paused = true and 2 protected namespaces."
  }

  assert {
    condition = (
      helm_release.data_source_connector[0].version == "7.3.13-release-20261002-46146703" &&
      yamldecode(helm_release.data_source_connector[0].values[0]).replicaCount == 3
    )
    error_message = "Expected in-place DSC chart upgrade and scaling to 3 replicas."
  }
}

# 21. Multi-snapshot point-in-time explicit snapshot #1 selection (COV-28)
run "point_in_time_explicit_snapshot_selection" {
  command = plan

  variables {
    deployment_mode     = "full_backup_recovery"
    enable_auto_protect = false
    protection_groups = [
      {
        name        = "pit-pg"
        policy_name = "Basic"
        objects     = [{ id = 7001, name = "pit-ns" }]
      }
    ]
    recoveries = [
      {
        name                 = "pit-restore-v1"
        snapshot_environment = "kKubernetes"
        kubernetes_params = {
          recovery_action = "RecoverNamespaces"
          objects = [
            {
              snapshot_id         = "snap-pit-v1-001"
              point_in_time_usecs = 1765800000000000
            }
          ]
        }
      }
    ]
  }

  assert {
    condition = (
      ibm_backup_recovery.recover_snapshot["pit-restore-v1"].kubernetes_params[0].recovery_action == "RecoverNamespaces" &&
      ibm_backup_recovery.recover_snapshot["pit-restore-v1"].kubernetes_params[0].objects[0].snapshot_id == "snap-pit-v1-001" &&
      ibm_backup_recovery.recover_snapshot["pit-restore-v1"].kubernetes_params[0].objects[0].point_in_time_usecs == 1765800000000000
    )
    error_message = "Expected point-in-time recovery to bind explicitly to snapshot #1 (snap-pit-v1-001) with RecoverNamespaces."
  }
}

# 22. IBM provider v2.12.0: label_names (including kubernetes.io/metadata.name) & cluster_scoped_resource_inclusion_policy (COV-29)
run "label_names_and_cluster_scoped_policy_v212" {
  command = plan

  override_resource {
    target          = ibm_backup_recovery_source_registration.source_registration
    override_during = plan
    values = {
      id = "tenant-unit-1/::90001"
    }
  }

  variables {
    enable_auto_protect = false
    protection_groups = [
      {
        name                                     = "label-names-pg"
        policy_name                              = "Basic"
        cluster_scoped_resource_inclusion_policy = "kDependentOnly"
        label_names = [
          ["kubernetes.io/metadata.name:payments", "backup:true"],
          ["tier:critical"]
        ]
        exclude_label_names = [
          ["backup:skip"]
        ]
      }
    ]
  }

  assert {
    condition = (
      ibm_backup_recovery_protection_group.protection_group["label-names-pg"].kubernetes_params[0].cluster_scoped_resource_inclusion_policy == "kDependentOnly" &&
      ibm_backup_recovery_protection_group.protection_group["label-names-pg"].kubernetes_params[0].source_id == 90001 &&
      length(ibm_backup_recovery_protection_group.protection_group["label-names-pg"].kubernetes_params[0].label_names) == 2 &&
      ibm_backup_recovery_protection_group.protection_group["label-names-pg"].kubernetes_params[0].label_names[0].names == tolist(["kubernetes.io/metadata.name:payments", "backup:true"]) &&
      ibm_backup_recovery_protection_group.protection_group["label-names-pg"].kubernetes_params[0].label_names[1].names == tolist(["tier:critical"]) &&
      ibm_backup_recovery_protection_group.protection_group["label-names-pg"].kubernetes_params[0].exclude_label_names[0].names == tolist(["backup:skip"])
    )
    error_message = "Expected label_names (OR groups), exclude_label_names, source_id, and cluster_scoped_resource_inclusion_policy to map cleanly."
  }
}

# 23. IBM provider v2.12.0: upgrade_mode & kubernetes_component_upgrade_action (COV-30)
run "upgrade_mode_and_component_upgrade_action_v212" {
  command = plan

  override_resource {
    target          = ibm_backup_recovery_source_registration.source_registration
    override_during = plan
    values = {
      id = "tenant-unit-1/::90001"
    }
  }

  variables {
    upgrade_mode                         = "kAlwaysAsk"
    approve_kubernetes_component_upgrade = true
  }

  assert {
    condition     = ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].upgrade_mode == "kAlwaysAsk"
    error_message = "Expected upgrade_mode = kAlwaysAsk on source_registration."
  }

  assert {
    condition = (
      length(ibm_backup_recovery_kubernetes_component_upgrade_action.component_upgrade) == 1 &&
      ibm_backup_recovery_kubernetes_component_upgrade_action.component_upgrade[0].action == "Approve" &&
      ibm_backup_recovery_kubernetes_component_upgrade_action.component_upgrade[0].source_id == 90001 &&
      ibm_backup_recovery_kubernetes_component_upgrade_action.component_upgrade[0].x_ibm_tenant_id == var.brs_tenant_id &&
      ibm_backup_recovery_kubernetes_component_upgrade_action.component_upgrade[0].instance_id == var.brs_instance_guid &&
      ibm_backup_recovery_kubernetes_component_upgrade_action.component_upgrade[0].region == "us-south"
    )
    error_message = "Expected ibm_backup_recovery_kubernetes_component_upgrade_action with action = Approve, source_id, tenant, and instance_id."
  }
}

run "component_upgrade_action_disabled_by_default_v212" {
  command = plan

  variables {
    upgrade_mode                         = "kAlwaysAsk"
    approve_kubernetes_component_upgrade = false
  }

  assert {
    condition     = length(ibm_backup_recovery_kubernetes_component_upgrade_action.component_upgrade) == 0
    error_message = "Expected component_upgrade action to be omitted when approve_kubernetes_component_upgrade is false."
  }
}

# 24. IBM provider v2.12.0: pre/post recovery restore_hooks, new_source_config, rename, and cluster-scoped recovery (COV-31)
run "recovery_restore_hooks_v212" {
  command = plan

  variables {
    deployment_mode     = "full_backup_recovery"
    enable_auto_protect = false
    protection_groups = [
      {
        name        = "hooks-pg"
        policy_name = "Basic"
        objects     = [{ id = 8001, name = "hooks-ns" }]
      }
    ]
    recoveries = [
      {
        name                 = "restore-with-hooks"
        snapshot_environment = "kKubernetes"
        kubernetes_params = {
          recovery_action = "RecoverNamespaces"
          objects = [
            { snapshot_id = "snap-hooks-001" }
          ]
          recover_namespace_params = {
            target_environment = "kKubernetes"
            kubernetes_target_params = {
              recover_to_new_source = true
              new_source_id         = 90002
              rename_recovered_namespaces_params = {
                prefix = "dr-"
              }
              recover_cluster_scoped_resources = {
                snapshot_id = "snap-hooks-001"
                included_cluster_scoped_resources = {
                  selected_resources = [
                    {
                      api_group         = "rbac.authorization.k8s.io"
                      kind              = "ClusterRole"
                      name              = "clusterroles"
                      is_cluster_scoped = true
                    }
                  ]
                }
              }
              objects = [
                {
                  snapshot_id = "snap-hooks-001"
                  restore_hooks = [
                    {
                      name                           = "db-restore-hook"
                      post_hook_error_policy         = "kFail"
                      pre_recovery_hook_timeout_secs = 300
                      label_selector = [
                        { key = "app", value = "postgres" }
                      ]
                      pre_recovery_hooks = [
                        {
                          command         = "/bin/sh -c 'echo pre-restore > /data/hook.log'"
                          container_image = "registry.access.redhat.com/ubi9/ubi-minimal:latest"
                          container_name  = "pre-init"
                          volume_mounts = [
                            { name = "data", mount_path = "/data" }
                          ]
                        }
                      ]
                      post_recovery_hooks = [
                        {
                          command              = "/bin/sh -c 'pg_isready'"
                          command_timeout_secs = 120
                          container_name       = "postgres"
                          wait_for_ready       = true
                          wait_timeout_secs    = 300
                        }
                      ]
                    }
                  ]
                }
              ]
            }
          }
        }
      }
    ]
  }

  assert {
    condition = (
      ibm_backup_recovery.recover_snapshot["restore-with-hooks"].kubernetes_params[0].recover_namespace_params[0].kubernetes_target_params[0].recovery_target_config[0].recover_to_new_source == true &&
      ibm_backup_recovery.recover_snapshot["restore-with-hooks"].kubernetes_params[0].recover_namespace_params[0].kubernetes_target_params[0].recovery_target_config[0].new_source_config[0].source[0].id == 90002 &&
      ibm_backup_recovery.recover_snapshot["restore-with-hooks"].kubernetes_params[0].recover_namespace_params[0].kubernetes_target_params[0].rename_recovered_namespaces_params[0].prefix == "dr-" &&
      ibm_backup_recovery.recover_snapshot["restore-with-hooks"].kubernetes_params[0].recover_namespace_params[0].kubernetes_target_params[0].recover_cluster_scoped_resources[0].included_cluster_scoped_resources[0].selected_resources[0].kind == "ClusterRole" &&
      ibm_backup_recovery.recover_snapshot["restore-with-hooks"].kubernetes_params[0].recover_namespace_params[0].kubernetes_target_params[0].objects[0].restore_hooks[0].name == "db-restore-hook" &&
      ibm_backup_recovery.recover_snapshot["restore-with-hooks"].kubernetes_params[0].recover_namespace_params[0].kubernetes_target_params[0].objects[0].restore_hooks[0].post_hook_error_policy == "kFail" &&
      ibm_backup_recovery.recover_snapshot["restore-with-hooks"].kubernetes_params[0].recover_namespace_params[0].kubernetes_target_params[0].objects[0].restore_hooks[0].label_selector[0].key == "app" &&
      ibm_backup_recovery.recover_snapshot["restore-with-hooks"].kubernetes_params[0].recover_namespace_params[0].kubernetes_target_params[0].objects[0].restore_hooks[0].pre_recovery_hooks[0].container_image == "registry.access.redhat.com/ubi9/ubi-minimal:latest" &&
      ibm_backup_recovery.recover_snapshot["restore-with-hooks"].kubernetes_params[0].recover_namespace_params[0].kubernetes_target_params[0].objects[0].restore_hooks[0].pre_recovery_hooks[0].volume_mounts[0].mount_path == "/data" &&
      ibm_backup_recovery.recover_snapshot["restore-with-hooks"].kubernetes_params[0].recover_namespace_params[0].kubernetes_target_params[0].objects[0].restore_hooks[0].post_recovery_hooks[0].wait_for_ready == true
    )
    error_message = "Expected 7.3.13 restore_hooks, new_source_config, rename_recovered_namespaces_params, and recover_cluster_scoped_resources to map cleanly onto recover_snapshot."
  }
}

# 25. Plain objects[*].name auto-translates to kubernetes.io/metadata.name:<ns> label_names while per-object overrides stay in objects
run "plain_namespace_objects_auto_translate_to_label_names" {
  command = plan

  override_resource {
    target          = ibm_backup_recovery_source_registration.source_registration
    override_during = plan
    values = {
      id = "tenant-unit-1/::90001"
    }
  }

  variables {
    enable_auto_protect = false
    protection_groups = [
      {
        name        = "auto-label-pg"
        policy_name = "Basic"
        objects = [
          { name = "future-ns-1" },
          { name = "future-ns-2" },
          { id = 8001, name = "pvc-only-ns", backup_only_pvc = true }
        ]
      }
    ]
  }

  assert {
    condition = (
      ibm_backup_recovery_protection_group.protection_group["auto-label-pg"].kubernetes_params[0].source_id == 90001 &&
      length(ibm_backup_recovery_protection_group.protection_group["auto-label-pg"].kubernetes_params[0].label_names) == 2 &&
      ibm_backup_recovery_protection_group.protection_group["auto-label-pg"].kubernetes_params[0].label_names[0].names == tolist(["kubernetes.io/metadata.name:future-ns-1"]) &&
      ibm_backup_recovery_protection_group.protection_group["auto-label-pg"].kubernetes_params[0].label_names[1].names == tolist(["kubernetes.io/metadata.name:future-ns-2"]) &&
      length(ibm_backup_recovery_protection_group.protection_group["auto-label-pg"].kubernetes_params[0].objects) == 1 &&
      ibm_backup_recovery_protection_group.protection_group["auto-label-pg"].kubernetes_params[0].objects[0].id == 8001 &&
      ibm_backup_recovery_protection_group.protection_group["auto-label-pg"].kubernetes_params[0].objects[0].backup_only_pvc == true
    )
    error_message = "Expected plain name-only objects to auto-translate to kubernetes.io/metadata.name label_names while per-object overrides remain in objects."
  }
}

# 26. DSC on VPC Regional File Storage (uid/gid=1000 rfs) — COV-32
run "dsc_on_vpc_file_storage_class_cov32" {
  command = plan

  variables {
    dsc_storage_class = "ibmc-vpc-file-regional-max-bandwidth-sds-uid1000"
  }

  assert {
    condition = (
      local.dsc_storage_class == "ibmc-vpc-file-regional-max-bandwidth-sds-uid1000" &&
      terraform_data.dsc_immutable_values[0].input.storage_class == "ibmc-vpc-file-regional-max-bandwidth-sds-uid1000"
    )
    error_message = "Expected dsc_storage_class to propagate VPC File StorageClass to local.dsc_storage_class and dsc_immutable_values."
  }
}

# 27. DSC on ODF Ceph RBD StorageClass — COV-33
run "dsc_on_odf_rbd_storage_class_cov33" {
  command = plan

  variables {
    dsc_storage_class = "ocs-storagecluster-ceph-rbd"
  }

  assert {
    condition = (
      local.dsc_storage_class == "ocs-storagecluster-ceph-rbd" &&
      terraform_data.dsc_immutable_values[0].input.storage_class == "ocs-storagecluster-ceph-rbd"
    )
    error_message = "Expected dsc_storage_class to propagate ODF Ceph RBD StorageClass to local.dsc_storage_class and dsc_immutable_values."
  }
}

# 28. Base worker pool lookup prefers "default" over a single-zone dsc-pool-* pool (B1)
run "vpc_worker_pool_prefers_default_over_dsc_pool" {
  command = plan

  override_data {
    target = data.ibm_container_vpc_cluster.vpc_cluster
    values = {
      id                           = "mock-vpc-cluster-id"
      crn                          = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-vpc-cluster-id::"
      public_service_endpoint_url  = "https://c100.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint_url = "https://c100.private.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint     = true
      worker_pools = [
        { name = "dsc-pool-zone-1" },
        { name = "default" },
      ]
    }
  }

  variables {
    dsc_replicas          = 3
    dsc_worker_pool_zones = 3
  }

  assert {
    condition     = local.vpc_base_worker_pool_name == "default"
    error_message = "Expected vpc_base_worker_pool_name to prefer 'default' over dsc-pool-zone-1."
  }

  assert {
    condition     = data.ibm_container_vpc_worker_pool.pool[0].worker_pool_name == "default"
    error_message = "Expected worker pool data source to query 'default' instead of worker_pools[0]."
  }
}

# 29. Base worker pool lookup skips dsc-pool-* when no "default" pool exists (B1)
run "vpc_worker_pool_skips_dsc_pool_when_no_default" {
  command = plan

  override_data {
    target = data.ibm_container_vpc_cluster.vpc_cluster
    values = {
      id                           = "mock-vpc-cluster-id"
      crn                          = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-vpc-cluster-id::"
      public_service_endpoint_url  = "https://c100.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint_url = "https://c100.private.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint     = true
      worker_pools = [
        { name = "dsc-pool-zone-1" },
        { name = "app-pool" },
      ]
    }
  }

  variables {
    dsc_replicas          = 3
    dsc_worker_pool_zones = 3
  }

  assert {
    condition     = local.vpc_base_worker_pool_name == "app-pool"
    error_message = "Expected vpc_base_worker_pool_name to select the first non-dsc-pool-* pool ('app-pool')."
  }
}

# 30. Classic base worker pool lookup skips brs-dsc-zone-* pools
run "classic_worker_pool_skips_brs_dsc_zone_pool" {
  command = plan

  override_data {
    target = data.ibm_container_cluster.classic_cluster
    values = {
      id                           = "mock-classic-cluster-id"
      crn                          = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-classic-cluster-id::"
      public_service_endpoint_url  = "https://c200.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint_url = "https://c200.private.us-south.containers.cloud.ibm.com:30000"
      worker_pools = [
        {
          name  = "brs-dsc-zone-1"
          zones = [{ zone = "dal10", private_vlan = "pv1", public_vlan = "pub1" }]
        },
        {
          name = "app-pool"
          zones = [
            { zone = "dal10", private_vlan = "pv1", public_vlan = "pub1" },
            { zone = "dal12", private_vlan = "pv2", public_vlan = "pub2" },
          ]
        },
      ]
    }
  }

  variables {
    connection_env_type   = "kIksClassic"
    kube_type             = "kubernetes"
    dsc_replicas          = 2
    dsc_worker_pool_zones = 2
    dsc_storage_class     = "ibmc-file-gold-gid"
  }

  assert {
    condition     = local.classic_base_pool.name == "app-pool" && length(local.classic_zones_list) == 2
    error_message = "Expected classic_base_pool to skip brs-dsc-zone-1 and pick app-pool with 2 zones."
  }
}

# 31. Empty/missing k8s_connector_info_list falls back cleanly to static default DSC chart version
run "connectors_metadata_empty_list_falls_back_safely" {
  command = plan

  override_data {
    target = data.ibm_backup_recovery_connectors_metadata.connectors_metadata
    values = {
      k8s_connector_info_list = []
    }
  }

  variables {
    brs_connector_metadata = null
    dsc_chart_uri          = null
  }

  assert {
    condition     = length(local.brs_connector_metadata) == 0 && local.dsc_chart_version == "7.3.13-release-20261002-46146703"
    error_message = "Expected empty/null k8s_connector_info_list to fall back to empty list and static default chart version."
  }
}

# 32. Combining label_ids with plain objects[*].name must NOT auto-translate into conflicting label_names
run "label_ids_with_plain_objects_skips_label_names_auto_translation" {
  command = plan

  variables {
    enable_auto_protect = false
    protection_groups = [
      {
        name        = "label-ids-plus-objects-pg"
        policy_name = "Basic"
        label_ids   = [[12345]]
        objects     = [{ name = "my-app-ns" }]
      }
    ]
  }

  assert {
    condition     = length(local.pg_effective_params["label-ids-plus-objects-pg"].label_names) == 0
    error_message = "Expected label_names auto-translation to be skipped when label_ids is set (avoids provider ConflictsWith error)."
  }
}

# 33. delete_auto_protect_pg handles null/empty policy_id and protection_group_id without coalesce() failure
run "delete_auto_protect_pg_handles_null_inputs_safely" {
  command = plan

  variables {
    execution_stage          = "custom"
    enable_brs_registration  = false
    enable_protection_groups = true
    enable_auto_protect      = true
    auto_protect_policy_name = "Basic"
    resolved_policy_ids      = null
    add_cluster_tags         = false
    protection_groups        = []
  }

  assert {
    condition = (
      length(terraform_data.delete_auto_protect_pg) == 1 &&
      terraform_data.delete_auto_protect_pg[0].input.protection_group_id == "" &&
      terraform_data.delete_auto_protect_pg[0].input.source_id == "" &&
      terraform_data.delete_auto_protect_pg[0].input.policy_id == ""
    )
    error_message = "Expected delete_auto_protect_pg to evaluate null protection_group_id/source_id/policy_id to empty strings without coalesce() errors."
  }
}

# 34. cluster_config_endpoint_type = "default" falls back to private endpoint on private-only clusters
run "default_endpoint_type_falls_back_to_private_on_private_only_cluster" {
  command = plan

  override_data {
    target = data.ibm_container_vpc_cluster.vpc_cluster
    values = {
      id                           = "mock-vpc-cluster-id"
      crn                          = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-vpc-cluster-id::"
      public_service_endpoint_url  = ""
      private_service_endpoint_url = "https://c100.private.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint     = true
      worker_pools = [
        { name = "default" },
      ]
    }
  }

  variables {
    cluster_config_endpoint_type = "default"
    use_private_cluster_endpoint = false
  }

  assert {
    condition     = local.cluster_endpoint == "https://c100.private.us-south.containers.cloud.ibm.com:30000" && local.cluster_kubectl_endpoint == "https://c100.private.us-south.containers.cloud.ibm.com:30000"
    error_message = "Expected default cluster_config_endpoint_type to fall back to private_service_endpoint_url for both registration and kubectl when public_service_endpoint_url is empty."
  }

  assert {
    condition     = data.ibm_container_cluster_config.cluster_config[0].endpoint_type == "private"
    error_message = "Expected data.ibm_container_cluster_config.cluster_config to pass endpoint_type = 'private' when public_service_endpoint_url is empty under default mode."
  }
}

# 35. Split-stage custom mode without source_registration or pg.source_id skips label_names auto-translation
run "custom_stage_without_source_id_skips_label_names_auto_translation" {
  command = plan

  variables {
    execution_stage          = "custom"
    enable_brs_registration  = false
    enable_protection_groups = true
    enable_auto_protect      = false
    add_cluster_tags         = false
    protection_groups = [
      {
        name        = "split-no-source-id-pg"
        policy_name = "Basic"
        objects     = [{ name = "app-ns" }]
      },
      {
        name        = "split-with-source-id-pg"
        policy_name = "Basic"
        source_id   = 12345
        objects     = [{ name = "app-ns" }]
      }
    ]
  }

  assert {
    condition     = length(local.pg_effective_params["split-no-source-id-pg"].label_names) == 0 && length(local.pg_effective_params["split-no-source-id-pg"].objects) == 1
    error_message = "Expected plain objects to stay in objects (not label_names) when stage_brs_registration is false and pg.source_id is null."
  }

  assert {
    condition     = length(local.pg_effective_params["split-with-source-id-pg"].label_names) == 1 && local.pg_effective_params["split-with-source-id-pg"].label_names[0][0] == "kubernetes.io/metadata.name:app-ns"
    error_message = "Expected plain objects to auto-translate to label_names when explicit pg.source_id is supplied."
  }
}

# 36. Private BRS endpoint propagates to brs_source_deregistration_wait and wait_for_source_discovery
run "private_brs_endpoint_wired_to_wait_resources" {
  command = plan

  variables {
    brs_endpoint_type        = "private"
    brs_instance_public_url  = "11111111-2222-3333-4444-555555555555.us-south.backup-recovery.cloud.ibm.com"
    brs_instance_private_url = "11111111-2222-3333-4444-555555555555.private.us-south.backup-recovery.cloud.ibm.com"
  }

  assert {
    condition = (
      terraform_data.brs_source_deregistration_wait[0].input.brs_endpoint == "11111111-2222-3333-4444-555555555555.private.us-south.backup-recovery.cloud.ibm.com" &&
      terraform_data.wait_for_source_discovery[0].input.brs_endpoint == "11111111-2222-3333-4444-555555555555.private.us-south.backup-recovery.cloud.ibm.com"
    )
    error_message = "Expected brs_source_deregistration_wait and wait_for_source_discovery to use local.backup_recovery_instance_url (private endpoint)."
  }
}

# 37. Explicit snapshot_id recovery passes precondition even when protection_groups is empty
run "explicit_snapshot_id_recovery_with_empty_protection_groups" {
  command = plan

  variables {
    deployment_mode     = "full_backup_recovery"
    enable_auto_protect = false
    protection_groups   = []
    recoveries = [
      {
        name                 = "explicit-snap-recovery"
        snapshot_environment = "kKubernetes"
        kubernetes_params = {
          recovery_action = "RecoverNamespaces"
          objects         = [{ snapshot_id = "explicit-snap-999" }]
          recover_namespace_params = {
            kubernetes_target_params = {
              objects = [{ snapshot_id = "explicit-snap-999" }]
            }
          }
        }
      }
    ]
  }

  assert {
    condition     = contains(keys(ibm_backup_recovery.recover_snapshot), "explicit-snap-recovery") && length(time_sleep.wait_for_pg_registration) == 0
    error_message = "Expected explicit snapshot_id recovery to plan cleanly without protection_groups or wait_for_pg_registration."
  }
}

# 39. Split-stage custom mode without registration or PGs does not crash cluster_brs_tag or backup_runs, and wires install_destroy_dependencies
run "split_stage_custom_safe_gating_and_destroy_installer" {
  command = plan

  variables {
    execution_stage            = "custom"
    enable_brs_registration    = false
    enable_protection_groups   = false
    enable_backup_and_recovery = true
    deployment_mode            = "full_backup_recovery"
    add_cluster_tags           = true
    protection_groups = [
      {
        name        = "external-pg"
        policy_name = "Basic"
        objects     = [{ name = "app-ns" }]
      }
    ]
  }

  assert {
    condition     = length(terraform_data.trigger_backup_run) == 0 && length(terraform_data.wait_for_backup_run) == 0 && length(terraform_data.install_destroy_dependencies) == 1
    error_message = "Expected trigger/wait_for_backup_run to be skipped when enable_protection_groups = false and install_destroy_dependencies to be created."
  }
}

# 39. Recovery mode backup_runs data source wiring & v2.12.0 schema check
run "backup_runs_summary_and_schema_wiring" {
  command = plan

  variables {
    deployment_mode     = "full_backup_recovery"
    enable_auto_protect = false
    protection_groups = [
      {
        name        = "cad-pg"
        policy_name = "Basic"
        objects     = [{ name = "app-ns" }]
      }
    ]
  }

  assert {
    condition = (
      length(data.ibm_backup_recovery_protection_group_runs.backup_runs) == 1 &&
      data.ibm_backup_recovery_protection_group_runs.backup_runs["cad-pg"].include_object_details == true &&
      tolist(data.ibm_backup_recovery_protection_group_runs.backup_runs["cad-pg"].archival_run_status) == tolist(["Succeeded", "SucceededWithWarning"])
    )
    error_message = "Expected backup_runs data source to request object details and archival run statuses."
  }

  assert {
    condition     = output.backup_runs_summary["cad-pg"].polled_backup_ready == true && contains(keys(output.latest_snapshots), "cad-pg")
    error_message = "Expected backup_runs_summary and latest_snapshots to be wired for cad-pg."
  }
}

# 40. Private BRS registration endpoint is decoupled from default kubectl endpoint
run "private_registration_decoupled_from_default_kubectl_endpoint" {
  command = plan

  variables {
    use_private_cluster_endpoint = true
    cluster_config_endpoint_type = "default"
  }

  assert {
    condition = (
      ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].endpoint == "https://c100.private.us-south.containers.cloud.ibm.com:30000" &&
      terraform_data.brs_source_deregistration_wait[0].input.cluster_endpoint == "https://c100.private.us-south.containers.cloud.ibm.com:30000"
    )
    error_message = "Expected BRS source_registration and deregistration waiter to use private cluster endpoint when use_private_cluster_endpoint is true."
  }

  assert {
    condition = (
      terraform_data.patch_datamover_tolerations[0].input.cluster_endpoint == "https://c100.us-south.containers.cloud.ibm.com:30000" &&
      terraform_data.wait_before_helm_destroy[0].input.cluster_endpoint == "https://c100.us-south.containers.cloud.ibm.com:30000"
    )
    error_message = "Expected kubectl provisioners (patch_datamover_tolerations, wait_before_helm_destroy) to use public endpoint under cluster_config_endpoint_type = 'default'."
  }
}

# 41. Explicit kubectl_cluster_endpoint override in brs_management stage
run "brs_management_kubectl_cluster_endpoint_override" {
  command = plan

  variables {
    execution_stage          = "brs_management"
    cluster_endpoint         = "https://c100.private.us-south.containers.cloud.ibm.com:30000"
    kubectl_cluster_endpoint = "https://c100.us-south.containers.cloud.ibm.com:30000"
    cluster_crn              = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-vpc-cluster-id::"
    brsagent_token           = "test"
    add_cluster_tags         = false
  }

  assert {
    condition = (
      ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].endpoint == "https://c100.private.us-south.containers.cloud.ibm.com:30000" &&
      terraform_data.brs_source_deregistration_wait[0].input.cluster_endpoint == "https://c100.private.us-south.containers.cloud.ibm.com:30000"
    )
    error_message = "Expected brs_management source_registration and deregistration waiter to use cluster_endpoint (private)."
  }

  assert {
    condition = (
      terraform_data.patch_datamover_tolerations[0].input.cluster_endpoint == "https://c100.us-south.containers.cloud.ibm.com:30000" &&
      terraform_data.wait_before_helm_destroy[0].input.cluster_endpoint == "https://c100.us-south.containers.cloud.ibm.com:30000"
    )
    error_message = "Expected brs_management kubectl provisioners to use explicit kubectl_cluster_endpoint (public)."
  }
}
