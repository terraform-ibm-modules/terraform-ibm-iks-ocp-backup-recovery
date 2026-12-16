#!/usr/bin/env bash
# Self-contained unit tests for scripts/ using mocked CLI binaries.
# Run with: ./tests/scripts/test_scripts.sh
set -euo pipefail

export IBMCLOUD_API_KEY="dummy" # pragma: allowlist secret
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS_COUNT=0
FAIL_COUNT=0

pass() {
  echo "  PASS: $1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  echo "  FAIL: $1" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$label"
  else
    fail "$label (expected='$expected', actual='$actual')"
  fi
}

make_mock_env() {
  local dir
  dir=$(mktemp -d)
  cat > "$dir/sleep" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$dir/sleep"
  echo "$dir"
}

###############################################################################
# 1. scripts/common_utils.sh
###############################################################################
echo "=== Testing scripts/common_utils.sh ==="
# shellcheck source=scripts/common_utils.sh
source "${REPO_ROOT}/scripts/common_utils.sh"

assert_eq "brs_endpoint_host bare" "abc.us-east.backup-recovery.cloud.ibm.com" \
  "$(brs_endpoint_host "abc.us-east.backup-recovery.cloud.ibm.com")"
assert_eq "brs_endpoint_host doubled scheme + /v2/" "abc.us-east.backup-recovery.cloud.ibm.com" \
  "$(brs_endpoint_host "  https://https://abc.us-east.backup-recovery.cloud.ibm.com/v2/  ")"
assert_eq "brs_endpoint_url" "https://abc.us-east.backup-recovery.cloud.ibm.com" \
  "$(brs_endpoint_url "https://abc.us-east.backup-recovery.cloud.ibm.com/v2")"
assert_eq "brs_endpoint_service_url" "https://abc.us-east.backup-recovery.cloud.ibm.com/v2" \
  "$(brs_endpoint_service_url "abc.us-east.backup-recovery.cloud.ibm.com")"
assert_eq "brs_endpoint_url empty" "" "$(brs_endpoint_url "")"
assert_eq "get_ibmcloud_api_endpoint prod" "cloud.ibm.com" \
  "$(get_ibmcloud_api_endpoint "abc.us-south.backup-recovery.cloud.ibm.com")"
assert_eq "get_ibmcloud_api_endpoint test" "test.cloud.ibm.com" \
  "$(get_ibmcloud_api_endpoint "abc.us-east.backup-recovery.test.cloud.ibm.com")"

# retry_cmd succeeds on attempt 2
RETRY_TMP=$(mktemp)
echo 0 > "$RETRY_TMP"
flaky_fn() {
  local n
  n=$(cat "$RETRY_TMP")
  echo $((n + 1)) > "$RETRY_TMP"
  [[ "$n" -ge 1 ]] && echo "ok" && return 0
  return 1
}
RETRY_OUT=$(retry_cmd 3 0 flaky_fn 2>/dev/null)
assert_eq "retry_cmd recovers on attempt 2" "ok" "$RETRY_OUT"
assert_eq "retry_cmd ran exactly 2 times" "2" "$(cat "$RETRY_TMP")"
rm -f "$RETRY_TMP"

###############################################################################
# 2. scripts/delete_auto_protect_pg.sh
###############################################################################
echo "=== Testing scripts/delete_auto_protect_pg.sh ==="

# 2a. 404 on delete exits 0 on attempt 1
MOCK_DIR=$(make_mock_env)
COUNT_FILE=$(mktemp)
echo 0 > "$COUNT_FILE"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"protection-group delete"*)
    c=\$(cat "$COUNT_FILE")
    echo \$((c + 1)) > "$COUNT_FILE"
    echo "Protection group not found (404)" >&2
    exit 1
    ;;
  *"protection-group get"*)
    echo '{"name":"AutoProtectK8s","policyId":"p1","environment":"kKubernetes","kubernetesParams":{}}'
    exit 0
    ;;
  *"protection-group-run list"*)
    echo '{"runs":[]}'
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
rc=0
PATH="$MOCK_DIR:$PATH" \
  "${REPO_ROOT}/scripts/delete_auto_protect_pg.sh" au-syd tenant/ 123:456:789 host.example.com >/dev/null 2>&1 || rc=$?
