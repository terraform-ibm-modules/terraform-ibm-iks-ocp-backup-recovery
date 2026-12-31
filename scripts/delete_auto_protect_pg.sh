#!/bin/bash
set -euo pipefail

# delete_auto_protect_pg.sh — pause, drain active runs, then delete a BRS
# auto-protect protection group that was created by BRS itself (not tracked
# in Terraform state).
#
# Uses the ibmcloud backup-recovery CLI (br plugin) throughout — no raw curl
# or manual IAM token management.  Mirrors cancel_pg_runs.sh exactly for the
# pause + cancel + drain loop, then adds a final CLI delete.
#
# Usage: delete_auto_protect_pg.sh REGION TENANT PROTECTION_GROUP_ID BRS_ENDPOINT \
#                                   [SOURCE_ID] [POLICY_ID]
#   REGION               — IBM Cloud region (e.g. us-south)
#   TENANT               — X-IBM-Tenant-Id value (e.g. mq9k8wzuwf/)
#   PROTECTION_GROUP_ID  — full Terraform PG ID (tenant/::timestamp:id:id) or empty
#                          when BRS created the group asynchronously after registration
#   BRS_ENDPOINT         — BRS hostname without scheme/path
#                          e.g. <guid>.<region>.backup-recovery.cloud.ibm.com
#   SOURCE_ID            — optional registered source ID used for fallback lookup
#                          when PROTECTION_GROUP_ID is empty
#   POLICY_ID            — optional policy ID to narrow fallback PG list lookup
#
# Required env var:
#   IBMCLOUD_API_KEY     — IBM Cloud API key
#
# Optional env var:
#   VERBOSE              — set to 0 to suppress raw CLI responses (default: 1 — on)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common_utils.sh
source "${SCRIPT_DIR}/common_utils.sh"

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
if [ "$#" -lt 4 ]; then
  echo "Usage: $0 REGION TENANT PROTECTION_GROUP_ID BRS_ENDPOINT [SOURCE_ID] [POLICY_ID]" >&2
  echo "Note: IBMCLOUD_API_KEY must be set as an environment variable" >&2
  exit 1
fi

if [ -z "${IBMCLOUD_API_KEY:-}" ]; then  # pragma: allowlist secret
  echo "ERROR: IBMCLOUD_API_KEY environment variable is not set" >&2
  exit 1
fi

REGION=$1
TENANT=$2
PROTECTION_GROUP_ID=$3
BRS_ENDPOINT=$4
SOURCE_ID="${5:-}"
POLICY_ID="${6:-}"
# Sanitise to a bare hostname (any "https://" scheme and "/v2" path removed) so
# the service URL below always carries the scheme and "/v2" exactly once.
BRS_ENDPOINT=$(brs_endpoint_host "${BRS_ENDPOINT}")

# Extract numeric PG ID (strip leading "tenant::" prefix).
# Full Terraform ID format:  tenant/::timestamp:pgid:something
# API expects:               timestamp:pgid:something
API_PG_ID="${PROTECTION_GROUP_ID#*::}"

# ---------------------------------------------------------------------------
# Verbose logging
# vlog is provided by common_utils.sh (sourced above).
# ---------------------------------------------------------------------------
VERBOSE="${VERBOSE:-1}"

# ---------------------------------------------------------------------------
# Login + set BRS service URL (isolated IBMCLOUD_HOME avoids parallel CLI races)
# ---------------------------------------------------------------------------
ibmcloud_login() {
  init_isolated_ibmcloud_home

  local api_endpoint login_region
  api_endpoint=$(get_ibmcloud_api_endpoint "${BRS_ENDPOINT}")
  login_region="${REGION}"
  if [[ "${api_endpoint}" == private.* ]]; then
    login_region=$(private_accounts_region "${REGION}")
  fi
  echo "Logging in to IBM Cloud (region: ${login_region}, endpoint: ${api_endpoint})..." >&2
  export IBMCLOUD_API_KEY
  retry_cmd 3 10 ibmcloud login -a "${api_endpoint}" -r "${login_region}" -q >&2

  # Set the BRS service URL so all backup-recovery CLI commands reach the
  # correct instance. Without this step every 'ibmcloud backup-recovery'
  # command fails with an authentication or 404 error — the CLI has no default
  # endpoint and the config is not persisted between sessions.
  local brs_url
  brs_url=$(brs_endpoint_service_url "${BRS_ENDPOINT}")
  echo "Setting BRS service URL: ${brs_url}" >&2
  retry_cmd 3 5 ibmcloud backup-recovery config set service-url "${brs_url}" >&2
}

