variable "resource_group_name" {
  description = "Resource group to create for the lab."
  type        = string
  default     = "rg-sqlmi-postgres-linked-server"
}

variable "region" {
  description = "Azure region to deploy into."
  type        = string
  default     = "centralus"
}

variable "size" {
  description = "Gateway VM size tier (Small/Medium/Large)."
  type        = string
  default     = "Small"
  validation {
    condition     = contains(["Small", "Medium", "Large"], var.size)
    error_message = "size must be Small, Medium, or Large."
  }
}

variable "mi_vcores" {
  description = "vCores for the General Purpose (Gen5) SQL Managed Instance."
  type        = number
  default     = 4
  validation {
    condition     = contains([4, 8, 16, 24, 32], var.mi_vcores)
    error_message = "mi_vcores must be one of 4, 8, 16, 24, 32."
  }
}

variable "pg_version" {
  description = "Azure Database for PostgreSQL Flexible Server major version."
  type        = string
  default     = "16"
  validation {
    condition     = contains(["14", "15", "16", "17"], var.pg_version)
    error_message = "pg_version must be one of 14, 15, 16, 17."
  }
}

variable "gateway_edition" {
  description = "SQL Server edition on the gateway VM (SQL Server 2022 image). The Ninja team article used Standard."
  type        = string
  default     = "standard"
  validation {
    condition     = contains(["developer", "standard"], var.gateway_edition)
    error_message = "gateway_edition must be 'developer' or 'standard'."
  }
}

variable "configure_in_guest" {
  description = "Wire the workaround end to end: install psqlODBC, create the DSN, both linked servers, sample PostgreSQL data, gateway views and MI synonyms. When false, only the Azure footprint is deployed."
  type        = bool
  default     = true
}

variable "name_prefix" {
  description = "Short prefix for resource names (lowercase letters/numbers)."
  type        = string
  default     = "milab"
  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,11}$", var.name_prefix))
    error_message = "name_prefix must be 2-12 lowercase letters/digits, starting with a letter."
  }
}

variable "admin_username" {
  description = "Local administrator username for the gateway VM."
  type        = string
  default     = "labadmin"
}

variable "vm_size_override" {
  description = "Exact VM SKU for the gateway, overriding the Small/Medium/Large tier. Empty = use the tier."
  type        = string
  default     = ""
}

variable "encryption_at_host" {
  description = "Enable encryption at host on the gateway VM. Requires the Microsoft.Compute/EncryptionAtHost subscription feature."
  type        = bool
  default     = false
}

variable "bastion_sku" {
  type        = string
  default     = "Standard"
  description = "Bastion SKU. Standard enables native-client tunneling; Basic is browser-only."
  validation {
    condition     = contains(["Basic", "Standard", "Premium"], var.bastion_sku)
    error_message = "bastion_sku must be Basic, Standard or Premium."
  }
}

