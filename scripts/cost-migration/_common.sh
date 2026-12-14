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

# control 노드에서 kubectl 실행 (SSH 없이 Azure VM Run Command 사용)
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

# Terraform 단계 실행: state 백업 → plan(-target 등) → tf_guard.py 검사 → 확인 → apply
# 사용: tf_stage "<설명>" <tf_guard 인자...> -- <terraform plan 인자...>
#       PLAN_ONLY=1 이면 검사까지만
TF_DIR="${TF_DIR:-$REPO_ROOT/infra/terraform/environments/prod}"
tf_stage() {
  local label="$1"; shift
  local gargs=() pargs=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do gargs+=("$1"); shift; done
  [ $# -gt 0 ] && shift
  pargs=("$@")
  [ -n "${TF_VAR_postgres_admin_password:-}" ] || die "TF_VAR_postgres_admin_password 미설정 (실제 값 필요)"
  [ -n "${CLOUDFLARE_API_TOKEN:-}" ] || die "CLOUDFLARE_API_TOKEN 미설정"
  local ts plan
  ts=$(date +%Y%m%d-%H%M%S)
  plan="$STATE_DIR/$ts.tfplan"
  ( cd "$TF_DIR"
    cp terraform.tfstate "$STATE_DIR/terraform.tfstate.$ts" && chmod 600 "$STATE_DIR/terraform.tfstate.$ts"
    log "[$label] tfstate 백업: $STATE_DIR/terraform.tfstate.$ts"
    terraform init -input=false >/dev/null
    terraform plan -input=false -no-color -out="$plan" "${pargs[@]}" | grep -E '^  # |^Plan:|^No changes' || true
    log "[$label] 변경 검사"
    terraform show -json "$plan" | python3 "$REPO_ROOT/scripts/cost-migration/tf_guard.py" "${gargs[@]}"
  ) || die "[$label] 검사 실패: 적용하지 않음"
  if [ "${PLAN_ONLY:-0}" = 1 ]; then log "[$label] PLAN_ONLY: 적용하지 않음"; return 0; fi
  confirm "[$label] 위 변경을 적용."
  ( cd "$TF_DIR" && terraform apply -input=false "$plan" )
}

# 리전 vCPU 할당량 여유 확인: quota_free <family 이름> → 남은 vCPU 출력
quota_free() {
  az vm list-usage -l "${LOCATION:-southeastasia}" -o json 2>/dev/null | python3 -c "
import sys, json
for u in json.load(sys.stdin):
    if u['name']['value'] == '$1':
        print(int(u['limit']) - int(u['currentValue'])); break
else:
    print(0)"
}

# control 노드에 kubectl 명령을 보내 조건이 맞을 때까지 대기
wait_node_ready() {
  local node="$1"
  for _ in $(seq 1 40); do
    if kube "get node $node --no-headers" 2>/dev/null | grep -q " Ready"; then
      log "노드 $node Ready"; return 0
    fi
    sleep 15
  done
  die "노드 $node 가 10분 안에 Ready가 되지 않음"
}
