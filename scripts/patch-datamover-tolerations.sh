#!/bin/bash
# patch-datamover-tolerations.sh
#
# Configurable stopgap for tainted worker nodes:
# Patches the cohesity-dm DaemonSet with user-specified tolerations once
# BRS has registered the source cluster and deployed the agent.
#
# Environment variables:
#   KUBECONFIG       — path to kubeconfig file (optional)
#   CLUSTER_ENDPOINT — cluster API server endpoint (optional, e.g. https://...)
#   CLUSTER_TOKEN    — bearer token for Kubernetes API (optional)
#   TOLERATIONS_JSON — JSON array of toleration objects
#   BINARIES_PATH    — directory where kubectl/jq are installed (default: /tmp)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common_utils.sh
source "${SCRIPT_DIR}/common_utils.sh"

BINARIES_PATH="${BINARIES_PATH:-/tmp}"
if [[ ":${PATH}:" != *":${BINARIES_PATH}:"* ]]; then
  export PATH="${PATH}:${BINARIES_PATH}"
fi

TOLERATIONS_JSON="${TOLERATIONS_JSON:-[]}"
if [ "${TOLERATIONS_JSON}" = "[]" ] || [ -z "${TOLERATIONS_JSON}" ]; then
  echo "No datamover tolerations specified; skipping patch."
  exit 0
fi

TMP_WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_WORK_DIR}"' EXIT

# Build a 0600 temporary kubeconfig when KUBECONFIG is absent/missing so bearer
# tokens are never exposed on the kubectl command line (argv / ps).
if { [ -z "${KUBECONFIG:-}" ] || [ ! -f "${KUBECONFIG}" ]; } && [ -n "${CLUSTER_ENDPOINT:-}" ] && [ -n "${CLUSTER_TOKEN:-}" ]; then
  TMP_KC="${TMP_WORK_DIR}/kubeconfig.yml"
  (
    umask 077
    if [ -n "${CLUSTER_CA_CERT:-}" ]; then
      CA_B64=$(printf '%s' "${CLUSTER_CA_CERT}" | base64 | tr -d '\n')
      cat > "${TMP_KC}" <<KCEOF
apiVersion: v1
kind: Config
clusters:
- name: target
  cluster:
    server: ${CLUSTER_ENDPOINT}
    certificate-authority-data: ${CA_B64}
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
    else
      cat > "${TMP_KC}" <<KCEOF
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
    fi
  )
  chmod 600 "${TMP_KC}"
  export KUBECONFIG="${TMP_KC}"
fi

run_kubectl() {
  kubectl --request-timeout=10s "$@"
}

echo "=== Searching for cohesity-dm DaemonSet... ==="
AGENT_NS=""
LAST_KUBECTL_ERR=""
KUBECTL_ERR_FILE="${TMP_WORK_DIR}/kubectl.err"
WAIT_ATTEMPTS="${DATAMOVER_WAIT_ATTEMPTS:-60}"
WAIT_INTERVAL="${DATAMOVER_WAIT_INTERVAL:-2}"
for _ in $(seq 1 "${WAIT_ATTEMPTS}"); do
  if DS_NS_OUT=$(run_kubectl get ds -A --field-selector=metadata.name=cohesity-dm -o jsonpath='{.items[*].metadata.namespace}' 2>"${KUBECTL_ERR_FILE}"); then
    AGENT_NS=$(printf '%s\n' "${DS_NS_OUT}" | awk '{print $1}')
    LAST_KUBECTL_ERR=""
    if [ -n "${AGENT_NS}" ]; then
      break
    fi
  else
    LAST_KUBECTL_ERR=$(cat "${KUBECTL_ERR_FILE}" 2>/dev/null || true)
  fi
  sleep "${WAIT_INTERVAL}"
done

