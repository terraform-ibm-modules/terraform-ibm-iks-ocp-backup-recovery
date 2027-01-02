#!/bin/bash
# trigger_recovery.sh — POST a new recovery to the BRS API and print the recovery_id.
#
# Supports both same-cluster and cross-cluster recovery. For cross-cluster, pass
# a non-empty TARGET_SOURCE_ID; for same-cluster, pass an empty string or omit it.
#
# Usage:
#   trigger_recovery.sh URL TENANT ENDPOINT_TYPE INSTANCE_ID \
#       PG_ID SNAPSHOT_ID RECOVERY_NAME NAMESPACE_PREFIX \
#       [TARGET_SOURCE_ID] [BINARIES_PATH] [STORAGE_CLASS_MAPPING_JSON]
#
# STORAGE_CLASS_MAPPING_JSON: optional JSON array of {source,target} objects,
#   e.g. '[{"source":"ibmc-block-silver","target":"ibmc-vpc-block-metro-5iops-tier"}]'
#   Passed as storageClassMapping in kubernetesTargetParams. Required for
#   Classic-to-VPC cross-cluster recovery where source storage classes do not
#   exist on the target cluster. Omit or pass '' for same-class clusters.
#
# IBMCLOUD_API_KEY must be set as an environment variable.
#
# The recovery_id is written to stdout so callers can capture it:
#   recovery_id=$(trigger_recovery.sh ...)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common_utils.sh
source "${SCRIPT_DIR}/common_utils.sh"

if [ "$#" -lt 8 ]; then
  echo "Usage: $0 URL TENANT ENDPOINT_TYPE INSTANCE_ID PG_ID SNAPSHOT_ID RECOVERY_NAME NAMESPACE_PREFIX [TARGET_SOURCE_ID] [BINARIES_PATH] [STORAGE_CLASS_MAPPING_JSON]" >&2
  echo "Note: IBMCLOUD_API_KEY must be set as an environment variable" >&2 # pragma: allowlist secret
  exit 1
fi

if [ -z "${IBMCLOUD_API_KEY:-}" ]; then # pragma: allowlist secret
  echo "ERROR: IBMCLOUD_API_KEY environment variable is not set" >&2
  exit 1
fi

URL=$1
# Sanitise to "https://<host>" (scheme once, no path): this script appends its
# own "/v2/..." paths, so a caller-supplied "/v2" suffix must not be doubled.
URL=$(brs_endpoint_url "${URL}")
TENANT=$2
ENDPOINT_TYPE=$3
# shellcheck disable=SC2034  # Accepted for signature parity with other BRS scripts
INSTANCE_ID=$4
# Strip any composite "<tenant>::" prefix from Terraform resource IDs.
PG_ID="${5#*::}"
SNAPSHOT_ID=$6
RECOVERY_NAME=$7
NAMESPACE_PREFIX=$8
TARGET_SOURCE_ID=${9:-}
BINARIES_PATH=${10:-/tmp}
STORAGE_CLASS_MAPPING_JSON=${11:-}

if [[ ":${PATH}:" != *":${BINARIES_PATH}:"* ]]; then
  export PATH="${PATH}:${BINARIES_PATH}"
fi
VERBOSE="${VERBOSE:-1}"

if [ -n "${TARGET_SOURCE_ID}" ] && ! [[ "${TARGET_SOURCE_ID}" =~ ^[0-9]+$ ]]; then
  echo "ERROR: TARGET_SOURCE_ID must be numeric, got '${TARGET_SOURCE_ID}'" >&2
  exit 1
fi

if [ -n "${STORAGE_CLASS_MAPPING_JSON}" ] && [ "${STORAGE_CLASS_MAPPING_JSON}" != "[]" ]; then
  if ! printf '%s' "${STORAGE_CLASS_MAPPING_JSON}" | jq -e 'type == "array"' >/dev/null 2>&1; then
    echo "ERROR: STORAGE_CLASS_MAPPING_JSON must be a valid JSON array" >&2
    exit 1
  fi
fi

echo "=== trigger_recovery.sh ===" >&2
echo "PG ID:           ${PG_ID}" >&2
echo "Snapshot ID:     ${SNAPSHOT_ID}" >&2
echo "Recovery name:   ${RECOVERY_NAME}" >&2
echo "Namespace prefix: ${NAMESPACE_PREFIX}" >&2
if [ -n "${TARGET_SOURCE_ID}" ]; then
  echo "Target source ID: ${TARGET_SOURCE_ID} (cross-cluster)" >&2
