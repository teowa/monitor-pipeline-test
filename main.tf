terraform {
  required_version = ">= 1.6.0"

  required_providers {
    azapi = {
      source  = "Azure/azapi"
      version = "~> 2.5"
    }

    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }

    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.79"
    }

    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.0"
    }

    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }

    null = {
      source  = "hashicorp/null"
      version = "~> 3.2"
    }
  }
}

provider "azurerm" {
  features {}
}

provider "azapi" {}

variable "location" {
  description = "Azure region for the resource group, custom location, and pipeline group."
  type        = string
  default     = "eastus"
}

variable "resource_name_prefix" {
  description = "Prefix used for resource names."
  type        = string
  default     = "acctest-monitor-pipeline"
}

variable "vm_admin_password" {
  description = "Admin password for the bootstrap VM, matching the Arc Kubernetes acceptance test access pattern. If left unset, a random password is generated."
  type        = string
  sensitive   = true
  default     = null
}

# Generated only when var.vm_admin_password is not supplied.
resource "random_password" "vm_admin" {
  count            = var.vm_admin_password == null ? 1 : 0
  length           = 20
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

resource "random_string" "resource_suffix" {
  length  = 6
  special = false
  upper   = false
}

data "azurerm_client_config" "current" {}

# Object ID of the Custom Locations RP service principal in this tenant. Used to
# grant the Microsoft.ExtendedLocation RP permission to manage namespaces on the
# cluster (the `--custom-locations-oid` that `az connectedk8s connect` sets).
# bc313c14-388c-4e7d-a58e-70017303ee3b is the fixed Custom Locations RP app ID.
data "azuread_service_principal" "custom_locations" {
  client_id = "bc313c14-388c-4e7d-a58e-70017303ee3b"
}

resource "azurerm_resource_group" "this" {
  name     = "rg-${local.resource_name}"
  location = var.location
}

locals {
  resource_name             = "${var.resource_name_prefix}-${random_string.resource_suffix.result}"
  custom_location_namespace = "monitoring"
  arc_cluster_name          = "${local.resource_name}-arc-cluster"
  virtual_machine_name      = "vm-${local.resource_name}"
  vm_admin_username         = "adminuser"
  vm_working_dir            = "/home/adminuser"
  sse_service_account       = "ampipeline-akv-sa"
  vm_admin_password         = coalesce(var.vm_admin_password, try(random_password.vm_admin[0].result, null))

  dcr_definitions = {
    custom_table = {
      name        = "dcr-${local.resource_name}-custom-table"
      stream_name = "Custom-MyTableRawData_CL"
      table_name  = "MyTableRawData_CL"
      columns = [
        { name = "Body", dcr_type = "string", table_type = "string" },
        { name = "SeverityText", dcr_type = "string", table_type = "string" },
        { name = "TimeGenerated", dcr_type = "datetime", table_type = "dateTime" },
      ]
    }
    otlp_custom_table = {
      name        = "dcr-${local.resource_name}-otlp-custom"
      stream_name = "Custom-OTLPTable_CL"
      table_name  = "OTLPTable_CL"
      columns = [
        { name = "FooColumn", dcr_type = "string", table_type = "string" },
        { name = "Body", dcr_type = "string", table_type = "string" },
        { name = "TimeGenerated", dcr_type = "datetime", table_type = "dateTime" },
        { name = "ResourceColumnUpd", dcr_type = "string", table_type = "string" },
        { name = "ScopeColumnUpd", dcr_type = "string", table_type = "string" },
      ]
    }
    custom_cef_table = {
      name        = "dcr-${local.resource_name}-cef-custom"
      stream_name = "Custom-CommonSecurityLogTable_CL"
      table_name  = "CommonSecurityLogTable_CL"
      columns = [
        { name = "TimeGenerated", dcr_type = "datetime", table_type = "dateTime" },
        { name = "DeviceVendor", dcr_type = "string", table_type = "string" },
        { name = "FooColumn", dcr_type = "string", table_type = "string" },
      ]
    }
    custom_syslog_table = {
      name        = "dcr-${local.resource_name}-syslog-custom-managed"
      stream_name = "Custom-SyslogTable_CL"
      table_name  = "SyslogTable_CL"
      columns = [
        { name = "TimeGenerated", dcr_type = "datetime", table_type = "dateTime" },
        { name = "Facility", dcr_type = "string", table_type = "string" },
        { name = "FooColumn", dcr_type = "string", table_type = "string" },
      ]
    }
    secure_production = {
      name        = "dcr-${local.resource_name}-secure-prod"
      stream_name = "Custom-SecureProductionLogs_CL"
      table_name  = "SecureProductionLogs_CL"
      columns = [
        { name = "SeverityText", dcr_type = "string", table_type = "string" },
        { name = "Body", dcr_type = "string", table_type = "string" },
        { name = "TimeGenerated", dcr_type = "datetime", table_type = "dateTime" },
        { name = "ServiceName", dcr_type = "string", table_type = "string" },
        { name = "SecurityLevel", dcr_type = "string", table_type = "string" },
        { name = "CertificateSource", dcr_type = "string", table_type = "string" },
      ]
    }
  }

  tags = {
    environment = "test"
    workload    = "all-parameters"
  }
}

# Arc agent key pair, generated entirely in Terraform so `terraform apply` is
# self-contained. tls_private_key.private_key_pem is already PKCS#1
# ("-----BEGIN RSA PRIVATE KEY-----"), which is what the Arc agent requires.
resource "tls_private_key" "arc_agent" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

locals {
  # tls only exposes the SPKI public key (public_key_pem). Azure Arc needs the
  # PKCS#1 (RSAPublicKey) form. For an RSA key >= 2048 bits the SPKI DER has a
  # fixed 24-byte prefix before the embedded PKCS#1; 24 bytes == 32 base64
  # chars, so stripping the first 32 chars of the base64 body yields PKCS#1.
  arc_agent_public_key_spki_b64 = replace(replace(replace(tls_private_key.arc_agent.public_key_pem, "-----BEGIN PUBLIC KEY-----\n", ""), "\n-----END PUBLIC KEY-----\n", ""), "\n", "")
  arc_agent_public_key_pkcs1    = substr(local.arc_agent_public_key_spki_b64, 32, -1)
}

resource "azurerm_virtual_network" "this" {
  name                = "vnet-${local.resource_name}"
  address_space       = ["10.0.0.0/16"]
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
}

resource "azurerm_subnet" "this" {
  name                 = "subnet-${local.resource_name}"
  resource_group_name  = azurerm_resource_group.this.name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = ["10.0.2.0/24"]
}

resource "azurerm_public_ip" "this" {
  name                = "pip-${local.resource_name}"
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  allocation_method   = "Static"
  # Max allowed value, to prevent the long-lived SSH connection used by the
  # remote-exec provisioner (e.g. during "helm upgrade --install --wait") from
  # being dropped by Azure's TCP idle disconnect while helm silently waits.
  idle_timeout_in_minutes = 30
}

resource "azurerm_network_interface" "this" {
  name                = "nic-${local.resource_name}"
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.this.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.this.id
  }
}

