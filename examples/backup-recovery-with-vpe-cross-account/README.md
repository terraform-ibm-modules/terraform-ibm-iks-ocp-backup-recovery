# Backup and Recovery with VPE (Cross-Account) Example

<!-- BEGIN SCHEMATICS DEPLOY HOOK -->
<p>
  <a href="https://cloud.ibm.com/schematics/workspaces/create?workspace_name=iks-ocp-backup-recovery-backup-recovery-with-vpe-cross-account-example&repository=https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/backup-recovery-with-vpe-cross-account">
    <img src="https://img.shields.io/badge/Deploy%20with%20IBM%20Cloud%20Schematics-0f62fe?style=flat&logo=ibm&logoColor=white&labelColor=0f62fe" alt="Deploy with IBM Cloud Schematics">
  </a><br>
  ℹ️ Ctrl/Cmd+Click or right-click on the Schematics deploy button to open in a new tab.
</p>
<!-- END SCHEMATICS DEPLOY HOOK -->


This example demonstrates end-to-end IBM Cloud Backup and Recovery Service (BRS) protection across two IBM Cloud accounts with cross-account Virtual Private Endpoint (VPE) connectivity:

- **Source account (`source_ibmcloud_api_key` / `ibm.source`):** owns the VPC, IKS cluster, VPE Gateway, DSC worker pool, and DSC Helm deployment (`execution_stage = "cluster_prep"`).
- **Target account (`ibmcloud_api_key` / default `ibm`):** owns the BRS instance, data-source connection, service-to-service IAM authorization policy (`terraform-ibm-modules/s2s-auth/ibm`), source registration, and protection groups (`execution_stage = "brs_management"`).

