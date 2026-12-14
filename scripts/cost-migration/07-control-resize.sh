#!/usr/bin/env bash
# control VM B2s_v2(8GB) → B2ls_v2(4GB), 같은 Intel Bsv2 계열 (월 약 -5.2만 원, A안 P4)
#
# 사전 조건: A안 P1~P3 완료(모니터링 Grafana Cloud 이전, control taint로 pod를 worker로 이동),
#            control 사용 메모리 약 3.2GB 이하
# 영향: control 재부팅 동안 약 5~10분 apiserver·redis(로그인·토큰 갱신) 중단. worker의 mate·ingress는 응답
# 데이터: 디스크 유지. 작업 전 etcd 스냅샷을 control /var/backups/mate에 저장
# 되돌리기: tfvars의 kubernetes_control_vm_size를 Standard_B2s_v2로 되돌린 뒤 이 스크립트 재실행
# 사용: ./07-control-resize.sh          (PLAN_ONLY=1 이면 검사까지만)
source "$(dirname "$0")/_common.sh"

TARGET_SIZE=$(awk -F'"' '/^kubernetes_control_vm_size/{print $2}' "$TF_DIR/terraform.tfvars")
CUR_SIZE=$(az vm show -g "$RG" -n "$CONTROL_VM" --query hardwareProfile.vmSize -o tsv)
log "control 크기: 현재 $CUR_SIZE → 목표 $TARGET_SIZE"

if [ "${PLAN_ONLY:-0}" != 1 ] && [ "$CUR_SIZE" != "$TARGET_SIZE" ]; then
  log "control 사용 메모리 / etcd 스냅샷 (control: /var/backups/mate)"
  kube_script '
free -m | awk "NR==2{print \"control used MiB:\",\$3,\"/\",\$2}"
TS=$(date +%Y%m%d-%H%M%S)
mkdir -p /var/backups/mate
kubectl -n kube-system exec etcd-mate-k8s-control -- etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save /var/lib/etcd/snapshot-$TS.db
mv /var/lib/etcd/snapshot-$TS.db /var/backups/mate/
ls -lh /var/backups/mate/snapshot-$TS.db'
fi

[ "$CUR_SIZE" != "$TARGET_SIZE" ] || { log "이미 $TARGET_SIZE"; exit 0; }

tf_stage "control VM 4GB 축소" \
  --update '^module\.kubernetes_vms\.azurerm_linux_virtual_machine\.control$=size' \
  --expect-changes 1 \
  -- \
  -target=module.kubernetes_vms.azurerm_linux_virtual_machine.control

[ "${PLAN_ONLY:-0}" = 1 ] && exit 0
wait_node_ready "$CONTROL_VM"
log "Running이 아닌 pod (비어 있으면 정상)"
kube 'get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded'
log "완료: $(az vm show -g "$RG" -n "$CONTROL_VM" --query hardwareProfile.vmSize -o tsv)"
