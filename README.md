# Claude Code VM Setup Guide

Sandboxed QEMU/KVM virtual machine for running Claude Code safely on Linux.

## Quick Start

```bash
cp vm.conf.example vm.conf   # then edit vm.conf with your VM username
./setup-claude-vm.sh          # one-time: install QEMU/KVM and create the VM
./start-vm.sh                 # day-to-day: start VM, fix bridge, open display
```

## Table of Contents

- [Overview](#overview)
- [Scripts](#scripts)
- [Step-by-Step Setup](#step-by-step-setup-from-scratch)
  - [1. Create the VM](#1-create-the-vm)
  - [2. Wait for the VM to boot](#2-wait-for-the-vm-to-boot)
  - [3. Fix networking (Docker interference)](#3-fix-networking-docker-interference)
  - [4. Configure static IP](#4-configure-static-ip-inside-the-vm)
  - [5. Set up SSH access](#5-set-up-ssh-access)
  - [6. Enable passwordless sudo](#6-enable-passwordless-sudo-in-the-vm)
  - [7. Install Claude Code](#7-install-claude-code)
  - [8. Install dev tools (VS Code, Haskell)](#8-install-dev-tools)
  - [9. Sync repos from host](#9-sync-repos-from-host)
  - [10. Disable screen lock](#10-disable-screen-lock-and-screen-blanking)
  - [11. Bump VM RAM](#11-bump-vm-ram)
  - [12. Set up host firewall](#12-set-up-host-firewall)
  - [13. Verify security](#13-verify-security)
  - [14. Set up dual display](#14-set-up-dual-display)
- [Day-to-day usage](#day-to-day-usage)
- [Troubleshooting](#troubleshooting)
  - [Black screen / blank display](#black-screen--waiting-for-display-1)
  - [Screen lock causes blank display](#screen-lock-causes-blank-display)
  - [No internet in the VM](#no-internet-in-the-vm)
  - ["Network unavailable" in VM taskbar](#network-unavailable-in-vm-taskbar)
  - [curl works but DNS fails / IPv6 timeout](#curl-times-out-but-ping-works-ipv6-issue)
  - [VM not showing in virt-manager](#vm-not-showing-in-virt-manager)
  - ["No route to host" when SSHing](#no-route-to-host-when-sshing-to-vm)
  - [libvirtd hangs / virsh commands hang](#libvirtd-hangs--virsh-commands-hang)
  - [iptables rules lost after reboot](#iptables-rules-lost-after-reboot)

---

## Overview

The VM runs Ubuntu 24.04 Desktop inside QEMU/KVM with NAT networking. The host can SSH into the VM, but the VM is firewalled from reaching the host. This ensures that any compromise within the VM remains isolated.

```
┌─────────────────────────────────────────┐
│  Host (Linux)                            │
│                                         │
│  virbr0 bridge (192.168.122.1)          │
│       │                                 │
│       │  iptables: VM→Host blocked      │
│       │  iptables: VM→LAN blocked       │
│       │                                 │
│  ┌────┴──────────────────────────────┐  │
│  │  VM (Ubuntu 24.04)                │  │
│  │  192.168.122.100 (static)         │  │
│  │  16 GB RAM, 4 vCPUs               │  │
│  │  Claude Code + VS Code + GHCup    │  │
│  │  Passwordless sudo enabled        │  │
│  └───────────────────────────────────┘  │
└─────────────────────────────────────────┘
```

**Key details:**
- VM name: `claude-vm`
- VM IP: `192.168.122.100`
- VM user: configured in `vm.conf`
- Host bridge: `virbr0` (gateway `192.168.122.1`)
- DNS: `8.8.8.8` (Google public DNS)

---

## Configuration

All scripts read shared settings from `vm.conf`. Copy the example and edit it:

```bash
cp vm.conf.example vm.conf
```

At minimum, set `VM_USER` to the username you chose during Ubuntu install.

## Scripts

| Script | Where to run | What it does |
|---|---|---|
| `setup-claude-vm.sh` | Host | Installs QEMU/KVM, downloads Ubuntu 24.04 ISO, creates the VM |
| `post-install-vm.sh` | VM | Installs SPICE guest tools, Node.js, and Claude Code |
| `fix-vm-network.sh` | Host | Fixes VM networking (bridge + static IP). Run after each VM start if needed |
| `qemu-hook.sh` | Host (auto) | Libvirt hook that auto-attaches the VM's tap device to the bridge on start |
| `start-vm.sh` | Host | **Recommended way to start the VM.** Handles boot, bridge fix, display, SSH check |
| `test-vm-security.sh` | Host | Verifies VM sandbox is secure (SSH isolation, no shared mounts, firewall) |
| `backup-vm.sh` | Host | Backs up the VM disk image and XML config to a compressed tarball |

---

## Step-by-Step Setup (from scratch)

### 1. Create the VM

```bash
./setup-claude-vm.sh
```

This installs QEMU/KVM packages, downloads the Ubuntu 24.04 ISO, and creates a VM named `claude-vm`. The Ubuntu installer opens in a GUI. Complete the standard installation, and when prompted to remove the installation medium, press Enter.

### 2. Wait for the VM to boot

After installation, the VM reboots. Allow approximately 20 seconds for the QXL graphics driver to load before opening virt-viewer, otherwise the display will be blank.

```bash
virsh start claude-vm
sleep 20
virt-viewer claude-vm
```

Alternatively, use the startup script (recommended):
```bash
./start-vm.sh
```

### 3. Fix networking (Docker interference)

Docker conflicts with libvirt's bridge networking, preventing the VM's tap device from attaching to the `virbr0` bridge automatically. Two solutions:

**One-time fix** (run on host after VM starts):
```bash
./fix-vm-network.sh
```

**Permanent fix** — install the libvirt hook so it happens automatically on every VM start:
```bash
sudo cp qemu-hook.sh /etc/libvirt/hooks/qemu
sudo chmod +x /etc/libvirt/hooks/qemu
sudo systemctl restart libvirtd
```

### 4. Configure static IP inside the VM

The VM requires a persistent network configuration to retain the static IP `192.168.122.100` across reboots. Create `/etc/systemd/network/10-enp1s0.network` inside the VM:

```ini
[Match]
Name=enp1s0

[Network]
Address=192.168.122.100/24
Gateway=192.168.122.1
DNS=8.8.8.8
```

Then switch from NetworkManager to systemd-networkd (inside the VM):

```bash
sudo mkdir -p /etc/systemd/network
# (write the file above to /etc/systemd/network/10-enp1s0.network)
sudo systemctl disable --now NetworkManager
sudo systemctl enable --now systemd-networkd
sudo systemctl disable --now systemd-resolved
sudo rm -f /etc/resolv.conf
echo "nameserver 8.8.8.8" | sudo tee /etc/resolv.conf
sudo chattr +i /etc/resolv.conf
```

Also configure IPv4 preference (IPv6 is not supported over NAT):
```bash
echo "precedence ::ffff:0:0/96 100" | sudo tee -a /etc/gai.conf
```

The `fix-vm-network.sh` script performs all of these steps automatically via SSH.

### 5. Set up SSH access

Inside the VM:
```bash
sudo apt install -y openssh-server
```

From the host:
```bash
ssh-copy-id <vm-user>@192.168.122.100
```

Verify:
```bash
ssh <vm-user>@192.168.122.100 'echo "SSH works"'
```

### 6. Enable passwordless sudo in the VM

This allows scripts to execute `sudo` commands over SSH without a password prompt. Acceptable here because the VM is a disposable sandbox.

Inside the VM:
```bash
echo "$USER ALL=(ALL) NOPASSWD:ALL" | sudo tee /etc/sudoers.d/$USER
```

### 7. Install Claude Code

Via SSH from the host:
```bash
ssh <vm-user>@192.168.122.100 'sudo apt install -y npm curl'
ssh <vm-user>@192.168.122.100 'sudo npm install -g @anthropic-ai/claude-code'
ssh <vm-user>@192.168.122.100 'claude --version'
```

Then run `claude` inside the VM to complete authentication via the browser.

### 8. Install dev tools

**VS Code:**
```bash
ssh <vm-user>@192.168.122.100 bash -s <<'EOF'
sudo apt install -y wget gpg
wget -qO- https://packages.microsoft.com/keys/microsoft.asc | gpg --dearmor > /tmp/packages.microsoft.gpg
sudo install -D -o root -g root -m 644 /tmp/packages.microsoft.gpg /etc/apt/keyrings/packages.microsoft.gpg
echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/packages.microsoft.gpg] https://packages.microsoft.com/repos/code stable main" | sudo tee /etc/apt/sources.list.d/vscode.list
rm /tmp/packages.microsoft.gpg
sudo apt update && sudo apt install -y code
EOF
```

**GHCup (Haskell toolchain — GHC, Cabal, Stack):**
```bash
ssh <vm-user>@192.168.122.100 'sudo apt install -y build-essential libffi-dev libgmp-dev libncurses-dev zlib1g-dev curl'
ssh <vm-user>@192.168.122.100 'curl --proto =https --tlsv1.2 -sSf https://get-ghcup.haskell.org | BOOTSTRAP_HASKELL_NONINTERACTIVE=1 sh'
ssh <vm-user>@192.168.122.100 'echo "source ~/.ghcup/env" >> ~/.bashrc'
```

Verify:
```bash
ssh <vm-user>@192.168.122.100 'source ~/.ghcup/env && ghc --version && cabal --version && stack --version'
```

### 9. Sync repos from host

Use rsync to copy your code to the VM, excluding build artifacts and caches:

```bash
rsync -avz --progress \
  --exclude '.stack-work' \
  --exclude '.cabal-sandbox' \
  --exclude 'dist-newstyle' \
  --exclude 'dist' \
  --exclude 'node_modules' \
  --exclude '.next' \
  --exclude '__pycache__' \
  --exclude '.cache' \
  --exclude '.git/objects' \
  --exclude 'target' \
  --exclude '.build' \
  --exclude 'vendor' \
  --exclude '.terraform' \
  --exclude 'elm-stuff' \
  ~/projects/ <vm-user>@192.168.122.100:~/projects/
```

### 10. Disable screen lock and screen blanking

Screen locking causes virt-viewer to display a blank screen that does not recover. Since the VM is an isolated sandbox, screen lock is unnecessary.

Inside the VM (or via SSH):
```bash
gsettings set org.gnome.desktop.screensaver lock-enabled false
gsettings set org.gnome.desktop.session idle-delay 0
gsettings set org.gnome.desktop.screensaver idle-activation-enabled false
gsettings set org.gnome.settings-daemon.plugins.power idle-dim false
gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing'
```

Verify:
```bash
gsettings get org.gnome.desktop.screensaver lock-enabled           # false
gsettings get org.gnome.desktop.session idle-delay                 # uint32 0
gsettings get org.gnome.desktop.screensaver idle-activation-enabled # false
gsettings get org.gnome.settings-daemon.plugins.power idle-dim     # false
gsettings get org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type  # 'nothing'
```

GUI location: **Settings → Privacy & Security → Screen Lock** and **Settings → Power**.

### 11. Change VM RAM

The default is 16 GB. To adjust, **shut down the VM first:**

```bash
virsh shutdown claude-vm
# wait for it to stop, then:
virsh setmaxmem claude-vm 16G --config
virsh setmem claude-vm 16G --config
virsh start claude-vm
```

Verify (inside VM): `free -h`

### 12. Set up host firewall

Block the VM from reaching the host and LAN. The `start-vm.sh` script and `qemu-hook.sh` apply these rules automatically on every VM start, but you should also install them persistently so they survive reboots.

**INPUT rules** — block all new VM→Host connections, allow return traffic for host-initiated SSH:
```bash
# Allow return packets for connections the HOST initiated (e.g., SSH into the VM)
sudo iptables -I INPUT -s 192.168.122.0/24 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
# Block all NEW connections from VM to host (any port — SSH, Docker API, web servers, etc.)
sudo iptables -I INPUT -s 192.168.122.0/24 -j DROP
```

The order matters: the ESTABLISHED,RELATED rule must come before the DROP rule. When you SSH from host→VM, the return packets are ESTABLISHED and get accepted. But if the VM tries to initiate a new connection to any host port, it hits the DROP.

**FORWARD rules** — block VM→LAN (prevent lateral movement to other machines on your network):
```bash
sudo iptables -I FORWARD -s 192.168.122.0/24 -d 10.0.0.0/8 -j DROP
sudo iptables -I FORWARD -s 192.168.122.0/24 -d 172.16.0.0/12 -j DROP
sudo iptables -I FORWARD -s 192.168.122.0/24 -d 192.168.0.0/16 -j DROP
```

These block all RFC 1918 private address ranges. The VM can still reach the public internet (Anthropic API, apt repos, npm, etc.) but cannot reach your NAS, router, printers, or other workstations.

**Persist across reboots:**
```bash
sudo apt install -y iptables-persistent
sudo netfilter-persistent save
```

### 13. Verify security

```bash
./test-vm-security.sh
```

All 10 tests should pass.

### 14. Set up dual display

Use two monitors with the VM. **Requires VM shutdown.**

**Step 1: Configure QXL for 2 heads (from host):**
```bash
virsh shutdown claude-vm
# wait for it to stop, then:
virsh dumpxml claude-vm > /tmp/claude-vm.xml
```

Edit `/tmp/claude-vm.xml` — find the `<video>` section and change `heads='1'` to `heads='2'`:
```xml
<video>
  <model type='qxl' ram='65536' vram='65536' vgamem='16384' heads='2' primary='yes'/>
</video>
```

Apply and start:
```bash
virsh define /tmp/claude-vm.xml
virsh start claude-vm
```

**Step 2: Enable the second display in virt-viewer:**

Once the VM is up and virt-viewer opens, go to **View → Displays → Display 2** (check it). A second window will pop up — drag it to your other monitor.

You can also arrange the displays inside the VM: **Settings → Displays**.

---

## Day-to-day usage

**Start the VM (recommended — handles everything):**
```bash
./start-vm.sh
```

**Or start manually:**
```bash
virsh start claude-vm
sleep 20
virt-viewer claude-vm
```

**Connect to the VM via SSH:**
```bash
ssh <vm-user>@192.168.122.100
```

**Run Claude Code (inside VM):**
```bash
claude
```

**Open VS Code (inside VM):**
```bash
code
```

**Enable second display (after VM starts):**
In virt-viewer: **View → Displays → Display 2**. Drag the second window to your other monitor.

**Stop the VM:**
```bash
virsh shutdown claude-vm
```

**Force stop:**
```bash
virsh destroy claude-vm
```

**Re-sync repos (from host):**
```bash
rsync -avz --progress \
  --exclude '.stack-work' --exclude 'dist-newstyle' --exclude 'node_modules' \
  --exclude '.git/objects' --exclude '__pycache__' --exclude 'target' \
  ~/projects/ <vm-user>@192.168.122.100:~/projects/
```

---

## Troubleshooting

### Black screen / "Waiting for display 1"
**Cause:** virt-viewer connected before the QXL graphics driver finished loading.
**Solution:** Wait 20 seconds after starting the VM before opening virt-viewer, or use `./start-vm.sh` which handles this automatically.
```bash
killall virt-viewer
sleep 20
virt-viewer claude-vm
```
If the display remains blank, reset the VM:
```bash
virsh reset claude-vm
sleep 20
virt-viewer claude-vm
```

### Screen lock causes blank display
**Cause:** Locking the screen (Super+L or idle timeout) causes virt-viewer to display a blank screen that does not recover.
**Solution:** Disable screen lock (see [step 10](#10-disable-screen-lock-and-screen-blanking)). If the screen is already locked, reset the VM:
```bash
virsh reset claude-vm
sleep 20
virt-viewer claude-vm
```

### No internet in the VM
**Cause:** Docker interferes with libvirt's bridge networking, causing the VM's tap device to detach from `virbr0`.
**Solution (from host):**
```bash
./fix-vm-network.sh
```
To diagnose manually:
```bash
brctl show virbr0  # should list a vnetX interface
```
If the bridge has no interfaces, find and attach the tap device:
```bash
TAP=$(virsh dumpxml claude-vm | grep -A5 "<interface" | grep "target dev" | head -1 | sed "s/.*dev='\([^']*\)'.*/\1/")
sudo brctl addif virbr0 $TAP
```

### "Network unavailable" in VM taskbar
**Cause:** Cosmetic. NetworkManager is disabled in favor of systemd-networkd, and the desktop indicator does not recognize systemd-networkd.
**Solution:** This can be safely ignored. Verify connectivity with `ping google.com` in the VM terminal.

### curl times out but ping works (IPv6 issue)
**Cause:** curl attempts IPv6 resolution first, but the VM's NAT only supports IPv4, causing a timeout.
**Solution (inside VM):**
```bash
echo "precedence ::ffff:0:0/96 100" | sudo tee -a /etc/gai.conf
```
This configures the system to prefer IPv4 addresses.

### VM not showing in virt-manager
```bash
killall virt-manager
virt-manager &
```

### "No route to host" when SSHing to VM
**Cause:** The VM may have received a different IP via DHCP instead of the expected static address.
**Solution:**
```bash
ssh <vm-user>@192.168.122.100  # try the static IP first
virsh domifaddr claude-vm   # check the actual assigned IP
```
If the static IP configuration was lost, re-run `./fix-vm-network.sh`.

### libvirtd hangs / virsh commands hang
**Cause:** The libvirtd service became unresponsive, typically due to conflicts between Docker and libvirt.
**Solution:**
```bash
sudo systemctl restart libvirtd
virsh list --all
```

### iptables rules lost after reboot
**Cause:** iptables rules are stored in memory by default and do not persist across reboots. The `iptables-persistent` package saves and restores them. Note: `start-vm.sh` and `qemu-hook.sh` re-apply rules on every VM start, but persistence ensures they're active even before the VM starts.
**Solution:**
```bash
# Re-apply all rules (or just run start-vm.sh)
sudo iptables -I INPUT -s 192.168.122.0/24 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
sudo iptables -I INPUT -s 192.168.122.0/24 -j DROP
sudo iptables -I FORWARD -s 192.168.122.0/24 -d 10.0.0.0/8 -j DROP
sudo iptables -I FORWARD -s 192.168.122.0/24 -d 172.16.0.0/12 -j DROP
sudo iptables -I FORWARD -s 192.168.122.0/24 -d 192.168.0.0/16 -j DROP
sudo netfilter-persistent save
```