assert_eq "delete_auto_protect_pg 404 exits 0" "0" "$rc"
assert_eq "delete_auto_protect_pg 404 stops after 1 attempt" "1" "$(cat "$COUNT_FILE")"
rm -rf "$MOCK_DIR" "$COUNT_FILE"

# 2b. Persistent error retries 3 times and exits 0 (non-fatal)
MOCK_DIR=$(make_mock_env)
COUNT_FILE=$(mktemp)
echo 0 > "$COUNT_FILE"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"protection-group delete"*)
    c=\$(cat "$COUNT_FILE")
    echo \$((c + 1)) > "$COUNT_FILE"
    echo "KInvalidRequest: source already deleted" >&2
    exit 1
    ;;
  *"protection-group get"*)
    echo '{"name":"AutoProtectK8s","policyId":"p1","environment":"kKubernetes","kubernetesParams":{}}'
    exit 0
    ;;
  *"protection-group-run list"*)
    echo '{"runs":[]}'
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
rc=0
PATH="$MOCK_DIR:$PATH" \
  "${REPO_ROOT}/scripts/delete_auto_protect_pg.sh" au-syd tenant/ 123:456:789 host.example.com >/dev/null 2>&1 || rc=$?
assert_eq "delete_auto_protect_pg persistent error exits 0" "0" "$rc"
assert_eq "delete_auto_protect_pg retries 3 times" "3" "$(cat "$COUNT_FILE")"
rm -rf "$MOCK_DIR" "$COUNT_FILE"

###############################################################################
# 3. scripts/trigger_recovery.sh
###############################################################################
echo "=== Testing scripts/trigger_recovery.sh ==="

# 3a. Same-cluster recovery omits storageClass when empty
MOCK_DIR=$(make_mock_env)
PAYLOAD_FILE=$(mktemp)
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
prev=""
for arg in "\$@"; do
  if [[ "\$prev" == "-d" ]]; then
    printf '%s' "\$arg" > "$PAYLOAD_FILE"
  fi
  prev="\$arg"
