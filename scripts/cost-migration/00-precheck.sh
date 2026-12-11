#!/usr/bin/env bash
# 마이그레이션 전 점검 (읽기 전용, 아무것도 바꾸지 않음)
source "$(dirname "$0")/_common.sh"

ok=0; bad=0
pass() { printf '  \033[32m✔\033[0m %s\n' "$*"; ok=$((ok+1)); }
fail() { printf '  \033[31m✘\033[0m %s\n' "$*"; bad=$((bad+1)); }

log "1. Azure 로그인·구독"
SUB_NAME=$(az account show --query name -o tsv 2>/dev/null) && pass "az 로그인: $SUB_NAME" || fail "az login 필요"
az group show -n "$RG" >/dev/null 2>&1 && pass "리소스 그룹 $RG 접근" || fail "리소스 그룹 $RG 접근 불가 (az account set -s <구독>)"

log "2. Key Vault 시크릿 읽기 권한"
az keyvault secret show --vault-name "$KV_NAME" -n redis-host --query name -o tsv >/dev/null 2>&1 \
  && pass "Key Vault $KV_NAME 시크릿 읽기 가능" || fail "Key Vault 시크릿 권한 없음 (Key Vault Secrets Officer 필요)"

log "3. control 노드 원격 명령(Run Command)"
AGENT=$(az vm get-instance-view -g "$RG" -n "$CONTROL_VM" --query "instanceView.vmAgent.statuses[0].displayStatus" -o tsv 2>/dev/null || true)
[ "$AGENT" = "Ready" ] && pass "VM 에이전트 Ready" || fail "VM 에이전트 상태: ${AGENT:-알 수 없음}"
NODES=$(kube 'get nodes --no-headers' 2>/dev/null || true)
[ -n "$NODES" ] && pass "Run Command로 kubectl 실행 가능" && echo "$NODES" | sed 's/^/      /' || fail "Run Command로 kubectl 실행 실패"

log "4. Bastion (control 공인 IP 제거 후 SSH 경로)"
BST=$(az network bastion show -g "$RG" -n mate-vnet-bastion --query provisioningState -o tsv 2>/dev/null || echo 없음)
[ "$BST" = "Succeeded" ] && pass "Bastion 정상" || fail "Bastion 상태 $BST → 공인 IP 제거 전 복구 또는 Run Command만으로 운영할지 결정 필요"

log "5. Azure Redis 사용량 (새 Redis maxmemory 128MB 대비)"
RID=$(az redis show -g "$RG" -n "$AZ_REDIS_NAME" --query id -o tsv 2>/dev/null || true)
if [ -n "$RID" ]; then
  MAXB=$(az monitor metrics list --resource "$RID" --metric usedmemory --interval PT1H --offset 7d --aggregation Maximum \
    --query "max(value[0].timeseries[0].data[].maximum)" -o tsv 2>/dev/null || echo 0)
  MB=$(python3 -c "print(round(float('${MAXB:-0}' or 0)/2**20,1))")
  python3 -c "import sys; sys.exit(0 if float('$MB')<64 else 1)" && pass "7일 최대 ${MB}MB" || fail "7일 최대 ${MB}MB → redis.yaml maxmemory 상향 필요"
else
  warn "Azure Redis 없음(이미 삭제?)"
fi

log "6. 외부로 나가는 IP (Toss 등 IP 허용 목록 확인용)"
CIP=$(az network public-ip show -g "$RG" -n mate-k8s-control-pip --query ipAddress -o tsv 2>/dev/null || echo 없음)
IIP=$(az network public-ip show -g "$RG" -n mate-k8s-control-ingress-pip --query ipAddress -o tsv 2>/dev/null || echo 없음)
echo "      control 공인 IP: $CIP  (제거 예정)"
echo "      ingress 공인 IP: $IIP  (제거 후 control·worker 모두 이 IP로 나감)"
warn "외부 API(Toss 등)에 IP 허용 목록이 있으면 ingress IP 등록 여부를 직접 확인"

log "7. 로컬 도구"
for c in docker gh terraform python3; do command -v $c >/dev/null && pass "$c" || fail "$c 없음"; done
docker buildx version >/dev/null 2>&1 && pass "docker buildx" || fail "docker buildx 없음"
GH_USER=$(gh api user --jq .login 2>/dev/null || true)
echo "      gh 활성 계정: ${GH_USER:-없음} (KUSITMS-CHECKMATE 쓰기·패키지 권한 있는 계정이어야 함)"
gh auth status 2>&1 | grep -q "write:packages" && pass "gh 토큰 write:packages" || fail "gh 토큰에 write:packages 없음 → gh auth refresh -s write:packages,read:packages"

log "8. 작업 브랜치"
for b in chore/redis-in-cluster chore/ghcr-registry chore/terraform-cost-cleanup; do
  git -C "$REPO_ROOT" rev-parse --verify -q "$b" >/dev/null && pass "$b" || fail "$b 없음"
done

echo; log "결과: 통과 $ok, 실패 $bad"
[ "$bad" -eq 0 ] || exit 1