# ---------------------------------------------------------------------------
# pg_pause — GET first, echo all required fields back verbatim on the PUT.
# kKubernetes PGs require kubernetesParams on every update or BRS returns
# "Parameters 'kubernetesParams' must be specified for environment type kKubernetes".
# Returns 0 on success, 1 (without exiting) when the PG is already gone.
# ---------------------------------------------------------------------------
pg_pause() {
  local pg_json err_file err_out rc=0
  err_file="$(mktemp)"
  pg_json=$(ibmcloud backup-recovery protection-group get \
    --id "${API_PG_ID}" \
    --xibm-tenant-id "${TENANT}" \
    --output json -q 2>"${err_file}") || rc=$?
  err_out="$(cat "${err_file}" 2>/dev/null || true)"
  rm -f "${err_file}"

  if [[ $rc -ne 0 ]]; then
    vlog "protection-group get (error)" "${pg_json}${err_out}"
    if echo "${pg_json} ${err_out}" | grep -qEi 'not found|does not exist|(^|[^0-9a-fA-F])404([^0-9a-fA-F]|$)'; then
      echo "Protection group ${API_PG_ID} already gone. Skipping pause." >&2
      return 1
    fi
    echo "WARNING: Transient error fetching protection group details (exit ${rc}); skipping pause and continuing to drain/delete." >&2
    return 0
  fi
  vlog "protection-group get" "${pg_json}"

  # Guard against a 404/error JSON payload returned with exit code 0.
  if echo "${pg_json}" | jq -e '.statusCode == 404' > /dev/null 2>&1; then
    echo "Protection group ${API_PG_ID} already gone. Skipping pause." >&2
    return 1
  fi
  if ! echo "${pg_json}" | jq -e 'type == "object"' > /dev/null 2>&1; then
    echo "WARNING: Non-JSON response from protection-group get; skipping pause and continuing." >&2
    return 0
  fi

  local pg_name pg_policy_id pg_env
  pg_name=$(echo      "${pg_json}" | jq -r '.name        // empty' 2>/dev/null || true)
  pg_policy_id=$(echo "${pg_json}" | jq -r '.policyId    // empty' 2>/dev/null || true)
  pg_env=$(echo       "${pg_json}" | jq -r '.environment // empty' 2>/dev/null || true)

  if [[ -z "${pg_name}" || -z "${pg_policy_id}" || -z "${pg_env}" ]]; then
    echo "Could not extract required PG fields (name/policyId/environment); skipping pause." >&2
    return 0
  fi

  # Build the update command as an array so we can conditionally append
  # --kubernetes-params without messy quoting or eval.
  local -a update_cmd=(
    ibmcloud backup-recovery protection-group update
    --id             "${API_PG_ID}"
    --xibm-tenant-id "${TENANT}"
    --name           "${pg_name}"
    --policy-id      "${pg_policy_id}"
    --environment    "${pg_env}"
    --is-paused=true
    -q
  )

  if [[ "${pg_env}" == "kKubernetes" ]]; then
    local k8s_params
    k8s_params=$(echo "${pg_json}" | jq -c '.kubernetesParams // empty')
    if [[ -n "${k8s_params}" ]]; then
      update_cmd+=(--kubernetes-params "${k8s_params}")
    else
      echo "Warning: kKubernetes PG has no kubernetesParams in GET response; pause may fail." >&2
    fi
  fi

  local update_out
  update_out=$("${update_cmd[@]}" 2>&1) \
    || { echo "Pause request failed; continuing anyway..." >&2
         vlog "protection-group update (error)" "${update_out}"
         return 0; }
  vlog "protection-group update" "${update_out}"
  echo "Protection group ${API_PG_ID} paused successfully." >&2
}

# ---------------------------------------------------------------------------
# Run-state queries — two targeted server-side status filter calls.
# ---------------------------------------------------------------------------
ACTIVE_STATUSES="Accepted,Running,Canceling,OnHold,Finalizing"

