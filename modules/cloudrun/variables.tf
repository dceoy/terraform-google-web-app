variable "system_name" {
  description = "System name"
  type        = string
}

variable "env_type" {
  description = "Environment type"
  type        = string
}

variable "project_id" {
  description = "Project ID for Google Cloud resources"
  type        = string
  default     = null
}

variable "region" {
  description = "Region for Google Cloud resources"
  type        = string
  default     = null
}

variable "enabled_apis" {
  description = "List of Google Cloud APIs to enable"
  type        = list(string)
  default = [
    "run.googleapis.com",
    "iam.googleapis.com",
  ]
}

variable "project_service_disable_on_destroy" {
  description = "Whether to disable the Google Cloud APIs when the resources are destroyed"
  type        = bool
  default     = false
}

variable "project_service_disable_dependent_services" {
  description = "Whether to disable dependent services when the Google Cloud APIs are disabled"
  type        = bool
  default     = false
}

variable "image" {
  description = "Bootstrap container image URL for the Cloud Run service; subsequent image deployment is expected to be managed externally by CI/CD"
  type        = string
  default     = "us-docker.pkg.dev/cloudrun/container/hello"
}

variable "create_artifact_registry_repository" {
  description = "Whether to create an Artifact Registry Docker repository for application images"
  type        = bool
  default     = false
}

variable "artifact_registry_repository_id" {
  description = "Artifact Registry repository ID; defaults to <system_name>-<env_type> when repository creation is enabled"
  type        = string
  default     = null
}

variable "container_name" {
  description = "Container name"
  type        = string
  default     = "app"
}

variable "container_port" {
  description = "Port that the container listens on"
  type        = number
  default     = 8080
}

variable "container_command" {
  description = "Entrypoint command of the container (overrides the image ENTRYPOINT)"
  type        = list(string)
  default     = null
}

variable "container_args" {
  description = "Arguments of the container (overrides the image CMD)"
  type        = list(string)
  default     = null
}

variable "cpu_limit" {
  description = "CPU limit of the container"
  type        = string
  default     = "1"
}

variable "memory_limit" {
  description = "Memory limit of the container"
  type        = string
  default     = "512Mi"
}

variable "cpu_idle" {
  description = "Whether to throttle CPU when no requests are being processed"
  type        = bool
  default     = true
}

variable "startup_cpu_boost" {
  description = "Whether to allocate extra CPU during container startup"
  type        = bool
  default     = false
}

variable "env_vars" {
  description = "Plain environment variables for the container"
  type        = map(string)
  default     = {}
}

variable "secret_env_vars" {
  description = "Environment variables sourced from Secret Manager secrets (map of variable name to secret ID and version)"
  type = map(object({
    secret  = string
    version = optional(string, "latest")
  }))
  default = {}
}

variable "grant_secret_accessor" {
  description = "Whether to grant roles/secretmanager.secretAccessor on each secret referenced by secret_env_vars to the Cloud Run service account"
  type        = bool
  default     = false
}

variable "min_instance_count" {
  description = "Minimum number of instances"
  type        = number
  default     = 0
  validation {
    condition     = var.min_instance_count >= 0
    error_message = "Minimum instance count must be non-negative."
  }
}

variable "max_instance_count" {
  description = "Maximum number of instances"
  type        = number
  default     = 3
  validation {
    condition     = var.max_instance_count >= 1
    error_message = "Maximum instance count must be at least 1."
  }
}

variable "max_instance_request_concurrency" {
  description = "Maximum number of concurrent requests per instance"
  type        = number
  default     = 80
}

variable "timeout_seconds" {
  description = "Request timeout in seconds"
  type        = number
  default     = 300
}

variable "execution_environment" {
  description = "Execution environment of the revision"
  type        = string
  default     = "EXECUTION_ENVIRONMENT_GEN2"
  validation {
    condition     = contains(["EXECUTION_ENVIRONMENT_GEN1", "EXECUTION_ENVIRONMENT_GEN2"], var.execution_environment)
    error_message = "Execution environment must be EXECUTION_ENVIRONMENT_GEN1 or EXECUTION_ENVIRONMENT_GEN2."
  }
}

