#!/usr/bin/env bash
# worker VM x86 B2ls_v2 → ARM B2pls_v2 교체 (월 약 -1.0만 원)
#
# 순서(각 단계 따로 실행, 결과 확인 후 다음 단계):
#   ./06-worker-arm.sh precheck        ARM 할당량, 클러스터의 모든 이미지 arm64 지원 여부 (변경 없음)
#   ./06-worker-arm.sh backup-grafana  grafana.db → control 디스크 /var/backups/mate/
#   ./06-worker-arm.sh drain           worker의 pod를 control로 이동 (mate 1개·mate-bot·mate-pdf)
#   ./06-worker-arm.sh replace         노드 삭제 → Terraform으로 worker VM을 ARM 이미지로 재생성
#   ./06-worker-arm.sh bootstrap       새 VM에 containerd·kubeadm 설치 후 join
#   ./06-worker-arm.sh finalize        Grafana DB 복원, 상태 확인, join 토큰 삭제
#
# 영향: 사용자 서비스는 control의 mate로 계속 동작. 교체 중 mate 1개 운영, 모니터링 약 1시간 공백
# 데이터: worker의 Prometheus·Loki 과거 기록은 폐기(결정 사항). Grafana DB만 백업·복원
# 되돌리기: bootstrap 실패 시 tfvars를 x86(B2ls_v2, 22_04-lts-gen2)으로 되돌리고 replace·bootstrap 재실행
source "$(dirname "$0")/_common.sh"

WORKER_VM="${WORKER_VM:-mate-k8s-worker}"
WORKER_RES="module.kubernetes_vms.azurerm_linux_virtual_machine.worker"
BACKUP_DIR=/var/backups/mate

case "${1:-}" in
precheck)
  FREE=$(quota_free standardBpsv2Family)
  [ "${FREE:-0}" -ge 2 ] && log "ARM(standardBpsv2Family) 할당량 여유 $FREE" \
    || die "ARM(standardBpsv2Family) vCPU 할당량 여유 ${FREE:-0} → 포털 '사용량 + 할당량'에서 2 이상으로 증가 요청"
  grep -q '^kubernetes_worker_image_sku *= *"22_04-lts-arm64"' "$TF_DIR/terraform.tfvars" \
    || die "tfvars에 ARM 설정 없음 → chore/vm-amd-arm 이후 브랜치 체크아웃"
  log "클러스터 이미지의 arm64 지원 확인"
  IMGS=$(kube "get pods -A -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{\"\\n\"}{end}{range .spec.initContainers[*]}{.image}{\"\\n\"}{end}{end}'" | sort -u | sed 's/@sha256:.*//')
  miss=0
  while read -r img; do
    [ -n "$img" ] || continue
    if docker buildx imagetools inspect "$img" 2>/dev/null | grep -q 'linux/arm64'; then echo "  ✔ $img"
    else echo "  ✘ $img (arm64 없음 또는 조회 실패)"; miss=1; fi
  done <<< "$IMGS"
  [ "$miss" = 0 ] || die "arm64를 지원하지 않는 이미지가 있음 → 멀티 아키텍처 CI(chore/multiarch-images) 머지·재빌드 먼저"
  log "precheck 통과"
  ;;

backup-grafana)
  kube_script "
mkdir -p $BACKUP_DIR
POD=\$(kubectl -n monitoring get pod -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].metadata.name}')
TS=\$(date +%Y%m%d-%H%M%S)
kubectl -n monitoring exec \$POD -c grafana -- cat /var/lib/grafana/grafana.db > $BACKUP_DIR/grafana-\$TS.db
ln -sf grafana-\$TS.db $BACKUP_DIR/grafana-latest.db
ls -lh $BACKUP_DIR/grafana-\$TS.db
head -c 16 $BACKUP_DIR/grafana-\$TS.db | grep -q 'SQLite format 3' && echo 'SQLite 파일 확인' || { echo '백업 파일 형식 이상'; exit 1; }"
  ;;

drain)
  confirm "worker 노드를 drain (pod가 control로 이동, 모니터링 pod는 Pending)."
  kube_script "
kubectl cordon $WORKER_VM
kubectl drain $WORKER_VM --ignore-daemonsets --delete-emptydir-data --timeout=600s
kubectl get pods -A -o wide --field-selector=status.phase!=Succeeded | grep -v ' Running ' || true"
  ;;

replace)
  grep -q '^kubernetes_worker_vm_size *= *"Standard_B2pls_v2"' "$TF_DIR/terraform.tfvars" || warn "tfvars worker 크기가 B2pls_v2가 아님 (되돌리기 중이면 정상)"
  kube "get node $WORKER_VM -o jsonpath='{.spec.unschedulable}'" | grep -q true || die "worker가 drain되지 않음 → drain 먼저"
  confirm "Kubernetes에서 노드 $WORKER_VM 삭제 후 VM을 새 이미지로 재생성(기존 OS 디스크 삭제)."
  kube "delete node $WORKER_VM"
  # worker에 묶인 local-path 볼륨(Prometheus·Loki·Grafana) 정리: 새 VM은 이름이 같아 빈 폴더에 권한 없이 붙을 수 있으므로
  # PVC를 지워 새 노드에서 다시 만들게 한다 (Grafana는 finalize에서 백업 복원)
  kube_script "
