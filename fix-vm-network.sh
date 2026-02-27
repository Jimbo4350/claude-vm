#!/usr/bin/env bash
set -euo pipefail

# fix-vm-network.sh — Fix networking for the claude-vm
#
# The VM uses "NAT networking" — think of it like your home router.
# Your host machine acts as a router for the VM:
#   VM (192.168.122.100) --> Host bridge (192.168.122.1) --> Real internet
#
# There are three parts to fix:
#   1. HOST side:  make sure the VM's virtual cable is plugged into the bridge
#   2. VM side:    give the VM an IP address, a gateway, and a DNS server
#   3. Persistent: write config files so the VM remembers its network after reboot
#
# Run the HOST section on your host.
# Run the VM section inside the VM (Ubuntu 24.04).
# Or just run this script from the host and it will do both via SSH.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/vm.conf"

# =============================================================================
# PART 1: HOST SIDE — Plug the VM's virtual cable into the bridge
# =============================================================================
# When the VM starts, libvirt creates a "tap" device (like vnet3) which is the
# VM's virtual ethernet cable. This cable needs to be plugged into virbr0
# (the virtual switch). Sometimes libvirt fails to do this automatically,
# especially when Docker is also installed.

echo "=== Part 1: Host-side bridge fix ==="

# First, make sure virbr0 has its IPv4 address (192.168.122.1).
# If it's missing, the VM has no gateway and can't route traffic — even if the
# tap device is correctly attached. Restart the libvirt default network to fix.
# This must run BEFORE the tap check, since restarting the network detaches the tap.
if ip addr show "$HOST_BRIDGE" 2>/dev/null | grep -q "inet ${GATEWAY}/"; then
    echo "Bridge IP OK: $GATEWAY on $HOST_BRIDGE"
else
    echo "Bridge $HOST_BRIDGE is missing $GATEWAY — restarting libvirt default network..."
    sudo virsh net-destroy default 2>/dev/null || true
    sudo virsh net-start default
    sleep 2
    if ip addr show "$HOST_BRIDGE" 2>/dev/null | grep -q "inet ${GATEWAY}/"; then
        echo "Bridge IP restored: $GATEWAY on $HOST_BRIDGE"
    else
        echo "WARNING: Could not restore $GATEWAY on $HOST_BRIDGE"
    fi
fi

# Find the VM's tap device name (e.g., vnet3) from the VM's XML config.
# We look inside the <interface> block specifically — "target dev" also appears
# in <disk> blocks (like vda for the virtual hard drive), so we need to filter
# for the one near "mac address" or "network" to get the network tap device.
TAP_DEV=$(virsh dumpxml "$VM_NAME" 2>/dev/null | grep -A5 "<interface" | grep "target dev" | head -1 | sed "s/.*dev='\([^']*\)'.*/\1/")

if [ -z "$TAP_DEV" ]; then
    echo "ERROR: Could not find the VM's tap device. Is the VM running?"
    echo "  Start it with: virsh start $VM_NAME"
    exit 1
fi

echo "VM's tap device: $TAP_DEV"

# Check if the tap device is already on the bridge
if brctl show "$HOST_BRIDGE" 2>/dev/null | grep -q "$TAP_DEV"; then
    echo "OK: $TAP_DEV is already on $HOST_BRIDGE"
else
    echo "Attaching $TAP_DEV to $HOST_BRIDGE..."
    sudo brctl addif "$HOST_BRIDGE" "$TAP_DEV"
    echo "Done."
fi

echo ""

# =============================================================================
# PART 2: VM SIDE — Give the VM an IP address, gateway, and DNS
# =============================================================================
# The VM needs three things to reach the internet:
#
# 1. IP address (192.168.122.100/24)
#    This is the VM's address on the virtual network. The "/24" means the
#    first 3 numbers (192.168.122.x) define the network — any device with
#    an IP in that range is on the same virtual LAN.
#
# 2. Default gateway (192.168.122.1)
#    This tells the VM: "to reach anything outside the 192.168.122.x network,
#    send traffic to 192.168.122.1" — which is the host machine. The host
#    then forwards it to the real internet (NAT = Network Address Translation).
#
# 3. DNS server (8.8.8.8)
#    DNS translates names like "google.com" into IP addresses like 172.217.x.x.
#    Without DNS, "ping google.com" fails even if the network works.
#    8.8.8.8 is Google's free public DNS server.

echo "=== Part 2: VM-side network config (via SSH) ==="
echo "Configuring network inside the VM..."

ssh -o ConnectTimeout=5 -o BatchMode=yes "${VM_USER}@${VM_IP}" bash -s <<REMOTE_SCRIPT 2>/dev/null && {
    # Assign the IP address to the VM's network interface (enp1s0)
    sudo ip addr add ${VM_IP}/24 dev enp1s0 2>/dev/null || true

    # Set the default route — all non-local traffic goes to the host (our gateway)
    sudo ip route add default via ${GATEWAY} 2>/dev/null || true

    # Disable systemd-resolved (it manages /etc/resolv.conf and overwrites our DNS)
    sudo systemctl disable --now systemd-resolved 2>/dev/null || true

    # Write our DNS server directly to resolv.conf
    sudo rm -f /etc/resolv.conf
    echo "nameserver ${DNS}" | sudo tee /etc/resolv.conf > /dev/null

    echo "Temporary network configured."
REMOTE_SCRIPT
    echo "VM network configured via SSH."
} || {
    # If SSH fails (e.g., first time setup, no SSH key yet), print manual instructions
    echo ""
    echo "Could not SSH into VM. Run these commands manually inside the VM:"
    echo ""
    echo "  sudo ip addr add ${VM_IP}/24 dev enp1s0"
    echo "  sudo ip route add default via ${GATEWAY}"
    echo "  sudo systemctl disable --now systemd-resolved"
    echo "  sudo rm -f /etc/resolv.conf"
    echo "  echo 'nameserver ${DNS}' | sudo tee /etc/resolv.conf"
}