variable "ingress" {
  description = "Ingress setting of the Cloud Run service"
  type        = string
  default     = "INGRESS_TRAFFIC_ALL"
  validation {
    condition = contains([
      "INGRESS_TRAFFIC_ALL",
      "INGRESS_TRAFFIC_INTERNAL_ONLY",
      "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER",
    ], var.ingress)
    error_message = "Ingress must be INGRESS_TRAFFIC_ALL, INGRESS_TRAFFIC_INTERNAL_ONLY, or INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER."
  }
}

variable "launch_stage" {
  description = "Launch stage of the Cloud Run service"
  type        = string
  default     = "GA"
}

variable "deletion_protection" {
  description = "Whether to protect the Cloud Run service from deletion"
  type        = bool
  default     = true
}

variable "startup_probe" {
  description = "Custom startup probe for the container (configure exactly one of tcp_socket, http_get, or grpc; leave null for the Cloud Run default)"
  type = object({
    initial_delay_seconds = optional(number)
    timeout_seconds       = optional(number)
    period_seconds        = optional(number)
    failure_threshold     = optional(number)
    tcp_socket = optional(object({
      port = optional(number)
    }))
    http_get = optional(object({
      path = optional(string)
      port = optional(number)
      http_headers = optional(list(object({
        name  = string
        value = optional(string)
      })), [])
    }))
    grpc = optional(object({
      port    = optional(number)
      service = optional(string)
    }))
  })
  default = null
  validation {
    condition = var.startup_probe == null ? true : length([
      for probe in [var.startup_probe.tcp_socket, var.startup_probe.http_get, var.startup_probe.grpc] : probe
      if probe != null
    ]) == 1
    error_message = "startup_probe must configure exactly one of tcp_socket, http_get, or grpc."
  }
  validation {
    condition = var.startup_probe == null ? true : alltrue([
      var.startup_probe.initial_delay_seconds == null ? true : (var.startup_probe.initial_delay_seconds >= 0 && var.startup_probe.initial_delay_seconds <= 600 && floor(var.startup_probe.initial_delay_seconds) == var.startup_probe.initial_delay_seconds),
      var.startup_probe.timeout_seconds == null ? true : (var.startup_probe.timeout_seconds >= 1 && var.startup_probe.timeout_seconds <= 600 && floor(var.startup_probe.timeout_seconds) == var.startup_probe.timeout_seconds),
      var.startup_probe.period_seconds == null ? true : (var.startup_probe.period_seconds >= 1 && var.startup_probe.period_seconds <= 600 && floor(var.startup_probe.period_seconds) == var.startup_probe.period_seconds),
      var.startup_probe.failure_threshold == null ? true : (var.startup_probe.failure_threshold >= 1 && floor(var.startup_probe.failure_threshold) == var.startup_probe.failure_threshold),
      coalesce(var.startup_probe.timeout_seconds, 1) <= coalesce(var.startup_probe.period_seconds, 10),
      coalesce(var.startup_probe.failure_threshold, 3) * coalesce(var.startup_probe.period_seconds, 10) <= 600,
    ])
    error_message = "startup_probe timing values must be valid integers (initial_delay_seconds 0-600, timeout_seconds 1-600, period_seconds 1-600, failure_threshold >= 1) with timeout_seconds <= period_seconds and failure_threshold * period_seconds <= 600."
  }
  validation {
    condition = var.startup_probe == null ? true : alltrue([
      for port in [
        try(var.startup_probe.tcp_socket.port, null),
        try(var.startup_probe.http_get.port, null),
        try(var.startup_probe.grpc.port, null),
      ] : port == null ? true : (port >= 1 && port <= 65535 && floor(port) == port)
    ])
    error_message = "startup_probe port must be an integer between 1 and 65535."
  }
  validation {
    condition = var.startup_probe == null ? true : var.startup_probe.http_get == null ? true : alltrue([
      var.startup_probe.http_get.path == null ? true : startswith(var.startup_probe.http_get.path, "/"),
      alltrue([
        for header in try(coalescelist(var.startup_probe.http_get.http_headers, []), []) : trimspace(header.name) != ""
      ]),
    ])
    error_message = "startup_probe.http_get.path must start with '/' and every http_headers entry must have a non-empty name."
  }
}