if [ -z "${AGENT_NS}" ]; then
  if [ -n "${LAST_KUBECTL_ERR}" ]; then
    echo "Last kubectl error: ${LAST_KUBECTL_ERR}" >&2
  fi
  if [ "${ALLOW_MISSING_DATAMOVER:-false}" = "true" ]; then
    echo "WARNING: cohesity-dm DaemonSet not found in cluster after $((WAIT_ATTEMPTS * WAIT_INTERVAL))s; skipping (ALLOW_MISSING_DATAMOVER=true)." >&2
    exit 0
  fi
  echo "ERROR: cohesity-dm DaemonSet not found in cluster after $((WAIT_ATTEMPTS * WAIT_INTERVAL))s; cannot apply datamover_tolerations." >&2
  exit 1
fi

echo "Found cohesity-dm in namespace: ${AGENT_NS}"

# Merge desired tolerations with any existing BRS-native tolerations (deduping
# identical entries) because Kubernetes strategic-merge patch replaces the full
# PodSpec.tolerations array rather than merging items.
EXISTING_TOLS=$(run_kubectl get ds cohesity-dm -n "${AGENT_NS}" -o json 2>/dev/null \
  | jq -c 'if type == "object" then (.spec.template.spec.tolerations // []) else [] end' 2>/dev/null || echo '[]')
if [ -z "${EXISTING_TOLS}" ]; then
  EXISTING_TOLS='[]'
fi
MERGED_TOLS=$(jq -cn --argjson existing "${EXISTING_TOLS}" --argjson desired "${TOLERATIONS_JSON}" \
  '($existing + $desired) | reduce .[] as $t ([]; if any(.[]; . == $t) then . else . + [$t] end)')
PATCH_PAYLOAD=$(jq -cn --argjson tols "${MERGED_TOLS}" '{"spec":{"template":{"spec":{"tolerations": $tols}}}}')

echo "Applying tolerations patch to cohesity-dm DaemonSet..."
if run_kubectl patch ds cohesity-dm -n "${AGENT_NS}" --type='strategic' -p "${PATCH_PAYLOAD}"; then
  echo "=== Successfully patched cohesity-dm DaemonSet with tolerations ==="
  exit 0
fi

# Fallback: direct HTTP PATCH to Kubernetes API server if kubectl failed
if [ -n "${CLUSTER_ENDPOINT:-}" ] && [ -n "${CLUSTER_TOKEN:-}" ]; then
  echo "kubectl patch failed; attempting direct Kubernetes API PATCH..."
  CURL_CFG="${TMP_WORK_DIR}/curl.cfg"
  (
    umask 077
    printf 'header = "Authorization: Bearer %s"\n' "${CLUSTER_TOKEN}" > "${CURL_CFG}"
  )
  chmod 600 "${CURL_CFG}"

  declare -a TLS_ARGS=()
  if [ -n "${CLUSTER_CA_CERT:-}" ]; then
    CA_FILE="${TMP_WORK_DIR}/ca.crt"
    printf '%s\n' "${CLUSTER_CA_CERT}" > "${CA_FILE}"
    TLS_ARGS=(--cacert "${CA_FILE}")
  else
    echo "WARNING: CLUSTER_CA_CERT not set; using --insecure for Kubernetes REST fallback." >&2
    TLS_ARGS=(-k)
  fi

  HTTP_CODE=$(curl --connect-timeout 10 --max-time 30 --retry 3 --retry-delay 2 --retry-connrefused \
    -sS "${TLS_ARGS[@]}" -K "${CURL_CFG}" -o /dev/null -w "%{http_code}" -X PATCH \
    -H "Content-Type: application/strategic-merge-patch+json" \
    "${CLUSTER_ENDPOINT}/apis/apps/v1/namespaces/${AGENT_NS}/daemonsets/cohesity-dm" \
    -d "${PATCH_PAYLOAD}") || HTTP_CODE="000"
  if [[ "${HTTP_CODE}" =~ ^2 ]]; then
    echo "=== Successfully patched cohesity-dm DaemonSet via Kubernetes REST API ==="
    exit 0
  fi
  echo "ERROR: Kubernetes REST API PATCH returned HTTP ${HTTP_CODE}" >&2
  exit 1
fi

echo "ERROR: Failed to patch cohesity-dm DaemonSet" >&2
exit 1