echo ""

# =============================================================================
# PART 2b: MAKE VM NETWORK PERSISTENT (survives reboot)
# =============================================================================
# The commands above only set the network in RAM — it's lost on reboot.
# To make it permanent, we write config files that Ubuntu reads at boot.
#
# We use "systemd-networkd" — Ubuntu's built-in network manager for servers.
# It reads .network files from /etc/systemd/network/ at boot and applies them.
#
# We also disable NetworkManager (the desktop GUI network tool) because it
# conflicts with systemd-networkd — they'd fight over the same interface.

echo "=== Part 2b: Making network config persistent ==="

NETPLAN_SCRIPT=$(cat <<'PERSIST_EOF'
    # --- Step 1: Write a systemd-networkd config file ---
    # This file tells systemd-networkd: "when you see the enp1s0 interface,
    # give it this static IP, use this gateway, and use this DNS server."
    sudo mkdir -p /etc/systemd/network
    sudo tee /etc/systemd/network/10-enp1s0.network > /dev/null <<'NETFILE'
# Static network config for the VM's ethernet interface.
# Managed by fix-vm-network.sh — do not edit manually.

[Match]
# Apply this config to the interface named enp1s0
Name=enp1s0

[Network]
# Static IP address for this VM on the virtual network
Address=192.168.122.100/24
# The host machine acts as our gateway/router to the internet
Gateway=192.168.122.1
# Google's public DNS server for name resolution
DNS=8.8.8.8
NETFILE

    # --- Step 2: Disable NetworkManager ---
    # NetworkManager is the desktop GUI network tool (the icon in your taskbar).
    # It conflicts with systemd-networkd — both try to manage the same interface.
    # We disable it so systemd-networkd is in full control.
    sudo systemctl disable --now NetworkManager 2>/dev/null || true

    # --- Step 3: Enable systemd-networkd ---
    # This is the service that reads our config file above and applies it at boot.
    sudo systemctl enable --now systemd-networkd

    # --- Step 4: Make sure DNS stays configured ---
    # systemd-resolved is already disabled (from Part 2), so we protect our
    # /etc/resolv.conf from being overwritten by making it a regular file.
    sudo rm -f /etc/resolv.conf
    echo "nameserver 8.8.8.8" | sudo tee /etc/resolv.conf > /dev/null
    # Make it immutable so nothing can overwrite it (optional safety measure).
    # Use "sudo chattr -i /etc/resolv.conf" if you ever need to change it.
    sudo chattr +i /etc/resolv.conf 2>/dev/null || true

    echo "Persistent network config written."
PERSIST_EOF
)

ssh -o ConnectTimeout=5 -o BatchMode=yes "${VM_USER}@${VM_IP}" bash -s <<< "$NETPLAN_SCRIPT" 2>/dev/null && {
    echo "VM persistent network configured via SSH."
} || {
    echo ""
    echo "Could not SSH into VM. Run these commands manually inside the VM:"
    echo ""
    echo '  # Write network config file'
    echo '  sudo mkdir -p /etc/systemd/network'
    echo '  sudo tee /etc/systemd/network/10-enp1s0.network > /dev/null <<EOF'
    echo '  [Match]'
    echo '  Name=enp1s0'
    echo '  [Network]'
    echo '  Address=192.168.122.100/24'
    echo '  Gateway=192.168.122.1'
    echo '  DNS=8.8.8.8'
    echo '  EOF'
    echo ''
    echo '  # Switch from NetworkManager to systemd-networkd'
    echo '  sudo systemctl disable --now NetworkManager'
    echo '  sudo systemctl enable --now systemd-networkd'
    echo ''
    echo '  # Lock DNS config'
    echo '  sudo rm -f /etc/resolv.conf'
    echo '  echo "nameserver 8.8.8.8" | sudo tee /etc/resolv.conf'
    echo '  sudo chattr +i /etc/resolv.conf'
}

echo ""

# =============================================================================
# PART 3: Verify connectivity
# =============================================================================

echo "=== Part 3: Verifying connectivity ==="

# Test 1: Can the host reach the VM?
echo -n "Host -> VM ping: "
if ping -c 1 -W 3 "$VM_IP" &>/dev/null; then
    echo "OK"
else
    echo "FAILED (host cannot reach VM)"
fi

# Test 2: Can the VM reach the internet?
echo -n "VM -> Internet:  "
if ssh -o ConnectTimeout=5 -o BatchMode=yes "${VM_USER}@${VM_IP}" \
    "ping -c 1 -W 3 google.com" &>/dev/null; then
    echo "OK"
else
    echo "FAILED (VM cannot reach internet — try running commands manually in VM)"
fi

echo ""
echo "=== Done ==="
