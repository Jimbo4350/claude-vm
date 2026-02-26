#!/usr/bin/env bash
set -euo pipefail

# setup-claude-vm.sh — Set up QEMU/KVM and create an Ubuntu Desktop VM
# Run this on the host.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/vm.conf"

RAM_MB=16384
VCPUS=4
DISK_GB=80
DISK_PATH="/var/lib/libvirt/images/${VM_NAME}.qcow2"
ISO_URL="https://releases.ubuntu.com/24.04/ubuntu-24.04.4-desktop-amd64.iso"
ISO_DIR="/var/lib/libvirt/images"
ISO_PATH="${ISO_DIR}/ubuntu-24.04.4-desktop-amd64.iso"

echo "=== Claude Code VM Setup ==="
echo ""

# 1. Check KVM support
echo "Checking KVM support..."
if ! grep -qE '(vmx|svm)' /proc/cpuinfo; then
    echo "ERROR: CPU virtualization (VT-x/AMD-V) not detected."
    echo "Enable it in your BIOS/UEFI settings and try again."
    exit 1
fi

if [ ! -e /dev/kvm ]; then
    echo "ERROR: /dev/kvm not found. KVM kernel module may not be loaded."
    echo "Try: sudo modprobe kvm_intel  (or kvm_amd for AMD CPUs)"
    exit 1
fi

echo "KVM support: OK"
echo ""

# 2. Install QEMU/KVM packages
echo "Installing QEMU/KVM packages..."
sudo apt-get update
sudo apt-get install -y \
    qemu-kvm \
    libvirt-daemon-system \
    libvirt-clients \
    bridge-utils \
    virt-manager \
    virt-viewer \
    virtinst \
    ovmf

echo "Packages installed."
echo ""

# 3. Add user to libvirt/kvm groups
echo "Adding $USER to libvirt and kvm groups..."
sudo usermod -aG libvirt "$USER"
sudo usermod -aG kvm "$USER"
echo "Groups updated. (You may need to log out and back in for this to take effect.)"
echo ""

# 4. Enable and start libvirtd
echo "Enabling libvirtd service..."
sudo systemctl enable --now libvirtd
echo "libvirtd is running."
echo ""

# 5. Download Ubuntu Desktop ISO
if [ -f "$ISO_PATH" ]; then
    echo "ISO already exists at $ISO_PATH — skipping download."
elif [ -f "$HOME/ISOs/ubuntu-24.04.4-desktop-amd64.iso" ]; then
    echo "Found ISO in ~/ISOs, copying to $ISO_PATH..."
    sudo cp "$HOME/ISOs/ubuntu-24.04.4-desktop-amd64.iso" "$ISO_PATH"
    echo "Copy complete."
else
    echo "Downloading Ubuntu Desktop 24.04 ISO..."
    echo "This is ~6 GB and may take a while."
    sudo wget -O "$ISO_PATH" "$ISO_URL"
    echo "Download complete."
fi
echo ""

# 6. Create disk image directory and VM
mkdir -p "$(dirname "$DISK_PATH")"

if virsh list --all --name 2>/dev/null | grep -qx "$VM_NAME"; then
    echo "VM '$VM_NAME' already exists. To recreate, first run:"
    echo "  virsh destroy $VM_NAME; virsh undefine $VM_NAME --remove-all-storage"
    exit 1
fi

echo "Creating VM: $VM_NAME"
echo "  RAM: ${RAM_MB} MB | vCPUs: ${VCPUS} | Disk: ${DISK_GB} GB"
echo ""

virt-install \
    --name "$VM_NAME" \
    --ram "$RAM_MB" \
    --vcpus "$VCPUS" \
    --disk path="$DISK_PATH",size="$DISK_GB",format=qcow2,bus=virtio \
    --cdrom "$ISO_PATH" \
    --os-variant ubuntu24.04 \
    --network network=default,model=virtio \
    --graphics spice \
    --video qxl \
    --channel spicevmc \
    --boot uefi \
    --noautoconsole

echo ""
echo "=== VM created successfully ==="
echo ""
echo "Next steps:"
echo "  1. Open the VM console:  virt-manager  (or: virt-viewer $VM_NAME)"
echo "  2. Install Ubuntu Desktop through the GUI installer"
echo "  3. After installation, reboot the VM"
echo "  4. Copy post-install-vm.sh into the VM and run it:"
echo ""
echo "     Option A — shared clipboard (after spice tools are installed):"
echo "       Copy/paste the script contents into a terminal inside the VM"
echo ""
echo "     Option B — scp from host:"
echo "       Find the VM's IP:  virsh domifaddr $VM_NAME"
echo "       Then: scp post-install-vm.sh <user>@<vm-ip>:~/"
echo "       Inside the VM: chmod +x ~/post-install-vm.sh && ~/post-install-vm.sh"
echo ""
echo "  5. Run 'claude' inside the VM to authenticate and start using Claude Code"