variable "nfs_volumes" {
  description = "External NFS volumes mounted into the container (map of volume name to NFS server, export path, and container mount path)"
  type = map(object({
    server     = string
    path       = string
    mount_path = string
    read_only  = optional(bool, false)
    sub_path   = optional(string)
  }))
  default = {}
  validation {
    condition     = alltrue([for name in keys(var.nfs_volumes) : can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", name))])
    error_message = "NFS volume names must be valid DNS labels (lowercase alphanumeric characters or '-', starting and ending with an alphanumeric character, max 63 characters)."
  }
  validation {
    condition = alltrue([
      for volume in values(var.nfs_volumes) : alltrue([
        trimspace(volume.server) != "",
        startswith(volume.path, "/"),
        startswith(volume.mount_path, "/"),
        !strcontains(volume.mount_path, ":"),
      ])
    ])
    error_message = "Each NFS volume must specify a non-empty server, an export path starting with '/', and a mount_path starting with '/' without ':'."
  }
  validation {
    condition     = length(distinct([for volume in values(var.nfs_volumes) : volume.mount_path])) == length(var.nfs_volumes)
    error_message = "Each NFS volume must use a unique mount_path."
  }
  validation {
    condition = alltrue([
      for volume in values(var.nfs_volumes) : volume.sub_path == null ? true : alltrue([
        trimspace(volume.sub_path) != "",
        !startswith(volume.sub_path, "/"),
        !contains(split("/", volume.sub_path), ".."),
      ])
    ])
    error_message = "NFS volume sub_path must be a non-empty relative path without '..' segments."
  }
}

variable "vpc_access_connector" {
  description = "Full resource name of the Serverless VPC Access connector (mutually exclusive with vpc_access_network_interface)"
  type        = string
  default     = null
  validation {
    condition     = var.vpc_access_connector == null ? true : trimspace(var.vpc_access_connector) != ""
    error_message = "vpc_access_connector must be null or a non-empty resource name."
  }
}

variable "vpc_access_network_interface" {
  description = "Direct VPC egress network interface settings (mutually exclusive with vpc_access_connector; specify network, subnetwork, or both)"
  type = object({
    network    = optional(string)
    subnetwork = optional(string)
    tags       = optional(list(string))
  })
  default = null
  validation {
    condition = var.vpc_access_network_interface == null ? true : alltrue([
      var.vpc_access_network_interface.network == null ? true : trimspace(var.vpc_access_network_interface.network) != "",
      var.vpc_access_network_interface.subnetwork == null ? true : trimspace(var.vpc_access_network_interface.subnetwork) != "",
      var.vpc_access_network_interface.network != null || var.vpc_access_network_interface.subnetwork != null,
    ])
    error_message = "vpc_access_network_interface must specify at least one non-empty network or subnetwork."
  }
  validation {
    condition = var.vpc_access_network_interface == null ? true : var.vpc_access_network_interface.tags == null ? true : alltrue([
      for tag in var.vpc_access_network_interface.tags : trimspace(tag) != ""
    ])
    error_message = "Network tags in vpc_access_network_interface must be non-empty strings."
  }
}

variable "vpc_access_egress" {
  description = "Egress setting for VPC access (applies to both Serverless VPC Access connector and Direct VPC egress)"
  type        = string
  default     = "PRIVATE_RANGES_ONLY"
  validation {
    condition     = contains(["ALL_TRAFFIC", "PRIVATE_RANGES_ONLY"], var.vpc_access_egress)
    error_message = "VPC access egress must be ALL_TRAFFIC or PRIVATE_RANGES_ONLY."
  }
}

variable "create_service_account" {
  description = "Whether to create a dedicated service account for the Cloud Run service"
  type        = bool
  default     = true
}

variable "service_account_email" {
  description = "Email of an existing service account to run the service as (used when create_service_account is false)"
  type        = string
  default     = null
}

variable "service_account_project_roles" {
  description = "Project-level IAM roles granted to the Cloud Run service account (created or existing)"
  type        = list(string)
  default     = []
}

variable "iap_enabled" {
  description = "Whether to enable Identity-Aware Proxy for the Cloud Run service"
  type        = bool
  default     = false
}

variable "allow_unauthenticated" {
  description = "Whether to allow unauthenticated (public) invocations"
  type        = bool
  default     = false
}

variable "invoker_members" {
  description = "IAM members granted roles/run.invoker on the Cloud Run service"
  type        = list(string)
  default     = []
}
