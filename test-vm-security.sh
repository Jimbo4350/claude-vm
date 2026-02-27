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
# WHAT:  Does the INPUT chain block ALL new VM→Host connections?
# WHY:   The VM should not be able to reach any service on the host — not
#        just SSH. Docker API (2375/2376), web servers, databases, X11, etc.
#        are all attack vectors if exposed. We use two rules:
#          1. ACCEPT ESTABLISHED,RELATED — allows return traffic for
#             host-initiated connections (e.g., host SSHing into the VM)
#          2. DROP all from 192.168.122.0/24 — blocks everything else
# HOW:   "iptables -C" checks if each rule exists in the current chain.
echo "[6] Host iptables blocks all VM->host connections"
RULE6_PASS=true
if ! sudo iptables -C INPUT -s 192.168.122.0/24 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT &>/dev/null; then
    RULE6_PASS=false
fi
if ! sudo iptables -C INPUT -s 192.168.122.0/24 -j DROP &>/dev/null; then
    RULE6_PASS=false
fi
if $RULE6_PASS; then
    green "INPUT chain blocks all new VM→Host connections"
else
    red "INPUT chain missing rules — run start-vm.sh or see README step 12"
fi

# ── Test 7 ──────────────────────────────────────────────────────────────────
# WHAT:  Will the iptables rules survive a reboot?
# WHY:   iptables rules live in memory by default. When you reboot, they
#        disappear! The "iptables-persistent" package saves rules to a
#        file (/etc/iptables/rules.v4) and reloads them at boot.
#        Without this, you'd lose your firewall rules every time you restart.
# HOW:   We check that:
#        1. iptables-persistent is installed
#        2. The saved rules file exists
#        3. The file contains both the blanket DROP and the FORWARD rules
echo "[7] iptables rules are persistent"
if dpkg -l iptables-persistent &>/dev/null && [ -f /etc/iptables/rules.v4 ] && \
    sudo grep -q "192.168.122.0/24.*DROP" /etc/iptables/rules.v4 2>/dev/null && \
    sudo grep -q "192.168.122.0/24.*10.0.0.0/8.*DROP" /etc/iptables/rules.v4 2>/dev/null; then
    green "iptables rules are saved and will persist across reboots"
else
    red "iptables rules may not survive a reboot — run: sudo netfilter-persistent save"
fi

# ── Test 8 ──────────────────────────────────────────────────────────────────
# WHAT:  Does the FORWARD chain block VM→LAN traffic?
# WHY:   Without FORWARD rules, the VM's traffic is NAT-masqueraded through
#        the host and can reach any machine on the local network — NAS,
#        routers, printers, IoT devices, other workstations. This is a
#        major sandbox escape vector (lateral movement / LAN pivoting).
# HOW:   Check that FORWARD DROP rules exist for all three RFC 1918 ranges.
echo "[8] FORWARD chain blocks VM->LAN (RFC 1918)"
RULE8_PASS=true
if ! sudo iptables -C FORWARD -s 192.168.122.0/24 -d 10.0.0.0/8 -j DROP &>/dev/null; then
    RULE8_PASS=false
fi
if ! sudo iptables -C FORWARD -s 192.168.122.0/24 -d 172.16.0.0/12 -j DROP &>/dev/null; then
    RULE8_PASS=false
fi
if ! sudo iptables -C FORWARD -s 192.168.122.0/24 -d 192.168.0.0/16 -j DROP &>/dev/null; then
    RULE8_PASS=false
fi
if $RULE8_PASS; then
    green "FORWARD chain blocks VM→LAN for all RFC 1918 ranges"
else
    red "FORWARD chain missing rules — run start-vm.sh or see README step 12"
fi

# ── Test 9 ──────────────────────────────────────────────────────────────────
# WHAT:  Can the VM reach the host on a non-SSH port?
# WHY:   This is the practical test that proves the INPUT DROP rule works
#        beyond just SSH. Before hardening, only port 22 was blocked —
#        the VM could reach Docker API, web servers, etc. on the host.
# HOW:   From inside the VM, try to connect to the host on port 8080.
#        We use curl with a short timeout. If the connection is dropped
#        or times out, the firewall is working.
echo "[9] VM cannot reach host on non-SSH port"
if ssh -o BatchMode=yes "${VM_USER}@${VM_IP}" \
    "curl -s --connect-timeout 3 -o /dev/null http://${HOST_IP}:8080" &>/dev/null; then
    red "VM can reach host on port 8080 — INPUT DROP rule not working"
else
    green "VM cannot reach host on non-SSH port (port 8080 blocked)"
fi

# ── Test 10 ─────────────────────────────────────────────────────────────────
# WHAT:  Can the VM still reach the internet?
# WHY:   The FORWARD rules block VM→LAN (RFC 1918) but must NOT break
#        outbound internet access. Claude Code needs to reach Anthropic's
#        API, and you need apt/npm/pip to work. This confirms the FORWARD
#        rules are correctly scoped to private ranges only.
# HOW:   Same as test 5 — reach a public IP. This test exists separately
#        to confirm the FORWARD rules didn't break anything.
echo "[10] VM internet still works after FORWARD rules"
if ssh -o BatchMode=yes "${VM_USER}@${VM_IP}" \
    'curl -s --connect-timeout 10 -o /dev/null -w "%{http_code}" https://google.com' 2>/dev/null | grep -q "^[2-4]"; then
    green "VM can still reach the internet (FORWARD rules correctly scoped)"
else
    red "VM cannot reach the internet — FORWARD rules may be too broad"
fi

echo ""
echo "=== Results: ${PASS} passed, ${FAIL} failed ==="