resource "azurerm_network_security_group" "this" {
  name                = "nsg-${local.resource_name}"
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name

  security_rule {
    name                       = "SSH"
    priority                   = 1001
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_network_interface_security_group_association" "this" {
  network_interface_id      = azurerm_network_interface.this.id
  network_security_group_id = azurerm_network_security_group.this.id
}

resource "azurerm_linux_virtual_machine" "this" {
  name                = local.virtual_machine_name
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  # D2_v3 (2 vCPU) is enough for the Arc agent alone, but once cert-manager +
  # the pipeline controller + diagnostics + secret-store extensions are all
  # installed, node CPU requests hit ~99% of the 2 vCPU allocatable and new
  # diagnostics-operator/statefulset pods get stuck Pending, which makes the
  # pipeline extension "Resources have not deployed within the timeout period
  # of 5m0s". Bump to 4 vCPU for headroom.
  size                            = "Standard_D4s_v3"
  admin_username                  = local.vm_admin_username
  admin_password                  = local.vm_admin_password
  provision_vm_agent              = false
  allow_extension_operations      = false
  disable_password_authentication = false
  network_interface_ids           = [azurerm_network_interface.this.id]

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts"
    version   = "latest"
  }
}

resource "azapi_resource" "this" {
  type      = "Microsoft.Kubernetes/connectedClusters@2025-12-01-preview"
  name      = local.arc_cluster_name
  parent_id = azurerm_resource_group.this.id
  location  = var.location

  identity {
    type = "SystemAssigned"
  }

  body = {
    properties = {
      agentPublicKeyCertificate = local.arc_agent_public_key_pkcs1
      # Match the agent-reported values so azapi doesn't churn/re-detect them.
      distribution   = "generic"
      infrastructure = "generic"
      # Enable workload identity federation so the Key Vault Secret Store
      # extension can authenticate to Azure Key Vault (declarative equivalent of
      # `az connectedk8s connect --enable-oidc-issuer --enable-workload-identity`).
      oidcIssuerProfile = {
        enabled = true
      }
      securityProfile = {
        workloadIdentity = {
          enabled = true
        }
      }
    }
  }

  tags = {
    environment = "production"
    workload    = "all-parameters"
  }

  # Azure-hosted OIDC issuer URL the agent provisions (used by the federated
  # identity credential below).
  response_export_values = ["properties.oidcIssuerProfile.issuerUrl"]

  timeouts {
    create = "2h"
  }

  connection {
    type     = "ssh"
    host     = azurerm_public_ip.this.ip_address
    user     = local.vm_admin_username
    password = local.vm_admin_password
  }

  provisioner "file" {
    content = templatefile("${path.module}/scripts/install_agent.sh.tftpl", {
      subscription_id      = data.azurerm_client_config.current.subscription_id
      resource_group_name  = azurerm_resource_group.this.name
      cluster_name         = local.arc_cluster_name
      location             = azurerm_resource_group.this.location
      tenant_id            = data.azurerm_client_config.current.tenant_id
      working_dir          = local.vm_working_dir
      custom_locations_oid = data.azuread_service_principal.custom_locations.object_id
    })
    destination = "${local.vm_working_dir}/install_agent.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/install_agent.py"
    destination = "${local.vm_working_dir}/install_agent.py"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/kind.yaml"
    destination = "${local.vm_working_dir}/kind.yaml"
  }

  provisioner "file" {
    content     = tls_private_key.arc_agent.private_key_pem
    destination = "${local.vm_working_dir}/private.pem"
  }

  provisioner "remote-exec" {
    inline = [
      "sudo sed -i 's/\\r$//' ${local.vm_working_dir}/install_agent.sh",
      "sudo chmod +x ${local.vm_working_dir}/install_agent.sh",
      "bash ${local.vm_working_dir}/install_agent.sh > ${local.vm_working_dir}/agent_log",
    ]
  }

  depends_on = [
    azurerm_linux_virtual_machine.this,
    azurerm_network_interface_security_group_association.this,
  ]
}

