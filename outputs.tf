output "resource_group_id" {
  description = "Resource group ID for the monitor pipeline deployment."
  value       = azurerm_resource_group.this.id
}

output "custom_location_id" {
  description = "Created custom location ID."
  value       = azurerm_extended_location_custom_location.this.id
}

output "arc_cluster_id" {
  description = "Arc-enabled Kubernetes cluster resource ID."
  value       = azapi_resource.this.id
}

output "arc_bootstrap_vm_public_ip" {
  description = "Public IP of the Linux VM used to bootstrap the Kind cluster and Arc agent installation."
  value       = azurerm_public_ip.this.ip_address
}

output "log_analytics_workspace_id" {
  description = "Log Analytics workspace ID used by the pipeline exporters."
  value       = azurerm_log_analytics_workspace.this.id
}

output "data_collection_endpoint_logs_ingestion_url" {
  description = "Logs ingestion endpoint URL wired into the pipeline exporters."
  value       = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
}

output "data_collection_rule_immutable_ids" {
  description = "Immutable IDs of the data collection rules created for the exporters."
  value = {
    for key, rule in azapi_resource.exporters : key => rule.output.immutable_id
  }
}

output "pipeline_group_id" {
  description = "Resource ID of the monitor pipeline group."
  value       = azapi_resource.pipeline_group.id
}