done
printf '{"id":"rec-same-123"}\n201\n'
EOF
chmod +x "$MOCK_DIR/curl"
export IAM_TOKEN="test" # pragma: allowlist secret
REC_ID=$(PATH="$MOCK_DIR:$PATH" \
  "${REPO_ROOT}/scripts/trigger_recovery.sh" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant/" "public" "inst-1" \
  "pg-1" "snap-1" "rec-name" "restored-" "" "/tmp" "[]" 2>/dev/null)
assert_eq "trigger_recovery same-cluster returns recovery_id" "rec-same-123" "$REC_ID"
assert_eq "trigger_recovery same-cluster recoverToNewSource=false" "false" \
  "$(jq -r '.kubernetesParams.recoverNamespaceParams.kubernetesTargetParams.recoveryTargetConfig.recoverToNewSource' "$PAYLOAD_FILE")"
assert_eq "trigger_recovery omits storageClass when []" "false" \
  "$(jq -r '.kubernetesParams.recoverNamespaceParams.kubernetesTargetParams | has("storageClass")' "$PAYLOAD_FILE")"

# 3b. Cross-cluster recovery includes target source ID and storageClassMapping
REC_ID=$(PATH="$MOCK_DIR:$PATH" \
  "${REPO_ROOT}/scripts/trigger_recovery.sh" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant/" "public" "inst-2" \
  "pg-1" "snap-1" "rec-xc" "restored-" "98765" "/tmp" '[{"key":"ibmc-block-silver","value":"ibmc-vpc-block-metro-5iops-tier"}]' 2>/dev/null)
unset IAM_TOKEN
assert_eq "trigger_recovery cross-cluster returns recovery_id" "rec-same-123" "$REC_ID"
assert_eq "trigger_recovery cross-cluster recoverToNewSource=true" "true" \
  "$(jq -r '.kubernetesParams.recoverNamespaceParams.kubernetesTargetParams.recoveryTargetConfig.recoverToNewSource' "$PAYLOAD_FILE")"
assert_eq "trigger_recovery cross-cluster target source id" "98765" \
  "$(jq -r '.kubernetesParams.recoverNamespaceParams.kubernetesTargetParams.recoveryTargetConfig.newSourceConfig.source.id' "$PAYLOAD_FILE")"
assert_eq "trigger_recovery cross-cluster storageClassMapping enabled" "true" \
  "$(jq -r '.kubernetesParams.recoverNamespaceParams.kubernetesTargetParams.storageClass.useStorageClassMapping' "$PAYLOAD_FILE")"
rm -rf "$MOCK_DIR" "$PAYLOAD_FILE" /tmp/recovery_id_inst-1.txt /tmp/recovery_id_inst-2.txt

###############################################################################
# 4. scripts/check-existing-registration.sh
###############################################################################
echo "=== Testing scripts/check-existing-registration.sh ==="

# 4a. Clean cluster -> exit 0
MOCK_DIR=$(make_mock_env)
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
printf 'namespace/default\nnamespace/kube-system\n'
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/check-existing-registration.sh" >/dev/null 2>&1 || rc=$?
assert_eq "check-existing-registration clean cluster exits 0" "0" "$rc"

# 4b. Existing brs-backup-agent-* namespace -> exit 1
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
printf 'namespace/default\nnamespace/brs-backup-agent-abc123\n'
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/check-existing-registration.sh" >/dev/null 2>&1 || rc=$?
assert_eq "check-existing-registration conflict exits 1" "1" "$rc"
rm -rf "$MOCK_DIR"

###############################################################################
# 5. scripts/purge-stale-dsc-pvc.sh
###############################################################################
echo "=== Testing scripts/purge-stale-dsc-pvc.sh ==="

# 5a. Pre-install with live Running pod -> does NOT call kubectl delete
MOCK_DIR=$(make_mock_env)
DEL_MARKER=$(mktemp)
rm -f "$DEL_MARKER"
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get pod"*) echo "Running" ;;
  *"delete pvc"*) touch "$DEL_MARKER" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/purge-stale-dsc-pvc.sh" ibm-brs-data-source-connector dsc >/dev/null 2>&1
if [[ ! -f "$DEL_MARKER" ]]; then
  pass "purge-stale-dsc-pvc preserves PVCs when live pod exists"
else
  fail "purge-stale-dsc-pvc deleted PVC while live pod was running"
fi

# 5b. Pre-install with no pod + orphaned PVC -> deletes stale PVC
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get pod"*) echo "" ;;
  *"get pvc"*) echo "persistentvolumeclaim/primary-vol-dsc-0" ;;
  *"delete pvc"*) touch "$DEL_MARKER" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/purge-stale-dsc-pvc.sh" ibm-brs-data-source-connector dsc >/dev/null 2>&1
if [[ -f "$DEL_MARKER" ]]; then
  pass "purge-stale-dsc-pvc deletes orphaned PVC when no live pod exists"
else
  fail "purge-stale-dsc-pvc failed to delete orphaned PVC"
fi

# 5c. Destroy mode warns on RECLAIMPOLICY=Retain
rm -f "$DEL_MARKER"
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get pvc -n"*) echo "persistentvolumeclaim/primary-vol-dsc-0" ;;
  *"get pvc primary-vol-dsc-0"*) echo "pvc-retain-123" ;;
  *"get pv pvc-retain-123"*) echo "Retain" ;;
  *"delete pvc"*) touch "$DEL_MARKER" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
DESTROY_OUT=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/purge-stale-dsc-pvc.sh" ibm-brs-data-source-connector dsc destroy 2>&1)
if [[ -f "$DEL_MARKER" ]] && grep -q "RECLAIMPOLICY=Retain" <<< "$DESTROY_OUT"; then
  pass "purge-stale-dsc-pvc destroy deletes PVC and warns on Retain PV"
else
  fail "purge-stale-dsc-pvc destroy did not delete PVC or warn on Retain PV"
fi
rm -rf "$MOCK_DIR" "$DEL_MARKER"

###############################################################################
# 6. scripts/patch-datamover-tolerations.sh (COV-10)
###############################################################################
echo "=== Testing scripts/patch-datamover-tolerations.sh ==="

