#!/usr/bin/env bash

# /etc/libvirt/hooks/qemu — Libvirt hook script for QEMU VMs
#
# Libvirt runs this script automatically whenever a VM changes state
# (start, stop, migrate, etc). It passes these arguments:
#   $1 = VM name (e.g., "claude-vm")
#   $2 = action (e.g., "started", "stopped", "prepare", etc.)
#   $3 = sub-action
#
# PROBLEM THIS SOLVES:
# Every time the VM starts, libvirt creates a new tap device (vnet3, vnet4, etc.)
# that's supposed to be attached to the virbr0 bridge. But when Docker is also
# installed, it interferes and the tap device doesn't get attached. This means
# the VM has no network every time it starts, and we have to manually run
# "brctl addif virbr0 vnetX" each time.
#
# FIX:
# This hook runs after the VM starts ("started" action), finds the VM's tap
# device, and forces it onto the virbr0 bridge.

VM_NAME="$1"
ACTION="$2"

# Only act on VM start
if [ "$ACTION" != "started" ]; then
    exit 0
fi

# Only act on our VM (remove this check if you want it for all VMs)
if [ "$VM_NAME" != "claude-vm" ]; then
    exit 0
fi

BRIDGE="virbr0"
GATEWAY="192.168.122.1"

# Ensure virbr0 has its IPv4 address — without it the VM has no gateway.
# Since this hook runs as root, we can add the IP directly (lightweight fix
# that avoids restarting the full network during a hook).
if ! ip addr show "$BRIDGE" 2>/dev/null | grep -q "inet ${GATEWAY}/"; then
    ip addr add "${GATEWAY}/24" dev "$BRIDGE" 2>/dev/null || true
    logger "libvirt-hook: Restored $GATEWAY on $BRIDGE for $VM_NAME"
fi

# Find the tap device from the running VM's XML config
TAP_DEV=$(virsh dumpxml "$VM_NAME" 2>/dev/null \
    | grep -A5 "<interface" \
    | grep "target dev" \
    | head -1 \
    | sed "s/.*dev='\([^']*\)'.*/\1/")

if [ -z "$TAP_DEV" ]; then
    logger "libvirt-hook: Could not find tap device for $VM_NAME"
    exit 0
fi

# Check if already on the bridge
if brctl show "$BRIDGE" 2>/dev/null | grep -q "$TAP_DEV"; then
    logger "libvirt-hook: $TAP_DEV already on $BRIDGE for $VM_NAME"
    exit 0
fi

# Attach the tap device to the bridge
brctl addif "$BRIDGE" "$TAP_DEV"
logger "libvirt-hook: Attached $TAP_DEV to $BRIDGE for $VM_NAME"

# --- Ensure firewall rules ---
# Block ALL new connections from VM→Host and VM→LAN.
# Allow ESTABLISHED,RELATED so host-initiated SSH into the VM still works.
FIREWALL_RULES=(
    "INPUT -s 192.168.122.0/24 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT"
    "INPUT -s 192.168.122.0/24 -j DROP"
    "FORWARD -s 192.168.122.0/24 -d 10.0.0.0/8 -j DROP"
    "FORWARD -s 192.168.122.0/24 -d 172.16.0.0/12 -j DROP"
    "FORWARD -s 192.168.122.0/24 -d 192.168.0.0/16 -j DROP"
)

for (( i=${#FIREWALL_RULES[@]}-1; i>=0; i-- )); do
    rule="${FIREWALL_RULES[$i]}"
    if ! iptables -C $rule &>/dev/null; then
        iptables -I $rule
        logger "libvirt-hook: Added iptables rule: $rule"
    fi
done
