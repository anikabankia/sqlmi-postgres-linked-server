###############################################################################
# SQL MI -> PostgreSQL via a SQL Server gateway VM (heterogeneous linked server workaround)
#
# Azure SQL Managed Instance only supports linked servers to SQL Server / SQL MI.
# Native PostgreSQL linked servers on MI are a confirmed, permanent product gap,
# so this lab builds the documented workaround ("Using heterogeneous linked
# servers from Azure SQL MI", Modernization Best Practices blog):
#
#   SQL MI ──linked server (MSOLEDBSQL)──▶ SQL Server VM "gateway"
#          ──linked server (MSDASQL + psqlODBC System DSN)──▶ PostgreSQL Flexible
#
# Everything lives in one VNet, which is what the article requires: the gateway
# VM must sit in a subnet of the MI's VNet (or a peered one).
#
#   10.70.0.0/24  mi       delegated to Microsoft.Sql/managedInstances (+NSG, RT)
#   10.70.1.0/24  gateway  SQL Server 2022 VM, NAT gateway for the driver download
#   10.70.2.0/24  pg       delegated to Microsoft.DBforPostgreSQL/flexibleServers
#   10.70.3.0/26  AzureBastionSubnet
#
# VNet, Bastion and the VM are Azure Verified Modules (same pinned versions as
# sql-alwayson). SQL MI and PostgreSQL Flexible Server are native azurerm
# resources: their shapes here are small and stable, and the MI subnet's
# NSG/route-table ownership (Azure injects rules into both) is easier to reason
# about without another module layer. In-guest wiring is in in_guest.tf.
###############################################################################

terraform {
  required_version = ">= 1.5.0"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 3.110, < 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.5"
    }
  }
}

provider "azurerm" {
  features {
    resource_group {
      # Azure creates resources Terraform does not manage (the Bastion subnet NSG,
      # MI's virtual cluster). Without this, destroy refuses to delete the RG and
      # the lab keeps billing.
      prevent_deletion_if_contains_resources = false
    }
  }
  storage_use_azuread = true
}

locals {
  vm_sizes = {
    Small  = "Standard_E2s_v5"
    Medium = "Standard_E4s_v5"
    Large  = "Standard_E8s_v5"
  }
  vm_size = var.vm_size_override != "" ? var.vm_size_override : local.vm_sizes[var.size]

  gateway_sku = { developer = "sqldev-gen2", standard = "standard-gen2" }[var.gateway_edition]

  suffix = random_string.suffix.result

  gateway_ip   = "10.70.1.10"
  pg_admin     = "pgadmin"
  sql_admin    = "sqladmin" # SQL-auth sysadmin on the gateway (created by the SQL IaaS extension)
  link_login   = "mi_link"  # least-privilege login MI uses for the hop into the gateway
  pg_database  = "labdb"
  odbc_dsn     = "PGLAB"
  gw_link_name = "PG_LAB"    # gateway -> PostgreSQL linked server
  mi_link_name = "PGGATEWAY" # MI -> gateway linked server
  gw_database  = "PgGateway" # holds the pg.* views on the gateway
  mi_database  = "LinkedServerDemo"

  tags = {
    Scenario = "sqlmi-postgres-linked-server"
  }
}

resource "random_string" "suffix" {
  length  = 5
  upper   = false
  special = false
}

# One generated password for every credential in the lab (VM admin,
# PostgreSQL admin, gateway SQL logins). The minimums guarantee it satisfies
# MI's and PostgreSQL's complexity rules. No ';' or quote characters, so it is
# safe inside ODBC/OLE DB connection strings and T-SQL literals.
resource "random_password" "admin" {
  length           = 24
  special          = true
  override_special = "!#%*-_"
  min_upper        = 2
  min_lower        = 2
  min_numeric      = 2
  min_special      = 2
}

resource "azurerm_resource_group" "lab" {
  name     = var.resource_group_name
  location = var.region
  tags     = local.tags
}

# --- Network -----------------------------------------------------------------

# MI subnet NSG + route table. Both must exist and be associated before the MI
# is created; Azure then injects its required rules/routes via a network intent
# policy. Terraform must not fight those, hence the ignore_changes.
resource "azurerm_network_security_group" "mi" {
  name                = "${var.name_prefix}-mi-nsg"
  resource_group_name = azurerm_resource_group.lab.name
  location            = azurerm_resource_group.lab.location
  tags                = local.tags

  lifecycle {
    ignore_changes = [security_rule]
  }
}

resource "azurerm_route_table" "mi" {
  name                = "${var.name_prefix}-mi-rt"
  resource_group_name = azurerm_resource_group.lab.name
  location            = azurerm_resource_group.lab.location
  tags                = local.tags

  lifecycle {
    ignore_changes = [route]
  }
}

