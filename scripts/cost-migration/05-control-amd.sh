#!/usr/bin/env bash
# control VM Intel B2s_v2 → AMD B2as_v2 (같은 2 vCPU·8GB, 월 약 -1.1만 원)
#
# 영향: control 재부팅 동안 약 5~10분 전체 서비스 중단(ingress·API 서버가 control에만 있음) → 새벽 진행
# 데이터: 디스크 유지(etcd, Redis, 모니터링 그대로). 작업 전 etcd 스냅샷을 control에 저장
# 사전 조건: AMD(standardBasv2Family) vCPU 할당량 2 이상, chore/vm-amd-arm 이후 브랜치 체크아웃
# 되돌리기: tfvars의 kubernetes_control_vm_size를 Standard_B2s_v2로 되돌린 뒤 이 스크립트 재실행
# 사용: ./05-control-amd.sh            (PLAN_ONLY=1 이면 검사까지만)
source "$(dirname "$0")/_common.sh"

TARGET_SIZE=$(awk -F'"' '/^kubernetes_control_vm_size/{print $2}' "$TF_DIR/terraform.tfvars")
CUR_SIZE=$(az vm show -g "$RG" -n "$CONTROL_VM" --query hardwareProfile.vmSize -o tsv)
log "control 크기: 현재 $CUR_SIZE → 목표 $TARGET_SIZE"
[ "$CUR_SIZE" != "$TARGET_SIZE" ] || { log "이미 $TARGET_SIZE"; exit 0; }

FREE=$(quota_free standardBasv2Family)
[ "${FREE:-0}" -ge 2 ] || die "AMD(standardBasv2Family) vCPU 할당량 여유 ${FREE:-0} → 포털 '사용량 + 할당량'에서 2 이상으로 증가 요청"

if [ "${PLAN_ONLY:-0}" != 1 ]; then
  log "etcd 스냅샷 저장 (control: /var/backups/mate)"
  kube_script '
TS=$(date +%Y%m%d-%H%M%S)
mkdir -p /var/backups/mate
kubectl -n kube-system exec etcd-mate-k8s-control -- etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save /var/lib/etcd/snapshot-$TS.db
mv /var/lib/etcd/snapshot-$TS.db /var/backups/mate/
ls -lh /var/backups/mate/snapshot-$TS.db'
fi

tf_stage "control VM AMD 전환" \
  --update '^module\.kubernetes_vms\.azurerm_linux_virtual_machine\.control$=size' \
  --expect-changes 1 \
  -- \
  -target=module.kubernetes_vms.azurerm_linux_virtual_machine.control

[ "${PLAN_ONLY:-0}" = 1 ] && exit 0
wait_node_ready "$CONTROL_VM"
log "Running이 아닌 pod (비어 있으면 정상)"
kube 'get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded'
log "완료: $(az vm show -g "$RG" -n "$CONTROL_VM" --query hardwareProfile.vmSize -o tsv)"
