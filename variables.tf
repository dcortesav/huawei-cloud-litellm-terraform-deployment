# ==============================================================================
# Required variables - fill them in terraform.tfvars
# ==============================================================================

variable "ecs_password" {
  description = "Password used to log in to the ECS (root user). 8-26 characters, at least 3 of: uppercase, lowercase, digits, special characters."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition = (
      length(var.ecs_password) >= 8 &&
      length(var.ecs_password) <= 26 &&
      (
        (can(regex("[A-Z]", var.ecs_password)) ? 1 : 0) +
        (can(regex("[a-z]", var.ecs_password)) ? 1 : 0) +
        (can(regex("[0-9]", var.ecs_password)) ? 1 : 0) +
        (can(regex("[^A-Za-z0-9]", var.ecs_password)) ? 1 : 0)
      ) >= 3
    )
    error_message = "The ECS password must be 8-26 characters long and contain at least 3 of: uppercase letters, lowercase letters, digits, special characters."
  }
}

variable "maas_api_key" {
  description = "Huawei Cloud MaaS API key. Injected as the MAAS_API_KEY environment variable of the liteLLM service on the ECS; the models defined in config.yaml authenticate against MaaS with it."
  type        = string
  sensitive   = true
  nullable    = false
}

variable "litellm_master_key" {
  description = "LiteLLM master key (LITELLM_MASTER_KEY environment variable). Used for the admin API authentication (bearer token) and break-glass access - not for the Admin UI login. Must start with 'sk-' and be at most 24 characters."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = (
      length(regexall("^sk-.{1,21}$", var.litellm_master_key)) > 0 &&
      length(var.litellm_master_key) <= 24
    )
    error_message = "The LiteLLM master key must start with 'sk-' and be at most 24 characters in total."
  }
}

variable "litellm_ui_username" {
  description = "Username for the LiteLLM Admin UI login (distinct from the default 'admin')."
  type        = string
  default     = "litellm-admin"
  nullable    = false

  validation {
    condition     = can(regex("^[A-Za-z0-9._@-]{3,64}$", var.litellm_ui_username))
    error_message = "The UI username must be 3-64 characters: letters, digits, dot, underscore, @ or hyphen."
  }
}

variable "litellm_ui_password" {
  description = "Password for the LiteLLM Admin UI login. Must differ from the master key. 12-128 chars, at least 3 of: uppercase, lowercase, digits, special characters. No double-quote or newline."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition = (
      length(var.litellm_ui_password) >= 12 &&
      length(var.litellm_ui_password) <= 128 &&
      can(regex("^[^\"\\n\\r]+$", var.litellm_ui_password)) &&
      (
        (can(regex("[A-Z]", var.litellm_ui_password)) ? 1 : 0) +
        (can(regex("[a-z]", var.litellm_ui_password)) ? 1 : 0) +
        (can(regex("[0-9]", var.litellm_ui_password)) ? 1 : 0) +
        (can(regex("[^A-Za-z0-9]", var.litellm_ui_password)) ? 1 : 0)
      ) >= 3
    )
    error_message = "The UI password must be 12-128 characters, contain at least 3 of uppercase/lowercase/digit/special, and have no double-quote or newline."
  }
}

variable "allowed_source_ip" {
  description = "Single source IP (or /32 CIDR) of the machine that starts the communication. Only this IP is allowed to SSH the ECS. Example: 203.0.113.10/32."
  type        = string
  nullable    = false

  validation {
    condition     = can(cidrhost(var.allowed_source_ip, 0)) || can(cidrhost("${var.allowed_source_ip}/32", 0))
    error_message = "Must be a valid IPv4 address or CIDR, e.g. 203.0.113.10 or 203.0.113.10/32."
  }
}

# ==============================================================================
# Optional variables (sensible defaults)
# ==============================================================================

variable "ecs_flavor" {
  description = "ECS flavor. Default: s7n.xlarge.2 (4 vCPUs, 8 GiB)."
  type        = string
  default     = "s7n.xlarge.2"
  nullable    = false
}

variable "system_disk_size" {
  description = "EVS system disk size of the ECS, in GB."
  type        = number
  default     = 60
  nullable    = false

  validation {
    condition     = var.system_disk_size >= 40 && var.system_disk_size <= 1024
    error_message = "The system disk size must be between 40 and 1024 GB."
  }
}

variable "bandwidth_size" {
  description = "Size of the EIP dedicated bandwidth, in Mbit/s (traffic billing mode). 100 Mbit/s speeds up the bootstrap image pulls; can be lowered again after deployment."
  type        = number
  default     = 100
  nullable    = false

  validation {
    condition     = var.bandwidth_size >= 1 && var.bandwidth_size <= 300
    error_message = "The bandwidth size must be between 1 and 300 Mbit/s."
  }
}

variable "availability_zone" {
  description = "Availability zone for the ECS. Leave empty ('') to automatically use the first available AZ of the region."
  type        = string
  default     = ""
  nullable    = false
}
