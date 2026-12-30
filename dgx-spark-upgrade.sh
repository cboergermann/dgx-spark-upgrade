#!/usr/bin/env bash
# DGX Spark / GB10 - R620 + CUDA 13.5, Ubuntu 24.04 ARM64
# Target versions: NVIDIA driver 620.85.02 and CUDA Toolkit 13.5.1-1.
# Review and test before use; this script changes system packages and APT preferences.
set -Eeuo pipefail
export LC_ALL=C
umask 077

DRIVER=nvidia-driver-620-open
DRIVER_VERSION=620.85.02-0ubuntu0.24.04.1
CUDA_PKG=cuda-toolkit-13-5
CUDA_VERSION=13.5.1-1
MODULE_META=linux-modules-nvidia-620-open-nvidia-7.0
PIN_NAME=00-local-nvidia-driver
PIN_DIR=/etc/apt/preferences.d
PIN_FILE="$PIN_DIR/$PIN_NAME"
LOG_DIR=/var/log/dgx-spark-upgrade
MODE="${1:---plan}"

usage() {
  cat <<'HELP'
DGX Spark Upgrade (Ubuntu 24.04 / ARM64, Kernel 7.0 NVIDIA)

  sudo bash dgx-spark-upgrade.sh --plan     # Default: check/simulate only
  sudo bash dgx-spark-upgrade.sh --upgrade  # apt update, plan, confirmation, installation
  sudo reboot                             # separately, after successful installation
  sudo bash dgx-spark-upgrade.sh --verify   # Host, Docker, and CUDA functional tests

Before use: create a backup, ensure local console access, and stop running AI/Ray workloads.
--plan uses the existing APT cache; run sudo apt update first if needed.
Target package versions are 620.85.02 and 13.5.1-1.
The script aborts on other kernels, package conflicts, or unexpected changes.
A newer kernel must be checked separately. No automatic rollback.
Secure Boot is not changed. No autoremove and no automatic reboot.
Logs are stored under /var/log/dgx-spark-upgrade/.
HELP
}

case "$MODE" in
  -h|--help) usage; exit 0 ;;
  --plan|--upgrade|--verify) ;;
  *) usage >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { usage >&2; exit 2; }
[[ $EUID -eq 0 ]] || { echo "Please run with sudo bash." >&2; exit 1; }

mkdir -p "$LOG_DIR"
chmod 0700 "$LOG_DIR"
LOG=$(mktemp "$LOG_DIR/$(hostname -s)-${MODE#--}-$(date +%Y%m%d-%H%M%S)-XXXXXX.log")
exec > >(tee -a "$LOG") 2>&1

die() { printf '\nABORT: %s\nLog: %s\n' "$*" "$LOG" >&2; exit 1; }
info() { printf '\n=== %s ===\n' "$*"; }
WORK=""
cleanup() {
  if [[ -n "$WORK" && -d "$WORK" ]]; then rm -rf -- "$WORK"; fi
}
trap cleanup EXIT
trap 'rc=$?; echo "ERROR (line $LINENO, exit $rc). Log: $LOG" >&2; exit "$rc"' ERR

for cmd in apt-get apt-cache apt-mark dpkg dpkg-query uname mokutil modinfo            update-initramfs update-alternatives flock mktemp awk grep nvidia-smi depmod; do
  command -v "$cmd" >/dev/null || die "Required command missing: $cmd"
done
exec 9>/run/lock/dgx-spark-upgrade.lock
flock -n 9 || die "Another script run is active."
WORK=$(mktemp -d /tmp/dgx-spark-upgrade.XXXXXX)

