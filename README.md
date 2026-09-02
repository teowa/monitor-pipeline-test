# Monitor Pipeline Terraform

This directory creates an Azure Monitor pipeline group with the provided sample configuration and creates the supporting Azure resources for AKS, Arc, custom location, Log Analytics, data collection endpoint, custom tables, and data collection rules.

Terraform creates an AKS cluster with OIDC and workload identity enabled, connects that cluster to Azure Arc, and installs the Arc extensions required by the custom location and monitor pipeline. Arc is retained because the custom location and pipeline controller extensions use the connected-cluster resource. The Arc agent installer in [scripts/install_agent.py](scripts/install_agent.py) is adapted from the official [`examples/arckubernetes`](https://github.com/hashicorp/terraform-provider-azurerm/tree/main/examples/arckubernetes) example.

## What Terraform creates

- An Azure resource group.
- An `azurerm_kubernetes_cluster` with one `Standard_D4s_v3` node.
- An Azure Storage account, file share, and static Azure Files CSI persistent volume.
- A `Microsoft.Kubernetes/connectedClusters` Arc resource and the cert-manager, pipeline controller, and secret store extensions.
- An `azurerm_extended_location_custom_location` resource.
- An `azurerm_log_analytics_workspace` resource.
- An `azurerm_monitor_data_collection_endpoint` resource.
- Multiple `azurerm_monitor_data_collection_rule` resources.
- Custom Log Analytics tables via `azapi_resource`.
- An `azapi_resource` for `Microsoft.Monitor/pipelineGroups@2026-04-01`, followed by an `azapi_update_resource` that exercises the in-place update cases from `TestAccMonitorPipelineGroup_update`.

## Prerequisites

The Terraform host must have `az`, `kubectl`, and Python 3 installed. Azure CLI must be authenticated to the same tenant used by Terraform and able to run `az ad sp show`; Terraform itself can use separate service-principal credentials without Microsoft Graph read permissions. The host also needs outbound access to Azure, the Kubernetes API server, and the Arc Helm registry during `terraform apply`.

Two Terraform inputs define the deployment names and region, both with defaults in [main.tf](main.tf):

- `resource_name_prefix` (default `acctest-monitor-pipeline`)
- `location` (default `eastus`)

All other values are embedded in [main.tf](main.tf), including derived names for the resource group, Arc cluster, custom location, workspace, DCE, and DCRs.

## Usage

```bash
terraform init
terraform plan
terraform apply
```

Override `resource_name_prefix` or `location` with `-var` flags if the defaults don't suit your environment, e.g. `terraform apply -var="resource_name_prefix=my-pipeline" -var="location=westus2"`.

## Removal probes

After the normal apply, `removal_probe` can send an isolated update for one field:

```bash
terraform apply -refresh=false \
	-var="removal_probe=pipelines" \
	-var="removal_probe_method=patch" \
	-target=azapi_resource_action.removal_probe_patch
```

Supported values include `tags_empty`, `tags_one`, `tags_null`, `constraints`, `exporters`, `processors`, `receivers`, `pipelines`, `pipelines_empty`, and `tls_configurations`. `removal_probe_method` accepts `put` or `patch`; use `patch` to match the AzureRM provider's update API. Set `removal_probe` back to `none` after a probe.

Observed with API version `2026-04-01`:

| Request | Result |
| --- | --- |
| PUT with `{ tags = {} }` or a reduced tag map | `Succeeded`, but omitted keys are retained after more than one minute. |
| PUT with a removed tag key set to `null` | `400 InvalidNullTagValue`. |
| PATCH reducing tags from three keys to one | `Succeeded`; omitted keys are removed immediately and remain removed after more than one minute. |
| PATCH with placement constraints set to `[]` | `Succeeded`; constraints are removed. |
| Partial PATCH containing only `service.pipelines` | `400` with `MissingExporterReference`, `MissingProcessorReference`, and `MissingReceiverReference`; the API validates references against the submitted update graph. |
| PATCH with a complete consistent graph and an exporter, processor, receiver, service pipeline, or TLS configuration omitted | `Succeeded`; the omitted member is removed and the operator reaches `Succeeded`. |

`azapi_update_resource` sends PUT for this resource, while the generated AzureRM client and portal use PATCH. Removal conclusions must therefore be based on the PATCH probes. Component deletion is supported in place, provided the PATCH includes a complete internally consistent graph for all cross-referenced collections.