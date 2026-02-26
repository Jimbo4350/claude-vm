#!/usr/bin/env bash
set -euo pipefail

# backup-vm.sh — Back up the Claude VM disk image and XML config
#
# Shuts down the VM (if running), then creates a compressed tarball of the
# qcow2 disk image and VM definition XML.
#
# Run this from the host.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/vm.conf"

DISK_PATH="/var/lib/libvirt/images/${VM_NAME}.qcow2"
BACKUP_DIR="$HOME/vm-backups"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_FILE="${BACKUP_DIR}/${VM_NAME}-${TIMESTAMP}.tar.gz"

mkdir -p "$BACKUP_DIR"

# --- Shut down the VM if it's running ---
STATE=$(virsh domstate "$VM_NAME" 2>/dev/null || echo "unknown")

if [ "$STATE" = "running" ]; then
    echo "Shutting down VM..."
    virsh shutdown "$VM_NAME"
    echo -n "Waiting for VM to stop"
    for i in $(seq 1 60); do
        STATE=$(virsh domstate "$VM_NAME" 2>/dev/null || echo "unknown")
        if [ "$STATE" = "shut off" ]; then
            echo " done."
            break
        fi
        echo -n "."
        sleep 2
    done
    if [ "$STATE" != "shut off" ]; then
        echo ""
        echo "ERROR: VM didn't shut down after 2 minutes."
        echo "Force stop with: virsh destroy $VM_NAME"
        exit 1
    fi
elif [ "$STATE" = "shut off" ]; then
    echo "VM is already shut off."
else
    echo "ERROR: VM is in state '$STATE'. Expected 'running' or 'shut off'."
    exit 1
fi

# --- Export VM definition ---
XML_TMP=$(mktemp /tmp/${VM_NAME}-XXXXX.xml)
virsh dumpxml "$VM_NAME" > "$XML_TMP"

# --- Create compressed backup ---
echo "Creating backup (this may take a while)..."
echo "  Disk: $DISK_PATH"
echo "  XML:  $XML_TMP"
echo "  Dest: $BACKUP_FILE"

DISK_SIZE=$(sudo stat --format=%s "$DISK_PATH")
sudo tar cf - \
    -C "$(dirname "$DISK_PATH")" "$(basename "$DISK_PATH")" \
    -C "$(dirname "$XML_TMP")" "$(basename "$XML_TMP")" \
    | pv -s "$DISK_SIZE" \
    | gzip > "$BACKUP_FILE"

rm -f "$XML_TMP"

SIZE=$(du -h "$BACKUP_FILE" | cut -f1)
SIZE_BYTES=$(stat --format=%s "$BACKUP_FILE")
echo ""
echo "Backup complete: $BACKUP_FILE ($SIZE)"

# --- Compare with previous backup ---
PREV_BACKUP=$(ls -t "$BACKUP_DIR"/${VM_NAME}-*.tar.gz 2>/dev/null | sed -n '2p')

if [ -n "$PREV_BACKUP" ]; then
    PREV_SIZE=$(du -h "$PREV_BACKUP" | cut -f1)
    PREV_BYTES=$(stat --format=%s "$PREV_BACKUP")
    DIFF_BYTES=$((SIZE_BYTES - PREV_BYTES))

    if [ "$DIFF_BYTES" -gt 0 ]; then
        DIFF_MB=$(( DIFF_BYTES / 1048576 ))
        echo "  Previous: $PREV_SIZE ($(basename "$PREV_BACKUP"))"
        echo "  Change:   +${DIFF_MB} MB — new data was written in the VM"
    elif [ "$DIFF_BYTES" -lt 0 ]; then
        DIFF_MB=$(( (-DIFF_BYTES) / 1048576 ))
        echo "  Previous: $PREV_SIZE ($(basename "$PREV_BACKUP"))"
        echo "  Change:   -${DIFF_MB} MB — VM disk shrank (deleted files, better compression)"
    else
        echo "  Previous: $PREV_SIZE ($(basename "$PREV_BACKUP"))"
        echo "  Change:   identical size — nothing changed in the VM since last backup"
    fi
else
    echo "  (first backup — nothing to compare against)"
fi

echo ""
echo "To restore:"
echo "  sudo tar xzf $BACKUP_FILE -C /var/lib/libvirt/images"
echo "  virsh define /var/lib/libvirt/images/$(basename "$XML_TMP")"
