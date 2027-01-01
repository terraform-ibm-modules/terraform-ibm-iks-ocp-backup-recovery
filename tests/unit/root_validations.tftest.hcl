# Unit tests for root module input variable validations and preconditions.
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
        }
      ]
    }
  }

  mock_data "ibm_backup_recovery_protection_sources" {
    defaults = {
      protection_sources = []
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

run "invalid_execution_stage_fails" {
  command = plan

  variables {
    execution_stage = "invalid_stage"
  }

  expect_failures = [var.execution_stage]
}

run "invalid_cluster_crn_fails" {
  command = plan

  variables {
    cluster_crn = "not-a-valid-crn"
  }

  expect_failures = [var.cluster_crn]
}

run "invalid_brs_instance_crn_fails" {
  command = plan

  variables {
    brs_instance_crn = "invalid-brs-crn"
  }

  expect_failures = [var.brs_instance_crn]
}

run "invalid_cluster_config_endpoint_type_fails" {
  command = plan

  variables {
    cluster_config_endpoint_type = "public"
  }

  expect_failures = [var.cluster_config_endpoint_type]
}

run "invalid_kube_type_fails" {
  command = plan

  variables {
    kube_type = "eks"
  }

  expect_failures = [var.kube_type]
}

run "invalid_connection_env_type_fails" {
  command = plan

  variables {
    connection_env_type = "kEksVpc"
  }

  expect_failures = [var.connection_env_type]
}

run "mismatched_kube_type_and_connection_env_type_fails_precondition" {
  command = plan

  variables {
    kube_type           = "kubernetes"
    connection_env_type = "kRoksVpc"
  }

  expect_failures = [helm_release.data_source_connector]
}

run "invalid_wait_till_fails" {
  command = plan

  variables {
    wait_till = "AlmostReady"
  }

  expect_failures = [var.wait_till]
}

run "invalid_dsc_replicas_zero_fails" {
  command = plan

  variables {
    dsc_replicas = 0
  }

  expect_failures = [var.dsc_replicas]
}

run "invalid_dsc_worker_pool_zones_too_high_fails" {
  command = plan

  variables {
    dsc_worker_pool_zones = 4
  }

  expect_failures = [var.dsc_worker_pool_zones]
}

run "invalid_brs_endpoint_type_fails" {
  command = plan

  variables {
    brs_endpoint_type = "vpe"
  }

  expect_failures = [var.brs_endpoint_type]
}

run "invalid_brs_service_type_fails" {
  command = plan

  variables {
    brs_service_type = "backup-recovery-dev"
  }

  expect_failures = [var.brs_service_type]
}

run "invalid_deployment_mode_fails" {
  command = plan

  variables {
    deployment_mode = "recovery_only"
  }

  expect_failures = [var.deployment_mode]
}

run "connected_component_without_target_cluster_fails" {
  command = plan

  variables {
    deployment_mode                  = "connected_component"
    target_cluster_id                = null
    target_cluster_resource_group_id = null
  }

  expect_failures = [
    var.target_cluster_id,
    var.target_cluster_resource_group_id,
  ]
}

run "cross_cluster_recovery_without_target_cluster_fails" {
  command = plan

  variables {
    deployment_mode                  = "full_backup_recovery"
    recovery_mode                    = "cross-cluster"
    target_cluster_id                = null
    target_cluster_resource_group_id = null
  }

  expect_failures = [
    var.target_cluster_id,
    var.target_cluster_resource_group_id,
  ]
}

run "invalid_datamover_service_type_fails" {
  command = plan

  variables {
    datamover_service_type = "kIngress"
  }

  expect_failures = [var.datamover_service_type]
}

run "invalid_datamover_hostport_out_of_range_fails" {
  command = plan

  variables {
    datamover_hostport_number = 70000
  }

  expect_failures = [var.datamover_hostport_number]
}

run "invalid_datamover_hostport_non_integer_fails" {
  command = plan

  variables {
    datamover_hostport_number = 33769.5
  }

  expect_failures = [var.datamover_hostport_number]
}

run "invalid_poll_timeout_and_interval_fail" {
  command = plan

  variables {
    backup_run_poll_timeout_minutes  = 0
    backup_run_poll_interval_seconds = 2
  }

  expect_failures = [
    var.backup_run_poll_timeout_minutes,
    var.backup_run_poll_interval_seconds,
  ]
}

run "invalid_recovery_mode_fails" {
  command = plan

  variables {
    recovery_mode = "multi-region"
  }

  expect_failures = [var.recovery_mode]
}

run "invalid_recovery_snapshot_environment_fails" {
  command = plan

  variables {
    recoveries = [
      {
        name                 = "bad-recovery"
        snapshot_environment = "kInvalidEnv"
      }
    ]
  }

  expect_failures = [var.recoveries]
}

run "invalid_upgrade_mode_fails" {
  command = plan

  variables {
    upgrade_mode = "kAutoMagic"
  }

  expect_failures = [var.upgrade_mode]
}

run "upgrade_mode_with_registration_images_fails" {
  command = plan

  variables {
    upgrade_mode = "kAlwaysAsk"
    registration_images = {
      data_mover = "icr.io/ext/brs/cohesity-datamover:7.3.13"
    }
  }

  expect_failures = [var.upgrade_mode]
}

run "invalid_cluster_scoped_policy_fails" {
  command = plan

  variables {
    protection_groups = [
      {
        name                                     = "bad-policy-pg"
        policy_name                              = "Basic"
        cluster_scoped_resource_inclusion_policy = "kInvalidPolicy"
      }
    ]
  }

  expect_failures = [var.protection_groups]
}

run "recover_to_new_source_without_new_source_id_fails" {
  command = plan

  variables {
    recoveries = [
      {
        name                 = "missing-new-source-id"
        snapshot_environment = "kKubernetes"
        kubernetes_params = {
          recovery_action = "RecoverNamespaces"
          objects         = [{ snapshot_id = "snap-1" }]
          recover_namespace_params = {
            kubernetes_target_params = {
              recover_to_new_source = true
            }
          }
        }
      }
    ]
  }

  expect_failures = [var.recoveries]
}

run "invalid_restore_hooks_wait_timeout_without_wait_for_ready_fails" {
  command = plan

  variables {
    recoveries = [
      {
        name                 = "bad-hook"
        snapshot_environment = "kKubernetes"
        kubernetes_params = {
          recovery_action = "RecoverNamespaces"
          objects         = [{ snapshot_id = "snap-1" }]
          recover_namespace_params = {
            kubernetes_target_params = {
              objects = [
                {
                  snapshot_id = "snap-1"
                  restore_hooks = [
                    {
                      post_hook_error_policy = "kFail"
                      label_selector         = [{ key = "app", value = "db" }]
                      post_recovery_hooks = [
                        {
                          command           = "/bin/true"
                          wait_for_ready    = false
                          wait_timeout_secs = 60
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

  expect_failures = [var.recoveries]
}

run "non_empty_exclude_pvcs_fails_validation" {
  command = plan

  variables {
    protection_groups = [
      {
        name        = "bad-exclude-pvcs-pg"
        policy_name = "Basic"
        objects = [
          {
            name = "default"
            exclude_pvcs = [
              { name = "temp-pvc" }
            ]
          }
        ]
      }
    ]
  }

  expect_failures = [var.protection_groups]
}

run "dsc_replicas_less_than_worker_pool_zones_fails" {
  command = plan

  variables {
    create_dsc_worker_pool = true
    dsc_replicas           = 1
    dsc_worker_pool_zones  = 3
  }

  expect_failures = [var.dsc_worker_pool_zones]
}

run "classic_ha_multizone_default_storage_class_fails" {
  command = plan

  variables {
    kube_type              = "kubernetes"
    connection_env_type    = "kIksClassic"
    create_dsc_worker_pool = true
    dsc_replicas           = 3
    dsc_worker_pool_zones  = 3
    dsc_storage_class      = null
  }

  expect_failures = [var.dsc_worker_pool_zones]
}

run "brs_management_add_cluster_tags_without_crn_fails_precondition" {
  command = plan

  variables {
    execution_stage  = "brs_management"
    cluster_endpoint = "https://c100.private.us-south.containers.cloud.ibm.com:30000"
    brsagent_token   = "test"
    cluster_crn      = null
    add_cluster_tags = true
  }

  expect_failures = [ibm_resource_tag.cluster_brs_tag]
}

run "brs_management_without_brsagent_token_fails_precondition" {
  command = plan

  variables {
    execution_stage  = "brs_management"
    cluster_endpoint = "https://c100.private.us-south.containers.cloud.ibm.com:30000"
    cluster_crn      = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-vpc-cluster-id::"
    brsagent_token   = null
    add_cluster_tags = false
  }

  expect_failures = [ibm_backup_recovery_source_registration.source_registration]
}

run "unresolved_non_plain_object_namespace_fails_precondition" {
  command = plan

  override_data {
    target = data.ibm_backup_recovery_protection_sources.sources
    values = {
      protection_sources = [
        {
          nodes = [
            {
              protection_source = [{ id = 1000, name = "mock-vpc-cluster-id" }]
              nodes = [
                {
                  protection_source = [{ id = 1001, parent_id = 1000, name = "existing-ns" }]
                  nodes             = []
                }
              ]
            }
          ]
        }
      ]
    }
  }

  variables {
    execution_stage          = "custom"
    enable_brs_registration  = false
    enable_protection_groups = true
    add_cluster_tags         = false
    protection_groups = [
      {
        name        = "unresolved-obj-pg"
        policy_name = "Basic"
        objects = [
          {
            name            = "nonexistent-ns"
            backup_only_pvc = true
          }
        ]
      }
    ]
  }

  expect_failures = [ibm_backup_recovery_protection_group.protection_group]
}

run "pg_label_names_and_label_ids_conflict_fails" {
  command = plan

  variables {
    protection_groups = [
      {
        name        = "conflict-labels-pg"
        policy_name = "Basic"
        label_names = [["app:web"]]
        label_ids   = [[101]]
      }
    ]
  }

  expect_failures = [var.protection_groups]
}

run "pg_exclude_label_names_and_ids_conflict_fails" {
  command = plan

  variables {
    protection_groups = [
      {
        name                = "conflict-exclude-labels-pg"
        policy_name         = "Basic"
        exclude_label_names = [["skip:true"]]
        exclude_label_ids   = [[202]]
      }
    ]
  }

  expect_failures = [var.protection_groups]
}

run "pg_granular_selection_without_selected_resources_fails" {
  command = plan

  variables {
    protection_groups = [
      {
        name                                     = "granular-empty-pg"
        policy_name                              = "Basic"
        cluster_scoped_resource_inclusion_policy = "kGranularSelection"
      }
    ]
  }

  expect_failures = [var.protection_groups]
}

run "pg_granular_selection_with_both_include_and_exclude_selected_resources_fails" {
  command = plan

  variables {
    protection_groups = [
      {
        name                                     = "granular-both-pg"
        policy_name                              = "Basic"
        cluster_scoped_resource_inclusion_policy = "kGranularSelection"
        include_params = {
          selected_resources = [{ api_group = "rbac.authorization.k8s.io", kind = "ClusterRole", name = "clusterroles" }]
        }
        exclude_params = {
          selected_resources = [{ api_group = "rbac.authorization.k8s.io", kind = "ClusterRoleBinding", name = "clusterrolebindings" }]
        }
      }
    ]
  }

  expect_failures = [var.protection_groups]
}

run "restore_hooks_without_pre_or_post_hooks_fails" {
  command = plan

  variables {
    recoveries = [
      {
        name                 = "empty-hooks-recovery"
        snapshot_environment = "kKubernetes"
        kubernetes_params = {
          recovery_action = "RecoverNamespaces"
          objects         = [{ snapshot_id = "snap-1" }]
          recover_namespace_params = {
            kubernetes_target_params = {
              objects = [
                {
                  snapshot_id = "snap-1"
                  restore_hooks = [
                    {
                      post_hook_error_policy = "kFail"
                      label_selector         = [{ key = "app", value = "web" }]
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

  expect_failures = [var.recoveries]
}

run "restore_hooks_timeout_out_of_range_fails" {
  command = plan

  variables {
    recoveries = [
      {
        name                 = "bad-timeout-hooks-recovery"
        snapshot_environment = "kKubernetes"
        kubernetes_params = {
          recovery_action = "RecoverNamespaces"
          objects         = [{ snapshot_id = "snap-1" }]
          recover_namespace_params = {
            kubernetes_target_params = {
              objects = [
                {
                  snapshot_id = "snap-1"
                  restore_hooks = [
                    {
                      post_hook_error_policy = "kContinue"
                      label_selector         = [{ key = "app", value = "web" }]
                      post_recovery_hooks = [
                        {
                          command              = "/bin/true"
                          command_timeout_secs = 20000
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

  expect_failures = [var.recoveries]
}

run "recovery_included_and_excluded_cluster_scoped_resources_conflict_fails" {
  command = plan

  variables {
    recoveries = [
      {
        name                 = "conflict-csr-recovery"
        snapshot_environment = "kKubernetes"
        kubernetes_params = {
          recovery_action = "RecoverNamespaces"
          objects         = [{ snapshot_id = "snap-1" }]
          recover_namespace_params = {
            kubernetes_target_params = {
              recover_cluster_scoped_resources = {
                snapshot_id = "snap-1"
                included_cluster_scoped_resources = {
                  selected_resources = [{ api_group = "rbac.authorization.k8s.io", kind = "ClusterRole" }]
                }
                excluded_cluster_scoped_resources = {
                  selected_resources = [{ api_group = "rbac.authorization.k8s.io", kind = "ClusterRoleBinding" }]
                }
              }
            }
          }
        }
      }
    ]
  }

  expect_failures = [var.recoveries]
}