else
  echo "Recovery type:   same-cluster" >&2
fi
if [ -n "${STORAGE_CLASS_MAPPING_JSON}" ] && [ "${STORAGE_CLASS_MAPPING_JSON}" != "[]" ]; then
  echo "Storage class mapping: ${STORAGE_CLASS_MAPPING_JSON}" >&2
fi

IAM_TOKEN=$(get_iam_token "${IBMCLOUD_API_KEY}" "${ENDPOINT_TYPE}") # pragma: allowlist secret

# Build the recovery payload safely via jq (prevents JSON injection from special
# characters in recovery names, prefixes, or IDs).
if [ -n "${TARGET_SOURCE_ID}" ]; then
  RECOVERY_TARGET_CONFIG=$(jq -cn --argjson sid "${TARGET_SOURCE_ID}" \
    '{recoverToNewSource: true, newSourceConfig: {source: {id: $sid}}}')
else
  RECOVERY_TARGET_CONFIG='{"recoverToNewSource": false}'
fi

STORAGE_CLASS_ARG="null"
if [ -n "${STORAGE_CLASS_MAPPING_JSON}" ] && [ "${STORAGE_CLASS_MAPPING_JSON}" != "[]" ]; then
  STORAGE_CLASS_ARG="${STORAGE_CLASS_MAPPING_JSON}"
fi

RECOVERY_PAYLOAD=$(jq -cn \
  --arg name "${RECOVERY_NAME}" \
  --arg snapshotId "${SNAPSHOT_ID}" \
  --arg pgId "${PG_ID}" \
  --arg nsPrefix "${NAMESPACE_PREFIX}" \
  --argjson targetCfg "${RECOVERY_TARGET_CONFIG}" \
  --argjson scMapping "${STORAGE_CLASS_ARG}" '
  {
    name: $name,
    snapshotEnvironment: "kKubernetes",
    kubernetesParams: {
      recoveryAction: "RecoverNamespaces",
      objects: [{snapshotId: $snapshotId, protectionGroupId: $pgId}],
      recoverNamespaceParams: {
        targetEnvironment: "kKubernetes",
        kubernetesTargetParams: (
          {
            objects: [{snapshotId: $snapshotId, protectionGroupId: $pgId}],
            recoveryTargetConfig: $targetCfg,
            renameRecoveredNamespacesParams: {prefix: $nsPrefix}
          }
          + (if $scMapping != null then {storageClass: {useStorageClassMapping: true, storageClassMapping: $scMapping}} else {} end)
        )
      }
    }
  }
')

echo "Triggering recovery..." >&2
vlog "POST /v2/data-protect/recoveries payload" "${RECOVERY_PAYLOAD}"

# Do not use curl --retry on POST /recoveries: if the server accepts the request
# and the response times out, retrying would trigger a duplicate recovery job.
response=$(curl --connect-timeout 10 --max-time 60 \
  -s -w "\n%{http_code}" -X POST "${URL}/v2/data-protect/recoveries" \
  -H "Authorization: Bearer ${IAM_TOKEN}" \
  -H "X-IBM-Tenant-Id: ${TENANT}" \
  -H "Accept: application/json" \
  -H "Content-Type: application/json" \
  -d "${RECOVERY_PAYLOAD}") || response=$'\n000'

http_code=$(echo "$response" | tail -n1)
body=$(echo "$response" | sed '$d')

vlog "POST /v2/data-protect/recoveries → HTTP ${http_code}" "${body}"

if [[ "$http_code" -lt 200 || "$http_code" -ge 300 ]]; then
  echo "ERROR: Recovery API returned HTTP ${http_code}" >&2
  echo "${body}" >&2
  exit 1
fi

recovery_id=$(echo "$body" | jq -r '.id // empty')
if [ -z "$recovery_id" ]; then
  echo "ERROR: Could not extract recovery_id from response" >&2
  echo "${body}" >&2
  exit 1
fi

echo "Recovery ID: ${recovery_id}" >&2
echo "✓ Recovery triggered successfully!" >&2

# Print recovery_id to stdout — callers capture this
echo "$recovery_id"
