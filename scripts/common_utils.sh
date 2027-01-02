#!/bin/bash
# Common utility functions for BRS scripts

# Append BINARIES_PATH (default /tmp) so installed jq/kubectl/ibmcloud are found
# without shadowing system binaries or test mocks earlier on PATH.
if [[ ":${PATH}:" != *":${BINARIES_PATH:-/tmp}:"* ]]; then
  export PATH="${PATH}:${BINARIES_PATH:-/tmp}"
fi

# ---------------------------------------------------------------------------
# BRS endpoint sanitising.
#
# The BRS instance endpoints (extensions.endpoints.public / .private) are bare
# hostnames, e.g. <guid>.us-east.backup-recovery.cloud.ibm.com. Callers may
# nonetheless pass a value that already carries "https://" and/or a "/v2" suffix,
# which would otherwise yield "https://https://host/v2/v2" style URLs.
# These helpers accept any of those forms and always return the same result.
# ---------------------------------------------------------------------------

# brs_endpoint_host ENDPOINT — print the bare hostname.
# Strips any http(s):// scheme, then everything from the first "/" (path such as
# "/v2" and any trailing slashes), plus surrounding whitespace.
#   host                         -> host
#   https://host                 -> host
#   https://host/v2              -> host
#   https://host/v2/             -> host
#   https://https://host/v2      -> host
brs_endpoint_host() {
  local e="${1:-}"
  e="${e#"${e%%[![:space:]]*}"}"   # trim leading whitespace
  e="${e%"${e##*[![:space:]]}"}"   # trim trailing whitespace
  # Loop: tolerate a scheme that was already doubled ("https://https://host").
  while [[ "${e}" == http://* || "${e}" == https://* ]]; do
    e="${e#http://}"
    e="${e#https://}"
  done
  e="${e%%/*}"
  echo "${e}"
}

# brs_endpoint_url ENDPOINT — print "https://<host>" (scheme once, no path).
# Use for scripts that append their own "/v2/..." path.
brs_endpoint_url() {
  local host
  host=$(brs_endpoint_host "${1:-}")
  [[ -n "${host}" ]] || return 0
  echo "https://${host}"
}

# brs_endpoint_service_url ENDPOINT — print "https://<host>/v2" (scheme and /v2
# each exactly once). Use as the ibmcloud backup-recovery CLI service-url.
brs_endpoint_service_url() {
  local url
  url=$(brs_endpoint_url "${1:-}")
  [[ -n "${url}" ]] || return 0
  echo "${url}/v2"
}

# ---------------------------------------------------------------------------
# Verbose logging — all raw API responses are emitted to stderr when VERBOSE=1.
# Defined here so it is available to all scripts that source common_utils.sh.
# Individual scripts set VERBOSE="${VERBOSE:-0}" before sourcing this file,
# or rely on the VERBOSE env var set by the caller (e.g. VERBOSE=1 terraform apply).
# ---------------------------------------------------------------------------

# vlog LABEL JSON — print label + pretty-printed JSON to stderr when verbose.
# Safe to call even before VERBOSE is set (defaults to off).
vlog() {
  [[ "${VERBOSE:-0}" == "1" ]] || return 0
  local label="$1"
  local body="$2"
  echo "[VERBOSE] ${label}:" >&2
  echo "${body}" | jq '.' 2>/dev/null >&2 || echo "${body}" >&2
}

# retry_cmd MAX_ATTEMPTS SLEEP_SECS COMMAND...
# Retries idempotent CLI commands on transient network/API timeouts.
# Retries all non-zero exits (matching error strings is brittle across CLI versions).
# Captures stdout and emits it only on success so failed attempts never leak partial output.
retry_cmd() {
  local max_attempts="$1"
  local sleep_secs="$2"
  shift 2
  local cmd_label="$1${2:+ $2}"
  if [ "${3:-}" != "" ] && [[ "${3}" != -* ]]; then
    cmd_label="${cmd_label} $3"
  fi
  local attempt=1
  local out
  while true; do
    if out=$("$@"); then
      [ -z "${out}" ] || printf '%s\n' "${out}"
      return 0
    fi
    # Surface stdout from failed attempts to stderr (e.g. ibmcloud CLI prints
    # "FAILED" and the error reason to stdout) without leaking into callers' stdout.
    [ -z "${out}" ] || printf '%s\n' "${out}" >&2
    if [ "${attempt}" -ge "${max_attempts}" ]; then
      echo "ERROR: Command '${cmd_label}' failed after ${attempt} attempts." >&2
      return 1
    fi
    echo "WARN: Attempt ${attempt}/${max_attempts} failed; retrying in ${sleep_secs}s..." >&2
    sleep "${sleep_secs}"
    attempt=$((attempt + 1))
  done
}

# Get IAM token from IBM Cloud.
# Usage: get_iam_token API_KEY ENDPOINT_TYPE
# Returns: IAM access token
#
# Reuses a caller-provided IAM_TOKEN environment variable when it holds a real
# token, otherwise exchanges the API key for a fresh token via curl (also used
# for token refresh during long-running polling and for destroy-time
# provisioners). To force a fresh token exchange (e.g. during refresh), callers
# must `unset IAM_TOKEN` before invoking this function.
get_iam_token() {
  local api_key=$1
  local endpoint_type=$2

  if [[ -n "${IAM_TOKEN:-}" && "${IAM_TOKEN}" != "null" ]]; then
    echo "${IAM_TOKEN}"
    return 0
  fi

  local iam_endpoint="${IBMCLOUD_IAM_API_ENDPOINT:-iam.cloud.ibm.com}"
  iam_endpoint=${iam_endpoint#https://}

  if [[ "$iam_endpoint" == "iam.cloud.ibm.com" && "$endpoint_type" == "private" ]]; then
    iam_endpoint="private.${iam_endpoint}"
  fi

  local response
  response=$(curl --connect-timeout 10 --max-time 30 --retry 3 --retry-delay 2 --retry-connrefused \
    -s -X POST "https://${iam_endpoint}/identity/token" \
    --header 'Content-Type: application/x-www-form-urlencoded' \
    --header 'Accept: application/json' \
    --data-urlencode 'grant_type=urn:ibm:params:oauth:grant-type:apikey' \
    --data-urlencode "apikey=${api_key}") || {  # pragma: allowlist secret
    echo "IAM Error: curl token exchange request failed." >&2
    exit 1
  }

  if echo "$response" | jq -e 'has("errorMessage")' > /dev/null; then
    echo "IAM Error: $(echo "$response" | jq -r '.errorMessage')" >&2
    exit 1
  fi

  # Validate the exchange actually produced a token.
  local token
  token=$(echo "$response" | jq -r '.access_token // empty')
  if [[ -z "$token" ]]; then
    echo "IAM Error: token exchange did not return an access_token." >&2
    echo "Response: $response" >&2
    exit 1
  fi

  echo "$token"
}

# Derive the IBM Cloud API endpoint from a BRS instance endpoint URL.
# Usage: get_ibmcloud_api_endpoint BRS_ENDPOINT_OR_URL
# Returns: "private.test.cloud.ibm.com" / "test.cloud.ibm.com" for test endpoints,
#          "private.cloud.ibm.com" / "cloud.ibm.com" for production endpoints.
#
# Examples:
#   32ea8bb2-fe6c-4712-b02c-25ddc33110b6.us-east.backup-recovery.test.cloud.ibm.com
#     → test.cloud.ibm.com
#   32ea8bb2-fe6c-4712-b02c-25ddc33110b6.private.us-south.backup-recovery.cloud.ibm.com
#     → private.cloud.ibm.com
#   32ea8bb2-fe6c-4712-b02c-25ddc33110b6.us-south.backup-recovery.cloud.ibm.com
#     → cloud.ibm.com
get_ibmcloud_api_endpoint() {
  local brs_endpoint="$1"
  local host
  host=$(brs_endpoint_host "${brs_endpoint}")
  local base="cloud.ibm.com"
  if [[ "$host" == *"test.cloud.ibm.com"* ]]; then
    base="test.cloud.ibm.com"
  fi
  if [[ "$host" == *".private."* || "$host" == "private."* ]]; then
    echo "private.${base}"
  else
    echo "${base}"
  fi
}

# IBM Cloud's private Accounts/BSS endpoint (private.<region>.accounts.cloud.ibm.com)
# is only hosted in us-south and us-east; other regions return NXDOMAIN during
# `ibmcloud login -a private.cloud.ibm.com -r <region>`.
private_accounts_region() {
  case "${1:-}" in
    us-south|us-east) echo "$1" ;;
    *) echo "us-south" ;;
  esac
}

# Authenticate with ibmcloud CLI and target the requested region (and optional
# resource group). When private mode is requested without an explicit endpoint,
# authenticates against private.cloud.ibm.com using a supported private Accounts
# region (us-south/us-east), switches target region if needed, and falls back to
# the default public endpoint if private login/targeting fails (e.g. non-CSE
# runners or CLI private regional restrictions).
# Usage: ibmcloud_login_target REGION RESOURCE_GROUP_ID WANT_PRIVATE [EXPLICIT_ENDPOINT]
ibmcloud_login_target() {
  local region="$1"
  local resource_group="${2:-}"
  local want_private="${3:-false}"
  local explicit_endpoint="${4:-}"
  local login_region="${region}"

  if [ -n "${explicit_endpoint}" ]; then
    if [[ "${explicit_endpoint}" == private.* ]]; then
      login_region=$(private_accounts_region "${region}")
    fi
    local -a args=(-a "${explicit_endpoint}" -r "${login_region}" -q)
    if [ -n "${resource_group}" ]; then
      args+=(-g "${resource_group}")
    fi
    retry_cmd 3 10 ibmcloud login "${args[@]}" >&2
    if [ "${login_region}" != "${region}" ]; then
      retry_cmd 3 5 ibmcloud target -r "${region}" -q >&2
    fi
    return 0
  fi

  if [ "${want_private}" = "true" ]; then
    login_region=$(private_accounts_region "${region}")
    local -a priv_args=(-a "private.cloud.ibm.com" -r "${login_region}" -q)
    if [ -n "${resource_group}" ]; then
      priv_args+=(-g "${resource_group}")
    fi
    if ibmcloud login "${priv_args[@]}" >&2; then
      if [ "${login_region}" = "${region}" ] || ibmcloud target -r "${region}" -q >&2; then
        return 0
      fi
    fi
    echo "WARNING: Private ibmcloud login/targeting for region '${region}' failed; falling back to default public endpoint." >&2
  fi

  local -a pub_args=(-r "${region}" -q)
  if [ -n "${resource_group}" ]; then
    pub_args+=(-g "${resource_group}")
  fi
  retry_cmd 3 10 ibmcloud login "${pub_args[@]}" >&2
}

# Create an isolated IBMCLOUD_HOME directory with per-plugin private config.json
# copies and symlinked plugin binaries so parallel CLI invocations never race on
# ~/.bluemix/config.json or ~/.bluemix/plugins/<plugin>/config.json.
# Sets ISOLATED_IBMCLOUD_HOME and exports IBMCLOUD_HOME; caller should register
# an EXIT trap or let this helper install one.
ISOLATED_IBMCLOUD_HOME=""
init_isolated_ibmcloud_home() {
  local orig_home="${IBMCLOUD_HOME:-${HOME}}"
  local bin_dir="${BINARIES_PATH:-/tmp}"
  ISOLATED_IBMCLOUD_HOME="$(mktemp -d)"
  trap 'rm -rf "${ISOLATED_IBMCLOUD_HOME}"' EXIT
  local src_base pdir pname item iname
  for src_base in "${orig_home}" "${bin_dir}"; do
    [ -d "${src_base}/.bluemix/plugins" ] || continue
    mkdir -p "${ISOLATED_IBMCLOUD_HOME}/.bluemix/plugins"
    if [ -f "${src_base}/.bluemix/plugins/config.json" ] && [ ! -f "${ISOLATED_IBMCLOUD_HOME}/.bluemix/plugins/config.json" ]; then
      cp "${src_base}/.bluemix/plugins/config.json" "${ISOLATED_IBMCLOUD_HOME}/.bluemix/plugins/config.json"
    fi
    for pdir in "${src_base}/.bluemix/plugins"/*/; do
      [ -d "$pdir" ] || continue
      pname="$(basename "$pdir")"
      [ -d "${ISOLATED_IBMCLOUD_HOME}/.bluemix/plugins/${pname}" ] && continue
      mkdir -p "${ISOLATED_IBMCLOUD_HOME}/.bluemix/plugins/${pname}"
      for item in "${pdir}"*; do
        [ -e "$item" ] || continue
        iname="$(basename "$item")"
        if [ "$iname" = "config.json" ]; then
          cp "$item" "${ISOLATED_IBMCLOUD_HOME}/.bluemix/plugins/${pname}/${iname}"
        else
          ln -s "$item" "${ISOLATED_IBMCLOUD_HOME}/.bluemix/plugins/${pname}/${iname}"
        fi
      done
    done
  done
  export IBMCLOUD_HOME="${ISOLATED_IBMCLOUD_HOME}"
}

# Ensure KUBECONFIG points to an existing file on ephemeral destroy runners.
# Fast path: existing file. Fallback 1: ibmcloud ks cluster config --admin.
# Fallback 2: minimal 0600 kubeconfig built from CLUSTER_ENDPOINT + CLUSTER_TOKEN.
ensure_kubeconfig() {
  if [ -n "${KUBECONFIG:-}" ] && [ -f "${KUBECONFIG}" ]; then
    return 0
  fi

  if [ -n "${CLUSTER_ID:-}" ] && [ -n "${CLUSTER_REGION:-}" ] && [ -n "${IBMCLOUD_API_KEY:-}" ] && command -v ibmcloud >/dev/null 2>&1; then # pragma: allowlist secret
    echo "KUBECONFIG missing/stale — refreshing cluster config for ${CLUSTER_ID} via ibmcloud ks..." >&2
    init_isolated_ibmcloud_home
    export IBMCLOUD_API_KEY
    local want_private="false"
    if [ "${CLUSTER_ENDPOINT_TYPE:-}" = "private" ]; then
      want_private="true"
    fi
    if ibmcloud_login_target "${CLUSTER_REGION}" "${CLUSTER_RESOURCE_GROUP_ID:-}" "${want_private}" "${IBMCLOUD_API_ENDPOINT:-}"; then
      local tmp_kc="${ISOLATED_IBMCLOUD_HOME}/kubeconfig.yml"
      : > "${tmp_kc}"
      chmod 600 "${tmp_kc}"
      export KUBECONFIG="${tmp_kc}"
      local -a ks_args=(ks cluster config --cluster "${CLUSTER_ID}" --admin -q)
      if [ -n "${CLUSTER_ENDPOINT_TYPE:-}" ] && [ "${CLUSTER_ENDPOINT_TYPE}" != "default" ]; then
        ks_args+=(--endpoint "${CLUSTER_ENDPOINT_TYPE}")
      fi
      if retry_cmd 3 5 ibmcloud "${ks_args[@]}" >&2 && [ -s "${KUBECONFIG}" ]; then
        return 0
      fi
    fi
  fi

  if [ -n "${CLUSTER_ENDPOINT:-}" ] && [ -n "${CLUSTER_TOKEN:-}" ]; then
    echo "KUBECONFIG missing/stale — building temporary kubeconfig from CLUSTER_ENDPOINT + CLUSTER_TOKEN..." >&2
    if [ -z "${ISOLATED_IBMCLOUD_HOME}" ] || [ ! -d "${ISOLATED_IBMCLOUD_HOME}" ]; then
      ISOLATED_IBMCLOUD_HOME="$(mktemp -d)"
      trap 'rm -rf "${ISOLATED_IBMCLOUD_HOME}"' EXIT
    fi
    local tmp_kc="${ISOLATED_IBMCLOUD_HOME}/token-kubeconfig.yml"
    umask 077
    cat > "${tmp_kc}" <<KCEOF
apiVersion: v1
kind: Config
clusters:
- name: target
  cluster:
    server: ${CLUSTER_ENDPOINT}
    insecure-skip-tls-verify: true
contexts:
- name: target
  context:
    cluster: target
    user: brsagent
current-context: target
users:
- name: brsagent
  user:
    token: ${CLUSTER_TOKEN}
KCEOF
    chmod 600 "${tmp_kc}"
    export KUBECONFIG="${tmp_kc}"
    return 0
  fi

  return 1
}
