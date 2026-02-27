#!/usr/bin/env bash
set -euo pipefail

# start-vm.sh — Start the Claude VM and open the display
#
# This script handles the quirks we've hit:
#   1. Starts the VM (or skips if already running)
#   2. Fixes the bridge (Docker interferes with libvirt networking)
#   3. Ensures firewall rules (VM→Host and VM→LAN blocked)
#   4. Waits for the graphics driver to load (avoids blank screen)
#   5. Opens virt-viewer
#
# Run this from the host whenever you want to use the VM.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/vm.conf"

BRIDGE="$HOST_BRIDGE"
BOOT_WAIT=20  # seconds to wait for graphics driver to load

# Kill any stale viewer windows
killall virt-viewer 2>/dev/null || true
killall remote-viewer 2>/dev/null || true

# --- Step 0: Make sure libvirtd is responsive ---
# libvirtd can be dead (instant failure) or hung (never returns).
# We use timeout --kill-after to forcefully kill virsh if it hangs,
# and check the systemd service state as a fast pre-check.
ensure_libvirtd() {
    # Quick check: is the service even active?
    if ! systemctl is-active --quiet libvirtd; then
        return 1
    fi
    # Responsive check: can virsh actually talk to it?
    # --kill-after=2 sends SIGKILL if SIGTERM doesn't work after 2s
    if ! timeout --kill-after=2 5 virsh domstate "$VM_NAME" &>/dev/null; then
        return 1
    fi
    return 0
}

echo -n "Checking libvirtd... "
if ensure_libvirtd; then
    echo "OK"
else
    echo "not responding — restarting libvirtd..."
    sudo systemctl restart libvirtd
    sleep 3
    if ! ensure_libvirtd; then
        echo "ERROR: libvirtd still not responding after restart."
        exit 1
    fi
    echo "OK"
fi

# --- Step 1: Start the VM if it's not already running ---
# All virsh commands get a timeout — if libvirtd hangs mid-operation,
# we restart it and retry rather than blocking forever.
virsh_cmd() {
    if ! timeout --kill-after=2 15 virsh "$@" &>/dev/null; then
        echo "virsh $1 hung — restarting libvirtd and retrying..."
        sudo systemctl restart libvirtd
        sleep 3
        # Retry, but "already active" on start is fine
        timeout --kill-after=2 15 virsh "$@" 2>/dev/null || true
    fi
}

STATE=$(timeout --kill-after=2 5 virsh domstate "$VM_NAME" 2>/dev/null || echo "unknown")

if [ "$STATE" = "running" ]; then
    echo "VM is already running — resetting to fix display..."
    virsh_cmd reset "$VM_NAME"
    echo "Waiting ${BOOT_WAIT}s for VM to boot..."
    sleep "$BOOT_WAIT"
elif [ "$STATE" = "shut off" ] || [ "$STATE" = "unknown" ]; then
    echo "Starting VM..."
    virsh_cmd start "$VM_NAME"
    echo "Waiting ${BOOT_WAIT}s for VM to boot..."
    sleep "$BOOT_WAIT"
else
    echo "VM is in state: $STATE — destroying and restarting..."
    timeout --kill-after=2 10 virsh destroy "$VM_NAME" 2>/dev/null || true
    sleep 2
    virsh_cmd start "$VM_NAME"
    echo "Waiting ${BOOT_WAIT}s for VM to boot..."
    sleep "$BOOT_WAIT"
fi

# --- Step 1b: Ensure virbr0 has its IPv4 address ---
# If virbr0 loses 192.168.122.1 (e.g., after a libvirtd restart or Docker
# interference), the VM has no gateway and can't reach the internet — even
# if the tap device is properly attached. Fix by restarting the default network.
# This must run BEFORE the tap fix, since restarting the network detaches the tap.
ensure_bridge_ip() {
    if ip addr show "$BRIDGE" 2>/dev/null | grep -q "inet ${GATEWAY}/"; then
        echo "Bridge IP OK: $GATEWAY on $BRIDGE"
        return 0
    fi
    echo "Bridge $BRIDGE is missing $GATEWAY — restarting libvirt default network..."
    sudo virsh net-destroy default 2>/dev/null || true
    sudo virsh net-start default
    sleep 2
    if ip addr show "$BRIDGE" 2>/dev/null | grep -q "inet ${GATEWAY}/"; then
        echo "Bridge IP restored: $GATEWAY on $BRIDGE"
    else
        echo "WARNING: Could not restore $GATEWAY on $BRIDGE"
    fi
}

ensure_bridge_ip

# --- Step 2: Fix the bridge (Docker interference workaround) ---
# The libvirt hook should handle this, but just in case:
TAP_DEV=$(virsh dumpxml "$VM_NAME" 2>/dev/null \
    | grep -A5 "<interface" \
    | grep "target dev" \
    | head -1 \
    | sed "s/.*dev='\([^']*\)'.*/\1/")

if [ -n "$TAP_DEV" ]; then
    if brctl show "$BRIDGE" 2>/dev/null | grep -q "$TAP_DEV"; then
        echo "Bridge OK: $TAP_DEV on $BRIDGE"
    else
        echo "Fixing bridge: attaching $TAP_DEV to $BRIDGE..."
        sudo brctl addif "$BRIDGE" "$TAP_DEV"
    fi
fi

# --- Step 3: Ensure firewall rules ---
# Block ALL new connections from VM→Host (INPUT) and VM→LAN (FORWARD).
# Allow ESTABLISHED,RELATED so host-initiated SSH into the VM still works.
ensure_firewall() {
    local rules=(
        # INPUT: allow return traffic for host-initiated connections (e.g., SSH into VM)
        "INPUT -s 192.168.122.0/24 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT"
        # INPUT: block all new VM→Host connections (any port)
        "INPUT -s 192.168.122.0/24 -j DROP"
        # FORWARD: block VM→LAN (RFC 1918 private ranges)
        "FORWARD -s 192.168.122.0/24 -d 10.0.0.0/8 -j DROP"
        "FORWARD -s 192.168.122.0/24 -d 172.16.0.0/12 -j DROP"
        "FORWARD -s 192.168.122.0/24 -d 192.168.0.0/16 -j DROP"
    )

    # Insert rules in reverse order so they end up in the correct order
    # (ESTABLISHED,RELATED first, then DROP — so return traffic is accepted before the blanket drop)
    for (( i=${#rules[@]}-1; i>=0; i-- )); do
        local rule="${rules[$i]}"
        if ! sudo iptables -C $rule &>/dev/null; then
            sudo iptables -I $rule
        fi
    done
}

echo -n "Ensuring firewall rules... "
ensure_firewall
echo "OK"

# --- Step 4: Open the viewer ---
echo "Opening display..."
virt-viewer "$VM_NAME" &

# --- Step 5: Wait for SSH to come up ---
echo -n "Waiting for SSH..."
for i in $(seq 1 30); do
    if ssh -o ConnectTimeout=2 -o BatchMode=yes "${VM_USER}@${VM_IP}" 'true' 2>/dev/null; then
        echo " ready!"
        echo ""
        echo "=== VM is ready ==="
        echo "  Display: virt-viewer (already open)"
        echo "  SSH:     ssh ${VM_USER}@${VM_IP}"
        echo "  Claude:  ssh ${VM_USER}@${VM_IP} -t claude"
        exit 0
    fi
    echo -n "."
    sleep 2
done

echo ""
echo "SSH not available yet, but the display should be working."
echo "You can connect later with: ssh ${VM_USER}@${VM_IP}"