is_installed() {
  [[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)" == installed ]]
}
pkg_version() { dpkg-query -W -f='${Version}' "$1"; }
check_apt() {
  apt-get check
  local audit
  audit=$(dpkg --audit)
  [[ -z "$audit" ]] || die "dpkg reports unfinished installations: $audit"
}
check_platform() {
  local ID="" VERSION_ID=""
  # shellcheck disable=SC1091
  source /etc/os-release
  [[ "$ID" == ubuntu && "$VERSION_ID" == 24.04 ]] || die "Only Ubuntu 24.04 is supported."
  [[ "$(uname -m)" == aarch64 && "$(dpkg --print-architecture)" == arm64 ]] ||
    die "ARM64/aarch64 is required."
  KERNEL=$(uname -r)
  [[ "$KERNEL" =~ ^7\.0\.0-[0-9]+-nvidia$ ]] ||
    die "Unverified kernel series: $KERNEL. Do not migrate automatically."
  MODULE="linux-modules-nvidia-620-open-$KERNEL"
  [[ -d "/lib/modules/$KERNEL" ]] || die "Kernel module directory is missing."
  info "System: $(hostname -s) / $KERNEL"
  SB_STATE=$(mokutil --sb-state)
  printf '%s\n' "$SB_STATE"
  [[ "$SB_STATE" == *"SecureBoot enabled"* ]] ||
    die "Secure Boot is not confirmed as enabled. Check the system manually."
  nvidia-smi || die "Current driver is not functional; repair it manually first."
  nvidia-smi -L | grep -q "NVIDIA GB10" || die "No NVIDIA GB10 detected."
  check_apt
}

write_pin() {
  cat > "$WORK/$PIN_NAME" <<'PIN'
# Local policy validated on the first DGX Spark.
# Allow NVIDIA Container Toolkit packages in both NVIDIA repositories.
Package: nvidia-container-toolkit nvidia-container-toolkit-base libnvidia-container1 libnvidia-container-tools
Pin: release l=NVIDIA CUDA
Pin-Priority: 500

# Use distro drivers and signed kernel modules instead of CUDA-repo drivers.
Package: libnvidia-*
Pin: release l=NVIDIA CUDA
Pin-Priority: -1

Package: nvidia-*
Pin: release l=NVIDIA CUDA
Pin-Priority: -1

Package: xserver-xorg-video-nvidia*
Pin: release l=NVIDIA CUDA
Pin-Priority: -1

Package: cuda-drivers*
Pin: release l=NVIDIA CUDA
Pin-Priority: -1
PIN
}

# --plan uses a temporary copy of all preferences.
# Vendor files and the installed system remain unchanged.
prepare_policy() {
  write_pin
  mkdir "$WORK/preferences.d"
  if [[ -d "$PIN_DIR" ]]; then cp -a "$PIN_DIR/." "$WORK/preferences.d/"; fi
  rm -f -- "$WORK/preferences.d/$PIN_NAME"
  cp "$WORK/$PIN_NAME" "$WORK/preferences.d/$PIN_NAME"
  APT_OPTS=(-o "Dir::Etc::preferencesparts=$WORK/preferences.d")
}
candidate() {
  apt-cache "${APT_OPTS[@]}" policy "$1" | awk '/^[[:space:]]*Candidate:/ {print $2}'
}
require_candidate() {
  local p="$1" v
  v=$(candidate "$p")
  [[ -n "$v" && "$v" != "(none)" ]] || die "No installation candidate for $p."
  printf '%s: %s\n' "$p" "$v"
}
check_candidates() {
  local mv
  info "APT candidates with target pinning"
  apt-cache "${APT_OPTS[@]}" policy "$DRIVER" "$MODULE_META" "$MODULE" "$CUDA_PKG" \
    libnvidia-cfg1 libnvidia-cfg1-620 nvidia-container-toolkit
  require_candidate "$DRIVER"
  require_candidate "$MODULE_META"
  require_candidate "$MODULE"
  require_candidate "$CUDA_PKG"
  [[ "$(candidate "$DRIVER")" == "$DRIVER_VERSION" ]] ||
    die "Driver candidate differs from the tested version $DRIVER_VERSION."
  [[ "$(candidate "$CUDA_PKG")" == "$CUDA_VERSION" ]] ||
    die "CUDA candidate differs from the test version $CUDA_VERSION."
  local cfg_candidate
  cfg_candidate=$(candidate libnvidia-cfg1)
  if [[ "$cfg_candidate" != "(none)" ]]; then
    # An already installed package can still be a candidate despite the repository pin.
    # It is explicitly marked for removal, never reinstall.
    is_installed libnvidia-cfg1 && [[ "$cfg_candidate" == "$(pkg_version libnvidia-cfg1)" ]] ||
      die "Unversioned conflicting library libnvidia-cfg1 is not fully blocked."
  fi
  mv=$(candidate "$MODULE_META")
  # The meta-package must match the running kernel, not a future one.
  local meta_depends module_depends
  meta_depends=$(apt-cache "${APT_OPTS[@]}" show "$MODULE_META=$mv" | grep '^Depends:')
  [[ "$meta_depends" == *"$MODULE"* ]] ||
    die "Kernel meta-package does not track the running kernel $KERNEL. Update/reboot separately first."
  module_depends=$(apt-cache "${APT_OPTS[@]}" show "$MODULE=$(candidate "$MODULE")" | grep '^Depends:')
  [[ "$module_depends" == *"nvidia-kernel-common-620 (>= 620.85.02)"* ||
     "$module_depends" == *"nvidia-kernel-common-620 (= $DRIVER_VERSION)"* ]] ||
    die "Different kernel module dependency; check the version manually before installation."
  for p in nvidia-container-toolkit nvidia-container-toolkit-base libnvidia-container1 libnvidia-container-tools; do
    require_candidate "$p"
    is_installed "$p" || die "Container Toolkit component missing: $p (unexpected initial state)."
  done
}

# Allows only replacement of older, explicitly named driver packages
# including the explicitly unwanted 620 DKMS and known conflicting library.
allowed_removal() {
  local p="${1%%:*}" branch
  case "$p" in
    nvidia-dkms-620-open|libnvidia-cfg1) return 0 ;;
  esac
  if [[ "$p" =~ ^(libnvidia-(cfg1|common|compute|decode|encode|extra|fbc1|gl|ifr1)|nvidia-(driver|dkms|kernel-common|kernel-source|compute-utils|utils|headless|headless-no-dkms)|xserver-xorg-video-nvidia)-([0-9]{3})(-server)?(-open)?$ ]]; then
    # The branch is extracted independently of nested groups.
    [[ "$p" =~ -([0-9]{3})(-server)?(-open)?$ ]] || return 1
    branch="${BASH_REMATCH[1]}"
    (( 10#$branch < 620 )) && return 0
  fi
    # Old, explicitly NVIDIA-specific driver modules (not kernel images).
  if [[ "$p" =~ ^linux-(modules|objects)-nvidia-([0-9]{3})(-server)?-open-(7\.0\.0-[0-9]+-nvidia|nvidia(-7\.0|-hwe-24\.04)?)$ ]]; then
    branch="${BASH_REMATCH[2]}"
    (( 10#$branch < 620 )) && return 0
  fi
  return 1
}

check_plan() {
  local plan="$1" op pkg rest
  if grep -qi "will be DOWNGRADED" "$plan"; then
    die "APT plans a downgrade. Do not run automatically."
  fi
  while read -r op pkg rest; do
    [[ -n "${pkg:-}" ]] || continue
    local p="${pkg%%:*}"
    case "$op" in
      Remv|Purg)
        allowed_removal "$pkg" || die "Unexpected package removal: $pkg"
        ;;
      Inst)
        case "$p" in
          nvidia-dkms-*|cuda-drivers*|nvidia-open|nvidia-driver-pinning-*|libnvidia-cfg1)
            die "Unwanted driver package in simulation: $p";;
          nvidia-driver-*)
            [[ "$p" == "$DRIVER" ]] || die "Alternative driver in simulation: $p";;
          linux-image-*|linux-headers-*)
            die "Kernel/header change in driver transaction: $p";;
          linux-modules-nvidia-*)
            [[ "$p" == "$MODULE" || "$p" == "$MODULE_META" ]] ||
              die "Unexpected kernel module: $p";;
          nvidia-container-toolkit|nvidia-container-toolkit-base|libnvidia-container1|libnvidia-container-tools)
            die "Container Toolkit should be changed: $p. Clarify separately.";;
        esac
        ;;
    esac
  done < "$plan"
}

