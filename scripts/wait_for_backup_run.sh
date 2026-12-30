#!/bin/bash
set -euo pipefail

# Source common utilities
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common_utils.sh
source "${SCRIPT_DIR}/common_utils.sh"

# Log script invocation
echo "=== wait_for_backup_run.sh invoked at $(date) ===" >&2
echo "Arguments: $#" >&2

if [ "$#" -lt 5 ]; then
  echo "ERROR: Insufficient arguments (got $#, need at least 5)" >&2
  echo "Usage: $0 URL TENANT ENDPOINT_TYPE INSTANCE_ID PROTECTION_GROUP_ID [TIMEOUT_MINUTES] [POLL_INTERVAL_SECONDS] [BINARIES_PATH]" >&2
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
# shellcheck disable=SC2034  # Used in API URL construction
INSTANCE_ID=$4
PROTECTION_GROUP_ID=$5
API_KEY="${IBMCLOUD_API_KEY}"
TIMEOUT_MINUTES=${6:-45}
POLL_INTERVAL_SECONDS=${7:-30}
BINARIES_PATH=${8:-/tmp}

export PATH="${PATH}:${BINARIES_PATH}"

# ---------------------------------------------------------------------------
# Verbose logging — all raw API responses are emitted to stderr when VERBOSE=1.
# Set VERBOSE=0 once the script is known-good to reduce Terraform output noise.
# vlog is provided by common_utils.sh (sourced above).
# ---------------------------------------------------------------------------
VERBOSE="${VERBOSE:-1}"

call_api() {
  local method=$1
  local path=$2
  shift 2

  local -a retry_args=()
  if [[ "$method" != "POST" ]]; then
    retry_args=(--retry 3 --retry-delay 2 --retry-connrefused)
  fi

  local response
  response=$(curl --connect-timeout 10 --max-time 60 ${retry_args[@]+"${retry_args[@]}"} \
    -s -w "\n%{http_code}" -X "$method" "${URL}${path}" \
    -H "Authorization: Bearer ${IAM_TOKEN}" \
    -H "X-IBM-Tenant-Id: ${TENANT}" \
    -H "Accept: application/json" \
    -H "Content-Type: application/json" \
    "$@") || response=$'\n000'

  local http_code
  http_code=$(echo "$response" | tail -n1)
  local body
  body=$(echo "$response" | sed '$d')

  vlog "${method} ${path} → HTTP ${http_code}" "${body}"

  if [[ "$http_code" -eq 401 ]]; then
    echo "API Error: Received HTTP 401 (Unauthorized) from $path — refreshing IAM token" >&2
    echo "__HTTP_401__"
    return 0
  fi

  if [[ "$http_code" -eq 404 ]]; then
    echo "__HTTP_404__"
    return 0
  fi

  # HTTP 000 means curl could not connect at all (DNS failure, network not ready,
  # BRS endpoint not yet reachable). Treat it as a retryable transient error so
  # the polling loop keeps trying rather than failing immediately.
  if [[ "$http_code" -eq 0 ]]; then
    echo "API Error: Received HTTP 000 (curl connection failure) from $path — will retry" >&2
    echo "__HTTP_000__"
    return 0
  fi

  # Treat transient server / gateway / rate-limit errors as retryable during polling.
  if [[ "$http_code" -eq 429 || "$http_code" -eq 500 || "$http_code" -eq 502 || "$http_code" -eq 503 || "$http_code" -eq 504 ]]; then
    echo "API Error: Received transient HTTP $http_code from $path — will retry" >&2
    echo "__HTTP_RETRY__"
    return 0
  fi

  if [[ "${ALLOW_HTTP_400:-0}" == "1" && "$http_code" -eq 400 ]]; then
    echo "API Warning: Received HTTP 400 from $path: $body" >&2
    echo "__HTTP_400__"
    return 0
  fi

  if [[ "$http_code" -lt 200 || "$http_code" -ge 300 ]]; then
    echo "API Error: Received HTTP $http_code from $path" >&2
    echo "Response Body: $body" >&2
    exit 1
  fi

  echo "$body"
}

