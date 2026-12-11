#!/usr/bin/env bash
# 2단계: 운영 이미지를 ACR → GHCR로 복사하고 공개 접근 확인
#
# 사용:
#   ./02-ghcr-images.sh copy     origin/main kustomization의 현재 운영 태그를 GHCR로 복사
#   ./02-ghcr-images.sh verify   로그인 없이(공개) 받을 수 있는지 확인 → 통과해야 chore/ghcr-registry 머지
#
# copy 후 수동 작업: GitHub 조직 Packages에서 mate, mate-pdf를 Public으로 변경 + 저장소(MATE-SERVER) 연결
source "$(dirname "$0")/_common.sh"

KUST="deploy/apps/mate/kustomization.yaml"
tag_of() {   # $1 = 이미지 이름(mate | mate-pdf), origin/main 기준 운영 태그
  git -C "$REPO_ROOT" show "origin/main:$KUST" | awk -v img="$1" '
    $0 ~ "name: .*/" img "$" { f=1; next } f && /newTag:/ { print $2; exit }'
}

git -C "$REPO_ROOT" fetch -q origin main
MATE_TAG=$(tag_of mate); PDF_TAG=$(tag_of mate-pdf)
[ -n "$MATE_TAG" ] && [ -n "$PDF_TAG" ] || die "운영 태그를 읽지 못함 (mate=$MATE_TAG, mate-pdf=$PDF_TAG)"
log "운영 태그: mate=$MATE_TAG, mate-pdf=$PDF_TAG"

case "${1:-}" in
copy)
  log "ACR 로그인"
  az acr login -n "$ACR_NAME" >/dev/null
  log "GHCR 로그인 (gh 활성 계정 토큰)"
  GH_USER=$(gh api user --jq .login)
  gh auth token | docker login ghcr.io -u "$GH_USER" --password-stdin >/dev/null
  confirm "$ACR_NAME → $GHCR_REPO 로 mate:$MATE_TAG, mate-pdf:$PDF_TAG 복사."
  for pair in "mate:$MATE_TAG" "mate-pdf:$PDF_TAG"; do
    log "복사 $pair"
    docker buildx imagetools create -t "$GHCR_REPO/$pair" "$ACR_NAME.azurecr.io/$pair"
  done
  log "완료. 다음: GitHub 조직 Packages에서 mate, mate-pdf Public 전환 → ./02-ghcr-images.sh verify"
  ;;

verify)
  ok=1
  for pair in "mate:$MATE_TAG" "mate-pdf:$PDF_TAG"; do
    name=${pair%%:*}; tag=${pair#*:}
    path="${GHCR_REPO#ghcr.io/}/$name"
    tok=$(curl -fsS "https://ghcr.io/token?scope=repository:$path:pull" | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])' 2>/dev/null || true)
    code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" \
      -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json' \
      "https://ghcr.io/v2/$path/manifests/$tag")
    if [ "$code" = 200 ]; then echo "  ✔ $GHCR_REPO/$pair 공개 접근 가능"
    else echo "  ✘ $GHCR_REPO/$pair HTTP $code (비공개이거나 미복사)"; ok=0; fi
  done
  [ "$ok" = 1 ] && log "통과 → chore/ghcr-registry 머지 가능" || die "실패 → 머지 금지 (머지 시 이미지 pull 실패로 장애)"
  ;;

*) die "사용: $0 copy|verify" ;;
esac
