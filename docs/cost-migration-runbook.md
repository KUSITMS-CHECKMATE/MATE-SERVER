# Azure 비용 절감 마이그레이션 런북 (2026-12)

## 개요
- 목표: 월 약 21만 원(2026-09~11 실측) → 1차 약 17.2만 원 → 2차(VM 교체) 약 15.1만 원
- 1차 대상: Azure Cache for Redis(+Private Endpoint·DNS 존), ACR Basic
- 2차 대상: control VM Intel → AMD, worker VM x86 → ARM
- 유지: VM 2대, mate 2 replica, control 노드 공인 IP(SSH 접속용), PostgreSQL(현재 무료 혜택으로 청구 0원)
- 스크립트: `scripts/cost-migration/` (로컬 Mac에서 실행, 클러스터 명령은 Azure VM Run Command로 control 노드에서 실행)

| 항목 | 월 비용(실측) | 대체 | 브랜치 |
|---|---|---|---|
| Azure Redis C0 + PE + DNS 존 | 약 31,400원 | 클러스터 내부 Redis(StatefulSet, AOF) | `chore/redis-in-cluster` |
| ACR Basic | 약 6,700원 | GHCR 공개 패키지 | `chore/ghcr-registry` |
| Terraform 정리 | - | 위 두 리소스 삭제 | `chore/terraform-cost-cleanup` |
| control VM B2s_v2(Intel) | 약 103,900원 | B2as_v2(AMD, 동일 2 vCPU·8GB), 약 92,500원 | `chore/vm-amd-arm` |
| worker VM B2ls_v2(x86) | 약 51,700원 | B2pls_v2(ARM, 동일 2 vCPU·4GB), 약 41,600원 | `chore/vm-amd-arm` |
| 앱 이미지 amd64 전용 | - | amd64+arm64 멀티 아키텍처 빌드 | `chore/multiarch-images` |

## 전체 순서
| 단계 | 작업 | 서비스 영향 | 되돌리기 |
|---|---|---|---|
| 0 | 사전 점검·준비 | 없음 | - |
| 1 | Redis 전환 + 토큰 복사 | mate·mate-bot 순차 재시작 | Azure Redis 삭제 전까지 가능 |
| 2 | 이미지 GHCR 복사 → 매니페스트 전환 | mate·mate-pdf 재배포 | ACR 삭제 전까지 가능 |
| 3 | 1·2 이후 3일 이상 정상 운영 확인 | 없음 | - |
| 4 | Terraform 적용(Azure 리소스 삭제) | 없음 | 불가(삭제) |
| 5 | 다음 날부터 비용 확인 | 없음 | - |
| 6 | 멀티 아키텍처 이미지 전환 | mate·mate-pdf 재배포 | 머지 revert |
| 7 | control VM AMD 전환 | **약 5~10분 전체 중단** (새벽) | 크기 원복(재부팅) |
| 8 | worker VM ARM 교체 | 사용자 영향 없음, 모니터링 약 1시간 공백 | x86으로 재교체 |

## 0단계: 사전 점검
```bash
./scripts/cost-migration/00-precheck.sh
```
- 점검 항목: az 로그인, Key Vault 권한, Run Command로 kubectl 실행, Azure Redis 사용량, 로컬 도구, 브랜치
- 사전 조치: gh 계정 `rossenzii`(조직 admin) 사용, 토큰에 `write:packages` 추가 → `gh auth refresh -h github.com -s write:packages,read:packages`
- 추가 확인(수동)
  - 팀 공지: 1단계 재시작 시각
  - 로컬 Terraform state 백업 위치: `~/.mate-cost-migration/`(스크립트가 자동 백업)

## 1단계: Redis 전환
- 저장 데이터: JWT 리프레시 토큰, Toss 토큰, ShedLock 락(7일 최대 사용량 0.5MB)
- 새 Redis: `redis:7.4-alpine` 1개, AOF 영속화, `noeviction`, 비밀번호는 기존 `redis-password` 재사용
- 토큰 복사로 재로그인 없이 전환(복사 Job은 TTL 유지, 기존 키 덮어쓰기 없음, `auth:*`만 대상)