# cert-manager (+ trust-manager) for Arc. Required by the pipeline controller's
# dependent diagnostics extension, which creates cert-manager ClusterIssuer /
# trust Bundle resources. Must be installed before the pipeline extension.
#
# Also runs the post-bootstrap cluster prerequisites needed before the
# pipeline extension and pipeline group are created (via provisioners on this
# resource, since it's first in the extension chain):
#   - kubectl (kind ships none)
#   - the "my-pv" PersistentVolume that service.persistence.persistentVolumeName
#     references (must be created out-of-band per the pipeline docs; the
#     generated PVC requests ReadWriteMany, so the PV must advertise it too)
#   - the kube-apiserver service-account-issuer patched to the Arc OIDC issuer
#     URL, required for workload identity federation (akv-mtls-config) to
#     work on a self-managed cluster: https://azure.github.io/azure-workload-identity/docs/installation/self-managed-clusters.html
resource "azurerm_arc_kubernetes_cluster_extension" "cert_manager" {
  name           = "${local.resource_name}-certmanager-ext"
  cluster_id     = azapi_resource.this.id
  extension_type = "microsoft.certmanagement"
  release_train  = "preview"

  identity {
    type = "SystemAssigned"
  }

  connection {
    type     = "ssh"
    host     = azurerm_public_ip.this.ip_address
    user     = local.vm_admin_username
    password = local.vm_admin_password
  }

  provisioner "file" {
    content = templatefile("${path.module}/scripts/configure_cluster_prereqs.sh.tftpl", {
      working_dir     = local.vm_working_dir
      oidc_issuer_url = azapi_resource.this.output.properties.oidcIssuerProfile.issuerUrl
    })
    destination = "${local.vm_working_dir}/configure_cluster_prereqs.sh"
  }

  provisioner "remote-exec" {
    inline = [
      "sudo sed -i 's/\\r$//' ${local.vm_working_dir}/configure_cluster_prereqs.sh",
      "bash ${local.vm_working_dir}/configure_cluster_prereqs.sh",
    ]
  }
}

resource "azurerm_arc_kubernetes_cluster_extension" "this" {
  # Keep this short: the pipeline operator chart derives a Kubernetes Service
  # name as "<name>-pipeline-operator-metrics-service" (adds 34 chars), which
  # must stay within the 63-char DNS label limit.
  name              = "ampipeline"
  cluster_id        = azapi_resource.this.id
  extension_type    = "microsoft.monitor.pipelinecontroller"
  release_train     = "Preview"
  release_namespace = local.custom_location_namespace

  identity {
    type = "SystemAssigned"
  }

  depends_on = [azurerm_arc_kubernetes_cluster_extension.cert_manager]
}

