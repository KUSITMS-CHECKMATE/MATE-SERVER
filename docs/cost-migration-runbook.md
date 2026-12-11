# Azure 비용 절감 마이그레이션 런북 (2026-12)

## 개요
- 목표: 월 약 21만 원(2026-09~11 실측) → 약 16.7만 원
- 대상: Azure Cache for Redis(+Private Endpoint·DNS 존), ACR Basic, control 노드 공인 IP
- 유지: VM 2대, mate 2 replica, PostgreSQL(현재 무료 혜택으로 청구 0원)
- 스크립트: `scripts/cost-migration/` (로컬 Mac에서 실행, 클러스터 명령은 Azure VM Run Command로 control 노드에서 실행 → SSH 불필요)

| 항목 | 월 비용(실측) | 대체 | 브랜치 |
|---|---|---|---|
| Azure Redis C0 + PE + DNS 존 | 약 31,400원 | 클러스터 내부 Redis(StatefulSet, AOF) | `chore/redis-in-cluster` |
| ACR Basic | 약 6,700원 | GHCR 공개 패키지 | `chore/ghcr-registry` |
| control 공인 IP | 약 4,800원 | Bastion 또는 Run Command 접속 | `chore/terraform-cost-cleanup` |

## 전체 순서
| 단계 | 작업 | 서비스 영향 | 되돌리기 |
|---|---|---|---|
| 0 | 사전 점검·준비 | 없음 | - |
| 1 | Redis 전환 + 토큰 복사 | mate·mate-bot 순차 재시작 | Azure Redis 삭제 전까지 가능 |
| 2 | 이미지 GHCR 복사 → 매니페스트 전환 | mate·mate-pdf 재배포 | ACR 삭제 전까지 가능 |
| 3 | 1·2 이후 3일 이상 정상 운영 확인 | 없음 | - |
| 4 | Terraform 적용(Azure 리소스 삭제) | 없음(공인 IP 제거로 SSH 경로만 변경) | 불가(삭제) |
| 5 | 다음 날부터 비용 확인 | 없음 | - |

## 0단계: 사전 점검
```bash
./scripts/cost-migration/00-precheck.sh
```
- 점검 항목: az 로그인, Key Vault 권한, Run Command로 kubectl 실행, Bastion 상태, Azure Redis 사용량, 외부 송신 IP, 로컬 도구, 브랜치
- 2026-12-11 점검 결과: 통과 14, 실패 2

| 실패 항목 | 조치 |
|---|---|
| Bastion `Failed` 상태 | 4단계 전 결정: Bastion 재생성(Developer SKU, 무료) 또는 Run Command만으로 운영 |
| gh 토큰 `write:packages` 없음 | `gh auth switch`로 조직 권한 계정 선택 → `gh auth refresh -s write:packages,read:packages` |

- 추가 확인(수동)
  - Toss 등 외부 API의 IP 허용 목록 여부: 공인 IP 제거 후 control 노드 송신 IP가 ingress IP(`20.212.32.21`)로 통일. worker 노드는 이미 이 IP 사용 중
  - 팀 공지: 1단계 재시작 시각, 4단계 이후 SSH 경로 변경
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
- 대상: Azure Redis·Private Endpoint·DNS 존·존 링크, ACR, AcrPull·AcrPush 역할, control 공인 IP(총 8개 삭제) + control NIC 변경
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
- 적용 후 control 노드 접속
  - Bastion 정상: Azure 포털 → VM → 연결 → Bastion
  - Bastion 미복구: `scripts/cost-migration/_common.sh`의 `kube` 함수(Run Command) 사용

## 5단계: 비용 확인
```bash
./scripts/cost-migration/04-cost-check.sh 7   # 최근 7일 리소스별 비용, 30일 환산
```
- Cost Management 반영까지 1~2일 지연
- 기대: Redis·PE·DNS 존·ACR·control 공인 IP 항목 0원, 30일 환산 약 16.7만 원

## 범위 밖 후속 검토
- control VM Intel → AMD(B2as_v2, 동일 8GB): 월 약 -1.1만 원, 재시작 수 분
- PostgreSQL 무료 혜택 종료 시 월 2~3만 원 추가 가능
- `terraform.tfvars` 공개 저장소 커밋 상태 점검