resource "azurerm_network_security_group" "gateway" {
  name                = "${var.name_prefix}-gw-nsg"
  resource_group_name = azurerm_resource_group.lab.name
  location            = azurerm_resource_group.lab.location
  tags                = local.tags

  # RDP only from inside the VNet (via Bastion). TDS from MI arrives on 1433 and
  # is covered by the default AllowVnetInBound rule; stated explicitly here so
  # the dependency the workaround has on it is visible.
  security_rule {
    name                       = "Allow-RDP-VNet"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "3389"
    source_address_prefix      = "VirtualNetwork"
    destination_address_prefix = "VirtualNetwork"
  }

  security_rule {
    name                       = "Allow-TDS-from-MI"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "1433"
    source_address_prefix      = "10.70.0.0/24"
    destination_address_prefix = "*"
  }
}

# Outbound internet for the gateway subnet only: VMs get no default outbound
# access and the in-guest setup downloads the psqlODBC MSI.
resource "azurerm_public_ip" "nat" {
  name                = "${var.name_prefix}-nat-pip"
  resource_group_name = azurerm_resource_group.lab.name
  location            = azurerm_resource_group.lab.location
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.tags
  lifecycle {
    ignore_changes = [ip_tags]
  }
}

resource "azurerm_nat_gateway" "lab" {
  name                = "${var.name_prefix}-nat"
  resource_group_name = azurerm_resource_group.lab.name
  location            = azurerm_resource_group.lab.location
  sku_name            = "Standard"
  tags                = local.tags
}

resource "azurerm_nat_gateway_public_ip_association" "lab" {
  nat_gateway_id       = azurerm_nat_gateway.lab.id
  public_ip_address_id = azurerm_public_ip.nat.id
}

# AVM: virtual network + all four subnets.
module "vnet" {
  source  = "Azure/avm-res-network-virtualnetwork/azurerm"
  version = "0.9.2"

  name                = "${var.name_prefix}-vnet"
  location            = azurerm_resource_group.lab.location
  resource_group_name = azurerm_resource_group.lab.name
  address_space       = ["10.70.0.0/16"]
  tags                = local.tags

  subnets = {
    mi = {
      name                   = "mi-subnet"
      address_prefixes       = ["10.70.0.0/24"]
      network_security_group = { id = azurerm_network_security_group.mi.id }
      route_table            = { id = azurerm_route_table.mi.id }
      delegation = [{
        name               = "managedinstance"
        service_delegation = { name = "Microsoft.Sql/managedInstances" }
      }]
    }
    gateway = {
      name                   = "gateway-subnet"
      address_prefixes       = ["10.70.1.0/24"]
      network_security_group = { id = azurerm_network_security_group.gateway.id }
      nat_gateway            = { id = azurerm_nat_gateway.lab.id }
    }
    pg = {
      name             = "pg-subnet"
      address_prefixes = ["10.70.2.0/24"]
      # PostgreSQL Flexible Server adds this endpoint itself; declare it so
      # Terraform doesn't strip it on the next apply.
      service_endpoints = ["Microsoft.Storage"]
      delegation = [{
        name               = "postgres"
        service_delegation = { name = "Microsoft.DBforPostgreSQL/flexibleServers" }
      }]
    }
    bastion = {
      name             = "AzureBastionSubnet"
      address_prefixes = ["10.70.3.0/26"]
    }
  }

  depends_on = [azurerm_nat_gateway_public_ip_association.lab]
}

resource "azurerm_public_ip" "bastion" {
  name                = "${var.name_prefix}-bastion-pip"
  resource_group_name = azurerm_resource_group.lab.name
  location            = azurerm_resource_group.lab.location
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.tags
  lifecycle {
    ignore_changes = [ip_tags]
  }
}

# AVM: Bastion. The gateway VM has no public IP; MI and PostgreSQL are private.
module "bastion" {
  source  = "Azure/avm-res-network-bastionhost/azurerm"
  version = "0.9.0"

  name              = "${var.name_prefix}-bastion"
  location          = azurerm_resource_group.lab.location
  parent_id         = azurerm_resource_group.lab.id
  tags              = local.tags
  sku               = var.bastion_sku
  tunneling_enabled = var.bastion_sku != "Basic"
  zones             = []

  ip_configuration = {
    name                 = "configuration"
    subnet_id            = module.vnet.subnets["bastion"].resource_id
    create_public_ip     = false
    public_ip_address_id = azurerm_public_ip.bastion.id
  }
}