# ---------------------------------------------------------------------------
# Azure Key Vault Secret Store (SSE) path.
# Provides the akv-synced-* secrets consumed by the pipeline's akv-mtls-config
# by syncing certs from Key Vault into the cluster via the SSE extension.
# ---------------------------------------------------------------------------

resource "azurerm_key_vault" "this" {
  name                       = "kv-${substr(replace(lower(var.resource_name_prefix), "_", "-"), 0, 14)}-${random_string.resource_suffix.result}"
  location                   = var.location
  resource_group_name        = azurerm_resource_group.this.name
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
}

# Allow the deployer to write the cert secrets into the vault.
resource "azurerm_role_assignment" "kv_deployer_officer" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

# Self-signed cert used as the AKV-synced mTLS material.
resource "tls_private_key" "akv" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "akv" {
  private_key_pem       = tls_private_key.akv.private_key_pem
  validity_period_hours = 87600
  is_ca_certificate     = true
  allowed_uses          = ["cert_signing", "key_encipherment", "digital_signature", "server_auth", "client_auth"]

  subject {
    common_name = "ampipeline-akv"
  }
}

# ca.pem = the CA/cert; tls.pem = cert + private key (what the pipeline expects).
resource "azurerm_key_vault_secret" "akv_client_ca" {
  name         = "akv-client-ca-pem"
  key_vault_id = azurerm_key_vault.this.id
  value        = tls_self_signed_cert.akv.cert_pem
  content_type = "application/x-pem-file"

  depends_on = [azurerm_role_assignment.kv_deployer_officer]
}

resource "azurerm_key_vault_secret" "akv_tls_cert" {
  name         = "akv-tls-pem"
  key_vault_id = azurerm_key_vault.this.id
  value        = "${tls_self_signed_cert.akv.cert_pem}${tls_private_key.akv.private_key_pem}"
  content_type = "application/x-pem-file"

  depends_on = [azurerm_role_assignment.kv_deployer_officer]
}

# User-assigned identity the SSE uses (via workload identity federation) to read
# the vault.
resource "azurerm_user_assigned_identity" "sse" {
  name                = "id-${local.resource_name}-sse"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
}

resource "azurerm_role_assignment" "sse_kv_reader" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Reader"
  principal_id         = azurerm_user_assigned_identity.sse.principal_id
}

resource "azurerm_role_assignment" "sse_kv_secrets_user" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.sse.principal_id
}

# ---------------------------------------------------------------------------
# Plain (non-AKV) TLS material the pipeline's byoc-mtls-config and
# server-only-tls-config tlsConfigurations expect to find as Kubernetes
# secrets "client-ca-bundle", "pipeline-tls-cert" and "server-tls-cert" in the
# "monitoring" namespace. Self-signed; only the schema/wiring is under test.
# ---------------------------------------------------------------------------

resource "tls_private_key" "client_ca" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "client_ca" {
  private_key_pem       = tls_private_key.client_ca.private_key_pem
  validity_period_hours = 87600
  is_ca_certificate     = true
  allowed_uses          = ["cert_signing", "key_encipherment", "digital_signature", "server_auth", "client_auth"]

  subject {
    common_name = "${local.resource_name}-client-ca"
  }
}

resource "tls_private_key" "pipeline_tls" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "pipeline_tls" {
  private_key_pem       = tls_private_key.pipeline_tls.private_key_pem
  validity_period_hours = 87600
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth", "client_auth"]

  subject {
    common_name = "${local.resource_name}-pipeline-tls"
  }
}

resource "tls_private_key" "server_tls" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "server_tls" {
  private_key_pem       = tls_private_key.server_tls.private_key_pem
  validity_period_hours = 87600
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth"]

  subject {
    common_name = "${local.resource_name}-server-tls"
  }
}