# 6a. Empty tolerations -> skips without invoking kubectl
MOCK_DIR=$(make_mock_env)
PATCH_MARKER=$(mktemp)
rm -f "$PATCH_MARKER"
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
touch "$PATCH_MARKER"
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
PATH="$MOCK_DIR:$PATH" BINARIES_PATH="$MOCK_DIR" TOLERATIONS_JSON="[]" \
  "${REPO_ROOT}/scripts/patch-datamover-tolerations.sh" >/dev/null 2>&1 || rc=$?
assert_eq "patch-datamover-tolerations empty array exits 0" "0" "$rc"
if [[ ! -f "$PATCH_MARKER" ]]; then
  pass "patch-datamover-tolerations empty array skips kubectl"
else
  fail "patch-datamover-tolerations invoked kubectl on empty tolerations"
fi

# 6b. Custom tolerations -> patches cohesity-dm DaemonSet with strategic JSON
PATCH_OUT=$(mktemp)
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get ds"*) echo "brs-backup-agent-test123" ;;
  *"patch ds cohesity-dm"*)
    prev=""
    for arg in "\$@"; do
      if [[ "\$prev" == "-p" ]]; then
        printf '%s' "\$arg" > "$PATCH_OUT"
      fi
      prev="\$arg"
    done
    exit 0
    ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
PATH="$MOCK_DIR:$PATH" BINARIES_PATH="$MOCK_DIR" \
  TOLERATIONS_JSON='[{"key":"workload","operator":"Equal","value":"gpu","effect":"NoSchedule"}]' \
  "${REPO_ROOT}/scripts/patch-datamover-tolerations.sh" >/dev/null 2>&1 || rc=$?
assert_eq "patch-datamover-tolerations kubectl patch exits 0" "0" "$rc"
assert_eq "patch-datamover-tolerations payload key" "workload" \
  "$(jq -r '.spec.template.spec.tolerations[0].key' "$PATCH_OUT")"
assert_eq "patch-datamover-tolerations payload effect" "NoSchedule" \
  "$(jq -r '.spec.template.spec.tolerations[0].effect' "$PATCH_OUT")"

# 6c. kubectl patch failure falls back to direct Kubernetes REST API PATCH
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
case "$*" in
  *"get ds"*) echo "brs-backup-agent-test123" ;;
  *"patch ds"*) exit 1 ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
cat > "$MOCK_DIR/curl" << 'EOF'
#!/usr/bin/env bash
printf '200'
EOF
chmod +x "$MOCK_DIR/curl"
rc=0
export CLUSTER_TOKEN="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" BINARIES_PATH="$MOCK_DIR" \
  CLUSTER_ENDPOINT="https://mock-k8s.example.com:30000" \
  TOLERATIONS_JSON='[{"operator":"Exists"}]' \
  "${REPO_ROOT}/scripts/patch-datamover-tolerations.sh" >/dev/null 2>&1 || rc=$?
unset CLUSTER_TOKEN
assert_eq "patch-datamover-tolerations REST fallback exits 0 on HTTP 200" "0" "$rc"
rm -rf "$MOCK_DIR" "$PATCH_MARKER" "$PATCH_OUT"

###############################################################################
# 7. cancel_pg_runs.sh (mock ibmcloud + no-op sleep)
###############################################################################
echo "--- 7. cancel_pg_runs.sh ---"
MOCK_DIR=$(mktemp -d)
cat > "$MOCK_DIR/sleep" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$MOCK_DIR/sleep"

# 7a. Missing arguments exits non-zero
rc=0
"${REPO_ROOT}/scripts/cancel_pg_runs.sh" "us-south" >/dev/null 2>&1 || rc=$?
assert_eq "cancel_pg_runs missing args exits 1" "1" "$rc"