# --- Azure Database for PostgreSQL Flexible Server (VNet-integrated) --------
resource "azurerm_private_dns_zone" "pg" {
  name                = "${var.name_prefix}${local.suffix}.private.postgres.database.azure.com"
  resource_group_name = azurerm_resource_group.lab.name
  tags                = local.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "pg" {
  name                  = "${var.name_prefix}-pg-dns-link"
  resource_group_name   = azurerm_resource_group.lab.name
  private_dns_zone_name = azurerm_private_dns_zone.pg.name
  virtual_network_id    = module.vnet.resource_id
  tags                  = local.tags
}

resource "azurerm_postgresql_flexible_server" "lab" {
  name                          = "${var.name_prefix}-pg-${local.suffix}"
  resource_group_name           = azurerm_resource_group.lab.name
  location                      = azurerm_resource_group.lab.location
  version                       = var.pg_version
  delegated_subnet_id           = module.vnet.subnets["pg"].resource_id
  private_dns_zone_id           = azurerm_private_dns_zone.pg.id
  public_network_access_enabled = false
  administrator_login           = local.pg_admin
  administrator_password        = random_password.admin.result
  sku_name                      = "B_Standard_B1ms"
  storage_mb                    = 32768
  tags                          = local.tags

  # Azure picks a zone when none is given; don't churn on it afterwards.
  lifecycle {
    ignore_changes = [zone]
  }

  depends_on = [azurerm_private_dns_zone_virtual_network_link.pg]
}

resource "azurerm_postgresql_flexible_server_database" "lab" {
  name      = local.pg_database
  server_id = azurerm_postgresql_flexible_server.lab.id
  charset   = "UTF8"
  collation = "en_US.utf8"
}

# --- Azure SQL Managed Instance ----------------------------------------------
# Entra-only authentication. Many tenants enforce it with a deny policy
# (common in enterprise tenants), and it is the recommended posture anyway. The Entra
# admin is a user-assigned managed identity attached to the gateway VM, so the
# in-guest scripts authenticate to MI with a token instead of a password.
# This does not affect the linked server hops: MI -> gateway and gateway ->
# PostgreSQL use SQL logins defined on those *targets*.
data "azurerm_client_config" "current" {}

resource "azurerm_user_assigned_identity" "gateway" {
  name                = "${var.name_prefix}-gw-id"
  resource_group_name = azurerm_resource_group.lab.name
  location            = azurerm_resource_group.lab.location
  tags                = local.tags
}

resource "azurerm_mssql_managed_instance" "lab" {
  name                 = "${var.name_prefix}-mi-${local.suffix}"
  resource_group_name  = azurerm_resource_group.lab.name
  location             = azurerm_resource_group.lab.location
  license_type         = "LicenseIncluded"
  sku_name             = "GP_Gen5"
  vcores               = var.mi_vcores
  storage_size_in_gb   = 32
  storage_account_type = "LRS" # lab: no geo-redundant backup storage
  subnet_id            = module.vnet.subnets["mi"].resource_id
  minimum_tls_version  = "1.2"
  tags                 = local.tags

  azure_active_directory_administrator {
    login_username                      = azurerm_user_assigned_identity.gateway.name
    object_id                           = azurerm_user_assigned_identity.gateway.client_id # apps are identified by client ID
    tenant_id                           = data.azurerm_client_config.current.tenant_id
    principal_type                      = "Application"
    azuread_authentication_only_enabled = true
  }

  # azurerm updates PUT the whole instance and try to disable Entra-only auth
  # first when this block diffs, which Entra-only deny policies reject. Never
  # let Terraform touch it after create.
  lifecycle {
    ignore_changes = [azure_active_directory_administrator]
  }

  timeouts {
    create = "6h"
    delete = "6h"
  }
}

# --- Gateway VM: SQL Server 2022 on Windows Server 2022 (AVM) ----------------
module "gateway" {
  source  = "Azure/avm-res-compute-virtualmachine/azurerm"
  version = "0.21.0"

  name                       = "${var.name_prefix}-gw"
  resource_group_name        = azurerm_resource_group.lab.name
  location                   = azurerm_resource_group.lab.location
  zone                       = null
  os_type                    = "Windows"
  sku_size                   = local.vm_size
  encryption_at_host_enabled = var.encryption_at_host
  tags                       = local.tags

  managed_identities = {
    user_assigned_resource_ids = toset([azurerm_user_assigned_identity.gateway.id])
  }

  account_credentials = {
    admin_credentials = {
      username                           = var.admin_username
      password                           = random_password.admin.result
      generate_admin_password_or_ssh_key = false
    }
    password_authentication_disabled = true # module contract for Windows
  }

  source_image_reference = {
    publisher = "MicrosoftSQLServer"
    offer     = "SQL2022-WS2022"
    sku       = local.gateway_sku
    version   = "latest"
  }

  os_disk = {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
  }

  network_interfaces = {
    primary = {
      name = "${var.name_prefix}-gw-nic"
      ip_configurations = {
        primary = {
          name                          = "ipconfig"
          private_ip_subnet_resource_id = module.vnet.subnets["gateway"].resource_id
          private_ip_address_allocation = "Static"
          private_ip_address            = local.gateway_ip
        }
      }
    }
  }
}

# SQL IaaS Agent registration. PRIVATE connectivity turns on TCP/1433, mixed-mode
# auth and the Windows firewall rule, and creates a SQL-auth sysadmin - exactly
# what both hops need, without hand-editing the registry in-guest.
resource "azurerm_mssql_virtual_machine" "gateway" {
  virtual_machine_id               = module.gateway.resource_id
  sql_license_type                 = "PAYG"
  sql_connectivity_type            = "PRIVATE"
  sql_connectivity_port            = 1433
  sql_connectivity_update_username = local.sql_admin
  sql_connectivity_update_password = random_password.admin.result
  tags                             = local.tags
}