# Creates the Kubernetes prerequisites the pipeline group's tlsConfigurations
# and akv-mtls-config need, once the "monitoring" namespace (created by the
# pipeline extension) and the SSE extension both exist. Reuses the same SSH
# connection as the bootstrap VM provisioner.
resource "null_resource" "cluster_secrets" {
  connection {
    type     = "ssh"
    host     = azurerm_public_ip.this.ip_address
    user     = local.vm_admin_username
    password = local.vm_admin_password
  }

  provisioner "file" {
    content     = tls_self_signed_cert.client_ca.cert_pem
    destination = "${local.vm_working_dir}/client-ca.crt"
  }

  provisioner "file" {
    content     = tls_self_signed_cert.pipeline_tls.cert_pem
    destination = "${local.vm_working_dir}/pipeline-tls.crt"
  }

  provisioner "file" {
    content     = tls_private_key.pipeline_tls.private_key_pem
    destination = "${local.vm_working_dir}/pipeline-tls.key"
  }

  provisioner "file" {
    content     = tls_self_signed_cert.server_tls.cert_pem
    destination = "${local.vm_working_dir}/server-tls.crt"
  }

  provisioner "file" {
    content     = tls_private_key.server_tls.private_key_pem
    destination = "${local.vm_working_dir}/server-tls.key"
  }

  provisioner "file" {
    content = templatefile("${path.module}/scripts/akvsync.yaml.tftpl", {
      namespace            = local.custom_location_namespace
      service_account_name = local.sse_service_account
      client_id            = azurerm_user_assigned_identity.sse.client_id
      tenant_id            = data.azurerm_client_config.current.tenant_id
      keyvault_name        = azurerm_key_vault.this.name
      client_ca_secret     = azurerm_key_vault_secret.akv_client_ca.name
      tls_secret           = azurerm_key_vault_secret.akv_tls_cert.name
    })
    destination = "${local.vm_working_dir}/akvsync.yaml"
  }

  provisioner "remote-exec" {
    inline = [
      "export KUBECONFIG=${local.vm_working_dir}/kind-config",
      "export PATH=\"$HOME/go/bin:$PATH\"",
      # The cert-manager extension's default ClusterIssuers
      # (arc-amp-root-ca-cluster-issuer / arc-amp-client-root-ca-cluster-issuer)
      # reference "*-current"-suffixed CA secrets that nothing ever creates
      # automatically, leaving them permanently stuck (`ErrGetKeyPair: secrets
      # "arc-amp-root-ca-current" not found`), which in turn leaves the
      # pipeline's own Certificate stuck "Issuing" forever and the
      # pipelineGroups ARM resource stuck at provisioningState "Creating"
      # (retrying, but never succeeding, however long the timeout is). Fix by
      # aliasing the actual issued CA secrets to the "-current" names the
      # issuers expect.
      "kubectl wait --for=condition=Ready certificate/arc-amp-root-ca -n cert-manager --timeout=180s",
      "kubectl wait --for=condition=Ready certificate/arc-amp-client-root-ca -n cert-manager --timeout=180s",
      "for pair in 'arc-amp-root-ca arc-amp-root-ca-current' 'arc-amp-client-root-ca arc-amp-client-root-ca-current'; do set -- $pair; kubectl get secret -n cert-manager \"$1\" -o json | python3 -c \"import json,sys; d=json.load(sys.stdin); d['metadata']={'name':'$2','namespace':'cert-manager'}; print(json.dumps(d))\" | kubectl apply -f -; done",
      "kubectl create namespace ${local.custom_location_namespace} --dry-run=client -o yaml | kubectl apply -f -",
      "kubectl create secret generic client-ca-bundle -n ${local.custom_location_namespace} --from-file=ca.crt=${local.vm_working_dir}/client-ca.crt --dry-run=client -o yaml | kubectl apply -f -",
      "kubectl create secret tls pipeline-tls-cert -n ${local.custom_location_namespace} --cert=${local.vm_working_dir}/pipeline-tls.crt --key=${local.vm_working_dir}/pipeline-tls.key --dry-run=client -o yaml | kubectl apply -f -",
      "kubectl create secret tls server-tls-cert -n ${local.custom_location_namespace} --cert=${local.vm_working_dir}/server-tls.crt --key=${local.vm_working_dir}/server-tls.key --dry-run=client -o yaml | kubectl apply -f -",
      "kubectl apply -f ${local.vm_working_dir}/akvsync.yaml",
    ]
  }

  depends_on = [
    azurerm_arc_kubernetes_cluster_extension.this,
    azurerm_arc_kubernetes_cluster_extension.secret_store,
    azurerm_key_vault_secret.akv_client_ca,
    azurerm_key_vault_secret.akv_tls_cert,
    azurerm_federated_identity_credential.sse,
  ]
}

# Enable the OIDC issuer + workload identity on the connected cluster (folded
# into the azapi_resource.this body above). The running Arc agent reconciles
# this and provisions the issuer URL / JWKS.

