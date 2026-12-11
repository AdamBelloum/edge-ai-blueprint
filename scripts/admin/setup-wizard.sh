#!/usr/bin/env bash
# Configure and deploy an independent DIGITAfrica Tier-1 or Tier-2 workshop.
#
# Profiles:
#   basic                  Dummy-login workshop deployment.
#   managed-keycloak-oidc  Trusted TLS, managed Keycloak, and JupyterHub OIDC.
#
# The generated inventory and variables are local-only and excluded from Git.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
WORKSHOP_ROOT="${REPO_ROOT}/inventories/workshop"
DEPLOY_SCRIPT="${SCRIPT_DIR}/deploy-infrastructure.sh"
HEALTH_SCRIPT="${SCRIPT_DIR}/health-check.sh"
KEYCLOAK_BOOTSTRAP="${SCRIPT_DIR}/keycloak-bootstrap.sh"

# Presentation only; does not load deployment context.
# shellcheck source=../lib/ui.sh
source "${SCRIPT_DIR}/../lib/ui.sh"

WORKSHOP_DIR=""
INVENTORY=""
VARS_DIR=""
VARS_FILE=""
DEPLOYMENT_TIER=""
PROFILE=""
CENTRAL_HOST=""
PUBLIC_HOST=""
SSH_USER="adam"
ADMIN_USER="admin"
WORKER_HOSTS=()
WORKSHOP_TIMEZONE="${WORKSHOP_TIMEZONE:-Europe/Amsterdam}"
TLS_MODE="selfsigned"
TLS_CERT_DIR=""
TLS_ACME_EMAIL=""
STORAGE_CLASS="local-path"
IDENTITY_ENABLED="false"
KEYCLOAK_REALM="digitafrica"
KEYCLOAK_ADMIN_USER="admin"
KEYCLOAK_NAMESPACE="digitafrica-identity"
KEYCLOAK_ADMIN_PASSWORD_FILE=""
MANAGED_DEPLOYMENT_PAUSED="false"
RUN_DEPLOYMENT="false"
KEYCLOAK_ACME_RATE_LIMIT_RETRY_AFTER=""
KEYCLOAK_CERT_MANAGER_BACKOFF_RETRY_AFTER=""

info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARNING] %s\n' "$*" >&2; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage:
  scripts/admin/setup-wizard.sh
  scripts/admin/setup-wizard.sh --deploy
  scripts/admin/setup-wizard.sh --resume-managed-oidc <tier1|tier2>

Creates/replaces a local ignored Tier-1 or Tier-2 inventory and configuration.

--deploy
  After configuration confirmation, offer to run the selected deployment
  workflow immediately.

--resume-managed-oidc <tier1|tier2>
  Read the saved local configuration and resume a paused Managed-Keycloak OIDC
  deployment after trusted TLS is available. Platform and identity phases are
  not rerun.
USAGE
}

require_command() {
  command -v "$1" >/dev/null 2>&1 ||
    die "Required command not found: $1"
}

require_executable() {
  [[ -x "$1" ]] || die "Required executable is missing: $1"
}

confirm() {
  local answer
  read -r -p "$1 [y/N]: " answer
  [[ "${answer,,}" == "y" || "${answer,,}" == "yes" ]]
}

prompt_required() {
  local variable_name="$1"
  local prompt="$2"
  local default_value="${3:-}"
  local value

  while true; do
    if [[ -n "$default_value" ]]; then
      read -r -p "${prompt} [${default_value}]: " value
      value="${value:-$default_value}"
    else
      read -r -p "${prompt}: " value
    fi

    [[ -n "$value" ]] || {
      warn "A value is required."
      continue
    }

    printf -v "$variable_name" '%s' "$value"
    return 0
  done
}

prompt_choice() {
  local variable_name="$1"
  local prompt="$2"
  local default_value="$3"
  shift 3

  local value candidate
  local -a allowed=("$@")

  while true; do
    read -r -p "${prompt} [${default_value}]: " value
    value="${value:-$default_value}"

    for candidate in "${allowed[@]}"; do
      if [[ "$value" == "$candidate" ]]; then
        printf -v "$variable_name" '%s' "$value"
        return 0
      fi
    done

    warn "Choose one of: ${allowed[*]}"
  done
}

validate_host() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]*$ ]]
}