```bash
# 1) chore/redis-in-cluster 머지 → ArgoCD가 redis StatefulSet 생성
./scripts/cost-migration/01-redis-cutover.sh status     # statefulset redis READY 1/1 확인
# 2) Key Vault 전환 → 시크릿 강제 동기화 → mate·mate-bot 재시작
./scripts/cost-migration/01-redis-cutover.sh switch
# 3) 바로 이어서 토큰 복사(먼저 건수 확인)
./scripts/cost-migration/01-redis-cutover.sh copy-dry
./scripts/cost-migration/01-redis-cutover.sh copy
```
- 확인
  - `status`에서 `dbsize` 증가, 시크릿 `REDIS_HOST=redis.mate.svc.cluster.local`
  - 앱 로그에 Redis 연결 오류 없음, 로그인·토큰 갱신 정상, 스케줄러(ShedLock) 정상 실행
- 되돌리기: `./scripts/cost-migration/01-redis-cutover.sh rollback`(Key Vault 이전 값 복원 + 재시작)
- 미검증 항목: Azure Redis TLS(6380) 접속은 실환경에서 `copy-dry`로 첫 확인

## 2단계: ACR → GHCR
```bash
# 1) 현재 운영 태그를 GHCR로 복사 (origin/main kustomization 기준)
./scripts/cost-migration/02-ghcr-images.sh copy
# 2) GitHub 조직 Packages에서 mate, mate-pdf → Public 전환, MATE-SERVER 저장소 연결 (조직 관리자)
# 3) 로그인 없이 받을 수 있는지 확인 → 통과 시에만 머지
./scripts/cost-migration/02-ghcr-images.sh verify
# 4) chore/ghcr-registry 머지 → ArgoCD 재배포 → 다음 CI가 GHCR로 push하는지 확인
```
- 주의
  - `verify` 실패 상태로 머지 시 이미지 pull 실패로 장애
  - copy와 머지 사이 main에 새 이미지가 배포되면 태그가 바뀌므로 copy 재실행
- 되돌리기: 매니페스트 image를 ACR로 되돌리는 revert(ACR 삭제 전까지)
- 후속: 클러스터 `acr-pull` Secret 삭제, GitHub Secrets `AZURE_*` 정리

## 4단계: Terraform 적용
- 대상: Azure Redis·Private Endpoint·DNS 존·존 링크, ACR, AcrPull·AcrPush 역할(총 7개 삭제)
- 실행 위치: 원래 체크아웃(로컬 `terraform.tfstate`가 있는 곳)에서 `chore/terraform-cost-cleanup` 체크아웃 후

```bash
export TF_VAR_postgres_admin_password='<실제 값>'   # 실제 값이 아니면 DB 관리자 비밀번호 변경됨
export CLOUDFLARE_API_TOKEN='<토큰>'
./scripts/cost-migration/03-terraform-apply.sh plan-only   # 검사만
./scripts/cost-migration/03-terraform-apply.sh             # 검사 통과 + yes 입력 시 적용
```
- 스크립트 안전장치
  - tfstate 자동 백업
  - 허용 목록 밖의 변경(특히 Postgres) 발견 시 중단
  - Key Vault 시크릿 태그 drift(`db-password`의 `file-encoding` 태그)는 허용

## 5단계: 비용 확인
```bash
./scripts/cost-migration/04-cost-check.sh 7   # 최근 7일 리소스별 비용, 30일 환산
```
- Cost Management 반영까지 1~2일 지연
- 기대: Redis·PE·DNS 존·ACR 항목 0원, 30일 환산 약 17.2만 원