# Federate the SSE user-assigned identity to the k8s service account that the
# SecretSync/SecretProviderClass run as, via the cluster's OIDC issuer.
resource "azurerm_federated_identity_credential" "sse" {
  name                      = "fic-${local.resource_name}-sse"
  user_assigned_identity_id = azurerm_user_assigned_identity.sse.id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = azapi_resource.this.output.properties.oidcIssuerProfile.issuerUrl
  subject                   = "system:serviceaccount:${local.custom_location_namespace}:${local.sse_service_account}"
}

# Azure Key Vault Secret Store extension (syncs KV -> k8s secrets offline).
resource "azurerm_arc_kubernetes_cluster_extension" "secret_store" {
  name           = "ssestore"
  cluster_id     = azapi_resource.this.id
  extension_type = "microsoft.azure.secretstore"

  identity {
    type = "SystemAssigned"
  }

  depends_on = [azurerm_arc_kubernetes_cluster_extension.cert_manager]
}

resource "azurerm_log_analytics_workspace" "this" {
  name                       = substr(replace("law-${local.resource_name}", "_", "-"), 0, 63)
  location                   = var.location
  resource_group_name        = azurerm_resource_group.this.name
  sku                        = "PerGB2018"
  retention_in_days          = 30
  daily_quota_gb             = -1
  internet_ingestion_enabled = true
  internet_query_enabled     = true

  tags = local.tags
}

resource "azapi_resource" "custom_tables" {
  for_each = {
    for key, definition in local.dcr_definitions : key => definition
    if definition.table_name != null
  }

  type      = "Microsoft.OperationalInsights/workspaces/tables@2022-10-01"
  parent_id = azurerm_log_analytics_workspace.this.id
  name      = each.value.table_name

  body = {
    properties = {
      plan                 = "Analytics"
      retentionInDays      = 30
      totalRetentionInDays = 30
      schema = {
        name = each.value.table_name
        columns = [
          for column in each.value.columns : {
            name = column.name
            type = column.table_type
          }
        ]
      }
    }
  }

  schema_validation_enabled = false
  response_export_values    = ["*"]
}

resource "azurerm_monitor_data_collection_endpoint" "this" {
  name                = substr(replace("dce-${local.resource_name}", "_", "-"), 0, 63)
  resource_group_name = azurerm_resource_group.this.name
  location            = var.location
  description         = "Logs ingestion endpoint for ${local.resource_name}"

  lifecycle {
    create_before_destroy = true
  }

  tags = local.tags
}

resource "azapi_resource" "exporters" {
  for_each = local.dcr_definitions

  type      = "Microsoft.Insights/dataCollectionRules@2024-03-11"
  parent_id = azurerm_resource_group.this.id
  name      = each.value.name
  location  = var.location

  body = {
    properties = {
      dataCollectionEndpointId = azurerm_monitor_data_collection_endpoint.this.id
      description              = "Data collection rule for ${each.key}"
      destinations = {
        logAnalytics = [
          {
            workspaceResourceId = azurerm_log_analytics_workspace.this.id
            name                = "logAnalyticsDestination"
          }
        ]
      }
      dataFlows = [
        merge(
          {
            streams      = [each.value.stream_name]
            destinations = ["logAnalyticsDestination"]
          },
          endswith(each.value.stream_name, "-FullyFormed") ? {
            outputStream = replace(each.value.stream_name, "-FullyFormed", "")
          } : {}
        )
      ]
      streamDeclarations = each.value.table_name == null ? {} : {
        (each.value.stream_name) = {
          columns = [
            for column in each.value.columns : {
              name = column.name
              type = column.dcr_type
            }
          ]
        }
      }
    }
  }

  tags = local.tags

  schema_validation_enabled = false
  response_export_values = {
    immutable_id = "properties.immutableId"
  }

  depends_on = [azapi_resource.custom_tables]
}

resource "azurerm_extended_location_custom_location" "this" {
  name                  = "cl-${local.resource_name}"
  resource_group_name   = azurerm_resource_group.this.name
  location              = var.location
  namespace             = local.custom_location_namespace
  cluster_extension_ids = [azurerm_arc_kubernetes_cluster_extension.this.id]
  host_resource_id      = azapi_resource.this.id
  display_name          = title(replace(local.resource_name, "-", " "))
}