is_ipv4() {
  local ip="$1" octet
  local IFS=.
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  for octet in $ip; do
    (( 10#$octet <= 255 )) || return 1
  done
}

# Print an IPv4 address for an IPv4 literal or a DNS name.
resolve_ipv4() {
  local host="$1" ip
  if is_ipv4 "$host"; then
    printf '%s\n' "$host"
    return 0
  fi
  ip="$(getent ahostsv4 "$host" 2>/dev/null | awk 'NR==1 {print $1}')"
  is_ipv4 "$ip" || {
    printf 'ERROR: Cannot resolve "%s" to an IPv4 address. Use an IP or fix DNS.\n' \
      "$host" >&2
    return 1
  }
  printf '%s\n' "$ip"
}

# Print one inventory line: ansible_host is always an IP; node_hostname keeps
# the DNS name when the administrator entered one.
inventory_host_entry() {
  local alias="$1" host="$2" ip
  ip="$(resolve_ipv4 "$host")" || return 1
  if is_ipv4 "$host"; then
    printf '%s ansible_host=%s\n' "$alias" "$ip"
  else
    printf '%s ansible_host=%s node_hostname=%s\n' "$alias" "$ip" "$host"
  fi
}

validate_identifier() {
  [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]]
}

yaml_dq() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  value="${value//$'\n'/}"
  printf '"%s"' "$value"
}

