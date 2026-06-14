#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$REPO_ROOT/utils/logging.sh"
start_log "vm-106-docker-media"
source "$REPO_ROOT/lib/vm-cloudinit-common.sh"
source "$REPO_ROOT/utils/remote.sh"

MEDIA_VM_STORAGE="${MEDIA_VM_STORAGE:-nvme-vm-two}"
VM106_DISK_SIZE="${VM106_DISK_SIZE:-512G}"
VM106_RAM_MB="${VM106_RAM_MB:-65536}"
VM106_BALLOON_MB="${VM106_BALLOON_MB:-32768}"
VM106_ZRAM_MB="${VM106_ZRAM_MB:-8192}"
VM106_CORES="${VM106_CORES:-8}"
export VM106_BALLOON_MB VM106_ZRAM_MB

if ! pvesm status 2>/dev/null | awk '{print $1}' | grep -qx "$MEDIA_VM_STORAGE"; then
  echo "ERROR: VM106 storage not found: $MEDIA_VM_STORAGE"
  echo "Expected Homelab storage: nvme-vm-two."
  echo "Run storage normalize before VM106 install."
  exit 1
fi
VM_STORAGE="$MEDIA_VM_STORAGE"
export VM_STORAGE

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

remove_vm106_hostpci_if_present() {
  if qm config 106 2>/dev/null | grep -q '^hostpci0:'; then
    echo "VM106 stale hostpci0 removed so the VM can boot in CPU fallback mode."
    qm set 106 --delete hostpci0 || true
  fi
}

attach_igpu_to_vm106() {
  local pci short
  pci="$(find_intel_igpu || true)"
  if [[ -z "$pci" ]]; then
    echo "WARNING: Intel iGPU was not detected on the Proxmox host. VM106 GPU passthrough skipped."
    remove_vm106_hostpci_if_present
    return 0
  fi

  print_iommu_group "$pci"
  if ! igpu_vfio_ready "$pci"; then
    echo "VM106_IGPU_HOST_VFIO_NOT_READY: $pci driver=$(pci_driver "$pci")"
    echo "QEMU would fail with 'Device or resource busy' if hostpci0 is attached now."
    echo "REPAIR_HINT repair.vm106_igpu_host_vfio"
    remove_vm106_hostpci_if_present
    return 0
  fi

  short="${pci#0000:}"
  echo "Attaching VM106 Intel iGPU passthrough: $short"
  qm set 106 --hostpci0 "$short,pcie=1,rombar=0,x-vga=0" || {
    echo "WARNING: VM106 iGPU passthrough attach failed. Use repair.vm106_igpu_host_vfio, then rerun VM106 iGPU guest driver repair."
    remove_vm106_hostpci_if_present
    return 0
  }
}

validate_vm106_igpu_settle() {
  echo "VM106 iGPU settle/validate starting."
  wait_for_agent 106 60 || true
  wait_ssh 106 || {
    echo "WARNING: VM106 SSH is not ready; iGPU validation deferred."
    return 0
  }
  rssh 106 'sudo modprobe i915 || true; ls -lah /dev/dri 2>/dev/null || true; lspci -nnk | grep -A3 -Ei "Raptor Lake-S UHD|UHD Graphics|i915|VGA|Display" || true' || true
  if rssh 106 'test -e /dev/dri/renderD128' >/dev/null 2>&1; then
    echo "VM106 /dev/dri/renderD128 is ready."
  else
    echo "WARNING: VM106 /dev/dri/renderD128 is missing. Services can continue in CPU fallback mode."
    echo "Trying VM106 iGPU guest driver repair."
    if [[ -x "$REPO_ROOT/maintenance/repair/repair-vm106-igpu-driver.sh" ]]; then
      bash "$REPO_ROOT/maintenance/repair/repair-vm106-igpu-driver.sh" || true
    fi
    if rssh 106 'test -e /dev/dri/renderD128' >/dev/null 2>&1; then
      echo "VM106 /dev/dri/renderD128 is ready after repair."
    else
      echo "REPAIR_HINT repair.vm106_igpu_host_vfio"
      echo "REPAIR_HINT repair.vm106_igpu_driver"
    fi
  fi
}

AUTO_START=0
create_ubuntu_vm 106 "docker-media" "192.168.50.106/24" "$VM106_RAM_MB" "$VM106_CORES" "$VM106_DISK_SIZE" "yes" "media,tankphotos,privatephotos,ollama"
attach_igpu_to_vm106

if [[ "${AUTO_START_AFTER_GPU:-1}" == "1" ]]; then
  qm start 106 || true
  validate_vm106_igpu_settle
fi

echo "VM106 is ready. If iGPU is not available, services will use CPU fallback until the host VFIO and guest driver repairs pass."