<!-- BEGINNING OF PRE-COMMIT-TERRAFORM DOCS HOOK -->
### Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.9.0 |
| <a name="requirement_helm"></a> [helm](#requirement\_helm) | >= 3.1.0, < 4.0.0 |
| <a name="requirement_ibm"></a> [ibm](#requirement\_ibm) | >= 2.12.0, < 3.0.0 |
| <a name="requirement_kubernetes"></a> [kubernetes](#requirement\_kubernetes) | >= 3.0.1, < 4.0.0 |
| <a name="requirement_time"></a> [time](#requirement\_time) | >= 0.12.1, < 1.0.0 |

### Modules

| Name | Source | Version |
| ---- | ------ | ------- |
| <a name="module_backup_recovery"></a> [backup\_recovery](#module\_backup\_recovery) | ../.. | n/a |
| <a name="module_brs_instance"></a> [brs\_instance](#module\_brs\_instance) | terraform-ibm-modules/backup-recovery/ibm | 2.0.1 |
| <a name="module_brs_s2s_auth"></a> [brs\_s2s\_auth](#module\_brs\_s2s\_auth) | terraform-ibm-modules/s2s-auth/ibm | 2.3.1 |
| <a name="module_source_cluster_prep"></a> [source\_cluster\_prep](#module\_source\_cluster\_prep) | ../.. | n/a |
| <a name="module_source_resource_group"></a> [source\_resource\_group](#module\_source\_resource\_group) | terraform-ibm-modules/resource-group/ibm | 1.6.1 |
| <a name="module_target_resource_group"></a> [target\_resource\_group](#module\_target\_resource\_group) | terraform-ibm-modules/resource-group/ibm | 1.6.1 |

### Resources

| Name | Type |
| ---- | ---- |
| [ibm_container_addons.existing_cluster_vpc_block_csi_addon](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/container_addons) | resource |
| [ibm_container_addons.vpc_cluster_addons](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/container_addons) | resource |
| [ibm_container_vpc_cluster.vpc_cluster](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/container_vpc_cluster) | resource |
| [ibm_is_public_gateway.gateway](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_public_gateway) | resource |
| [ibm_is_subnet.subnet_zone_1](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_subnet) | resource |
| [ibm_is_subnet_reserved_ip.brs_vpe](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_subnet_reserved_ip) | resource |
| [ibm_is_virtual_endpoint_gateway.brs_vpe](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_virtual_endpoint_gateway) | resource |
| [ibm_is_virtual_endpoint_gateway_ip.brs_vpe](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_virtual_endpoint_gateway_ip) | resource |
| [ibm_is_vpc.vpc](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_vpc) | resource |
| [kubernetes_deployment_v1.test_workloads](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/deployment_v1) | resource |
| [kubernetes_namespace_v1.test_namespaces](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/namespace_v1) | resource |
| [kubernetes_persistent_volume_claim_v1.test_pvcs](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/persistent_volume_claim_v1) | resource |
| [time_sleep.wait_for_subnet](https://registry.terraform.io/providers/hashicorp/time/latest/docs/resources/sleep) | resource |
| [time_sleep.wait_operators](https://registry.terraform.io/providers/hashicorp/time/latest/docs/resources/sleep) | resource |
| [ibm_container_cluster_config.cluster_config](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/container_cluster_config) | data source |
| [ibm_container_vpc_cluster.vpc_cluster_data](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/container_vpc_cluster) | data source |
| [ibm_iam_auth_token.source_account](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/iam_auth_token) | data source |
| [ibm_is_security_group.kube_vpeg_sg](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/is_security_group) | data source |
| [ibm_is_subnet.cluster_subnet](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/is_subnet) | data source |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_access_tags"></a> [access\_tags](#input\_access\_tags) | Optional list of access management tags to apply to all provisioned resources. | `list(string)` | `[]` | no |
| <a name="input_brs_region"></a> [brs\_region](#input\_brs\_region) | IBM Cloud region for the target-account BRS instance. Defaults to var.region (same region as the cluster). | `string` | `null` | no |
| <a name="input_cluster_config_endpoint_type"></a> [cluster\_config\_endpoint\_type](#input\_cluster\_config\_endpoint\_type) | Cluster config endpoint type: 'default', 'private', 'vpe', or 'link'. | `string` | `"default"` | no |
| <a name="input_cluster_name_id"></a> [cluster\_name\_id](#input\_cluster\_name\_id) | Name or ID of an existing IKS VPC cluster in the source account. Leave null (default) to create a new VPC and cluster. | `string` | `null` | no |
| <a name="input_existing_brs_instance_crn"></a> [existing\_brs\_instance\_crn](#input\_existing\_brs\_instance\_crn) | CRN of an existing BRS instance in the TARGET account. If null a new BRS instance is created. | `string` | `null` | no |
| <a name="input_ibmcloud_api_key"></a> [ibmcloud\_api\_key](#input\_ibmcloud\_api\_key) | IBM Cloud API key for the TARGET account — the account that owns the BRS instance. The S2S IAM authorization policy is also created in this account. | `string` | n/a | yes |
| <a name="input_prefix"></a> [prefix](#input\_prefix) | Prefix applied to all resource names created by this example. | `string` | n/a | yes |
| <a name="input_region"></a> [region](#input\_region) | IBM Cloud region for the source-account cluster and VPC. The VPEG is created in this region. | `string` | `"us-south"` | no |
| <a name="input_resource_tags"></a> [resource\_tags](#input\_resource\_tags) | Optional list of user tags to attach to all provisioned resources. | `list(string)` | `[]` | no |
| <a name="input_service_type"></a> [service\_type](#input\_service\_type) | The IBM Cloud service name for the Backup and Recovery instance. Use the default `backup-recovery` for production. Set to `backup-recovery-tests` to provision or connect against the test-environment service. | `string` | `"backup-recovery"` | no |
| <a name="input_source_ibmcloud_api_key"></a> [source\_ibmcloud\_api\_key](#input\_source\_ibmcloud\_api\_key) | IBM Cloud API key for the SOURCE account — the account that owns the IKS cluster and its VPC. The VPEG is created in this account. | `string` | n/a | yes |
| <a name="input_source_resource_group"></a> [source\_resource\_group](#input\_source\_resource\_group) | Existing resource group name in the SOURCE account for the cluster and VPC. If null a new resource group is created. | `string` | `null` | no |
| <a name="input_target_resource_group"></a> [target\_resource\_group](#input\_target\_resource\_group) | Existing resource group name in the TARGET account for the BRS instance. If null a new resource group is created. | `string` | `null` | no |
| <a name="input_workload_namespace"></a> [workload\_namespace](#input\_workload\_namespace) | Kubernetes namespace to create for the test workload. This name is also used as the BRS protection-group object name. | `string` | `"brs-testing-10g"` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_brs_connection_id"></a> [brs\_connection\_id](#output\_brs\_connection\_id) | ID of the BRS data-source connection. |
| <a name="output_brs_instance_crn"></a> [brs\_instance\_crn](#output\_brs\_instance\_crn) | CRN of the Backup and Recovery Service instance (target account). |
| <a name="output_brs_private_hostname"></a> [brs\_private\_hostname](#output\_brs\_private\_hostname) | BRS private hostname that should resolve to the VPEG reserved IP inside the cluster VPC. Run 'getent hosts <value>' from inside a DSC pod to verify VPE routing. |
| <a name="output_brs_vpe_ips"></a> [brs\_vpe\_ips](#output\_brs\_vpe\_ips) | Map of VPEG name → list of reserved IP addresses bound to each subnet zone in the source-account VPC. |
| <a name="output_cluster_id"></a> [cluster\_id](#output\_cluster\_id) | ID of the IKS cluster being protected (source account). |
<!-- END OF PRE-COMMIT-TERRAFORM DOCS HOOK -->