pg_active_backup_runs() {
  local out
  out=$(ibmcloud backup-recovery protection-group-run list \
    --id "${API_PG_ID}" \
    --xibm-tenant-id "${TENANT}" \
    --local-backup-run-status "${ACTIVE_STATUSES}" \
    --num-runs 10 \
    --include-object-details=false \
    --output json -q 2>/dev/null) \
    || out='{"runs":[]}'
  # Guard: CLI may return empty or non-JSON output on a valid 200 with no matching runs.
  echo "${out}" | jq -e 'type == "object"' >/dev/null 2>&1 || out='{"runs":[]}'
  vlog "protection-group-run list (backup)" "${out}"
  echo "${out}"
}

pg_active_archival_runs() {
  local out
  out=$(ibmcloud backup-recovery protection-group-run list \
    --id "${API_PG_ID}" \
    --xibm-tenant-id "${TENANT}" \
    --archival-run-status "${ACTIVE_STATUSES}" \
    --num-runs 10 \
    --include-object-details=false \
    --output json -q 2>/dev/null) \
    || out='{"runs":[]}'
  # Guard: CLI may return empty or non-JSON output on a valid 200 with no matching runs.
  echo "${out}" | jq -e 'type == "object"' >/dev/null 2>&1 || out='{"runs":[]}'
  vlog "protection-group-run list (archival)" "${out}"
  echo "${out}"
}