## 2차 사전 조건
- vCPU 할당량 증가 요청(포털 → 구독 → 사용량 + 할당량, 지역 Southeast Asia)
  - `Standard Basv2 Family vCPUs`(AMD): 0 → 2 이상
  - `Standard Bpsv2 Family vCPUs`(ARM): 0 → 2 이상
- 1차 4단계(Terraform 정리) 적용 완료: `chore/vm-amd-arm`이 그 위 브랜치
- 확인 완료 사항(2026-12)
  - 클러스터 서드파티 이미지 25개, 앱 base 이미지 모두 `linux/arm64` 제공
  - containerd 2.2.1, runc, kubeadm·kubelet·kubectl 1.29.15 arm64 패키지 존재
  - B2as_v2 제한은 가용 영역 1 한정(현재 VM 영역 미지정 → 해당 없음)

## 6단계: 멀티 아키텍처 이미지
```bash
# 1) chore/multiarch-images 머지 → CI가 amd64+arm64로 빌드·push, kustomization 태그 갱신
# 2) 운영 태그 재생성: GitHub Actions → "CI - build and push to GHCR" → Run workflow (mate, mate-pdf 모두 체크)
# 3) 확인
./scripts/cost-migration/06-worker-arm.sh precheck   # 할당량 + 클러스터 모든 이미지 arm64 지원
```
- arm64 빌드는 QEMU 에뮬레이션: jar는 러너에서 빌드하므로 mate 빌드 시간 증가는 작음, mate-pdf(playwright base)는 수 분 증가 예상

## 7단계: control VM AMD 전환
```bash
export TF_VAR_postgres_admin_password='<실제 값>'
export CLOUDFLARE_API_TOKEN='<토큰>'
PLAN_ONLY=1 ./scripts/cost-migration/05-control-amd.sh   # 검사만
./scripts/cost-migration/05-control-amd.sh               # etcd 스냅샷 → 검사 → yes → 적용 → Ready 확인
```
- 영향: ingress·API 서버가 control에만 있어 재부팅 동안 전체 서비스 중단 → 새벽 진행, 팀 공지
- 데이터: OS 디스크 유지(etcd, Redis, 인증서 그대로), etcd 스냅샷은 control `/var/backups/mate/`
- 안전장치: control VM의 `size` 외 변경 발견 시 중단(-target으로 control VM만 plan)
- 되돌리기: tfvars `kubernetes_control_vm_size = "Standard_B2s_v2"` 후 재실행

## 8단계: worker VM ARM 교체
- ARM은 기존 x64 OS 디스크를 쓸 수 없어 VM 재생성(NIC·사설 IP 10.20.1.4·LB 백엔드 풀 연결은 유지)
- 데이터: worker local-path 볼륨의 Prometheus·Loki 과거 기록 폐기(결정 사항), Grafana DB만 백업·복원

```bash
S=./scripts/cost-migration/06-worker-arm.sh
$S precheck         # 할당량, 이미지 arm64 지원
$S backup-grafana   # grafana.db → control /var/backups/mate/ (SQLite 형식 확인)
$S drain            # worker pod → control 이동 (mate 1개만 운영, 모니터링 Pending)
$S replace          # 노드 삭제, worker 볼륨 PVC 정리, Terraform으로 VM 재생성(worker 교체 외 변경 시 중단)
$S bootstrap        # 새 VM에 containerd·kubeadm 설치(worker-bootstrap.sh) → join (토큰 유효 1시간)
$S finalize         # Grafana DB 복원, 노드·pod 상태 확인, join 토큰 삭제
```
- 확인
  - `kubectl get nodes -L kubernetes.io/arch`: worker `arm64`, Ready
  - mate 2개가 서로 다른 노드, Redis는 control
  - Grafana 기존 계정 로그인, 대시보드·Discord 알림 정상
