resource "google_project_service" "apis" {
  for_each                   = local.enabled_apis
  service                    = each.key
  project                    = local.project_id
  disable_on_destroy         = var.project_service_disable_on_destroy
  disable_dependent_services = var.project_service_disable_dependent_services
}

resource "google_artifact_registry_repository" "main" {
  count         = var.create_artifact_registry_repository ? 1 : 0
  depends_on    = [google_project_service.apis]
  project       = local.project_id
  location      = local.region
  repository_id = local.artifact_registry_repository_id
  description   = "Docker repository for ${var.system_name}-${var.env_type}"
  format        = "DOCKER"
  labels = {
    system-name = var.system_name
    env-type    = var.env_type
  }
}

resource "google_project_service_identity" "iap" {
  count      = var.iap_enabled ? 1 : 0
  provider   = google-beta
  depends_on = [google_project_service.apis]
  project    = local.project_id
  service    = "iap.googleapis.com"
}

resource "google_service_account" "main" {
  count        = var.create_service_account ? 1 : 0
  depends_on   = [google_project_service.apis]
  account_id   = "${var.system_name}-${var.env_type}-run-sa"
  display_name = "${var.system_name}-${var.env_type}-run-sa"
  description  = "Service account for the Cloud Run service"
  project      = local.project_id
}

resource "google_project_iam_member" "main" {
  # checkov:skip=CKV_GCP_41:Project role bindings are explicitly controlled via input variables.
  # checkov:skip=CKV_GCP_49:Project role bindings are explicitly controlled via input variables.
  for_each = toset(var.service_account_project_roles)
  member   = "serviceAccount:${local.service_account_email}"
  role     = each.value
  project  = local.project_id
}

resource "google_secret_manager_secret_iam_member" "accessor" {
  for_each   = var.grant_secret_accessor ? toset([for v in values(var.secret_env_vars) : v.secret]) : toset([])
  depends_on = [google_project_service.apis]
  project    = local.project_id
  secret_id  = each.value
  member     = "serviceAccount:${local.service_account_email}"
  role       = "roles/secretmanager.secretAccessor"
}

