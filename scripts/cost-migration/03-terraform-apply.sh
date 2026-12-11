#!/usr/bin/env bash
# 3단계: Terraform으로 Azure Redis·ACR 삭제 (비용이 실제로 줄어드는 단계)
#
# 사전 조건
#   - 1·2단계 완료 후 며칠 정상 운영 확인 (삭제 후에는 되돌리기 불가)
#   - Redis·ACR 모듈이 빠진 브랜치(chore/terraform-cost-cleanup 이후) 체크아웃
#   - 환경변수: TF_VAR_postgres_admin_password(실제 값), CLOUDFLARE_API_TOKEN
# 동작: 삭제 대상만 -target으로 plan → 허용 목록(삭제 7개) 밖 변경 시 중단 → 확인 후 apply
# 사용: ./03-terraform-apply.sh            (PLAN_ONLY=1 이면 검사까지만)
source "$(dirname "$0")/_common.sh"

grep -q 'module "redis"' "$TF_DIR/main.tf" && die "main.tf에 module \"redis\"가 남아 있음 → chore/terraform-cost-cleanup 이후 브랜치에서 실행"

tf_stage "Redis·ACR 삭제" \
  --delete '^module\.redis\.' \
  --delete '^module\.container_registry\.' \
  --delete '^module\.identity_role_assignments\.azurerm_role_assignment\.acr_pull' \
  --delete '^azurerm_role_assignment\.github_actions_acr_push' \
  --expect-changes 7 \
  -- \
  -target=module.redis \
  -target=module.container_registry \
  -target=module.identity_role_assignments.azurerm_role_assignment.acr_pull \
  -target=azurerm_role_assignment.github_actions_acr_push

log "완료. 다음 날부터 비용 확인: ./04-cost-check.sh"
