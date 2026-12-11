#!/usr/bin/env bash
# 비용 절감 마이그레이션 스크립트 공통 설정·함수
set -euo pipefail

RG="${RG:-kusitms_mate}"
CONTROL_VM="${CONTROL_VM:-mate-k8s-control}"
KV_NAME="${KV_NAME:-kusitms-mate-keyvault}"
AZ_REDIS_NAME="${AZ_REDIS_NAME:-kusitms-mate-redis}"
ACR_NAME="${ACR_NAME:-kusitmsmateacr}"
GHCR_REPO="${GHCR_REPO:-ghcr.io/kusitms-checkmate}"
STATE_DIR="${STATE_DIR:-$HOME/.mate-cost-migration}"   # 되돌리기용 이전 값 보관(저장소 밖)
REPO_ROOT="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"

mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"

log()  { printf '\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '\033[1;33m[주의]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[중단]\033[0m %s\n' "$*" >&2; exit 1; }

confirm() {
  local ans
  read -r -p "$1 계속하려면 yes 입력: " ans
  [ "$ans" = "yes" ] || die "취소"
}

# control 노드에서 kubectl 실행 (SSH·공인 IP 없이 Azure VM Run Command 사용)
# 사용: kube 'get pods -n mate'   또는   kube_script "<여러 줄 셸 스크립트>"
kube_script() {
  local script="export KUBECONFIG=/etc/kubernetes/admin.conf
set -e
$1"
  az vm run-command invoke -g "$RG" -n "$CONTROL_VM" --command-id RunShellScript \
    --scripts "$script" --query 'value[0].message' -o tsv 2>/dev/null \
    | sed -e '/^Enable succeeded:/d' -e '/^\[stdout\]$/d' -e '/^\[stderr\]$/d' -e '/^$/d'
}
kube() { kube_script "kubectl $*"; }