resource "google_cloud_run_v2_service" "main" {
  depends_on = [
    google_project_service.apis,
    google_project_iam_member.main,
    google_project_service_identity.iap,
    google_secret_manager_secret_iam_member.accessor,
  ]
  name                = local.service_name
  location            = local.region
  project             = local.project_id
  description         = "Cloud Run service for ${var.system_name}-${var.env_type}"
  ingress             = var.ingress
  launch_stage        = var.launch_stage
  deletion_protection = var.deletion_protection
  iap_enabled         = var.iap_enabled
  labels = {
    name        = local.service_name
    system-name = var.system_name
    env-type    = var.env_type
  }

  template {
    service_account                  = local.service_account_email
    timeout                          = "${var.timeout_seconds}s"
    execution_environment            = var.execution_environment
    max_instance_request_concurrency = var.max_instance_request_concurrency
    labels = {
      name        = local.service_name
      system-name = var.system_name
      env-type    = var.env_type
    }

    scaling {
      min_instance_count = var.min_instance_count
      max_instance_count = var.max_instance_count
    }

    dynamic "vpc_access" {
      for_each = local.has_vpc_access ? [true] : []
      content {
        connector = var.vpc_access_connector
        egress    = var.vpc_access_egress

        dynamic "network_interfaces" {
          for_each = var.vpc_access_network_interface != null ? [var.vpc_access_network_interface] : []
          content {
            network    = network_interfaces.value.network
            subnetwork = network_interfaces.value.subnetwork
            tags       = network_interfaces.value.tags
          }
        }
      }
    }

    dynamic "volumes" {
      for_each = var.nfs_volumes
      content {
        name = volumes.key
        nfs {
          server    = volumes.value.server
          path      = volumes.value.path
          read_only = volumes.value.read_only
        }
      }
    }

    containers {
      name    = var.container_name
      image   = var.image
      command = var.container_command
      args    = var.container_args

      ports {
        container_port = var.container_port
      }

      resources {
        limits = {
          cpu    = var.cpu_limit
          memory = var.memory_limit
        }
        cpu_idle          = var.cpu_idle
        startup_cpu_boost = var.startup_cpu_boost
      }

      dynamic "env" {
        for_each = var.env_vars
        content {
          name  = env.key
          value = env.value
        }
      }

      dynamic "env" {
        for_each = var.secret_env_vars
        content {
          name = env.key
          value_source {
            secret_key_ref {
              secret  = env.value.secret
              version = env.value.version
            }
          }
        }
      }

      dynamic "volume_mounts" {
        for_each = var.nfs_volumes
        content {
          name       = volume_mounts.key
          mount_path = volume_mounts.value.mount_path
          sub_path   = volume_mounts.value.sub_path
        }
      }

      dynamic "startup_probe" {
        for_each = var.startup_probe != null ? [var.startup_probe] : []
        content {
          initial_delay_seconds = startup_probe.value.initial_delay_seconds
          timeout_seconds       = startup_probe.value.timeout_seconds
          period_seconds        = startup_probe.value.period_seconds
          failure_threshold     = startup_probe.value.failure_threshold

          dynamic "tcp_socket" {
            for_each = startup_probe.value.tcp_socket != null ? [startup_probe.value.tcp_socket] : []
            content {
              port = tcp_socket.value.port
            }
          }

          dynamic "http_get" {
            for_each = startup_probe.value.http_get != null ? [startup_probe.value.http_get] : []
            content {
              path = http_get.value.path
              port = http_get.value.port

              dynamic "http_headers" {
                for_each = http_get.value.http_headers != null ? http_get.value.http_headers : []
                content {
                  name  = http_headers.value.name
                  value = http_headers.value.value
                }
              }
            }
          }

          dynamic "grpc" {
            for_each = startup_probe.value.grpc != null ? [startup_probe.value.grpc] : []
            content {
              port    = grpc.value.port
              service = grpc.value.service
            }
          }
        }
      }
    }
  }

  traffic {
    type    = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
    percent = 100
  }

  lifecycle {
    ignore_changes = [
      client,
      client_version,
      template[0].containers[0].image,
    ]
    precondition {
      condition     = var.create_service_account || var.service_account_email != null
      error_message = "service_account_email is required when create_service_account is false."
    }
    precondition {
      condition     = var.max_instance_count >= var.min_instance_count
      error_message = "max_instance_count must be greater than or equal to min_instance_count."
    }
    precondition {
      condition     = var.vpc_access_connector == null || var.vpc_access_network_interface == null
      error_message = "vpc_access_connector and vpc_access_network_interface are mutually exclusive."
    }
    precondition {
      condition     = length(var.nfs_volumes) == 0 || var.execution_environment == "EXECUTION_ENVIRONMENT_GEN2"
      error_message = "nfs_volumes requires execution_environment to be EXECUTION_ENVIRONMENT_GEN2."
    }
    precondition {
      condition     = length(var.nfs_volumes) == 0 || local.has_vpc_access
      error_message = "nfs_volumes requires VPC egress via vpc_access_connector or vpc_access_network_interface."
    }
  }
}

resource "google_cloud_run_v2_service_iam_member" "invoker" {
  # checkov:skip=CKV_GCP_102:Public access is opt-in via var.allow_unauthenticated.
  for_each = toset(concat(var.invoker_members, var.allow_unauthenticated ? ["allUsers"] : []))
  project  = google_cloud_run_v2_service.main.project
  location = google_cloud_run_v2_service.main.location
  name     = google_cloud_run_v2_service.main.name
  member   = each.value
  role     = "roles/run.invoker"
}

resource "google_cloud_run_v2_service_iam_member" "iap_invoker" {
  count    = var.iap_enabled ? 1 : 0
  project  = google_cloud_run_v2_service.main.project
  location = google_cloud_run_v2_service.main.location
  name     = google_cloud_run_v2_service.main.name
  member   = google_project_service_identity.iap[0].member
  role     = "roles/run.invoker"
}