- drain 후 control 메모리: 약 4.8GB / 8GB(7일 최대치 합산 기준)
- `worker-bootstrap.sh`: 기존 worker 구성 재현(Ubuntu 22.04, containerd + SystemdCgroup, pkgs.k8s.io v1.29 1.29.15 hold, overlay·br_netfilter, sysctl, 스왑 없음). CNI(Cilium)는 DaemonSet이 자동 설치
- 되돌리기: tfvars를 `Standard_B2ls_v2` + `22_04-lts-gen2`로 되돌린 뒤 `replace` → `bootstrap` → `finalize` 재실행(그동안 서비스는 control에서 동작)

## 3차(A안): 모니터링 Grafana Cloud 이전 + control 4GB
- 목표: control VM B2s_v2(8GB) → B2ls_v2(4GB), 월 약 5.2만 원 절감 (16.2만 → 약 11.0만)
- AMD·ARM 교체(7·8단계): Microsoft 할당량 보류(요청 2612140060000969)로 보류
- 순서: P0 준비 → P1 Alloy 병행 운영(3~7일) → P2 기존 모니터링 제거 → P3 pod 재배치(3~7일 관찰) → P4 control 크기 변경

### P0. 사전 준비 (사용자)
- Grafana Cloud 무료 스택 생성, 무료 한도 확인(활성 시계열 1만, 로그 월 50GB, 보관 기간)
- Access Policy 토큰 발급(scope: `metrics:write`, `logs:write`)
- Key Vault `kusitms-mate-keyvault`에 직접 입력
  - `grafana-cloud-metrics-url`: Prometheus remote write 주소(`.../api/prom/push`)
  - `grafana-cloud-metrics-user`: Prometheus 사용자 번호
  - `grafana-cloud-logs-url`: Loki 주소(`.../loki/api/v1/push`)
  - `grafana-cloud-logs-user`: Loki 사용자 번호
  - `grafana-cloud-token`: 위 토큰
- ESO 인증 시크릿 복사 (값은 화면에 출력하지 않음)
```bash
kubectl create namespace monitoring-cloud --dry-run=client -o yaml | kubectl apply -f -
kubectl -n monitoring get secret eso-azure-credentials -o json \
  | python3 -c "import sys,json; d=json.load(sys.stdin); m=d['metadata']; [m.pop(k,None) for k in ('uid','resourceVersion','creationTimestamp','managedFields','ownerReferences','annotations')]; m['namespace']='monitoring-cloud'; print(json.dumps(d))" \
  | kubectl apply -f -
```

### P1. Alloy 병행 운영 (다운타임 없음)
- 머지 시 ArgoCD가 `monitoring-cloud`, `kube-state-metrics-cloud`, `alloy` 앱 생성
- 구성
  - `deploy/monitoring-cloud/helm/alloy-values.yaml`: 노드마다 Alloy 1개, 자기 노드만 수집
    - 지표: cAdvisor(컨테이너 CPU·메모리), 내장 node exporter, mate(`/actuator/prometheus`), kube-state-metrics(허용 목록)
    - 로그: monitoring·monitoring-cloud 제외 전체, `tossUserKey=`·`userKey=` 값 `***` 처리
  - `deploy/monitoring-cloud/helm/kube-state-metrics-values.yaml`: 알림 규칙용 지표 7종만 노출
- 확인 (3~7일)
```bash
kubectl -n monitoring-cloud get pod -o wide            # alloy 2개(노드별), ksm 1개 Running
kubectl -n monitoring-cloud logs ds/alloy -c alloy --tail=50 | grep -iE "err|fail" || echo ok
kubectl -n monitoring-cloud top pod 2>/dev/null || true # Metrics API 없으면 Grafana Cloud 대시보드로 확인
```
  - Grafana Cloud 사용량: 활성 시계열 1만 미만, 일 로그량
  - 로그 마스킹: `{namespace="mate"} |= "userKey="` 결과에 원래 값이 없는지
  - 대시보드(mate-application, mate-logs) 가져오기, 알림 규칙 7개 재작성, Discord 연락처(웹훅은 사용자 입력), 테스트 알림 수신
- 되돌리기: `deploy/argocd/kustomization.yaml`에서 세 앱 제거 후 머지