resource "azapi_resource" "pipeline_group" {
  type      = "Microsoft.Monitor/pipelineGroups@2026-04-01"
  parent_id = azurerm_resource_group.this.id
  name      = local.resource_name
  location  = var.location

  timeouts {
    create = "2h"
    update = "2h"
    delete = "1h"
  }

  depends_on = [null_resource.cluster_secrets]

  body = {
    extendedLocation = {
      name = azurerm_extended_location_custom_location.this.id
      type = "CustomLocation"
    }
    properties = {
      executionPlacement = {
        # constraints = [
        #   {
        #     capability = "gpu-enabled"
        #     operator   = "Exists"
        #   },
        #   {
        #     capability = "node-type"
        #     operator   = "In"
        #     values     = ["high-cpu", "dedicated"]
        #   },
        # ]
        distribution = {
          maxInstancesPerHost = 1
        }
      }
      exporters = [
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["custom_table"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "body", to = "Body" },
                  { from = "severity_text", to = "SeverityText" },
                  { from = "time_unix_nano", to = "TimeGenerated" },
                ]
              }
              stream = "Custom-MyTableRawData_CL"
            }
            persistence = {
              maxStorageUsage = 100
              retentionPeriod = 10
            }
          }
          name = "custom-table-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["otlp_custom_table"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "attributes.FooColumn", to = "FooColumn" },
                  { from = "body", to = "Body" },
                  { from = "time_unix_nano", to = "TimeGenerated" },
                ]
                resourceMap = [
                  { from = "ResourceColumn", to = "ResourceColumnUpd" },
                ]
                scopeMap = [
                  { from = "ScopeColumn", to = "ScopeColumnUpd" },
                ]
              }
              stream = "Custom-OTLPTable_CL"
            }
          }
          name = "otlp-custom-table-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["custom_cef_table"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "attributes.TimeGenerated", to = "TimeGenerated" },
                  { from = "attributes.DeviceVendor", to = "DeviceVendor" },
                  { from = "attributes.FooColumn", to = "FooColumn" },
                ]
              }
              stream = "Custom-CommonSecurityLogTable_CL"
            }
          }
          name = "custom-cef-table-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["custom_syslog_table"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "attributes.TimeGenerated", to = "TimeGenerated" },
                  { from = "attributes.Facility", to = "Facility" },
                  { from = "attributes.FooColumn", to = "FooColumn" },
                ]
              }
              stream = "Custom-SyslogTable_CL"
            }
          }
          name = "custom-syslog-table-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["secure_production"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "severity_text", to = "SeverityText" },
                  { from = "body", to = "Body" },
                  { from = "time_unix_nano", to = "TimeGenerated" },
                  { from = "resource.service.name", to = "ServiceName" },
                  { from = "SecurityLevel", to = "SecurityLevel" },
                  { from = "CertificateSource", to = "CertificateSource" },
                ]
              }
              stream = "Custom-SecureProductionLogs_CL"
            }
          }
          name = "secure-production-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
      ]
      processors = [
        {
          batch = {
            timeout   = 300000
            batchSize = 8192
          }
          name = "batch-processor1"
          type = "Batch"
        },
        {
          name = "transform-language1"
          transformLanguage = {
            transformStatement = "source | extend FooColumn = 'bar'"
          }
          type = "TransformLanguage"
        },
        {
          name = "microsoft-cef-transform1"
          type = "MicrosoftCommonSecurityLog"
        },
        {
          name = "cef-additional-transform1"
          transformLanguage = {
            transformStatement = "source | where DeviceVendor == 'myVendor' | extend FooColumn = 'bar'"
          }
          type = "TransformLanguage"
        },
        {
          name = "microsoft-syslog-transform1"
          type = "MicrosoftSyslog"
        },
        {
          name = "syslog-additional-transform1"
          transformLanguage = {
            transformStatement = "source | where Facility == 'daemon'"
          }
          type = "TransformLanguage"
        },
      ]
      receivers = [
        {
          name = "syslog-receiver-udp"
          syslog = {
            allowSkipPriHeader = false
            allowedFormats = [
              "syslogRfc3164",
              "syslogRfc5424",
              "cefRfc3164",
              "cefRfc5424",
              "rawCef",
            ]
            endpoint          = "0.0.0.0:514"
            transportProtocol = "udp"
          }
          type = "Syslog"
        },
        {
          name = "otlp-receiver-mtls"
          otlp = {
            endpoint = "0.0.0.0:4317"
          }
          tlsConfiguration = "byoc-mtls-config"
          type             = "OTLP"
        },
        {
          name = "otlp-receiver-server-tls"
          otlp = {
            endpoint = "0.0.0.0:4318"
          }
          tlsConfiguration = "server-only-tls-config"
          type             = "OTLP"
        },
        {
          name = "otlp-receiver-no-tls"
          otlp = {
            endpoint = "0.0.0.0:4319"
          }
          tlsConfiguration = "dev-disabled-tls"
          type             = "OTLP"
        },
        {
          name = "otlp-receiver-akv"
          otlp = {
            endpoint = "0.0.0.0:4320"
          }
          tlsConfiguration = "akv-mtls-config"
          type             = "OTLP"
        },
      ]
      # maxInstancesPerHost = 1 (in executionPlacement.distribution above)
      # enforces one replica per node via pod anti-affinity. This test
      # cluster is a single-node kind cluster, so replicas beyond 1 can never
      # schedule and stay Pending forever (documented common issue, fix is to
      # reduce replicas to the number of eligible nodes):
      # https://github.com/MicrosoftDocs/azure-monitor-docs/blob/main/articles/azure-monitor/data-collection/pipeline-pod-placement.md#common-issues
      replicas = 1
      service = {
        persistence = {
          persistentVolumeName = "my-pv"
        }
        pipelines = [
          {
            exporters  = ["custom-table-exporter"]
            name       = "SyslogRawPipeline"
            processors = ["batch-processor1"]
            receivers  = ["syslog-receiver-udp"]
            type       = "Logs"
          },
          {
            exporters  = ["custom-cef-table-exporter"]
            name       = "SyslogCEFStandardPipeline"
            processors = ["microsoft-cef-transform1"]
            receivers  = ["syslog-receiver-udp"]
            type       = "Logs"
          },
          {
            exporters  = ["custom-syslog-table-exporter"]
            name       = "SyslogStandardPipeline"
            processors = ["microsoft-syslog-transform1", "syslog-additional-transform1"]
            receivers  = ["syslog-receiver-udp"]
            type       = "Logs"
          },
          {
            exporters  = ["otlp-custom-table-exporter"]
            name       = "OTLPWithTransformPipeline"
            processors = ["transform-language1"]
            receivers  = ["otlp-receiver-mtls"]
            type       = "Logs"
          },
          {
            exporters  = ["secure-production-exporter"]
            name       = "OTLPServerTLSPipeline"
            processors = ["batch-processor1"]
            receivers  = ["otlp-receiver-server-tls"]
            type       = "Logs"
          },
          {
            exporters  = ["otlp-custom-table-exporter"]
            name       = "OTLPNoTLSPipeline"
            processors = ["batch-processor1"]
            receivers  = ["otlp-receiver-no-tls"]
            type       = "Logs"
          },
          {
            exporters  = ["secure-production-exporter"]
            name       = "OTLPAkvPipeline"
            processors = ["batch-processor1"]
            receivers  = ["otlp-receiver-akv"]
            type       = "Logs"
          },
        ]
      }
      tlsConfigurations = [
        {
          clientCa = {
            location    = "client-ca-bundle"
            subLocation = "ca.crt"
            type        = "kubernetesSecret"
          }
          mode = "mutualTls"
          name = "byoc-mtls-config"
          tlsCertificate = {
            certificate = {
              location    = "pipeline-tls-cert"
              subLocation = "tls.crt"
              type        = "kubernetesSecret"
            }
            privateKey = {
              location    = "pipeline-tls-cert"
              subLocation = "tls.key"
              type        = "kubernetesSecret"
            }
          }
        },
        {
          mode = "serverOnly"
          name = "server-only-tls-config"
          tlsCertificate = {
            certificate = {
              location    = "server-tls-cert"
              subLocation = "tls.crt"
              type        = "kubernetesSecret"
            }
            privateKey = {
              location    = "server-tls-cert"
              subLocation = "tls.key"
              type        = "kubernetesSecret"
            }
          }
        },
        {
          mode = "disabled"
          name = "dev-disabled-tls"
        },
        {
          clientCa = {
            location    = "akv-synced-client-ca"
            subLocation = "ca.pem"
            type        = "kubernetesSecret"
          }
          mode = "mutualTls"
          name = "akv-mtls-config"
          tlsCertificate = {
            certificate = {
              location    = "akv-synced-tls-cert"
              subLocation = "tls.pem"
              type        = "kubernetesSecret"
            }
            privateKey = {
              location    = "akv-synced-tls-cert"
              subLocation = "tls.pem"
              type        = "kubernetesSecret"
            }
          }
        },
      ]
    }
    tags = local.tags
  }

  schema_validation_enabled = false
  ignore_casing             = false
  ignore_missing_property   = false
}