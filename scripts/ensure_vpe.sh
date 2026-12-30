#!/bin/bash
# ensure_vpe.sh — Idempotent create-and-forget VPE gateway + reserved IPs.
#
# Creates an IBM Cloud VPC Virtual Private Endpoint gateway for a given service
# CRN, plus one reserved IP per subnet, then exits. Because Terraform tracks
# this only via a terraform_data resource (not via provider resources), the VPE
# and IPs are NEVER destroyed when `terraform destroy` runs — they are shared
# infrastructure that outlives any individual workspace.
#
# Idempotent: if a VPE with the given name already exists in the VPC, the
# script exits 0 without making any changes.
#
# Usage:
#   ensure_vpe.sh VPE_NAME VPC_ID SERVICE_CRN RESOURCE_GROUP_ID REGION \
#                 SECURITY_GROUP_ID SUBNET_IDS_COMMA_SEPARATED
#
# IBMCLOUD_API_KEY must be set as an environment variable.
#
# Outputs to stdout (one per line, for capture):
#   <reserved_ip_id_zone1>
#   <reserved_ip_id_zone2>
#   ...
#   VPE_ID
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common_utils.sh
source "${SCRIPT_DIR}/common_utils.sh"

if [ "$#" -lt 7 ]; then
  echo "Usage: $0 VPE_NAME VPC_ID SERVICE_CRN RESOURCE_GROUP_ID REGION SECURITY_GROUP_ID SUBNET_IDS" >&2
  exit 1
fi

if [ -z "${IBMCLOUD_API_KEY:-}" ]; then # pragma: allowlist secret
  echo "ERROR: IBMCLOUD_API_KEY is not set" >&2
  exit 1
fi

VPE_NAME="$1"
VPC_ID="$2"
SERVICE_CRN="$3"
RESOURCE_GROUP_ID="$4"
REGION="$5"
SECURITY_GROUP_ID="$6"
# Comma-separated list of subnet IDs
SUBNET_IDS_RAW="$7"

echo "=== ensure_vpe.sh ===" >&2
echo "VPE name:       ${VPE_NAME}" >&2
echo "VPC:            ${VPC_ID}" >&2
echo "Service CRN:    ${SERVICE_CRN}" >&2
echo "Region:         ${REGION}" >&2
echo "Security group: ${SECURITY_GROUP_ID}" >&2
echo "Subnets:        ${SUBNET_IDS_RAW}" >&2

# ---------------------------------------------------------------------------
# 0. Authenticate and Target (isolated IBMCLOUD_HOME avoids parallel CLI races)
# ---------------------------------------------------------------------------
init_isolated_ibmcloud_home

echo "Authenticating via ibmcloud CLI..." >&2
export IBMCLOUD_API_KEY
login_args=(-r "${REGION}" -g "${RESOURCE_GROUP_ID}" -q)
if [ -n "${IBMCLOUD_API_ENDPOINT:-}" ]; then
  login_args+=(-a "${IBMCLOUD_API_ENDPOINT}")
elif [ "${PROVIDER_VISIBILITY:-}" = "private" ]; then
  login_args+=(-a "private.cloud.ibm.com")
fi
retry_cmd 3 10 ibmcloud login "${login_args[@]}" >&2

# ---------------------------------------------------------------------------
# 1. Check if VPE already exists (idempotent guard + missing subnet IP reconcile)
# ---------------------------------------------------------------------------
echo "Checking for existing VPE '${VPE_NAME}' in VPC '${VPC_ID}'..." >&2
existing=$(retry_cmd 3 10 ibmcloud is endpoint-gateways --output json | \
  jq -r --arg vpe_name "${VPE_NAME}" --arg vpc_id "${VPC_ID}" '.[] | select(.name == $vpe_name and .vpc.id == $vpc_id) | .id')

if [ -n "${existing}" ]; then
  VPE_ID="${existing}"
  echo "VPE '${VPE_NAME}' already exists (id=${VPE_ID}) — reconciling subnet reserved IPs." >&2
else
  # ---------------------------------------------------------------------------
  # 2. Create the VPE gateway
  # ---------------------------------------------------------------------------
  echo "Creating VPE gateway '${VPE_NAME}'..." >&2

  vpe_body=$(retry_cmd 3 10 ibmcloud is endpoint-gateway-create \
    --name "${VPE_NAME}" \
    --vpc "${VPC_ID}" \
    --target "${SERVICE_CRN}" \
    --resource-group-id "${RESOURCE_GROUP_ID}" \
    --sg "${SECURITY_GROUP_ID}" \
    --output json)

  VPE_ID=$(echo "${vpe_body}" | jq -r '.id')
  echo "✓ VPE created: ${VPE_ID}" >&2
fi

# ---------------------------------------------------------------------------
# 3. Ensure a bound reserved IP with --auto-delete true exists in each subnet
# ---------------------------------------------------------------------------
IFS=',' read -ra SUBNETS <<< "${SUBNET_IDS_RAW}"
for subnet_id in "${SUBNETS[@]}"; do
  subnet_id="${subnet_id// /}"   # trim spaces
  [ -z "${subnet_id}" ] && continue

  if [ -n "${existing}" ]; then
    existing_rip=$(retry_cmd 3 5 ibmcloud is subnet-reserved-ips "${subnet_id}" --output json 2>/dev/null | \
      jq -r --arg vpe "${VPE_ID}" '.[]? | select(.target.id == $vpe) | .id' | head -n 1 || true)
    if [ -n "${existing_rip}" ]; then
      echo "✓ Reserved IP ${existing_rip} already bound to VPE ${VPE_ID} in subnet ${subnet_id}." >&2
      continue
    fi
  fi

  echo "Creating and binding reserved IP in subnet ${subnet_id}..." >&2

  rip_body=$(retry_cmd 3 10 ibmcloud is subnet-reserved-ip-create "${subnet_id}" \
    --target "${VPE_ID}" \
    --trt endpoint_gateway \
    --auto-delete true \
    --output json)

  RIP_ID=$(echo "${rip_body}" | jq -r '.id')
  echo "✓ Reserved IP ${RIP_ID} created and bound to VPE ${VPE_ID} in subnet ${subnet_id} (auto-delete=true)" >&2
  echo "${RIP_ID}"
done

echo "✓ VPE ${VPE_NAME} ready." >&2
echo "${VPE_ID}"