ensure_local_git_exclude() {
  local exclude_file
  local pattern='inventories/workshop/'

  git -C "${REPO_ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
    return 0

  exclude_file="$(git -C "${REPO_ROOT}" rev-parse --git-path info/exclude)"
  [[ "$exclude_file" = /* ]] ||
    exclude_file="${REPO_ROOT}/${exclude_file}"

  mkdir -p "$(dirname "$exclude_file")"
  touch "$exclude_file"

  if ! grep -Fqx "$pattern" "$exclude_file"; then
    printf '\n# Local configuration generated by setup-wizard.sh\n%s\n' \
      "$pattern" >> "$exclude_file"
  fi
}

check_prerequisites() {
  require_command ansible
  require_command ansible-playbook
  require_command git
  require_command ssh
  require_command stat
  require_executable "${DEPLOY_SCRIPT}"
  require_executable "${HEALTH_SCRIPT}"
  require_executable "${KEYCLOAK_BOOTSTRAP}"
}

choose_deployment_tier() {
  digitafrica_ui_heading "Setup / Deployment tier"
  digitafrica_ui_option 1 "Tier-1"
  digitafrica_ui_option 2 "Tier-2"
  digitafrica_ui_note "Configuration is stored separately for each tier."
  printf '\n'
  digitafrica_ui_option 0 "Cancel setup / return"
  printf '\n'

  local choice
  prompt_choice choice "Deployment tier" "1" 0 1 2

  if [[ "$choice" == "0" ]]; then
    return 1
  fi

  if [[ "$choice" == "1" ]]; then
    DEPLOYMENT_TIER="tier1"
  else
    DEPLOYMENT_TIER="tier2"
  fi

  WORKSHOP_DIR="${WORKSHOP_ROOT}/${DEPLOYMENT_TIER}"
  INVENTORY="${WORKSHOP_DIR}/hosts.ini"
  VARS_DIR="${WORKSHOP_DIR}/group_vars"
  VARS_FILE="${VARS_DIR}/all.yml"
}

choose_profile() {
  digitafrica_ui_heading "Setup / Deployment profile"
  digitafrica_ui_option 1 "Basic workshop"
  digitafrica_ui_note "Self-signed TLS and JupyterHub dummy login."
  digitafrica_ui_option 2 "Managed-Keycloak OIDC"
  digitafrica_ui_note "Trusted TLS, PostgreSQL, Keycloak, and JupyterHub OIDC."
  printf '\n'

  local choice
  prompt_choice choice "Deployment profile" "1" 1 2

  if [[ "$choice" == "1" ]]; then
    PROFILE="basic"
    TLS_MODE="selfsigned"
    IDENTITY_ENABLED="false"
    return 0
  fi

  PROFILE="managed-keycloak-oidc"
  IDENTITY_ENABLED="true"

  digitafrica_ui_heading "Setup / Trusted HTTPS"
  digitafrica_ui_note "Managed-Keycloak OIDC requires trusted TLS."
  digitafrica_ui_option 1 "Let's Encrypt"
  digitafrica_ui_note "Requires an ACME registration email."
  digitafrica_ui_option 2 "Provided TLS certificate"
  digitafrica_ui_note "Requires local tls.crt and tls.key files."
  printf '\n'

  prompt_choice choice "Trusted TLS mode" "1" 1 2
  case "$choice" in
    1)
      TLS_MODE="letsencrypt"
      prompt_required TLS_ACME_EMAIL "ACME registration email"
      ;;
    2)
      TLS_MODE="provided"
      prompt_required TLS_CERT_DIR \
        "Control-machine directory containing tls.crt and tls.key"
      [[ -f "${TLS_CERT_DIR}/tls.crt" ]] ||
        die "Missing ${TLS_CERT_DIR}/tls.crt"
      [[ -f "${TLS_CERT_DIR}/tls.key" ]] ||
        die "Missing ${TLS_CERT_DIR}/tls.key"
      ;;
  esac

  prompt_required STORAGE_CLASS "Kubernetes StorageClass" "local-path"
}

collect_topology() {
  prompt_required CENTRAL_HOST \
    "Central ${DEPLOYMENT_TIER^} server hostname or IP"

  validate_host "$CENTRAL_HOST" ||
    die "Invalid central host: ${CENTRAL_HOST}"

  prompt_required SSH_USER "SSH username" "adam"
  validate_identifier "$SSH_USER" ||
    die "Invalid SSH username: ${SSH_USER}"

  [[ "$SSH_USER" == "adam" ]] ||
    die "The current workshop roles require the Linux account adam."

  prompt_required ADMIN_USER "JupyterHub administrator username" "admin"
  validate_identifier "$ADMIN_USER" ||
    die "Invalid JupyterHub administrator username: ${ADMIN_USER}"

  local workers_line worker
  while true; do
    read -r -p \
      "Worker VM hostnames or IPs (space-separated; at least two): " \
      workers_line
    read -r -a WORKER_HOSTS <<< "$workers_line"

    [[ "${#WORKER_HOSTS[@]}" -ge 2 ]] || {
      warn "At least two worker VMs are required."
      continue
    }

    for worker in "${WORKER_HOSTS[@]}"; do
      validate_host "$worker" || die "Invalid worker host: ${worker}"
      [[ "$worker" != "$CENTRAL_HOST" ]] ||
        die "A worker cannot equal the central host."
    done

    [[ "$(printf '%s\n' "${WORKER_HOSTS[@]}" | sort -u | wc -l)" \
      -eq "${#WORKER_HOSTS[@]}" ]] || {
      warn "Each worker must be listed only once."
      continue
    }

    break
  done

  prompt_required PUBLIC_HOST \
    "Public hostname or IP for JupyterHub and Keycloak" "${CENTRAL_HOST}"

  validate_host "$PUBLIC_HOST" ||
    die "Invalid public host: ${PUBLIC_HOST}"

  if [[ "$IDENTITY_ENABLED" == "true" &&
        "$TLS_MODE" == "letsencrypt" &&
        "$PUBLIC_HOST" =~ ^[0-9.]+$ ]]; then
    die "Let's Encrypt requires a DNS hostname, not an IPv4 address."
  fi

  prompt_required WORKSHOP_TIMEZONE \
    "Timezone for workshop VMs" "${WORKSHOP_TIMEZONE}"
}

check_ssh_access() {
  local host

  for host in "$CENTRAL_HOST" "${WORKER_HOSTS[@]}"; do
    printf 'Checking %s@%s ... ' "$SSH_USER" "$host"
    if ssh -o BatchMode=yes -o ConnectTimeout=10 \
      -o StrictHostKeyChecking=accept-new \
      "${SSH_USER}@${host}" true; then
      printf 'OK\n'
    else
      printf 'FAILED\n'
      die "SSH key authentication failed for ${SSH_USER}@${host}"
    fi
  done
}

prepare_keycloak_admin_password() {
  [[ "$IDENTITY_ENABLED" == "true" ]] || return 0

  KEYCLOAK_ADMIN_PASSWORD_FILE="${REPO_ROOT}/secrets/keycloak/${PUBLIC_HOST}/${KEYCLOAK_REALM}/master-admin.password"

  if [[ -f "$KEYCLOAK_ADMIN_PASSWORD_FILE" ]]; then
    [[ "$(stat -c '%a' "$KEYCLOAK_ADMIN_PASSWORD_FILE")" == "600" ]] ||
      die "Existing Keycloak password file must have mode 0600: ${KEYCLOAK_ADMIN_PASSWORD_FILE}"
    info "Retaining existing protected Keycloak administrator password record."
    return 0
  fi

  local password confirmation
  read -r -s -p \
    "Initial Keycloak master administrator password: " password
  printf '\n'
  read -r -s -p "Repeat Keycloak master administrator password: " confirmation
  printf '\n'

  [[ -n "$password" ]] || die "Keycloak administrator password must not be empty."
  [[ "$password" == "$confirmation" ]] ||
    die "Keycloak administrator passwords do not match."

  umask 077
  mkdir -p "$(dirname "$KEYCLOAK_ADMIN_PASSWORD_FILE")"
  chmod 700 "$(dirname "$KEYCLOAK_ADMIN_PASSWORD_FILE")"
  printf '%s\n' "$password" > "$KEYCLOAK_ADMIN_PASSWORD_FILE"
  chmod 600 "$KEYCLOAK_ADMIN_PASSWORD_FILE"
  unset password confirmation
}

write_inventory() {
  mkdir -p "$VARS_DIR"

  local server_entry worker_entry index=1 worker

  server_entry="$(
    inventory_host_entry "${DEPLOYMENT_TIER}-server" "$CENTRAL_HOST"
  )" || die "Cannot build inventory entry for central host: ${CENTRAL_HOST}"

  cat > "$INVENTORY" <<EOF_INVENTORY
# Generated by scripts/admin/setup-wizard.sh. Do not commit this local file.
[${DEPLOYMENT_TIER}_server]
${server_entry}

[${DEPLOYMENT_TIER}_agents]
EOF_INVENTORY

  for worker in "${WORKER_HOSTS[@]}"; do
    worker_entry="$(
      inventory_host_entry "${DEPLOYMENT_TIER}-worker-${index}" "$worker"
    )" || die "Cannot build inventory entry for worker host: ${worker}"
    printf '%s\n' "$worker_entry" >> "$INVENTORY"
    index=$((index + 1))
  done

  cat >> "$INVENTORY" <<EOF_INVENTORY

[all:vars]
ansible_user=${SSH_USER}
ansible_become=true
EOF_INVENTORY
}

write_variables() {
  local scheme="https"
  local oidc_issuer_url=""
  local oidc_client_id=""
  local oidc_client_secret_file=""
  local oidc_identity_namespace=""

  if [[ "$IDENTITY_ENABLED" == "true" ]]; then
    oidc_issuer_url="${scheme}://${PUBLIC_HOST}/keycloak/realms/${KEYCLOAK_REALM}"
    oidc_client_id="jupyterhub"
    oidc_client_secret_file="${REPO_ROOT}/secrets/keycloak/${PUBLIC_HOST}/${KEYCLOAK_REALM}/jupyterhub-client.secret"
    oidc_identity_namespace="${KEYCLOAK_NAMESPACE}"
  fi

  cat > "$VARS_FILE" <<EOF_VARIABLES
# Generated by scripts/admin/setup-wizard.sh. Do not commit this local file.
# Profile: ${PROFILE}
timezone: $(yaml_dq "${WORKSHOP_TIMEZONE}")

${DEPLOYMENT_TIER}:
  profile: $(yaml_dq "${PROFILE}")
  expose_mode: "ingress"
  tls_mode: $(yaml_dq "${TLS_MODE}")
  k3s_version: "v1.30.4+k3s1"
  k3s_server_host: "${DEPLOYMENT_TIER}-server"
  k3s_cluster_cidr: "10.42.0.0/16"
  k3s_service_cidr: "10.43.0.0/16"
  digitafrica_namespace: "digitafrica"
  jupyterhub:
    jupyter_nodeport: 30888
    jupyterhub_http_port: 8000
    jupyterhub_admin_users:
      - $(yaml_dq "${ADMIN_USER}")
    jupyterhub_public_url: $(yaml_dq "${scheme}://${PUBLIC_HOST}/jupyter")
    storage_class: $(yaml_dq "${STORAGE_CLASS}")
  mlflow:
    enabled: false
    mlflow_port: 5000
    mlflow_backend_store: "/opt/digitafrica/mlflow/backend"
    mlflow_artifact_root: "/opt/digitafrica/mlflow/artifacts"
    mlflow_auth: false
  grafana_enabled: false
EOF_VARIABLES

  case "$TLS_MODE" in
    letsencrypt)
      printf '  tls_acme_email: %s\n' \
        "$(yaml_dq "${TLS_ACME_EMAIL}")" >> "$VARS_FILE"
      ;;
    provided)
      printf '  tls_cert_dir: %s\n' \
        "$(yaml_dq "${TLS_CERT_DIR}")" >> "$VARS_FILE"
      ;;
  esac

  if [[ "$IDENTITY_ENABLED" == "true" ]]; then
    cat >> "$VARS_FILE" <<EOF_IDENTITY

  identity:
    enabled: true
    namespace: $(yaml_dq "${KEYCLOAK_NAMESPACE}")
    realm: $(yaml_dq "${KEYCLOAK_REALM}")
    admin_user: $(yaml_dq "${KEYCLOAK_ADMIN_USER}")
    bootstrap_admin_password_file: $(yaml_dq "${KEYCLOAK_ADMIN_PASSWORD_FILE}")
    keycloak_public_url: $(yaml_dq "${scheme}://${PUBLIC_HOST}/keycloak")
    postgres_storage_class: $(yaml_dq "${STORAGE_CLASS}")
    postgres_storage_size: "10Gi"
EOF_IDENTITY
  fi

  cat >> "$VARS_FILE" <<EOF_OIDC

oidc:
  oidc_enabled: ${IDENTITY_ENABLED}
  oidc_issuer_url: $(yaml_dq "${oidc_issuer_url}")
  oidc_client_id: $(yaml_dq "${oidc_client_id}")
  oidc_client_secret_file: $(yaml_dq "${oidc_client_secret_file}")
  oidc_identity_namespace: $(yaml_dq "${oidc_identity_namespace}")
  oidc_scope:
    - "openid"
    - "profile"
    - "email"
  oidc_username_claim: "preferred_username"
  oidc_groups_claim: "groups"
  oidc_tls_verify: ${IDENTITY_ENABLED}
EOF_OIDC

  # This is a top-level list consumed by the JupyterHub and workshop roles.
  printf '\nfl_workshop_client_hosts:\n' >> "$VARS_FILE"

  local worker_index
  for worker_index in "${!WORKER_HOSTS[@]}"; do
    printf '  - %s-worker-%s\n' \
      "$DEPLOYMENT_TIER" "$((worker_index + 1))" >> "$VARS_FILE"
  done

  chmod 600 "$VARS_FILE"
}


keycloak_discovery_url() {
  printf 'https://%s/keycloak/realms/master/.well-known/openid-configuration' \
    "$PUBLIC_HOST"
}

trusted_keycloak_tls_ready() {
  local endpoint
  endpoint="$(keycloak_discovery_url)"

  curl --fail --silent --show-error \
    --connect-timeout 10 --max-time 20 \
    "$endpoint" >/dev/null 2>&1
}

keycloak_acme_rate_limited() {
  local output

  # Read-only inspection of cert-manager's existing ACME Order resources.
  # The default Ansible callback is selected explicitly because the repository
  # callback suppresses ad-hoc command stdout.
  KEYCLOAK_ACME_RATE_LIMIT_RETRY_AFTER=""
  output="$(
    ANSIBLE_NOCOLOR=1 ANSIBLE_STDOUT_CALLBACK=default \
      ansible -o -i "$INVENTORY" "${DEPLOYMENT_TIER}_server" -b \
        -m command -a \
        "k3s kubectl -n ${KEYCLOAK_NAMESPACE} get order -o json" 2>&1
  )" || return 1

  [[ "$output" == *"acme:error:rateLimited"* ]] || return 1

  if [[ "$output" =~ retry[[:space:]]after[[:space:]]([0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]][0-9]{2}:[0-9]{2}:[0-9]{2}[[:space:]]UTC) ]]; then
    KEYCLOAK_ACME_RATE_LIMIT_RETRY_AFTER="${BASH_REMATCH[1]}"

    # ISO-8601 UTC timestamps sort chronologically as strings. Do not report
    # a historical failed Order as an active rate limit.
    [[ "$KEYCLOAK_ACME_RATE_LIMIT_RETRY_AFTER" > "$(TZ=UTC date '+%Y-%m-%d %H:%M:%S UTC')" ]] ||
      return 1
  else
    KEYCLOAK_ACME_RATE_LIMIT_RETRY_AFTER="a time reported by cert-manager"
  fi

  return 0
}


keycloak_cert_manager_backoff_active() {
  local output failed_attempts failure_time retry_after

  # cert-manager records failed issuance attempts on the Certificate. It retries
  # automatically with exponential backoff: 1h, 2h, 4h, 8h, capped at 32h.
  KEYCLOAK_CERT_MANAGER_BACKOFF_RETRY_AFTER=""
  output="$(
    ANSIBLE_NOCOLOR=1 ANSIBLE_STDOUT_CALLBACK=default \
      ansible -o -i "$INVENTORY" "${DEPLOYMENT_TIER}_server" -b \
        -m command -a \
        "k3s kubectl -n ${KEYCLOAK_NAMESPACE} get certificate keycloak-tls -o jsonpath='{.status.failedIssuanceAttempts}{\"|\"}{.status.lastFailureTime}'" \
        2>&1
  )" || return 1

  [[ "$output" =~ ([0-9]+)\|([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z) ]] ||
    return 1

  failed_attempts="${BASH_REMATCH[1]}"
  failure_time="${BASH_REMATCH[2]}"

  retry_after="$(
    python3 - "$failure_time" "$failed_attempts" <<'PYTHON'
from datetime import datetime, timedelta, timezone
import sys

failure_time = datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
failed_attempts = int(sys.argv[2])
backoff_hours = min(2 ** (failed_attempts - 1), 32)
retry_after = failure_time + timedelta(hours=backoff_hours)

if retry_after > datetime.now(timezone.utc):
    print(retry_after.strftime("%Y-%m-%d %H:%M:%S UTC"))
PYTHON
  )" || return 1

  [[ -n "$retry_after" ]] || return 1
  KEYCLOAK_CERT_MANAGER_BACKOFF_RETRY_AFTER="$retry_after"
  return 0
}

show_keycloak_tls_status() {
  local endpoint
  endpoint="$(keycloak_discovery_url)"

  printf '\nKeycloak TLS certificate status\n'
  printf '%s\n' '--------------------------------'
  printf 'Hostname:      %s\n' "$PUBLIC_HOST"
  printf 'Endpoint:      %s\n' "$endpoint"

  if trusted_keycloak_tls_ready; then
    printf 'Status:        READY\n'
    printf 'Public TLS:    TRUSTED\n'
    printf 'Next action:   Select "Resume managed OIDC deployment".\n'
    return 0
  fi

  if keycloak_acme_rate_limited; then
    printf "Status:        RATE LIMITED BY LET'S ENCRYPT\n"
    printf 'Public TLS:    NOT YET TRUSTED\n'
    printf 'Retry after:   %s\n' "$KEYCLOAK_ACME_RATE_LIMIT_RETRY_AFTER"
    printf 'Next action:   Do not rerun deployment before the retry time.\n'
    printf '               cert-manager will retry certificate issuance automatically.\n'
    return 1
  fi

  if keycloak_cert_manager_backoff_active; then
    printf 'Status:        CERT-MANAGER RETRY BACKOFF\n'
    printf 'Public TLS:    NOT YET TRUSTED\n'
    printf 'Retry after:   %s\n' "$KEYCLOAK_CERT_MANAGER_BACKOFF_RETRY_AFTER"
    printf 'Next action:   Do not recreate certificate resources.\n'
    printf '               cert-manager will retry issuance automatically after this time.\n'
    return 1
  fi

  printf 'Status:        NOT YET READY\n'
  printf 'Public TLS:    NOT YET TRUSTED\n'
  printf 'Next action:   Wait, then check again or resume deployment.\n'
  return 1
}

wait_for_trusted_keycloak_tls() {
  local wait_seconds=900
  local poll_seconds=15
  local elapsed=0

  info "Platform and identity deployment completed."
  info "Waiting for a trusted TLS certificate for ${PUBLIC_HOST}."
  info "This may take up to 15 minutes. Certificate status will be checked every ${poll_seconds} seconds."

  while (( elapsed < wait_seconds )); do
    if trusted_keycloak_tls_ready; then
      info "Trusted TLS certificate verified. Continuing with Keycloak bootstrap and JupyterHub deployment."
      return 0
    fi

    if keycloak_acme_rate_limited; then
      warn "Let's Encrypt certificate issuance is rate-limited."
      warn "No new certificate can be issued before ${KEYCLOAK_ACME_RATE_LIMIT_RETRY_AFTER}."
      warn "Managed OIDC deployment will remain paused; cert-manager will retry automatically."
      return 1
    fi

    if keycloak_cert_manager_backoff_active; then
      warn "cert-manager is waiting before its next certificate issuance attempt."
      warn "Automatic retry is scheduled after ${KEYCLOAK_CERT_MANAGER_BACKOFF_RETRY_AFTER}."
      warn "Managed OIDC deployment will remain paused; do not recreate certificate resources."
      return 1
    fi

    printf '[INFO] Certificate not yet trusted; waiting... (%sm/%sm)\n' \
      "$((elapsed / 60))" "$((wait_seconds / 60))"
    sleep "$poll_seconds"
    ((elapsed += poll_seconds))
  done

  warn "Trusted TLS was not available after 15 minutes."
  return 1
}

keycloak_tls_recovery_menu() {
  local choice

  while true; do
    digitafrica_ui_heading "Recovery / Managed-Keycloak OIDC"
    digitafrica_ui_warning "Deployment paused: trusted TLS is not yet available."
    digitafrica_ui_section "INSPECT"
    digitafrica_ui_option 1 "Check Keycloak TLS certificate status"
    digitafrica_ui_section "CONTINUE"
    digitafrica_ui_option 2 "Resume managed OIDC deployment"
    digitafrica_ui_note "Continues only after trusted TLS is verified."
    digitafrica_ui_section "PAUSE"
    digitafrica_ui_option 3 "Exit with deployment paused"
    digitafrica_ui_note "Resume later from the administrator menu."
    printf '\n'

    prompt_choice choice "Choose an action" "1" 1 2 3

    case "$choice" in
      1)
        if show_keycloak_tls_status; then
          :
        fi
        ;;
      2)
        if trusted_keycloak_tls_ready; then
          info "Trusted TLS certificate verified. Resuming managed OIDC deployment."
          return 0
        fi
        warn "Trusted TLS is not ready yet. No bootstrap or application changes were made."
        ;;
      3)
        MANAGED_DEPLOYMENT_PAUSED="true"
        info "Deployment remains paused. Re-run the wizard when you are ready to resume."
        return 0
        ;;
    esac
  done
}

load_saved_managed_oidc_configuration() {
  local tier="$1"
  local inventory_json
  local -a saved_values

  case "$tier" in
    tier1|tier2)
      DEPLOYMENT_TIER="$tier"
      ;;
    *)
      die "Unsupported deployment tier for managed OIDC resume: ${tier}"
      ;;
  esac

  WORKSHOP_DIR="${WORKSHOP_ROOT}/${DEPLOYMENT_TIER}"
  INVENTORY="${WORKSHOP_DIR}/hosts.ini"
  VARS_DIR="${WORKSHOP_DIR}/group_vars"
  VARS_FILE="${VARS_DIR}/all.yml"

  [[ -f "$INVENTORY" ]] ||
    die "Saved ${DEPLOYMENT_TIER} inventory is missing: ${INVENTORY}"
  [[ -f "$VARS_FILE" ]] ||
    die "Saved ${DEPLOYMENT_TIER} variables are missing: ${VARS_FILE}"

  inventory_json="$(
    ansible-inventory -i "$INVENTORY" \
      --host "${DEPLOYMENT_TIER}-server"
  )" || die "Could not read the saved ${DEPLOYMENT_TIER} Ansible configuration."

  mapfile -t saved_values < <(
    python3 -c '
import json
import sys
from urllib.parse import urlsplit

data = json.load(sys.stdin)
try:
    deployment = data[sys.argv[1]]
    jupyterhub = deployment["jupyterhub"]
    identity = deployment["identity"]
    public_url = urlsplit(jupyterhub["jupyterhub_public_url"])

    if public_url.scheme != "https" or public_url.path.rstrip("/") != "/jupyter":
        raise ValueError("jupyterhub_public_url must be an HTTPS /jupyter URL")
    if not public_url.netloc:
        raise ValueError("jupyterhub_public_url has no public host")
    if deployment["profile"] != "managed-keycloak-oidc":
        raise ValueError("profile is not managed-keycloak-oidc")
    if identity["enabled"] is not True:
        raise ValueError("identity.enabled is not true")

    values = [
        deployment["profile"],
        deployment["tls_mode"],
        public_url.netloc,
        identity["namespace"],
        identity["realm"],
        identity["admin_user"],
        identity["bootstrap_admin_password_file"],
    ]
except (KeyError, TypeError, ValueError) as error:
    raise SystemExit(f"Saved configuration is not a valid managed OIDC deployment: {error}")

for value in values:
    print(value)
' "$DEPLOYMENT_TIER" <<<"$inventory_json"
  )

  [[ "${#saved_values[@]}" == 7 ]] ||
    die "Could not load the saved managed OIDC configuration from ${VARS_FILE}."

  PROFILE="${saved_values[0]}"
  TLS_MODE="${saved_values[1]}"
  PUBLIC_HOST="${saved_values[2]}"
  KEYCLOAK_NAMESPACE="${saved_values[3]}"
  KEYCLOAK_REALM="${saved_values[4]}"
  KEYCLOAK_ADMIN_USER="${saved_values[5]}"
  KEYCLOAK_ADMIN_PASSWORD_FILE="${saved_values[6]}"
  IDENTITY_ENABLED="true"

  [[ "$TLS_MODE" == "letsencrypt" || "$TLS_MODE" == "provided" ]] ||
    die "Saved managed OIDC configuration has unsupported TLS mode: ${TLS_MODE}"
  [[ -r "$KEYCLOAK_ADMIN_PASSWORD_FILE" ]] ||
    die "Saved Keycloak administrator password file is missing or unreadable: ${KEYCLOAK_ADMIN_PASSWORD_FILE}"
}

resume_managed_oidc_deployment() {
  local tier="$1"

  require_command ansible
  require_command ansible-inventory
  require_command curl
  require_command python3

  load_saved_managed_oidc_configuration "$tier"

  info "Resuming managed OIDC deployment for ${DEPLOYMENT_TIER}."
  info "Platform and identity phases will not be rerun."

  if ! trusted_keycloak_tls_ready; then
    if show_keycloak_tls_status; then
      :
    fi
    keycloak_tls_recovery_menu
    [[ "$MANAGED_DEPLOYMENT_PAUSED" == "false" ]] ||
      return 0
  fi

  run_managed_oidc_post_tls

  info "Managed OIDC deployment resumed successfully."

  if confirm "Run the read-only health check now?"; then
    DIGITAFRICA_INVENTORY="$INVENTORY" \
    DIGITAFRICA_DEPLOYMENT_GROUP="${DEPLOYMENT_TIER}_server" \
      "$HEALTH_SCRIPT" all
  fi
}

run_managed_oidc_post_tls() {
  local keycloak_url jupyterhub_url secret_root

  keycloak_url="https://${PUBLIC_HOST}/keycloak"
  jupyterhub_url="https://${PUBLIC_HOST}/jupyter"
  secret_root="${REPO_ROOT}/secrets/keycloak/${PUBLIC_HOST}/${KEYCLOAK_REALM}"

  KEYCLOAK_ADMIN_PASSWORD_FILE="$KEYCLOAK_ADMIN_PASSWORD_FILE" \
    "$KEYCLOAK_BOOTSTRAP" \
      --server-url "$keycloak_url" \
      --realm "$KEYCLOAK_REALM" \
      --admin-user "$KEYCLOAK_ADMIN_USER" \
      --realm-manager-secret-output \
        "${secret_root}/realm-manager-client.secret" \
      --jupyterhub-client-id "jupyterhub" \
      --jupyterhub-secret-output \
        "${secret_root}/jupyterhub-client.secret" \
      --jupyterhub-redirect-uri \
        "${jupyterhub_url}/hub/oauth_callback" \
      --jupyterhub-web-origin "https://${PUBLIC_HOST}"

  DIGITAFRICA_INVENTORY="$INVENTORY" \
    "$DEPLOY_SCRIPT" "$DEPLOYMENT_TIER" applications
}

run_managed_oidc_deployment() {
  require_command curl
  require_command ansible
  require_command python3

  DIGITAFRICA_INVENTORY="$INVENTORY" \
    "$DEPLOY_SCRIPT" "$DEPLOYMENT_TIER" platform

  DIGITAFRICA_INVENTORY="$INVENTORY" \
    "$DEPLOY_SCRIPT" "$DEPLOYMENT_TIER" identity

  if ! wait_for_trusted_keycloak_tls; then
    keycloak_tls_recovery_menu
    [[ "$MANAGED_DEPLOYMENT_PAUSED" == "false" ]] ||
      return 0
  fi

  run_managed_oidc_post_tls
}

run_deployment() {
  if [[ "$IDENTITY_ENABLED" == "true" ]]; then
    run_managed_oidc_deployment
  else
    DIGITAFRICA_INVENTORY="$INVENTORY" \
      "$DEPLOY_SCRIPT" "$DEPLOYMENT_TIER" full
  fi

  [[ "$MANAGED_DEPLOYMENT_PAUSED" == "false" ]] || return 0

  info "Managed deployment completed."

  if confirm "Run the read-only health check now?"; then
    DIGITAFRICA_INVENTORY="$INVENTORY" \
    DIGITAFRICA_DEPLOYMENT_GROUP="${DEPLOYMENT_TIER}_server" \
      "$HEALTH_SCRIPT" all
  fi
}

show_summary() {
  printf '\nDeployment tier : %s\n' "$DEPLOYMENT_TIER"
  printf 'Profile         : %s\n' "$PROFILE"
  printf 'Central server  : %s\n' "$CENTRAL_HOST"
  printf 'Public host     : %s\n' "$PUBLIC_HOST"
  printf 'TLS mode        : %s\n' "$TLS_MODE"
  printf 'Inventory       : %s\n' "$INVENTORY"
  printf 'Variables       : %s\n' "$VARS_FILE"

  if [[ "$IDENTITY_ENABLED" == "true" ]]; then
    printf 'Keycloak URL    : https://%s/keycloak\n' "$PUBLIC_HOST"
    printf 'JupyterHub URL  : https://%s/jupyter\n' "$PUBLIC_HOST"
  fi
}

main() {
  case "${1:-}" in
    --deploy)
      RUN_DEPLOYMENT="true"
      ;;
    --resume-managed-oidc)
      [[ "$#" == 2 ]] ||
        die "Usage: scripts/admin/setup-wizard.sh --resume-managed-oidc <tier1|tier2>"
      cd "$REPO_ROOT"
      check_prerequisites
      resume_managed_oidc_deployment "$2"
      return 0
      ;;
    ""|--configure)
      ;;
    -h|--help|help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "Unknown option: $1"
      ;;
  esac

  if [[ -t 0 ]]; then
    digitafrica_ui_heading "Welcome to DIGITAfrica infrastructure setup"
    digitafrica_ui_note "Choose a tier and profile, review configuration, then confirm changes."
    digitafrica_ui_note "Generated configuration and secrets are local-only; never commit them."
  fi

  cd "$REPO_ROOT"
  check_prerequisites
  if ! choose_deployment_tier; then
    info "Setup cancelled; no configuration files were written or deployment started."
    return 0
  fi
  choose_profile
  collect_topology
  check_ssh_access
  prepare_keycloak_admin_password

  if ! confirm "Write the local ${DEPLOYMENT_TIER} configuration?"; then
    info "No files were written."
    exit 0
  fi

  ensure_local_git_exclude
  write_inventory
  write_variables
  show_summary

  if [[ "$RUN_DEPLOYMENT" == "true" ]] &&
     confirm "Start the selected deployment now?"; then
    run_deployment
  fi
}

main "$@"