latest_snapshot_id() {
  local body=$1
  # Inspect only the newest run (.runs[0]) so snapshot_id and run_id always come
  # from the same run and we never fall back to an older run while a new run is
  # active. Never return a snapshot from an active run (e.g. AutoProtectK8s where
  # an unrelated namespace finishes archival before the rest of the run completes).
  # When IGNORE_SNAPSHOT_ID is set (e.g. sequential backups in PIT/label tests),
  # skip the entire run if any of its snapshots equals IGNORE_SNAPSHOT_ID so
  # polling waits for a newly completed backup run rather than picking a sibling
  # local/archival snapshot from the prior run.
  echo "$body" | jq -r --arg ignore "${IGNORE_SNAPSHOT_ID:-}" '
    .runs[0]? // empty |
    def is_ok: (. // "") | test("^(Succeeded|SucceededWithWarning|kSuccess|kWarning)$");
    def is_active: (. // "") | test("^(Running|Accepted|Canceling|Finalizing|OnHold|kRunning|kAccepted|kCanceling|kFinalizing|kOnHold)$");
    def run_is_active:
      (.status | is_active) or
      (.localBackupInfo?.status | is_active) or
      ((.archivalInfo?.archivalTargetResults // []) | any(.status | is_active)) or
      ((.replicationInfo?.replicationTargetResults // []) | any(.status | is_active)) or
      ((.objects // []) | any(
        (.localSnapshotInfo?.snapshotInfo?.status | is_active) or
        ((.archivalInfo?.archivalTargetResults // []) | any(.status | is_active)) or
        ((.replicationInfo?.replicationTargetResults // []) | any(.status | is_active))
      ));
    select(run_is_active | not) |
    [
      # Prioritize user/workload namespaces over system namespaces (e.g. AutoProtectK8s
      # lists openshift-* / kube-* / brs-backup-agent-* alongside workload namespaces).
      (.objects[]? | select((.object?.name // "") != "" and ((.object?.name // "") | test("^(kube-|openshift-|ibm-|calico-|brs-backup-agent-|default$)") | not)) | (
        (.archivalInfo?.archivalTargetResults[]? | select(.status | is_ok) | .snapshotId),
        (.localSnapshotInfo? | select(.snapshotInfo?.status | is_ok) | .snapshotInfo?.snapshotId),
        (.replicationInfo?.replicationTargetResults[]? | select(.status | is_ok) | .snapshotId)
      )),

      # Object-level archival snapshots (most common for Kubernetes)
      (.objects[]?.archivalInfo?.archivalTargetResults[]? | select(.status | is_ok) | .snapshotId),

      # Object-level local snapshots
      (.objects[]?.localSnapshotInfo? | select(.snapshotInfo?.status | is_ok) | .snapshotInfo?.snapshotId),

      # Object-level replication snapshots
      (.objects[]?.replicationInfo?.replicationTargetResults[]? | select(.status | is_ok) | .snapshotId),

      # Run-level archival info
      (.archivalInfo?.archivalTargetResults[]? | select(.status | is_ok) | .snapshotId),

      # Run-level replication info
      (.replicationInfo?.replicationTargetResults[]? | select(.status | is_ok) | .snapshotId),

      # Direct snapshot locations (for local backups)
      (.localBackupInfo? | select((.status | is_ok) or (.snapshotInfo?.status | is_ok)) | .snapshotInfo?.snapshotId),

      # Nested in run instances
      (.localBackupInfo?.runInstances[]? | (
        (select((.status | is_ok) or (.snapshotInfo?.status | is_ok)) | .snapshotInfo?.snapshotId),
        (.archivalInfo?.archivalTargetResults[]? | select(.status | is_ok) | .snapshotId),
        (.replicationInfo?.replicationTargetResults[]? | select(.status | is_ok) | .snapshotId)
      ))
    ] | map(select(. != null and . != "")) |
    if ($ignore != "" and any(. == $ignore)) then empty else (.[0] // empty) end
  '
}

latest_run_id() {
  local body=$1
  echo "$body" | jq -r '.runs[0].id // empty'
}

check_for_failed_run() {
  local body=$1
  # Check if the latest run has terminally failed.
  # Never abort while the run or any object/archival/replication task is active
  # (AutoProtectK8s runs may report an individual failed namespace mid-run before
  # completing SucceededWithWarning with valid snapshots for other namespaces).
  echo "$body" | jq -r '
    .runs[0]? |
    def is_active: (. // "") | test("^(Running|Accepted|Canceling|Finalizing|OnHold|kRunning|kAccepted|kCanceling|kFinalizing|kOnHold)$");
    def is_failed: (. // "") | test("^(Failed|Canceled|kFailure|kCanceled)$");
    def is_ok: (. // "") | test("^(Succeeded|SucceededWithWarning|kSuccess|kWarning)$");
    def run_is_active:
      (.status | is_active) or
      (.localBackupInfo?.status | is_active) or
      ((.archivalInfo?.archivalTargetResults // []) | any(.status | is_active)) or
      ((.replicationInfo?.replicationTargetResults // []) | any(.status | is_active)) or
      ((.objects // []) | any(
        (.localSnapshotInfo?.snapshotInfo?.status | is_active) or
        ((.archivalInfo?.archivalTargetResults // []) | any(.status | is_active)) or
        ((.replicationInfo?.replicationTargetResults // []) | any(.status | is_active))
      ));
    if run_is_active
    then empty
    elif (.status | is_failed) or (.localBackupInfo?.status | is_failed)
    then "FAILED"
    elif (
      ((.archivalInfo?.archivalTargetResults // []) | any(.status | is_failed)) or
      ((.replicationInfo?.replicationTargetResults // []) | any(.status | is_failed)) or
      ((.objects // []) | any(
        (.localSnapshotInfo?.snapshotInfo?.status | is_failed) or
        ((.archivalInfo?.archivalTargetResults // []) | any(.status | is_failed)) or
        ((.replicationInfo?.replicationTargetResults // []) | any(.status | is_failed))
      ))
    ) and (
      (((.localBackupInfo?.status | is_ok) and ((.localBackupInfo?.snapshotInfo?.snapshotId // "") != "")) | not) and
      (((.archivalInfo?.archivalTargetResults // []) | any(.status | is_ok)) | not) and
      (((.replicationInfo?.replicationTargetResults // []) | any(.status | is_ok)) | not) and
      (((.objects // []) | any(
        (.localSnapshotInfo?.snapshotInfo?.status | is_ok) or
        ((.archivalInfo?.archivalTargetResults // []) | any(.status | is_ok)) or
        ((.replicationInfo?.replicationTargetResults // []) | any(.status | is_ok))
      )) | not)
    )
    then "FAILED"
    else empty
    end
  '
}

get_run_status() {
  local body=$1
  # Get the status of the latest run for logging
  echo "$body" | jq -r '
    .runs[0]?.localBackupInfo?.status
    // .runs[0]?.status
    // .runs[0]?.archivalInfo?.archivalTargetResults[0]?.status
    // .runs[0]?.objects[0]?.localSnapshotInfo?.snapshotInfo?.status
    // .runs[0]?.objects[0]?.archivalInfo?.archivalTargetResults[0]?.status
    // "Unknown"
  '
}

main() {
  local debug_suffix="${PROTECTION_GROUP_ID##*:}"
  debug_suffix="${debug_suffix:-${BRS_SOURCE_ID:-$$}}"
  debug_suffix="${debug_suffix//[^A-Za-z0-9._-]/_}"
  local debug_file
  # Create debug file atomically with 0600 permissions to avoid /tmp TOCTOU races.
  debug_file=$(mktemp "/tmp/backup_poll_debug_${debug_suffix}.XXXXXX" 2>/dev/null || mktemp "/tmp/backup_poll_debug.XXXXXX")

  echo "=== Script started at $(date) ===" | tee -a "$debug_file" >&2
  echo "Protection Group ID (full): ${PROTECTION_GROUP_ID}" | tee -a "$debug_file" >&2

  # Extract the numeric ID part after ::
  # Format: clusterid/::8009179080677672:1753125047518:126734
  # API expects: 8009179080677672:1753125047518:126734 (pattern: ^\d+:\d+:\d+$)
  local api_pg_id="${PROTECTION_GROUP_ID#*::}"
  echo "Protection Group ID (for API): ${api_pg_id:-<pending discovery>}" | tee -a "$debug_file" >&2

  if [[ -z "$api_pg_id" && -z "${BRS_SOURCE_ID:-}" ]]; then
    echo "ERROR: PROTECTION_GROUP_ID is empty and BRS_SOURCE_ID is not set; cannot poll backup runs." >&2
    exit 1
  fi

  echo "Timeout: ${TIMEOUT_MINUTES} minutes" | tee -a "$debug_file" >&2
  echo "Debug log: ${debug_file}" | tee -a "$debug_file" >&2

  echo "Getting IAM token..." | tee -a "$debug_file" >&2
  IAM_TOKEN=$(get_iam_token "${API_KEY}" "${ENDPOINT_TYPE}")
  export IAM_TOKEN
  local token_obtained_at
  token_obtained_at=$(date +%s)
  local token_refresh_threshold=3300  # Refresh before 60-minute expiry
  echo "IAM token obtained" | tee -a "$debug_file" >&2

  local deadline
  deadline=$(( $(date +%s) + TIMEOUT_MINUTES * 60 ))
  # Use portable date formatting that works on both Linux and macOS
  local deadline_str
  if date --version >/dev/null 2>&1; then
    # GNU date (Linux)
    deadline_str=$(date -d "@$deadline" 2>/dev/null || echo "timestamp: $deadline")
  else
    # BSD date (macOS)
    deadline_str=$(date -r "$deadline" 2>/dev/null || echo "timestamp: $deadline")
  fi
  echo "Deadline: $deadline_str" | tee -a "$debug_file" >&2
  echo "Entering polling loop..." | tee -a "$debug_file" >&2

  local poll_count=0
  local seen_valid_poll=0
  local retried_failed_run_id=""
  local consecutive_401=0

  refresh_iam_token() {
    consecutive_401=$((consecutive_401 + 1))
    if (( consecutive_401 >= 3 )); then
      echo "ERROR: Received ${consecutive_401} consecutive HTTP 401 responses — aborting." | tee -a "$debug_file" >&2
      exit 1
    fi
    echo "Refreshing IAM token after HTTP 401 (attempt ${consecutive_401}/3)..." | tee -a "$debug_file" >&2
    unset IAM_TOKEN
    IAM_TOKEN=$(get_iam_token "${API_KEY}" "${ENDPOINT_TYPE}")
    export IAM_TOKEN
    token_obtained_at=$(date +%s)
  }

  while [ "$(date +%s)" -lt "$deadline" ]; do
    local now
    now=$(date +%s)
    if (( now - token_obtained_at >= token_refresh_threshold )); then
      echo "Refreshing IAM token..." | tee -a "$debug_file" >&2
      unset IAM_TOKEN  # force API key exchange in get_iam_token, not cached env var
      IAM_TOKEN=$(get_iam_token "${API_KEY}" "${ENDPOINT_TYPE}")
      export IAM_TOKEN
      token_obtained_at=$(date +%s)
      echo "IAM token refreshed" | tee -a "$debug_file" >&2
    fi

    # When enable_auto_protect = true, BRS creates AutoProtectK8s-* asynchronously
    # after registration so PROTECTION_GROUP_ID may be empty at apply time.
    # Discover it from the registration or protection-groups list before polling runs.
    if [[ -z "$api_pg_id" ]]; then
      echo "Discovering auto-protect protection group for source ${BRS_SOURCE_ID}..." | tee -a "$debug_file" >&2
      local reg_resp discovered_id=""
      reg_resp=$(call_api "GET" "/v2/data-protect/sources/registrations/${BRS_SOURCE_ID}")
      if [[ "$reg_resp" == "__HTTP_401__" ]]; then
        refresh_iam_token
        sleep 2
        continue
      fi
      if [[ "$reg_resp" != "__HTTP_000__" && "$reg_resp" != "__HTTP_404__" && "$reg_resp" != "__HTTP_RETRY__" ]]; then
        consecutive_401=0
        discovered_id=$(echo "$reg_resp" | jq -r '.kubernetesParams.autoProtectConfig.protectionGroupId // empty' 2>/dev/null || true)
      fi
      if [[ -z "$discovered_id" ]]; then
        local pg_list_resp
        pg_list_resp=$(call_api "GET" "/v2/data-protect/protection-groups?environments=kKubernetes&isDeleted=false&isActive=true")
        if [[ "$pg_list_resp" == "__HTTP_401__" ]]; then
          refresh_iam_token
          sleep 2
          continue
        fi
        if [[ "$pg_list_resp" != "__HTTP_000__" && "$pg_list_resp" != "__HTTP_404__" && "$pg_list_resp" != "__HTTP_RETRY__" ]]; then
          consecutive_401=0
          discovered_id=$(echo "$pg_list_resp" | jq -r --arg sid "${BRS_SOURCE_ID}" '
            (.protectionGroups // [])[]
            | select((.name // "" | startswith("AutoProtectK8s"))
              and (
                ((.kubernetesParams.sourceId // "") | tostring) == $sid
                or ((.kubernetesParams.objects // []) | any((.id | tostring) == $sid))
              ))
            | .id // empty
          ' 2>/dev/null | head -n 1 || true)
        fi
      fi
      if [[ -n "$discovered_id" ]]; then
        api_pg_id="${discovered_id#*::}"
        PROTECTION_GROUP_ID="${discovered_id}"
        echo "Discovered auto-protect protection group ID: ${api_pg_id}" | tee -a "$debug_file" >&2
      else
        echo "Auto-protect protection group not created yet, waiting ${POLL_INTERVAL_SECONDS}s..." | tee -a "$debug_file" >&2
        sleep "$POLL_INTERVAL_SECONDS"
        continue
      fi
    fi

    poll_count=$((poll_count + 1))
    echo "=== Polling at $(date) (poll #${poll_count}) ===" | tee -a "$debug_file" >&2
    echo "Calling API: GET /v2/data-protect/protection-groups/${api_pg_id}/runs?includeObjectDetails=true" | tee -a "$debug_file" >&2

    local run_response
    run_response=$(call_api "GET" "/v2/data-protect/protection-groups/${api_pg_id}/runs?includeObjectDetails=true")

    echo "API call completed, response length: ${#run_response} chars" | tee -a "$debug_file" >&2

    if [[ "$run_response" == "__HTTP_401__" ]]; then
      refresh_iam_token
      sleep 2
      continue
    elif [[ "$run_response" == "__HTTP_000__" || "$run_response" == "__HTTP_RETRY__" ]]; then
      echo "BRS endpoint transient error (${run_response}), waiting ${POLL_INTERVAL_SECONDS}s before retry..." | tee -a "$debug_file" >&2
    elif [[ "$run_response" != "__HTTP_404__" ]]; then
      consecutive_401=0
      # Debug: Write full response to file
      echo "=== Poll at $(date) ===" | tee -a "$debug_file" >&2
      echo "$run_response" | jq '.' >> "$debug_file" 2>&1 || echo "$run_response" >> "$debug_file"

      # Check for failed backup run first
      local failed_status
      failed_status=$(check_for_failed_run "$run_response")

      if [[ -n "$failed_status" ]]; then
        local run_status
        run_status=$(get_run_status "$run_response")
        local run_id
        run_id=$(latest_run_id "$run_response")

        # BRS auto-protect fires an initial run at t=0s upon source registration,
        # which can fail before source discovery / datamover tolerations finish.
        # When RETRY_PREEXISTING_FAILED_RUN=true and the first valid poll sees an
        # already-failed run, trigger ONE fresh on-demand run now that cluster prep
        # is complete.
        if [[ "${RETRY_PREEXISTING_FAILED_RUN:-false}" == "true" && "$seen_valid_poll" -eq 0 && -z "$retried_failed_run_id" && -n "$run_id" ]]; then
          echo "WARNING: Pre-existing backup run ${run_id} failed before polling started (status: ${run_status}); triggering one fresh kRegular run now that discovery/datamover setup is complete..." | tee -a "$debug_file" >&2
          local retry_resp
          retry_resp=$(ALLOW_HTTP_400=1 call_api "POST" "/v2/data-protect/protection-groups/${api_pg_id}/runs" --data-raw '{"runType":"kRegular"}')
          if [[ "$retry_resp" == "__HTTP_401__" ]]; then
            refresh_iam_token
            sleep 2
            continue
          elif [[ "$retry_resp" == "__HTTP_000__" || "$retry_resp" == "__HTTP_RETRY__" || "$retry_resp" == "__HTTP_404__" || "$retry_resp" == "__HTTP_400__" ]]; then
            echo "WARNING: Retry trigger returned transient/conflict response (${retry_resp}); will retry on next poll..." | tee -a "$debug_file" >&2
          else
            consecutive_401=0
            retried_failed_run_id="${run_id}"
            seen_valid_poll=1
          fi
          sleep "$POLL_INTERVAL_SECONDS"
          continue
        fi

        if [[ -n "$retried_failed_run_id" && "$run_id" == "$retried_failed_run_id" ]]; then
          echo "Waiting for newly triggered retry run to replace pre-existing failed run ${retried_failed_run_id}..." | tee -a "$debug_file" >&2
          sleep "$POLL_INTERVAL_SECONDS"
          continue
        fi

        echo "✗ Backup run failed with status: ${run_status}" | tee -a "$debug_file" >&2
        echo "Run ID: ${run_id}" | tee -a "$debug_file" >&2
        echo "ERROR: Backup job failed for protection group ${PROTECTION_GROUP_ID}." >&2
        echo "Status: ${run_status}" >&2
        echo "Run ID: ${run_id}" >&2
        echo "Check the BRS instance logs for detailed error information." >&2
        echo "Debug log: ${debug_file}" >&2
        exit 1
      fi
      seen_valid_poll=1

      local snapshot_id
      snapshot_id=$(latest_snapshot_id "$run_response")

      echo "Found snapshot_id: ${snapshot_id:-<empty>}" | tee -a "$debug_file" >&2
      echo "Snapshot ID found: ${snapshot_id:-<none>}" | tee -a "$debug_file" >&2

      if [[ -n "$snapshot_id" ]]; then
        echo "✓ Backup snapshot ready: ${snapshot_id}" | tee -a "$debug_file" >&2
        local run_id
        run_id=$(latest_run_id "$run_response")
        jq -n \
          --arg snapshot_id "$snapshot_id" \
          --arg run_id "$run_id" \
          --arg protection_group_id "$PROTECTION_GROUP_ID" \
          '{snapshot_id: $snapshot_id, run_id: $run_id, protection_group_id: $protection_group_id}'
        exit 0
      else
        local run_status
        run_status=$(get_run_status "$run_response")
        echo "No snapshot found yet (run status: ${run_status}), waiting ${POLL_INTERVAL_SECONDS}s..." | tee -a "$debug_file" >&2
      fi
    else
      echo "Protection group not found (404), waiting ${POLL_INTERVAL_SECONDS}s..." | tee -a "$debug_file" >&2
    fi

    sleep "$POLL_INTERVAL_SECONDS"
  done

  echo "Timed out waiting for a restorable backup run for protection group ${PROTECTION_GROUP_ID} after ${TIMEOUT_MINUTES} minutes." >&2
  exit 1
}

main