simulate() {
  local plan="$1"; shift
  apt-get "${APT_OPTS[@]}" -o APT::Get::AutomaticRemove=false -o APT::Get::Purge=false -s install "$@" | tee "$plan"
  check_plan "$plan"
}

check_module() {
  local kernel="$1" path signer version
  path=$(modinfo -k "$kernel" -F filename nvidia)
  version=$(modinfo -k "$kernel" -F version nvidia)
  signer=$(modinfo -k "$kernel" -F signer nvidia)
  printf 'Module: %s\nVersion: %s\nSignature: %s\n' "$path" "$version" "$signer"
  [[ "$path" == */kernel/nvidia-620-open/* && "$path" != */updates/dkms/* ]] ||
    die "Unexpected precompiled module (DKMS or different path)."
  [[ "$version" == 620.85.02 ]] || die "Module version does not match the tested driver."
  [[ "$signer" == "Canonical Ltd. Kernel Module Signing" ]] ||
    die "Not the expected Canonical signature. Do not reboot."
}

verify_cuda() {
  [[ "$(readlink -f /usr/local/cuda)" == /usr/local/cuda-13.5 ]] ||
    die "CUDA symlink does not point to 13.5."
  /usr/local/cuda/bin/nvcc --version | tee "$WORK/nvcc.txt"
  grep -q 'release 13.5,' "$WORK/nvcc.txt" || die "CUDA compiler does not report 13.5."
  echo "Note: Check NVCC in the normal user PATH separately with nvcc --version."
}

verify_package_state() {
  check_apt
  is_installed "$DRIVER" && [[ "$(pkg_version "$DRIVER")" == "$DRIVER_VERSION" ]] ||
    die "Driver meta-package is missing or has a different version."
  is_installed "$MODULE_META" || die "Kernel module meta-package is missing."
  is_installed "$MODULE" || die "Precompiled kernel module is missing."
  if is_installed nvidia-dkms-620-open; then die "R620 DKMS is still installed."; fi
  is_installed "$CUDA_PKG" && [[ "$(pkg_version "$CUDA_PKG")" == "$CUDA_VERSION" ]] ||
    die "CUDA Toolkit is missing or has a different version."
  check_module "$KERNEL"
  verify_cuda
}

cuda_test() {
  info "CUDA functional test (SM 12.1, Unified Memory)"
  cat > "$WORK/cuda-test.cu" <<'CUDA'
#include <cstdio>
#include <cuda_runtime.h>
#define CHECK(call) do { \
    cudaError_t err = (call); \
    if (err != cudaSuccess) { \
        fprintf(stderr, "%s: %s\n", #call, cudaGetErrorString(err)); \
        return 1; \
    } \
} while (0)
__global__ void test(int *result) { *result = 42; }
int main() {
    int *result;
    CHECK(cudaMallocManaged(&result, sizeof(int)));
    test<<<1, 1>>>(result);
    CHECK(cudaGetLastError());
    CHECK(cudaDeviceSynchronize());
    printf("GPU result: %d\n", *result);
    bool ok = (*result == 42);
    CHECK(cudaFree(result));
    return ok ? 0 : 1;
}
CUDA
  /usr/local/cuda/bin/nvcc -arch=sm_121 "$WORK/cuda-test.cu" -o "$WORK/cuda-test"
  "$WORK/cuda-test"
}

check_platform
if [[ "$MODE" == --verify ]]; then
  info "After reboot: host and package status"
  verify_package_state
  nvidia-smi
  [[ "$(nvidia-smi --query-gpu=driver_version --format=csv,noheader)" == 620.85.02 ]] ||
    die "Running driver does not report 620.85.02."
  nvidia-smi -L | grep -q 'NVIDIA GB10' || die "GB10 not detected."
  info "Docker GPU test (Ubuntu image is downloaded if needed)"
  command -v docker >/dev/null || die "Docker is missing."
  docker run --rm --runtime=nvidia --gpus all ubuntu:24.04 nvidia-smi
  cuda_test
  info "All system tests successful. Test vLLM/NCCL separately."
  echo "Log: $LOG"
  exit 0
fi

if [[ "$MODE" == --upgrade ]]; then
  info "Update APT package lists"
  apt-get update
fi
prepare_policy
check_candidates

# Driver and toolkit are simulated and installed together.
# This reduces the risk of an intermediate state with mixed libraries.
PKGS=("$MODULE_META" "$MODULE" "$DRIVER=$DRIVER_VERSION" nvidia-dkms-620-open- "$CUDA_PKG=$CUDA_VERSION")
# Explicitly deselect old DKMS packages so that after the switch they do not
# continue to provide an nvidia.ko that takes precedence under updates/dkms.
while read -r p st; do
  if [[ "$st" == installed && "$p" =~ ^nvidia-dkms-([0-9]{3})(-server)?(-open)?$ ]]; then
    branch="${BASH_REMATCH[1]}"
    if (( 10#$branch < 620 )); then PKGS+=("$p-"); fi
  fi
done < <(dpkg-query -W -f='${Package} ${db:Status-Status}\n' 'nvidia-dkms-*' 2>/dev/null || true)
REMOVE_CFG=0
if is_installed libnvidia-cfg1; then
  REMOVE_CFG=1
  PKGS+=(libnvidia-cfg1-)
fi

info "APT simulation (no package changes)"
simulate "$WORK/plan.txt" "${PKGS[@]}"
if (( REMOVE_CFG )); then
  info "Known file conflict: unversioned libnvidia-cfg1"
  # Only if dpkg accepts removal without force.
  dpkg --no-act --remove libnvidia-cfg1:arm64 ||
    die "libnvidia-cfg1 has dependencies. No forced removal; clarify manually."
fi

if [[ "$MODE" == --plan ]]; then
  info "Plan successful. No packages and no permanent APT rules changed."
  echo "To install: sudo bash $0 --upgrade"
  echo "Log: $LOG"
  exit 0
fi

info "Confirmation required"
echo "Before proceeding: create a backup, ensure local console access, and stop vLLM/Ray/GPU workloads."
echo "Reference procedure; other machines may differ."
echo "The running driver may be temporarily unavailable until reboot."
echo "No automatic reboot, no automatic rollback, and no autoremove."
[[ -t 0 ]] || die "Upgrade requires an interactive terminal."
read -r -p "To continue, type exactly UPGRADE: " answer </dev/tty
[[ "$answer" == UPGRADE ]] || die "Not confirmed."

info "Secure and install permanent APT pinning"
mkdir -p "$PIN_DIR"
if [[ -f "$PIN_FILE" ]] && ! cmp -s "$PIN_FILE" "$WORK/$PIN_NAME"; then
  backup=$(mktemp "$LOG_DIR/$PIN_NAME-before-XXXXXX")
  cp -p "$PIN_FILE" "$backup"
  echo "Backup of existing local pinning: $backup"
fi
# The other NVIDIA/Ubuntu configuration files remain unchanged.
install -m 0644 "$WORK/$PIN_NAME" "$PIN_FILE"
APT_OPTS=()
check_candidates
simulate "$WORK/plan-live.txt" "${PKGS[@]}"

if (( REMOVE_CFG )); then
  info "Download packages first, then resolve the known file conflict"
  apt-get -o APT::Get::AutomaticRemove=false -o APT::Get::Purge=false --download-only install "${PKGS[@]}"
  dpkg --no-act --remove libnvidia-cfg1:arm64
  dpkg --remove libnvidia-cfg1:arm64
  # APT may remain temporarily inconsistent after removal.
  simulate "$WORK/plan-after-cfg.txt" --fix-broken "${PKGS[@]}"
  PKGS=(--fix-broken "${PKGS[@]}")
fi

info "Install driver and CUDA (APT shows its own confirmation)"
apt-get -o APT::Get::AutomaticRemove=false -o APT::Get::Purge=false -o APT::Get::Assume-Yes=false install "${PKGS[@]}"
apt-mark manual "$DRIVER" "$MODULE_META" "$CUDA_PKG"
depmod -a "$KERNEL"
update-alternatives --set cuda /usr/local/cuda-13.5
verify_package_state

info "Update initramfs"
update-initramfs -u -k "$KERNEL"

info "Final update simulation (no changes)"
apt-get -s dist-upgrade | tee "$WORK/dist-upgrade.txt"
# Do not allow unreviewed package changes after the actual upgrade.
if grep -Eq '^(Inst|Remv|Purg) ' "$WORK/dist-upgrade.txt"; then
  die "Upgrade installed, but further APT changes are offered. Check the log before reboot; do not run dist-upgrade."
fi
info "Installation successful. Reboot is still required."
echo "1. sudo reboot"
echo "2. sudo bash $0 --verify"
echo "3. Then run vLLM and NCCL/Ray functional tests."
echo "Log: $LOG"