# ---------------------------------------------------------------------------
# check_and_cancel — single pass across all active runs.
# Merges backup-phase localTaskId and archival-phase archivalTaskId[] into
# one cancel action per run.  Skips tasks already in Canceling state.
# Prints active run count to stdout; all diagnostic output goes to stderr.
# ---------------------------------------------------------------------------
check_and_cancel() {
  local active_found=0

  local backup_data archival_data
  backup_data=$(pg_active_backup_runs)
  archival_data=$(pg_active_archival_runs)

  local all_run_ids
  all_run_ids=$(
    { echo "$backup_data"; echo "$archival_data"; } \
      | jq -rs '[.[].runs // [] | .[].id // empty] | unique | .[]'
  )

  [[ -z "$all_run_ids" ]] && { echo "0"; return 0; }

  while IFS= read -r run_id; do
    [[ -z "$run_id" ]] && continue

    local local_task_id run_status
    local_task_id=$(echo "$backup_data" | jq -r --arg id "$run_id" \
      '(.runs // [])[] | select(.id == $id) | .localBackupInfo.localTaskId // empty')
    run_status=$(echo "$backup_data" | jq -r --arg id "$run_id" \
      '(.runs // [])[] | select(.id == $id) | .status // empty')

    local archival_task_ids
    archival_task_ids=$(echo "$archival_data" | jq -r --arg id "$run_id" '
      [ (.runs // [])[] | select(.id == $id) |
        (.archivalInfo.archivalTargetResults // [])[] |
        select(
          .archivalTaskId != null and .archivalTaskId != "" and
          .status != null and (.status | test("Canceling") | not)
        ) |
        .archivalTaskId
      ] | unique | .[]
    ')

    local a_statuses
    a_statuses=$(echo "$archival_data" | jq -r --arg id "$run_id" '
      [ (.runs // [])[] | select(.id == $id) |
        (.archivalInfo.archivalTargetResults // [])[] |
        select(.archivalTaskId != null and .archivalTaskId != "") |
        "\(.archivalTaskId)=\(.status // "unknown")"
      ] | .[]
    ')

    echo "  Run ${run_id}: backup_status=${run_status:-none} archival=[${a_statuses//$'\n'/, }]" >&2

    if [[ -z "$local_task_id" && -z "$archival_task_ids" ]]; then
      echo "  Run ${run_id}: all tasks already Canceling or terminal — waiting..." >&2
      active_found=$(( active_found + 1 ))
      continue
    fi

    local cancel_obj
    cancel_obj=$(jq -n --arg rid "$run_id" '{"runId": $rid}')

    if [[ -n "$local_task_id" ]]; then
      cancel_obj=$(echo "$cancel_obj" | jq --arg ltid "$local_task_id" \
        '. + {"localTaskId": $ltid}')
    fi

    if [[ -n "$archival_task_ids" ]]; then
      local arch_array
      arch_array=$(echo "$archival_task_ids" | jq -Rs '[split("\n")[] | select(. != "")]')
      cancel_obj=$(echo "$cancel_obj" | jq --argjson arr "$arch_array" \
        '. + {"archivalTaskId": $arr}')
    fi

    local cancel_params="[${cancel_obj}]"
    echo "  Issuing cancel for run ${run_id}..." >&2
    local cancel_out
    cancel_out=$(ibmcloud backup-recovery protection-group-run perform-action \
      --id "${API_PG_ID}" \
      --xibm-tenant-id "${TENANT}" \
      --action Cancel \
      --cancel-params "${cancel_params}" \
      -q 2>&1) \
      || echo "  Cancel request may have failed, continuing..." >&2
    vlog "perform-action Cancel run=${run_id} params=${cancel_params}" "${cancel_out}"

    active_found=$(( active_found + 1 ))
  done <<< "$all_run_ids"

  echo "$active_found"
}

# Returns 0 when active work exists, 1 when all runs are terminal.
# "Canceling" archival tasks are excluded — they are already being cancelled
# and BRS may take many minutes to complete the cancellation; treating them
# as "active" would cause the 20-min wait to always timeout.
has_active_work() {
  local backup_data archival_data backup_count archival_count
  backup_data=$(pg_active_backup_runs)
  archival_data=$(pg_active_archival_runs)

  # Backup runs: exclude any run that is already in Canceling state
  backup_count=$(echo "$backup_data" | jq '
    [ (.runs // [])[] |
      select(.status != null and .status != "" and (.status | test("Canceling") | not))
    ] | length' \
    2>/dev/null) || backup_count=0
  [[ "${backup_count}" =~ ^[0-9]+$ ]] || backup_count=0

  # Archival tasks: exclude Canceling (mirrors check_and_cancel filter)
  archival_count=$(echo "$archival_data" | jq '
    [ (.runs // [])[] |
      (.archivalInfo.archivalTargetResults // [])[] |
      select(
        .archivalTaskId != null and .archivalTaskId != "" and
        .status != null and (.status | test("Canceling") | not)
      )
    ] | length' \
    2>/dev/null) || archival_count=0
  [[ "${archival_count}" =~ ^[0-9]+$ ]] || archival_count=0

  [[ "$backup_count" -gt 0 || "$archival_count" -gt 0 ]]
}

# ---------------------------------------------------------------------------
# discover_auto_protect_pg_id — fallback discovery when Terraform state did
# not capture protection_group_id (e.g. BRS created AutoProtectK8s-*
# asynchronously after POST /registrations returned).
# 1. Re-reads the registration record via registration-get.
# 2. Falls back to listing kKubernetes protection groups and matching
#    AutoProtectK8s* by sourceId (and policyId when provided).
# Sets API_PG_ID on match; returns 0 if found, 1 if no PG exists.
# ---------------------------------------------------------------------------
discover_auto_protect_pg_id() {
  if [[ -n "${API_PG_ID}" ]]; then
    return 0
  fi

  if [[ -z "${SOURCE_ID}" ]]; then
    echo "No protection_group_id or source_id available — nothing to delete." >&2
    return 1
  fi

  echo "protection_group_id is empty in state; looking up auto-protect PG for source ${SOURCE_ID}..." >&2

  local reg_json found_id
  # Keep stderr separate so CLI notices/warnings do not corrupt JSON piped to jq.
  reg_json=$(ibmcloud backup-recovery protection-source registration-get \
    --id "${SOURCE_ID}" \
    --xibm-tenant-id "${TENANT}" \
    --output json -q 2>/dev/null) || reg_json=""
  if [[ -n "${reg_json}" ]]; then
    vlog "registration-get (fallback)" "${reg_json}"
    found_id=$(echo "${reg_json}" | jq -r '.kubernetesParams.autoProtectConfig.protectionGroupId // empty' 2>/dev/null || true)
    if [[ -n "${found_id}" ]]; then
      API_PG_ID="${found_id#*::}"
      echo "Discovered auto-protect PG ${API_PG_ID} from source registration." >&2
      return 0
    fi
  fi

  local list_json
  list_json=$(ibmcloud backup-recovery protection-group list \
    --xibm-tenant-id "${TENANT}" \
    --output json -q 2>/dev/null) || list_json="{}"
  vlog "protection-group list (fallback)" "${list_json}"

  found_id=$(echo "${list_json}" | jq -r \
    --arg sid "${SOURCE_ID}" \
    --arg pid "${POLICY_ID}" '
    [ (.protectionGroups // [])[] |
      select(
        (.isDeleted // false) == false and
        ((.name // "") | startswith("AutoProtectK8s")) and
        (
          ((.kubernetesParams.sourceId // "" | tostring) == $sid) or
          ((.kubernetesParams.objects // []) | any((.id | tostring) == $sid))
        ) and
        ($pid == "" or (.policyId // "") == $pid)
      ) | .id
    ][0] // empty' 2>/dev/null || true)

  if [[ -n "${found_id}" ]]; then
    API_PG_ID="${found_id#*::}"
    echo "Discovered auto-protect PG ${API_PG_ID} via protection-group list." >&2
    return 0
  fi

  echo "No auto-protect protection group found for source ${SOURCE_ID} — nothing to delete." >&2
  return 1
}

# ---------------------------------------------------------------------------
# pg_delete — delete the PG via CLI with retries for propagation lag,
# treating "not found" as success.
# ---------------------------------------------------------------------------
pg_delete() {
  local max_attempts=3
  local attempt=1
  local delete_out rc

  while [[ "${attempt}" -le "${max_attempts}" ]]; do
    echo "Deleting protection group ${API_PG_ID} (attempt ${attempt}/${max_attempts})..." >&2
    rc=0
    delete_out=$(ibmcloud backup-recovery protection-group delete \
      --id "${API_PG_ID}" \
      --xibm-tenant-id "${TENANT}" \
      --delete-snapshots=true \
      --force \
      -q 2>&1) || rc=$?
    vlog "protection-group delete (attempt ${attempt})" "${delete_out}"

    if [[ $rc -eq 0 ]]; then
      echo "Protection group ${API_PG_ID} deleted." >&2
      return 0
    fi

    if echo "${delete_out}" | grep -qEi 'not found|does not exist|(^|[^0-9a-fA-F])404([^0-9a-fA-F]|$)'; then
      echo "Protection group already gone." >&2
      return 0
    fi

    if [[ "${attempt}" -lt "${max_attempts}" ]]; then
      echo "WARNING: Delete attempt ${attempt} exited $rc — retrying in 15s..." >&2
      sleep 15
    else
      echo "WARNING: Delete request exited $rc after ${max_attempts} attempts — ${delete_out}" >&2
      echo "Continuing destroy despite delete failure (non-fatal)." >&2
    fi
    attempt=$(( attempt + 1 ))
  done
  return 0
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
main() {
  ibmcloud_login

  discover_auto_protect_pg_id || exit 0

  echo "Pausing protection group ${API_PG_ID} to block new runs..." >&2
  pg_pause || {
    echo "PG not found — nothing to delete." >&2
    exit 0
  }

  # Wait briefly so any run BRS had already internally queued (but not yet
  # visible via /runs) has time to surface before we check.
  echo "Waiting 30s for in-flight run state to surface..." >&2
  sleep 30

  local active_count
  active_count=$(check_and_cancel)

  if [[ "$active_count" -eq 0 ]]; then
    # Settle guard: BRS may queue a run between pause and our first check.
    echo "No active runs found — waiting 2m for any late-arriving runs..." >&2
    sleep 120
    if has_active_work; then
      echo "Newly-arrived run(s) detected after settle wait — entering cancel loop." >&2
    else
      echo "Still no active runs after settle. Protection group is ready for deletion." >&2
      pg_delete
      echo "Cleanup complete." >&2
      exit 0
    fi
    active_count=$(check_and_cancel)
  fi

  # Wait for all active runs to reach a terminal state.
  # Timeout is 20 minutes — archival (CloudArchiveDirect) tasks can take
  # several minutes to cancel when mid-upload to cloud storage.
  echo "Waiting for ${active_count} active run(s) to stop (timeout 20m)..." >&2
  local timeout_at
  timeout_at=$(( $(date +%s) + 1200 ))

  while [[ "$(date +%s)" -lt "$timeout_at" ]]; do
    sleep 15
    echo "Re-checking run states..." >&2
    if ! has_active_work; then
      echo "All runs stopped. Sleeping 60s for BRS backend state propagation..." >&2
      sleep 60
      echo "Protection group is ready for deletion." >&2
      break
    fi
    # Re-issue cancel each iteration: a run may have transitioned from a
    # non-cancellable phase (e.g. initialising) into a cancellable one, or
    # the previous cancel may have been silently dropped by BRS.
    check_and_cancel > /dev/null
  done

  if has_active_work; then
    echo "WARNING: Timed out (20 min) waiting for run cancellation. Proceeding anyway." >&2
  fi

  pg_delete
  echo "Cleanup complete." >&2
}

main