for pv in \$(kubectl get pv -o jsonpath='{range .items[*]}{.metadata.name}{\" \"}{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}{\"\\n\"}{end}' | awk '\$2==\"$WORKER_VM\"{print \$1}'); do
  ns=\$(kubectl get pv \$pv -o jsonpath='{.spec.claimRef.namespace}'); pvc=\$(kubectl get pv \$pv -o jsonpath='{.spec.claimRef.name}')
  echo \"정리: \$ns/\$pvc (\$pv)\"
  [ -n \"\$pvc\" ] && kubectl -n \$ns delete pvc \$pvc --wait=false
  kubectl delete pv \$pv --wait=false
done
kubectl -n monitoring delete pod --field-selector=status.phase=Pending --wait=false"
  tf_stage "worker VM 재생성" \
    --replace "^module\.kubernetes_vms\.azurerm_linux_virtual_machine\.worker$" \
    --expect-changes 1 \
    -- \
    -target="$WORKER_RES" -replace="$WORKER_RES"
  log "새 VM: $(az vm show -g "$RG" -n "$WORKER_VM" --query '[hardwareProfile.vmSize, storageProfile.imageReference.sku]' -o tsv | tr '\n' ' ')"
  ;;

bootstrap)
  log "새 VM 에이전트 대기"
  for _ in $(seq 1 40); do
    [ "$(az vm get-instance-view -g "$RG" -n "$WORKER_VM" --query 'instanceView.vmAgent.statuses[0].displayStatus' -o tsv 2>/dev/null)" = Ready ] && break
    sleep 15
  done
  log "control에서 join 명령 발급 (토큰 유효 1시간)"
  JOIN=$(kube_script 'kubeadm token create --ttl 1h --print-join-command' | grep '^kubeadm join ' | head -1)
  [ -n "$JOIN" ] || die "join 명령 발급 실패"
  # finalize에서 이 토큰만 삭제하도록 보관
  echo "$JOIN" | sed -E 's/.*--token ([^ ]+).*/\1/' > "$STATE_DIR/join-token"; chmod 600 "$STATE_DIR/join-token"
  TMP=$(mktemp "$STATE_DIR/bootstrap.XXXXXX")
  { echo '#!/usr/bin/env bash'; printf 'export JOIN_CMD=%q\n' "$JOIN"; cat "$(dirname "$0")/worker-bootstrap.sh"; } > "$TMP"
  log "새 worker에서 설치·join 실행 (수 분 소요)"
  az vm run-command invoke -g "$RG" -n "$WORKER_VM" --command-id RunShellScript --scripts @"$TMP" \
    --query 'value[0].message' -o tsv | sed -e '/^Enable succeeded:/d'
  rm -f "$TMP"
  wait_node_ready "$WORKER_VM"
  kube "get nodes -L kubernetes.io/arch -o wide"
  ;;

finalize)
  log "Grafana DB 복원 → 재시작"
  kube_script "
kubectl -n monitoring get pvc monitoring-grafana >/dev/null 2>&1 || { echo 'Grafana PVC 없음 → ArgoCD에서 monitoring 앱 Sync 후 재실행'; exit 1; }
POD=\$(kubectl -n monitoring get pod -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].metadata.name}')
kubectl -n monitoring wait --for=condition=Ready pod/\$POD --timeout=600s
test -s $BACKUP_DIR/grafana-latest.db || { echo '백업 없음'; exit 1; }
kubectl -n monitoring exec -i \$POD -c grafana -- sh -c 'cat > /var/lib/grafana/grafana.db.restore' < $BACKUP_DIR/grafana-latest.db
kubectl -n monitoring exec \$POD -c grafana -- sh -c 'cd /var/lib/grafana && mv grafana.db.restore grafana.db && rm -f grafana.db-journal grafana.db-wal grafana.db-shm'
kubectl -n monitoring delete pod \$POD --wait=false
sleep 20
kubectl -n monitoring rollout status deployment -l app.kubernetes.io/name=grafana --timeout=600s 2>/dev/null || kubectl -n monitoring get pods -l app.kubernetes.io/name=grafana"
  log "상태 확인"
  TOKEN=$(cat "$STATE_DIR/join-token" 2>/dev/null || true)
  kube_script "
echo '[노드]'; kubectl get nodes -L kubernetes.io/arch
echo '[mate 배치]'; kubectl -n mate get pods -o wide
echo '[Running 아닌 pod]'; kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded
${TOKEN:+kubeadm token delete $TOKEN}"
  rm -f "$STATE_DIR/join-token"
  ;;

*) die "사용: $0 precheck|backup-grafana|drain|replace|bootstrap|finalize" ;;
esac
