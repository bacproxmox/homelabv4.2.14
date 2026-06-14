#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/utils/logging.sh"
start_log "repair-vm106-igpu-driver"
source "$ROOT_DIR/utils/env-loader.sh"
load_all_env
source "$ROOT_DIR/utils/remote.sh"
source "$ROOT_DIR/lib/vm-cloudinit-common.sh"

find_intel_igpu() {
  lspci -Dnn | awk '/VGA compatible controller|Display controller|3D controller/ && /Intel/ && /UHD Graphics|Raptor Lake|Alder Lake|Integrated Graphics/ {print $1; exit}'
}

pci_driver() {
  local pci="$1" driver
  driver="$(readlink -f "/sys/bus/pci/devices/$pci/driver" 2>/dev/null || true)"
  [[ -n "$driver" ]] && basename "$driver" || echo "none"
}

print_iommu_group() {
  local pci="$1" group dev addr driver
  group="$(readlink -f "/sys/bus/pci/devices/$pci/iommu_group" 2>/dev/null || true)"
  if [[ -z "$group" || ! -d "$group/devices" ]]; then
    echo "VM106 iGPU IOMMU group: missing"
    return 0
  fi
  echo "VM106 iGPU IOMMU group: $(basename "$group")"
  for dev in "$group"/devices/*; do
    [[ -e "$dev" ]] || continue
    addr="$(basename "$dev")"
    driver="$(pci_driver "$addr")"
    echo "  - $addr driver=$driver $(lspci -Dnn -s "$addr" 2>/dev/null || true)"
  done
}

igpu_vfio_ready() {
  local pci="$1" group dev addr driver blockers=0
  [[ "$(pci_driver "$pci")" == "vfio-pci" ]] || return 1
  group="$(readlink -f "/sys/bus/pci/devices/$pci/iommu_group" 2>/dev/null || true)"
  [[ -n "$group" && -d "$group/devices" ]] || return 1
  for dev in "$group"/devices/*; do
    [[ -e "$dev" ]] || continue
    addr="$(basename "$dev")"
    driver="$(pci_driver "$addr")"
    if [[ "$driver" != "none" && "$driver" != "vfio-pci" ]]; then
      blockers=$((blockers + 1))
    fi
  done
  [[ "$blockers" -eq 0 ]]
}

stop_if_running() {
  if qm status 106 2>/dev/null | grep -q running; then
    qm shutdown 106 --timeout 60 || qm stop 106 || true
  fi
}

remove_vm106_hostpci_if_present() {
  if qm config 106 2>/dev/null | grep -q '^hostpci0:'; then
    echo "VM106 stale hostpci0 removed so the VM can boot in CPU fallback mode."
    stop_if_running
    qm set 106 --delete hostpci0 || true
  fi
}

ensure_vm106_hostpci() {
  local pci short
  pci="$(find_intel_igpu || true)"
  if [[ -z "$pci" ]]; then
    echo "VM106 iGPU repair: Intel iGPU not found on host."
    remove_vm106_hostpci_if_present
    return 1
  fi

  print_iommu_group "$pci"
  if ! igpu_vfio_ready "$pci"; then
    echo "VM106_IGPU_HOST_VFIO_NOT_READY: $pci driver=$(pci_driver "$pci")"
    echo "REPAIR_HINT repair.vm106_igpu_host_vfio"
    remove_vm106_hostpci_if_present
    return 1
  fi

  short="${pci#0000:}"
  if qm config 106 2>/dev/null | grep -q '^hostpci0:'; then
    echo "VM106 hostpci0 already configured:"
    qm config 106 | grep '^hostpci0:' || true
    return 0
  fi

  echo "Attaching Intel iGPU to VM106: $short"
  stop_if_running
  qm set 106 --hostpci0 "$short,pcie=1,rombar=0,x-vga=0"
}

ensure_vm106_running() {
  if ! qm status 106 2>/dev/null | grep -q running; then
    echo "Starting VM106."
    qm start 106 || true
  fi
  wait_for_agent 106 90 || true
  wait_ssh 106
}

install_guest_driver_stack() {
  echo "Installing/checking VM106 Intel iGPU guest driver stack."
  rssh 106 'sudo bash -lc '"'"'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "== VM106 kernel and GPU before repair =="
uname -a
cat /etc/os-release 2>/dev/null | sed -n "1,6p" || true
lspci -nnk | grep -EA6 "VGA|Display|3D|Intel|Raptor Lake|UHD|i915|xe" || true
echo
echo "modinfo i915: $(modinfo i915 >/dev/null 2>&1 && echo available || echo missing)"
echo "modinfo xe: $(modinfo xe >/dev/null 2>&1 && echo available || echo missing)"
ls -lah /dev/dri 2>/dev/null || true

apt-get update
apt-get install -y pciutils kmod linux-firmware linux-generic linux-modules-extra-generic vainfo intel-gpu-tools
apt-get install -y "linux-modules-extra-$(uname -r)" || true
if apt-cache show intel-media-va-driver-non-free >/dev/null 2>&1; then
  apt-get install -y intel-media-va-driver-non-free || true
else
  apt-get install -y intel-media-va-driver || true
fi

modprobe i915 || true
modprobe xe || true

echo
echo "== VM106 GPU after package repair =="
lspci -nnk | grep -EA8 "VGA|Display|3D|Intel|Raptor Lake|UHD|i915|xe" || true
echo "modinfo i915: $(modinfo i915 >/dev/null 2>&1 && echo available || echo missing)"
echo "modinfo xe: $(modinfo xe >/dev/null 2>&1 && echo available || echo missing)"
lsmod | grep -E "(^i915|^xe|drm)" || true
ls -lah /dev/dri 2>/dev/null || true
dmesg -T 2>/dev/null | grep -Ei "i915|xe|drm|firmware|guc|huc|renderD128" | tail -120 || true
'"'"''
}

reboot_and_retest_if_needed() {
  if rssh 106 'test -e /dev/dri/renderD128' >/dev/null 2>&1; then
    return 0
  fi

  echo "VM106 /dev/dri/renderD128 is still missing; rebooting VM106 once after driver/kernel package install."
  qm reboot 106 || qm reset 106 || true
  wait_for_agent 106 120 || true
  wait_ssh 106
  rssh 106 'sudo bash -lc '"'"'
modprobe i915 || true
modprobe xe || true
echo "Kernel after reboot: $(uname -r)"
lspci -nnk | grep -EA8 "VGA|Display|3D|Intel|Raptor Lake|UHD|i915|xe" || true
ls -lah /dev/dri 2>/dev/null || true
dmesg -T 2>/dev/null | grep -Ei "i915|xe|drm|firmware|guc|huc|renderD128" | tail -120 || true
'"'"''
}

echo "Starting VM106 iGPU guest driver repair."
ensure_vm106_hostpci || true
ensure_vm106_running
install_guest_driver_stack || true
reboot_and_retest_if_needed || true

if rssh 106 'test -e /dev/dri/renderD128' >/dev/null 2>&1; then
  echo "VM106_GPU_READY: /dev/dri/renderD128 is available."
  rssh 106 'vainfo --display drm --device /dev/dri/renderD128 || true'
  echo "If Jellyfin, Immich or Ollama were installed before GPU was ready, rerun their service scripts so compose files include /dev/dri."
else
  echo "VM106_GPU_REPAIR_NEEDED: /dev/dri/renderD128 is still missing."
  echo "If the VM log says the Intel GPU is not visible in lspci, run repair.vm106_igpu_host_vfio first."
  echo "Services can stay on CPU fallback; inspect the diagnostics above."
fi