### P2. 기존 모니터링 제거 (다운타임 없음)
- 지난 기록 백업: `matestoragedev` 컨테이너 `monitoring-archive`(비공개, Cool)
  - `prometheus-20261214.tar.gz`(1,080MB), `loki-20261214.tar.gz`(288MB), `grafana-20261214.tar.gz`(21MB)
  - 열람: 내려받아 로컬 Prometheus(`--storage.tsdb.path`)·Loki로 실행
- 머지 시 ArgoCD가 `kube-prometheus-stack`, `loki-stack`, `monitoring` 앱과 리소스 삭제
- 머지 후 수동 정리 (StatefulSet PVC·Retain 시크릿은 자동 삭제되지 않음)
```bash
kubectl -n argocd get application kube-prometheus-stack loki-stack monitoring   # NotFound 확인
kubectl delete namespace monitoring                                               # PVC·남은 시크릿 포함
kubectl get crd -o name | grep monitoring.coreos.com | xargs -r kubectl delete    # 사용처 없음
```
- `grafana` Cloudflare 레코드는 코드에서 제거, Terraform 적용은 P4와 함께
- 되돌리기: 이 커밋 revert(지난 기록은 백업에서만 복구)

### P3. control 노드 비우기 (서비스 중단 없음)
- 방식: control 노드에 `NoSchedule` taint → toleration 있는 것만 control에 남음
  - 남는 것: 쿠버네티스 핵심(static pod), DaemonSet(cilium·kube-proxy·alloy), coredns·cilium-operator(기본 toleration), mate 1개·redis(이번 PR toleration)
  - worker로 이동: ArgoCD 7개, external-secrets 3개, ingress-nginx, local-path-provisioner
- 순서: 이 PR 머지(toleration 반영) → taint → 이동 대상 재시작
```bash
kubectl taint nodes mate-k8s-control node-role.kubernetes.io/control-plane=:NoSchedule
for ns in argocd external-secrets ingress-nginx local-path-storage; do
  kubectl -n $ns rollout restart deploy,sts
done
kubectl get pod -A -o wide --field-selector spec.nodeName=mate-k8s-control
```
- 확인: control 사용 메모리 3.0GB 이하(Grafana Cloud `node_memory_*`), ArgoCD 동기화, 로그인(redis), ingress 응답
- 되돌리기: `kubectl taint nodes mate-k8s-control node-role.kubernetes.io/control-plane:NoSchedule-`

### P4. control VM 4GB 축소 (5~10분 일부 중단)
- `Standard_B2s_v2`(8GB) → `Standard_B2ls_v2`(4GB), 같은 Intel Bsv2 계열(할당량 추가 불필요)
- worker tfvars는 실제 상태(B2ls_v2, 22_04-lts-gen2)로 복원, ARM 전환은 할당량 보류로 대기
```bash
export TF_VAR_postgres_admin_password='실제값' CLOUDFLARE_API_TOKEN='실제값'
./scripts/cost-migration/07-control-resize.sh
```
- 스크립트: etcd 스냅샷 → plan 검사(control `size` 변경 1개만 허용) → 확인 후 적용 → 노드 Ready 대기
- 중단 범위: apiserver·redis(로그인·토큰 갱신). worker의 mate·ingress는 응답
- Cloudflare `grafana` 레코드는 Terraform state에 없음 → 남아 있으면 Cloudflare 대시보드에서 수동 삭제
- 되돌리기: tfvars `kubernetes_control_vm_size = "Standard_B2s_v2"` 후 재실행

## 범위 밖 후속 검토
- control 공인 IP 제거(월 약 -4,800원): SSH 접속 유지를 위해 보류. Bastion 리소스는 `Failed` 상태(원인 미확인, 미사용)
- PostgreSQL 무료 혜택 종료 시 월 2~3만 원 추가 가능
- `terraform.tfvars` 공개 저장소 커밋 상태 점검
