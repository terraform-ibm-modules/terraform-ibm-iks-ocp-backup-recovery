#!/bin/bash
set -euo pipefail

# Source common utilities
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common_utils.sh
source "${SCRIPT_DIR}/common_utils.sh"

if [ "$#" -lt 5 ]; then
  echo "Usage: $0 URL TENANT ENDPOINT_TYPE INSTANCE_ID RECOVERY_ID [TIMEOUT_MINUTES] [POLL_INTERVAL_SECONDS] [BINARIES_PATH]" >&2
  echo "Note: IBMCLOUD_API_KEY must be set as an environment variable" >&2
  exit 1
fi

if [ -z "${IBMCLOUD_API_KEY:-}" ]; then  # pragma: allowlist secret
  echo "ERROR: IBMCLOUD_API_KEY environment variable is not set" >&2
  exit 1
fi

URL=$1
# Sanitise to "https://<host>" (scheme once, no path): this script appends its
# own "/v2/..." paths, so a caller-supplied "/v2" suffix must not be doubled.
URL=$(brs_endpoint_url "${URL}")
TENANT=$2
ENDPOINT_TYPE=$3
# shellcheck disable=SC2034  # Used in error messages and file paths
INSTANCE_ID=$4
RECOVERY_ID=$5
# Strip any composite "<tenant>::" prefix returned by terraform-provider-ibm resource IDs.
API_RECOVERY_ID="${RECOVERY_ID#*::}"
if [ -z "${API_RECOVERY_ID}" ]; then
  echo "ERROR: RECOVERY_ID is empty — recovery may not have been triggered." >&2
  exit 1
fi
TIMEOUT_MINUTES=${6:-30}
POLL_INTERVAL_SECONDS=${7:-30}
BINARIES_PATH=${8:-/tmp}

export PATH="${PATH}:${BINARIES_PATH}"

echo "=== Waiting for Recovery Completion ===" >&2
echo "Recovery ID: ${RECOVERY_ID}" >&2
echo "Recovery ID (for API): ${API_RECOVERY_ID}" >&2
echo "Timeout: ${TIMEOUT_MINUTES} minutes" >&2
echo "Poll Interval: ${POLL_INTERVAL_SECONDS} seconds" >&2

API_KEY="${IBMCLOUD_API_KEY}"

IAM_TOKEN=$(get_iam_token "${API_KEY}" "${ENDPOINT_TYPE}")
export IAM_TOKEN
token_obtained_at=$(date +%s)
token_refresh_threshold=3300  # Refresh before 60-minute IAM token expiry

TIMEOUT_SECONDS=$((TIMEOUT_MINUTES * 60))
deadline=$(( $(date +%s) + TIMEOUT_SECONDS ))
consecutive_401=0

while [ "$(date +%s)" -lt "$deadline" ]; do
  now=$(date +%s)
  elapsed=$(( now - (deadline - TIMEOUT_SECONDS) ))
  echo "Checking recovery status (elapsed: ${elapsed}s)..." >&2

  # Refresh IAM token if approaching expiry
  if (( now - token_obtained_at >= token_refresh_threshold )); then
    echo "Refreshing IAM token..." >&2
    unset IAM_TOKEN
    IAM_TOKEN=$(get_iam_token "${API_KEY}" "${ENDPOINT_TYPE}")
    export IAM_TOKEN
    token_obtained_at=$(date +%s)
    echo "IAM token refreshed" >&2
  fi

  # Get recovery status
  response=$(curl --connect-timeout 10 --max-time 60 --retry 3 --retry-delay 2 --retry-connrefused \
    -s -w "\n%{http_code}" -X GET "${URL}/v2/data-protect/recoveries/${API_RECOVERY_ID}" \
    -H "Authorization: Bearer ${IAM_TOKEN}" \
    -H "X-IBM-Tenant-Id: ${TENANT}" \
    -H "Accept: application/json") || response=$'\n000'

  http_code=$(echo "$response" | tail -n1)
  body=$(echo "$response" | sed '$d')

  vlog "GET /v2/data-protect/recoveries/${API_RECOVERY_ID} → HTTP ${http_code}" "${body}"

  if [[ "$http_code" -eq 401 ]]; then
    consecutive_401=$((consecutive_401 + 1))
    if (( consecutive_401 >= 3 )); then
      echo "Recovery Status API Error: Received ${consecutive_401} consecutive HTTP 401 responses — aborting." >&2
      exit 1
    fi
    echo "Recovery Status API Error: Received HTTP 401 — refreshing IAM token (attempt ${consecutive_401}/3)..." >&2
    unset IAM_TOKEN
    IAM_TOKEN=$(get_iam_token "${API_KEY}" "${ENDPOINT_TYPE}")
    export IAM_TOKEN
    token_obtained_at=$(date +%s)
    sleep 2
    continue
  fi

  # HTTP 000 (curl connection failure) and 429/502/503/504 are transient errors — retry.
  if [[ "$http_code" -eq 0 || "$http_code" -eq 429 || "$http_code" -eq 502 || "$http_code" -eq 503 || "$http_code" -eq 504 ]]; then
    echo "Recovery Status API Error: Received transient HTTP $http_code — will retry" >&2
    sleep "$POLL_INTERVAL_SECONDS"
    continue
  fi

  if [[ "$http_code" -lt 200 || "$http_code" -ge 300 ]]; then
    echo "Recovery Status API Error: HTTP $http_code" >&2
    echo "Response: $body" >&2
    exit 1
  fi
  consecutive_401=0

  # Extract status from response
  status=$(echo "$body" | jq -r '.status // empty' 2>/dev/null || echo "")

  if [ -z "$status" ]; then
    echo "ERROR: Could not extract status from response" >&2
    echo "Response: $body" >&2
    exit 1
  fi

  echo "Recovery status: $status" >&2

  # Check if recovery is complete
  # Possible statuses: Running, Succeeded, Failed, Canceled, and k*-prefixed BRS enums.
  case "$status" in
    "Succeeded"|"Success"|"kSuccess"|"kSucceeded")
      echo "✓ Recovery completed successfully!" >&2
      echo "$body" | jq '.'
      exit 0
      ;;
    "SucceededWithWarning"|"kSuccessWithWarning"|"kWarning")
      echo "WARNING: Recovery completed with warnings!" >&2
      echo "$body" | jq '.'
      exit 0
      ;;
    "Failed"|"Failure"|"kFailure"|"kFailed")
      echo "ERROR: Recovery failed!" >&2
      echo "$body" | jq '.'
      exit 1
      ;;
    "Canceled"|"Cancelled"|"kCanceled"|"kCancelled")
      echo "ERROR: Recovery was canceled!" >&2
      echo "$body" | jq '.'
      exit 1
      ;;
    "Running"|"InProgress"|"Accepted"|"kRunning"|"kAccepted")
      echo "Recovery still in progress..." >&2
      ;;
    *)
      echo "Unknown recovery status: $status" >&2
      ;;
  esac

  sleep "$POLL_INTERVAL_SECONDS"
done

if [ "${ALLOW_TIMEOUT_CONTINUE:-false}" = "true" ]; then
  echo "WARNING: Recovery ${API_RECOVERY_ID} did not complete within ${TIMEOUT_MINUTES} minutes; continuing because ALLOW_TIMEOUT_CONTINUE=true — check the BRS UI for live status." >&2
  exit 0
fi

echo "ERROR: Recovery did not complete within ${TIMEOUT_MINUTES} minutes" >&2
exit 1
