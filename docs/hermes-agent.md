# Deploy Hermes Agent on Cloud Run

This guide deploys [NousResearch Hermes Agent](https://github.com/NousResearch/hermes-agent),
packaged by [dceoy/docker-hermes-agent](https://github.com/dceoy/docker-hermes-agent),
with [`modules/cloudrun`](../modules/cloudrun) as a single, always-on Cloud Run
service that serves the Hermes **Webapp** (the browser workspace) behind
Identity-Aware Proxy (IAP). Hermes state lives on an external NFS export so it
survives restarts and image upgrades.

```text
Browser ── IAP (Google sign-in) ── Cloud Run: Hermes gateway + Webapp (:9120)
                                       │ Direct VPC Egress
                                       └── Filestore (NFS) mounted at /home/hermes
```

## Design choices

| Topic       | Choice                                                                                                  | Why                                                                                                                                       |
| ----------- | ------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- |
| Image       | `docker.io/dceoy/hermes-agent` (multi-arch, `linux/amd64` included, with Chromium)                      | Cloud Run runs `linux/amd64` only. The guide pins a Hermes version tag by digest, and Renovate proposes updates.                           |
| Port        | Webapp on `9120` (`container_port = 9120`)                                                              | Cloud Run exposes one port. The [API server variant](#variant-openai-compatible-api-server) uses `8642` instead.                          |
| Startup     | The container runs a short shell script that writes the `webapp.*` keys, then `exec hermes gateway run` | Cloud Run has no `docker exec`, and the Webapp is configured only through `config.yaml`. The script is idempotent and runs on every boot. |
| Sign-in     | IAP in front, plus the Hermes username/password provider                                                | Hermes refuses a non-loopback Webapp without a sign-in provider. IAP keeps the service unreachable to anyone you have not granted.        |
| State       | `/home/hermes` (holding `HERMES_HOME`) on Filestore over Direct VPC Egress                              | Cloud Run's own filesystem is in memory and is lost when the instance stops. The runtime stays in the image, so nothing is copied.        |
| Concurrency | `min_instance_count = 1`, `max_instance_count = 1`, `cpu_idle = false`                                  | Hermes must not run two gateways on one data directory, and the gateway runs cron and messaging work between requests.                    |
| Timeout     | `timeout_seconds = 3600`                                                                                | The Webapp keeps WebSocket connections open; Cloud Run closes them at the request timeout.                                                |

## Prerequisites

1.  Complete steps 1 to 5 of the [Installation](../README.md#installation)
    section (Google Cloud SDK, Terraform, base APIs, and the Infra Manager
    service account).

2.  Grant the Infra Manager service account two more roles, so Terraform can
    grant secret access and attach the VPC network:

    ```sh
    $ PROJECT_ID='my-gcp-project-id'
    $ SERVICE_ACCOUNT_ID='my-infra-manager-sa'
    $ for ROLE in roles/secretmanager.admin roles/compute.networkUser; do
        gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
          --member="serviceAccount:${SERVICE_ACCOUNT_ID}@${PROJECT_ID}.iam.gserviceaccount.com" \
          --role="${ROLE}"
      done
    ```

3.  Enable the APIs used below:

    ```sh
    $ gcloud services enable \
        compute.googleapis.com \
        file.googleapis.com \
        secretmanager.googleapis.com \
        iap.googleapis.com \
        --project="${PROJECT_ID}"
    ```

4.  If this project is not in a Google Cloud organization and IAP has never
    been enabled in it, enable IAP once in the Google Cloud Console first (see
    the IAP note in the [README](../README.md#installation)).

## 1. Create the secrets

Create the Webapp sign-in password, the session-signing key, and one LLM
provider key in Secret Manager. Generated values never touch a file:

```sh
$ REGION='us-central1'
$ openssl rand -hex 24 | gcloud secrets create hermes-ui-password \
    --data-file=- --replication-policy=user-managed \
    --locations="${REGION}" --project="${PROJECT_ID}"
$ openssl rand -hex 32 | gcloud secrets create hermes-ui-secret \
    --data-file=- --replication-policy=user-managed \
    --locations="${REGION}" --project="${PROJECT_ID}"
$ read -rs PROVIDER_KEY && printf '%s' "${PROVIDER_KEY}" \
    | gcloud secrets create hermes-openrouter-api-key \
        --data-file=- --replication-policy=user-managed \
        --locations="${REGION}" --project="${PROJECT_ID}" \
    && unset PROVIDER_KEY
```

Read the password back when you first sign in:

```sh
$ gcloud secrets versions access latest \
    --secret=hermes-ui-password --project="${PROJECT_ID}"
```

Any provider that Hermes reads from an environment variable works the same way
(`OPENROUTER_API_KEY`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, and so on). Keep
`HERMES_DASHBOARD_BASIC_AUTH_SECRET` stable: if it changes, every Webapp
session is signed out.

## 2. Create the NFS share

Create a Filestore instance in the same VPC and region (the zone must be in
`REGION`). The `BASIC_HDD` tier starts at 1 TiB; a self-managed NFS server on
Compute Engine also works if that is too large.

```sh
$ gcloud filestore instances create hermes-nfs \
    --zone="${REGION}-a" \
    --tier=BASIC_HDD \
    --file-share=name=hermes,capacity=1TiB \
    --network=name=default \
    --project="${PROJECT_ID}"
$ gcloud filestore instances describe hermes-nfs \
    --zone="${REGION}-a" \
    --format='value(networks[0].ipAddresses[0])' \
    --project="${PROJECT_ID}"
```

Use the printed IP address as `server` and `/hermes` as `path` below.

The image runs as the `hermes` user (UID/GID 10000) and never as root, so give
the share to that user once before the first deployment. From any Compute
Engine VM in the same VPC (a small temporary one is enough):

```sh
$ sudo apt-get install -y nfs-common
$ sudo mkdir -p /mnt/hermes
$ sudo mount -t nfs 10.0.0.2:/hermes /mnt/hermes # Filestore IP address
$ sudo chown 10000:10000 /mnt/hermes
$ sudo umount /mnt/hermes
```

If the share is not writable, the container exits at start and the Cloud Run
logs show `... is not writable by UID 10000`.

- Hermes detects the NFS mount and creates its SQLite session database in
  rollback (`DELETE`) journal mode instead of WAL.
- Cloud Run mounts NFS without file locking. Keep a single instance, and read
  [Upgrade Hermes](#5-upgrade-hermes) before rolling out a new revision.

## 3. Write `envs/hermes/terraform.tfvars`

```hcl
system_name = "hermes"
env_type    = "prod"
project_id  = "my-gcp-project-id"
region      = "us-central1"

# Bootstrap image, pinned to a Hermes version tag and its digest (Cloud Run
# uses its linux/amd64 manifest). Renovate updates the tag and digest together.
# Later image updates are made with `gcloud run deploy` (step 5).
image          = "docker.io/dceoy/hermes-agent:1.0.8@sha256:47af1a37b77f72b2c2615c0f3d6950de5232a2c0eae8c44fc08f60318ff3f406"
container_port = 9120

# Configure the Webapp on every boot, then start the gateway. The image's
# entrypoint links the runtime into HERMES_HOME before this script runs.
# Cloud Run sets PORT to container_port.
container_args = [
  "sh",
  "-c",
  <<-EOT
  set -e
  hermes config set webapp.enabled true
  hermes config set webapp.host 0.0.0.0
  hermes config set webapp.port "$PORT"
  if [ -n "$WEBAPP_PUBLIC_URL" ]; then
    hermes config set webapp.public_url "$WEBAPP_PUBLIC_URL"
  fi
  if [ -n "$BOOT_MODEL_PROVIDER" ] && [ -n "$BOOT_MODEL" ]; then
    hermes config set model.provider "$BOOT_MODEL_PROVIDER"
    hermes config set model.default "$BOOT_MODEL"
  fi
  exec hermes gateway run
  EOT
]

# One always-on instance with enough memory for Chromium-based tools.
cpu_limit          = "2"
memory_limit       = "4Gi"
cpu_idle           = false
startup_cpu_boost  = true
min_instance_count = 1
max_instance_count = 1
timeout_seconds    = 3600

# /api/status answers 200 without signing in once the Webapp is serving.
startup_probe = {
  period_seconds    = 10
  timeout_seconds   = 5
  failure_threshold = 30
  http_get = {
    path = "/api/status"
  }
}

# Direct VPC Egress to reach Filestore on private IP space.
vpc_access_network_interface = {
  network    = "default"
  subnetwork = "default"
}
vpc_access_egress = "PRIVATE_RANGES_ONLY"

nfs_volumes = {
  hermes-data = {
    server     = "10.0.0.2" # Filestore IP address from step 2
    path       = "/hermes"
    mount_path = "/home/hermes"
  }
}

env_vars = {
  HERMES_DASHBOARD_BASIC_AUTH_USERNAME = "admin"
  # Optional: the model to select on boot (leave out to pick it in the Webapp).
  BOOT_MODEL_PROVIDER = "openrouter"
  BOOT_MODEL          = "anthropic/claude-sonnet-4.5"
}
secret_env_vars = {
  HERMES_DASHBOARD_BASIC_AUTH_PASSWORD = { secret = "hermes-ui-password" }
  HERMES_DASHBOARD_BASIC_AUTH_SECRET   = { secret = "hermes-ui-secret" }
  OPENROUTER_API_KEY                   = { secret = "hermes-openrouter-api-key" }
}

# Grant the Cloud Run service account access to exactly these three secrets
# (this also enables secretmanager.googleapis.com).
grant_secret_accessor = true

# Only IAP reaches the service; grant users with roles/iap.httpsResourceAccessor.
iap_enabled           = true
allow_unauthenticated = false
```

Notes:

- In a Terraform heredoc, `$PORT` reaches the shell unchanged. Write
  `$${VAR}` if you need the `${VAR}` form.
- The model names above are examples. Use a provider and model that your key
  can call.

## 4. Deploy and sign in

1.  Preview and apply with Infra Manager, as in steps 7 and 8 of the
    [Installation](../README.md#installation) section, using
    `--inputs-file='envs/hermes/terraform.tfvars'`.

2.  Grant yourself access through IAP:

    ```sh
    $ SERVICE_NAME='hermes-prod-cloud-run'
    $ USER_EMAIL='user@example.com'
    $ gcloud iap web add-iam-policy-binding \
        --member="user:${USER_EMAIL}" \
        --role='roles/iap.httpsResourceAccessor' \
        --region="${REGION}" \
        --resource-type='cloud-run' \
        --service="${SERVICE_NAME}" \
        --project="${PROJECT_ID}"
    ```

3.  Check that the revision is ready and the Webapp is serving:

    ```sh
    $ gcloud run services describe "${SERVICE_NAME}" \
        --region="${REGION}" --project="${PROJECT_ID}" \
        --format='value(status.url,status.latestReadyRevisionName)'
    $ gcloud run services logs read "${SERVICE_NAME}" \
        --region="${REGION}" --project="${PROJECT_ID}" --limit=100
    ```

    The logs show `Set webapp.enabled = True` and then the gateway starting.

4.  Open the service URL, sign in to IAP with your Google account, then sign
    in to Hermes as `admin` with the password from step 1.

5.  Optional: set `WEBAPP_PUBLIC_URL` in `env_vars` to the service URL and
    apply again. Hermes needs it only for OAuth or OIDC sign-in callbacks; the
    username/password sign-in works without it.

## 5. Upgrade Hermes

The `image` value in step 3 is the pinned release. Renovate opens a pull
request when an image for a new Hermes version (or a rebuild of the same
version, with a new digest) is published
(see `customManagers` in [`.github/renovate.json`](../.github/renovate.json)).
Terraform ignores later image changes (see the [README](../README.md)), so
after that update, deploy the new `image` value with Cloud Run directly:

```sh
$ HERMES_IMAGE='docker.io/dceoy/hermes-agent:<version>@sha256:<digest>'
$ gcloud run deploy "${SERVICE_NAME}" \
    --image="${HERMES_IMAGE}" \
    --region="${REGION}" --project="${PROJECT_ID}"
```

During a rollout the old and new revisions can briefly run at the same time on
the same NFS export, and Hermes does not support two gateways on one data
directory. Upgrade when nobody is using the agent and no scheduled job is due,
and read the
[NFS note in the README](../README.md#stateful-workloads-direct-vpc-egress-and-startup-probes).

## Operations

- **Logs:** Cloud Run logs show the container output. Detailed Hermes logs
  are under `.hermes/logs` on the NFS share (`/home/hermes/.hermes/logs` in
  the container).
- **Cookies:** Hermes cannot tell that Cloud Run's front end is a trusted
  proxy, so it marks session cookies without `Secure`. Cloud Run serves
  `*.run.app` over HTTPS only, so the cookies are still sent over TLS.
- **Without NFS:** removing `nfs_volumes` and the VPC settings gives a working
  trial deployment, but all Hermes state (sessions, memories and skills) is
  lost whenever the instance restarts, and it counts against `memory_limit`
  because Cloud Run's filesystem is in memory.
- **Packages added at run time:** `hermes pm install` and package opt-outs
  change the container's own filesystem, not the NFS share, so they reset on
  every restart. Build them into the image instead.

## Variant: OpenAI-compatible API server

To expose the Hermes API server for other tools instead of the Webapp, use
port 8642. The API server checks its own bearer key, and `/health` answers
without it. First create the API server key (at least 8 characters):

```sh
$ openssl rand -hex 32 | gcloud secrets create hermes-api-server-key \
    --data-file=- --replication-policy=user-managed \
    --locations="${REGION}" --project="${PROJECT_ID}"
```

Then change these inputs:

```hcl
container_port = 8642
container_args = ["hermes", "gateway", "run"]

startup_probe = {
  period_seconds    = 10
  timeout_seconds   = 5
  failure_threshold = 30
  http_get = {
    path = "/health"
  }
}

env_vars = {
  API_SERVER_ENABLED = "true"
  API_SERVER_HOST    = "0.0.0.0"
  API_SERVER_PORT    = "8642"
}
secret_env_vars = {
  API_SERVER_KEY     = { secret = "hermes-api-server-key" }
  OPENROUTER_API_KEY = { secret = "hermes-openrouter-api-key" }
}
```

Without IAP, callers also need `roles/run.invoker` (`invoker_members`) and a
Google ID token, unless you set `allow_unauthenticated = true` and rely on
`API_SERVER_KEY` alone.
