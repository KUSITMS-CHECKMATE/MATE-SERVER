#!/usr/bin/env bash
# 1단계: Azure Redis → 클러스터 내부 Redis 전환
#
# 사전 조건: chore/redis-in-cluster 머지 → ArgoCD가 statefulset/redis 생성 완료
# 사용:
#   ./01-redis-cutover.sh status      현재 상태 확인 (변경 없음)
#   ./01-redis-cutover.sh switch      Key Vault 값 전환 → 시크릿 동기화 → mate·mate-bot 재시작
#   ./01-redis-cutover.sh copy-dry    토큰 복사 Job, 건수만 확인
#   ./01-redis-cutover.sh copy        토큰 복사 Job 실행 (switch 직후)
#   ./01-redis-cutover.sh rollback    Key Vault 값을 Azure Redis로 되돌리고 재시작
source "$(dirname "$0")/_common.sh"

NEW_HOST="redis.mate.svc.cluster.local"
NEW_PORT="6379"
NEW_SSL="false"
BACKUP="$STATE_DIR/redis-kv-before.env"
JOB_PATH="deploy/apps/mate/oneoff/redis-copy-job.yaml"

kv_get() { az keyvault secret show --vault-name "$KV_NAME" -n "$1" --query value -o tsv; }
kv_set() { az keyvault secret set --vault-name "$KV_NAME" -n "$1" --value "$2" -o none; }

sync_and_restart() {
  local expect_host="$1"
  log "ExternalSecret 강제 동기화 → 시크릿 반영 확인 → mate·mate-bot 재시작"
  kube_script "
kubectl -n mate annotate externalsecret mate-app-from-kv force-sync=\$(date +%s) --overwrite
for i in \$(seq 1 30); do
  H=\$(kubectl -n mate get secret mate-app-secrets -o jsonpath='{.data.REDIS_HOST}' | base64 -d)
  [ \"\$H\" = '$expect_host' ] && break
  sleep 5
done
echo \"secret REDIS_HOST=\$H\"
[ \"\$H\" = '$expect_host' ] || { echo '시크릿 미반영: 재시작하지 않음'; exit 1; }
kubectl -n mate rollout restart deployment/mate deployment/mate-bot
kubectl -n mate rollout status deployment/mate --timeout=600s
kubectl -n mate rollout status deployment/mate-bot --timeout=600s
kubectl -n mate get pods -o wide"
}

case "${1:-status}" in
status)
  log "클러스터 Redis 상태"
  kube_script "kubectl -n mate get statefulset redis 2>&1 || true
kubectl -n mate get pods -l app=redis -o wide 2>&1 || true
kubectl -n mate exec redis-0 -- sh -c 'redis-cli -a \"\$REDIS_PASSWORD\" --no-auth-warning dbsize' 2>&1 || true
echo \"secret REDIS_HOST=\$(kubectl -n mate get secret mate-app-secrets -o jsonpath='{.data.REDIS_HOST}' | base64 -d)\""
  log "Key Vault 값 (비밀번호 제외)"
  for s in redis-host redis-port redis-ssl-enabled; do printf '  %-18s %s\n' "$s" "$(kv_get $s)"; done
  ;;

switch)
  log "새 Redis 준비 상태 확인"
  READY=$(kube 'get statefulset redis -n mate -o jsonpath={.status.readyReplicas}' | tr -d '[:space:]')
  [ "$READY" = "1" ] || die "statefulset/redis 미준비(readyReplicas=${READY:-0}). chore/redis-in-cluster 머지·ArgoCD 동기화 먼저"
  CUR_HOST=$(kv_get redis-host)
  [ "$CUR_HOST" != "$NEW_HOST" ] || die "이미 전환됨 (redis-host=$CUR_HOST)"
  {
    echo "redis-host=$CUR_HOST"
    echo "redis-port=$(kv_get redis-port)"
    echo "redis-ssl-enabled=$(kv_get redis-ssl-enabled)"
  } > "$BACKUP"; chmod 600 "$BACKUP"
  log "이전 값 백업: $BACKUP"; cat "$BACKUP" | sed 's/^/  /'
  warn "재시작 중 mate pod가 하나씩 교체됨. 직후 'copy' 실행 전까지 기존 로그인 사용자는 재로그인 필요할 수 있음"
  confirm "Key Vault redis-host/port/ssl을 $NEW_HOST:$NEW_PORT (ssl=$NEW_SSL)로 변경."
  kv_set redis-host "$NEW_HOST"; kv_set redis-port "$NEW_PORT"; kv_set redis-ssl-enabled "$NEW_SSL"
  sync_and_restart "$NEW_HOST"
  log "완료. 바로 다음 실행: ./01-redis-cutover.sh copy-dry → copy"
  ;;

copy-dry|copy)
  DRY=$([ "$1" = copy-dry ] && echo true || echo false)
  REF=$(git -C "$REPO_ROOT" cat-file -e "origin/main:$JOB_PATH" 2>/dev/null && echo origin/main || echo chore/redis-in-cluster)
  YAML=$(git -C "$REPO_ROOT" show "$REF:$JOB_PATH" | python3 -c "
import sys
s=sys.stdin.read()
a='- name: DRY_RUN\n              value: \"false\"'
assert a in s, 'DRY_RUN env 블록을 찾지 못함'
print(s.replace(a, a.replace('\"false\"', '\"$DRY\"')))")
  log "복사 Job 실행 (DRY_RUN=$DRY, 매니페스트: $REF)"
  [ "$DRY" = true ] || confirm "Azure Redis의 auth:* 키를 새 Redis로 복사(기존 키는 덮어쓰지 않음)."
  kube_script "
kubectl -n mate delete job redis-copy-from-azure --ignore-not-found --wait=true
cat <<'YAML_EOF' | kubectl apply -f -
$YAML
YAML_EOF
for i in \$(seq 1 60); do
  S=\$(kubectl -n mate get job redis-copy-from-azure -o jsonpath='{.status.succeeded}{.status.failed}')
  [ -n \"\$S\" ] && break
  sleep 5
done
kubectl -n mate logs job/redis-copy-from-azure --tail=20
kubectl -n mate get job redis-copy-from-azure -o jsonpath='succeeded={.status.succeeded} failed={.status.failed}{\"\\n\"}'"
  ;;

rollback)
  [ -f "$BACKUP" ] || die "백업 파일 없음: $BACKUP"
  # shellcheck disable=SC1090
  OLD_HOST=$(grep '^redis-host=' "$BACKUP" | cut -d= -f2-)
  OLD_PORT=$(grep '^redis-port=' "$BACKUP" | cut -d= -f2-)
  OLD_SSL=$(grep '^redis-ssl-enabled=' "$BACKUP" | cut -d= -f2-)
  az redis show -g "$RG" -n "$AZ_REDIS_NAME" -o none 2>/dev/null || die "Azure Redis가 이미 삭제됨 → 되돌리기 불가"
  confirm "Key Vault를 $OLD_HOST:$OLD_PORT (ssl=$OLD_SSL)로 되돌림."
  kv_set redis-host "$OLD_HOST"; kv_set redis-port "$OLD_PORT"; kv_set redis-ssl-enabled "$OLD_SSL"
  sync_and_restart "$OLD_HOST"
  ;;

*) die "사용: $0 status|switch|copy-dry|copy|rollback" ;;
esac
