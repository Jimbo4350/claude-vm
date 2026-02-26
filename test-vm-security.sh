#!/usr/bin/env bash
set -uo pipefail

# ============================================================================
# Claude VM Security Tests
# ============================================================================
#
# This script checks that your VM is properly sandboxed. The idea is:
#   - You (the host) can reach INTO the VM to copy files, SSH in, etc.
#   - The VM CANNOT reach back into your host machine.
#   - If Claude Code inside the VM gets compromised, the damage stays
#     contained inside the VM and can't spread to your real machine.
#
# Run this from your HOST machine, not from inside the VM.
# Some tests need sudo so it will prompt for your password.
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/vm.conf"
PASS=0
FAIL=0

green() { printf '\033[0;32m✓ PASS: %s\033[0m\n' "$1"; PASS=$((PASS + 1)); }
red()   { printf '\033[0;31m✗ FAIL: %s\033[0m\n' "$1"; FAIL=$((FAIL + 1)); }

echo "=== Claude VM Security Tests ==="
echo ""

# ── Test 1 ──────────────────────────────────────────────────────────────────
# WHAT:  Can we SSH from the host into the VM?
# WHY:   This is how you interact with the VM (copy files, run commands).
#        If this fails, something is wrong with the VM or SSH config.
# HOW:   We try to SSH in and run a simple "echo ok" command.
#        -o BatchMode=yes  = don't prompt for a password (use SSH keys only)
#        -o ConnectTimeout=5 = give up after 5 seconds
echo "[1] Host can SSH into VM"
if ssh -o ConnectTimeout=5 -o BatchMode=yes "${VM_USER}@${VM_IP}" 'echo ok' &>/dev/null; then
    green "Host can SSH into VM"
else
    red "Host cannot SSH into VM"
fi

# ── Test 2 ──────────────────────────────────────────────────────────────────
# WHAT:  Can the VM SSH back into our host?
# WHY:   This is the most realistic attack vector. If Claude Code is
#        compromised, we do NOT want it to be able to log into our real
#        machine. The iptables rule we added should block this.
# HOW:   We SSH into the VM, and FROM THERE try to SSH back to the host.
#        If the connection fails (times out / gets dropped), that's good —
#        it means the iptables firewall rule on the host is working.
echo "[2] VM cannot SSH back to host"
if ssh -o BatchMode=yes "${VM_USER}@${VM_IP}" \
    "ssh -o ConnectTimeout=5 -o BatchMode=yes ${USER}@${HOST_IP} 'echo ok'" &>/dev/null; then
    red "VM can SSH to host — iptables rule not working"
else
    green "VM cannot SSH to host"
fi

# ── Test 3 ──────────────────────────────────────────────────────────────────
# WHAT:  Are there any private SSH keys inside the VM?
# WHY:   SSH keys are like passwords. Your private key (~/.ssh/id_rsa) lets
#        you log into GitHub, servers, etc. If a private key is inside the
#        VM, a compromised Claude could steal it and impersonate you.
#        The VM should ONLY have "authorized_keys" (a list of public keys
#        that are allowed to log IN — that's harmless).
# HOW:   We list all files in ~/.ssh/ inside the VM and filter out the
#        safe ones (public keys, authorized_keys, known_hosts, config).
#        Anything left over would be a private key = bad.
echo "[3] No private SSH keys in VM"
PRIV_KEYS=$(ssh -o BatchMode=yes "${VM_USER}@${VM_IP}" \
    'find ~/.ssh -type f ! -name "*.pub" ! -name "authorized_keys" ! -name "known_hosts" ! -name "config" 2>/dev/null')
if [ -z "$PRIV_KEYS" ]; then
    green "No private SSH keys found in VM"
else
    red "Private keys found in VM: ${PRIV_KEYS}"
fi

# ── Test 4 ──────────────────────────────────────────────────────────────────
# WHAT:  Does the VM have any shared folders with the host?
# WHY:   Shared folders (like VirtualBox shared folders or virtiofs) let
#        the VM read/write files directly on your host filesystem. That
#        would completely bypass the sandbox — a compromised Claude could
#        read your real home directory, steal credentials, etc.
# HOW:   We check the VM's mounted filesystems for known shared folder
#        types: virtiofs, 9p, vboxsf (VirtualBox), vmhgfs (VMware).
#        None of these should be present.
echo "[4] No shared filesystem mounts"
SHARED=$(ssh -o BatchMode=yes "${VM_USER}@${VM_IP}" \
    'mount | grep -E "virtiofs|9p|vboxsf|vmhgfs"' 2>/dev/null)
if [ -z "$SHARED" ]; then
    green "No shared filesystem mounts"
else
    red "Shared mounts found: ${SHARED}"
fi

# ── Test 5 ──────────────────────────────────────────────────────────────────
# WHAT:  Can the VM reach the internet?
# WHY:   Claude Code needs internet access to talk to Anthropic's API,
#        and you'll want to install packages (npm, pip, apt). If this
#        fails, the VM's NAT networking isn't working.
# HOW:   From inside the VM, we try to reach google.com.
#        curl -w "%{http_code}" prints the HTTP status code (200, 301, etc).
#        Any response starting with 2, 3, or 4 means the server was reached.
echo "[5] VM has outbound internet access"
if ssh -o BatchMode=yes "${VM_USER}@${VM_IP}" \
    'curl -s --connect-timeout 10 -o /dev/null -w "%{http_code}" https://google.com' 2>/dev/null | grep -q "^[2-4]"; then
    green "VM can reach the internet"
else
    red "VM cannot reach the internet"
fi

# ── Test 6 ──────────────────────────────────────────────────────────────────
# WHAT:  Is the iptables firewall rule currently active?
# WHY:   This is the rule that blocks the VM from SSHing to our host
#        (what test 2 actually verifies). This test checks that the rule
#        exists in the firewall's rule list right now, in memory.
# HOW:   "iptables -C" checks if a specific rule exists. Our rule says:
#        "For any INPUT traffic from 192.168.122.0/24 (the VM network)
#         going to port 22 (SSH), DROP it (silently ignore it)."
echo "[6] Host iptables blocks VM->host SSH"
if sudo iptables -C INPUT -s 192.168.122.0/24 -p tcp --dport 22 -j DROP &>/dev/null; then
    green "iptables DROP rule is active"
else
    red "iptables DROP rule not found — run: sudo iptables -I INPUT -s 192.168.122.0/24 -p tcp --dport 22 -j DROP"
fi

# ── Test 7 ──────────────────────────────────────────────────────────────────
# WHAT:  Will the iptables rule survive a reboot?
# WHY:   iptables rules live in memory by default. When you reboot, they
#        disappear! The "iptables-persistent" package saves rules to a
#        file (/etc/iptables/rules.v4) and reloads them at boot.
#        Without this, you'd lose your firewall rule every time you restart.
# HOW:   We check three things:
#        1. Is the iptables-persistent package installed?
#        2. Does the saved rules file exist?
#        3. Does that file contain our specific DROP rule?
echo "[7] iptables rules are persistent"
if dpkg -l iptables-persistent &>/dev/null && [ -f /etc/iptables/rules.v4 ] && \
    sudo grep -q "192.168.122.0/24.*dport 22.*DROP" /etc/iptables/rules.v4 2>/dev/null; then
    green "iptables rules are saved and will persist across reboots"
else
    red "iptables rules may not survive a reboot — run: sudo netfilter-persistent save"
fi

echo ""
echo "=== Results: ${PASS} passed, ${FAIL} failed ==="
