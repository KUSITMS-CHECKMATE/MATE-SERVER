#!/usr/bin/env bash
# 새 worker VM을 기존 노드와 같은 구성으로 만들고 클러스터에 join (root로 실행, x86·ARM 공통)
# 기존 worker(2026-12 확인) 구성 재현:
#   Ubuntu 22.04, containerd(Ubuntu 저장소) + SystemdCgroup, pkgs.k8s.io v1.29 kubeadm/kubelet/kubectl 1.29.15-1.1(hold),
#   커널 모듈 overlay·br_netfilter, sysctl k8s.conf, 스왑 없음. CNI(Cilium)는 DaemonSet이 자동 설치
# 환경변수
#   JOIN_CMD   kubeadm join 명령 (06-worker-arm.sh bootstrap이 control에서 받아 넣음)
#   DRY_RUN=1  패키지 설치·설정 파일까지만 (커널·서비스·join 생략, 컨테이너 테스트용)
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

K8S_MINOR="v1.29"
K8S_PKG="1.29.15-1.1"
CONTAINERD_PREF="2.2.1-0ubuntu1~22.04.2"
DRY_RUN="${DRY_RUN:-0}"
say() { echo "[bootstrap] $*"; }

say "arch=$(dpkg --print-architecture) $(. /etc/os-release && echo "$PRETTY_NAME")"
[ -f /etc/kubernetes/kubelet.conf ] && { say "이미 클러스터에 join된 노드 → 종료"; exit 0; }

say "1) 커널 모듈·sysctl·스왑"
cat > /etc/modules-load.d/k8s.conf <<'M'
overlay
br_netfilter
M
cat > /etc/sysctl.d/k8s.conf <<'S'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
S
if [ "$DRY_RUN" != 1 ]; then
  modprobe overlay; modprobe br_netfilter
  sysctl --system >/dev/null
  swapoff -a
  sed -ri '/\sswap\s/s/^/#/' /etc/fstab
fi

say "2) containerd"
apt-get update -qq
apt-get install -y -qq ca-certificates curl gpg apt-transport-https >/dev/null
CAND=$(apt-cache madison containerd | awk '{print $3}' | grep -Fx "$CONTAINERD_PREF" || true)
if [ -n "$CAND" ]; then apt-get install -y -qq "containerd=$CONTAINERD_PREF" runc >/dev/null
else say "containerd $CONTAINERD_PREF 없음 → 저장소 최신 설치"; apt-get install -y -qq containerd runc >/dev/null; fi
mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
grep -q 'SystemdCgroup = false' /etc/containerd/config.toml || { say "config.toml에 SystemdCgroup 항목 없음"; exit 1; }
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
grep -q 'SystemdCgroup = true' /etc/containerd/config.toml
say "containerd $(containerd --version | awk '{print $3}'), SystemdCgroup=true"

say "3) kubeadm·kubelet·kubectl $K8S_PKG"
mkdir -p /etc/apt/keyrings
curl -fsSL "https://pkgs.k8s.io/core:/stable:/$K8S_MINOR/deb/Release.key" | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/$K8S_MINOR/deb/ /" > /etc/apt/sources.list.d/kubernetes.list
apt-get update -qq
apt-get install -y -qq "kubelet=$K8S_PKG" "kubeadm=$K8S_PKG" "kubectl=$K8S_PKG" >/dev/null
apt-mark hold kubelet kubeadm kubectl >/dev/null
say "$(kubeadm version -o short), $(kubelet --version)"

if [ "$DRY_RUN" = 1 ]; then say "DRY_RUN: 서비스 시작·join 생략"; exit 0; fi

say "4) 서비스 시작"
systemctl enable --now containerd >/dev/null
systemctl enable kubelet >/dev/null

say "5) kubeadm join"
[ -n "${JOIN_CMD:-}" ] || { say "JOIN_CMD 없음"; exit 1; }
case "$JOIN_CMD" in "kubeadm join "*) ;; *) say "JOIN_CMD 형식 오류"; exit 1;; esac
# shellcheck disable=SC2086
$JOIN_CMD --cri-socket=unix:///var/run/containerd/containerd.sock
say "join 완료"
