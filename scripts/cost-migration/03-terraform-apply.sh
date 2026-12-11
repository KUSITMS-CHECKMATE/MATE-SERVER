#!/usr/bin/env bash
# 3단계: Terraform으로 Azure Redis·ACR·control 공인 IP 삭제 (비용이 실제로 줄어드는 단계)
#
# 사전 조건
#   - 1·2단계 완료 후 며칠 정상 운영 확인 (삭제 후에는 되돌리기 불가)
#   - chore/terraform-cost-cleanup 체크아웃 (또는 머지된 main)
#   - 환경변수: TF_VAR_postgres_admin_password(실제 값), CLOUDFLARE_API_TOKEN
# 동작
#   tfstate 백업 → plan → 허용 목록 밖의 변경이 있으면 중단 → 확인 후 apply
# 사용: ./03-terraform-apply.sh [plan-only]
source "$(dirname "$0")/_common.sh"

TF_DIR="$REPO_ROOT/infra/terraform/environments/prod"
cd "$TF_DIR"

[ -n "${TF_VAR_postgres_admin_password:-}" ] || die "TF_VAR_postgres_admin_password 미설정. 실제 값이 아니면 DB 관리자 비밀번호가 바뀜"
[ -n "${CLOUDFLARE_API_TOKEN:-}" ] || die "CLOUDFLARE_API_TOKEN 미설정"
grep -q 'module "redis"' main.tf && die "main.tf에 module \"redis\"가 남아 있음 → chore/terraform-cost-cleanup 브랜치에서 실행"

TS=$(date +%Y%m%d-%H%M%S)
cp terraform.tfstate "$STATE_DIR/terraform.tfstate.$TS"
chmod 600 "$STATE_DIR/terraform.tfstate.$TS"
log "tfstate 백업: $STATE_DIR/terraform.tfstate.$TS"

terraform init -input=false >/dev/null
PLAN="$STATE_DIR/cost-cleanup-$TS.tfplan"
terraform plan -input=false -out="$PLAN" -no-color | grep -E '^  # |^Plan:' || true

log "변경 내용 검사"
terraform show -json "$PLAN" | python3 -c '
import sys, json, re
plan = json.load(sys.stdin)
allowed_delete = [
    r"^module\.redis\.",
    r"^module\.container_registry\.",
    r"^module\.identity_role_assignments\.azurerm_role_assignment\.acr_pull",
    r"^azurerm_role_assignment\.github_actions_acr_push",
    r"^module\.kubernetes_vms\.azurerm_public_ip\.control$",
]
allowed_update = [
    r"^module\.kubernetes_vms\.azurerm_network_interface\.control$",
]
tag_only_ok = [r"^module\.keyvault\.azurerm_key_vault_secret\.app"]  # 포털에서 붙은 태그 drift
bad = []
for rc in plan.get("resource_changes", []):
    a, acts = rc["address"], rc["change"]["actions"]
    if acts == ["no-op"] or acts == ["read"]:
        continue
    if acts == ["delete"] and any(re.match(p, a) for p in allowed_delete):
        print("  삭제 허용:", a); continue
    if acts == ["update"] and any(re.match(p, a) for p in allowed_update):
        print("  변경 허용:", a); continue
    if acts == ["update"] and any(re.match(p, a) for p in tag_only_ok):
        b, c = rc["change"]["before"] or {}, rc["change"]["after"] or {}
        diff = [k for k in set(b) | set(c) if b.get(k) != c.get(k) and k != "tags"]
        if not diff:
            print("  태그만 변경(허용):", a); continue
    bad.append("{} {}".format(acts, a))
if bad:
    print("\n허용 목록 밖의 변경 → 중단:")
    for x in bad: print("  ✘", x)
    print("Postgres 변경이 보이면 TF_VAR_postgres_admin_password 값 확인")
    sys.exit(1)
print("검사 통과")
'

[ "${1:-}" = plan-only ] && { log "plan-only: 적용하지 않음 ($PLAN)"; exit 0; }

BST=$(az network bastion show -g "$RG" -n mate-vnet-bastion --query provisioningState -o tsv 2>/dev/null || echo 없음)
[ "$BST" = "Succeeded" ] || warn "Bastion 상태 $BST: 공인 IP 삭제 후 SSH 불가. 접속은 Run Command(_common.sh의 kube)로만 가능"
confirm "위 리소스를 삭제(되돌리기 불가)."
terraform apply -input=false "$PLAN"
log "완료. 다음 날부터 비용 확인: ./04-cost-check.sh"