# 7b. Active backup + archival run -> pauses PG with --kubernetes-params, cancels
#     both localTaskId and non-Canceling archivalTaskId in one call, then exits 0
CANCEL_STATE=$(mktemp)
CANCEL_PAYLOAD=$(mktemp)
PAUSE_ARGS=$(mktemp)
echo "0" > "$CANCEL_STATE"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
case "\$*" in
  login*|"backup-recovery config set"*) exit 0 ;;
  *"protection-group get"*)
    echo '{"name":"test-pg","policyId":"pol-1","environment":"kKubernetes","kubernetesParams":{"objects":[{"id":1}]}}'
    exit 0 ;;
  *"protection-group update"*)
    printf '%s\n' "\$*" > "$PAUSE_ARGS"
    exit 0 ;;
  *"protection-group-run list"*)
    n=\$(cat "$CANCEL_STATE")
    n=\$((n + 1))
    echo "\$n" > "$CANCEL_STATE"
    # First two calls (backup + archival in check_and_cancel) return an active run;
    # subsequent calls (has_active_work) return empty runs (terminal).
    if [[ "\$n" -le 2 ]]; then
      if [[ "\$*" == *"--local-backup-run-status"* ]]; then
        echo '{"runs":[{"id":"run-42","status":"Running","localBackupInfo":{"localTaskId":"local-1"}}]}'
      else
        echo '{"runs":[{"id":"run-42","archivalInfo":{"archivalTargetResults":[{"archivalTaskId":"arch-1","status":"Running"},{"archivalTaskId":"arch-2","status":"Canceling"}]}}]}'
      fi
    else
      echo '{"runs":[]}'
    fi
    exit 0 ;;
  *"protection-group-run perform-action"*)
    prev=""
    for arg in "\$@"; do
      if [[ "\$prev" == "--cancel-params" ]]; then
        printf '%s' "\$arg" > "$CANCEL_PAYLOAD"
      fi
      prev="\$arg"
    done
    exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/cancel_pg_runs.sh" \
  "us-south" "tenant1/" "cluster1/::123:456:789" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com/v2" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "cancel_pg_runs active run cancel flow exits 0" "0" "$rc"
if [[ "$(cat "$PAUSE_ARGS")" == *"--kubernetes-params"* ]]; then
  pass "cancel_pg_runs pause passes --kubernetes-params"
else
  fail "cancel_pg_runs pause missing --kubernetes-params: $(cat "$PAUSE_ARGS")"
fi
assert_eq "cancel_pg_runs cancel payload runId" "run-42" "$(jq -r '.[0].runId' "$CANCEL_PAYLOAD")"
assert_eq "cancel_pg_runs cancel payload localTaskId" "local-1" "$(jq -r '.[0].localTaskId' "$CANCEL_PAYLOAD")"
assert_eq "cancel_pg_runs cancel skips already-Canceling archival task" "1" "$(jq -r '.[0].archivalTaskId | length' "$CANCEL_PAYLOAD")"
assert_eq "cancel_pg_runs cancel includes active archivalTaskId" "arch-1" "$(jq -r '.[0].archivalTaskId[0]' "$CANCEL_PAYLOAD")"

# 7c. No active runs -> pauses PG, settles, and exits 0 without perform-action
CANCEL_CALLED=$(mktemp)
rm -f "$CANCEL_CALLED"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
case "\$*" in
  login*|"backup-recovery config set"*|"backup-recovery protection-group update"*) exit 0 ;;
  *"protection-group get"*)
    echo '{"name":"idle-pg","policyId":"pol-1","environment":"kKubernetes","kubernetesParams":{"objects":[]}}'
    exit 0 ;;
  *"protection-group-run list"*)
    echo '{"runs":[]}'
    exit 0 ;;
  *"protection-group-run perform-action"*)
    touch "$CANCEL_CALLED"
    exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/cancel_pg_runs.sh" \
  "us-south" "tenant1/" "cluster1/::123:456:789" \
  "inst.us-south.backup-recovery.cloud.ibm.com" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "cancel_pg_runs no active runs exits 0" "0" "$rc"
if [[ ! -f "$CANCEL_CALLED" ]]; then
  pass "cancel_pg_runs skips perform-action when no active runs"
else
  fail "cancel_pg_runs unexpectedly invoked perform-action with no active runs"
fi
rm -rf "$MOCK_DIR" "$CANCEL_STATE" "$CANCEL_PAYLOAD" "$PAUSE_ARGS" "$CANCEL_CALLED"

###############################################################################
# Summary
###############################################################################
echo ""
echo "Script unit tests complete: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
