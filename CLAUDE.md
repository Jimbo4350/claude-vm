# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What This Repo Is

Shell scripts for setting up and managing a sandboxed QEMU/KVM virtual machine ("claude-vm") on a Linux host. The VM runs Ubuntu 24.04 Desktop and is designed as an isolated environment for running Claude Code safely. The VM has outbound internet but is firewalled from reaching back to the host.

## Key Constants

Shared settings live in `vm.conf` (gitignored; copy from `vm.conf.example`). All scripts source this file.

- VM name: `claude-vm`
- VM IP: `192.168.122.100` (static)
- Host bridge: `virbr0` / gateway `192.168.122.1`
- VM user: configured in `vm.conf`
- DNS: `8.8.8.8`

## Scripts Overview

All scripts are in the repo root. All run on the **host** unless noted otherwise.

| Script | Purpose |
|---|---|
| `setup-claude-vm.sh` | One-time: installs QEMU/KVM, downloads Ubuntu ISO, creates the VM |
| `post-install-vm.sh` | Run **inside the VM**: installs SPICE tools, Node.js, Claude Code |
| `fix-vm-network.sh` | Fixes Docker↔libvirt bridge conflict, configures VM static IP via SSH |
| `qemu-hook.sh` | Libvirt hook — auto-attaches tap device to bridge on VM start. Install to `/etc/libvirt/hooks/qemu` |
| `start-vm.sh` | **Day-to-day entry point.** Starts VM, fixes bridge, waits for graphics, opens viewer, checks SSH |
| `test-vm-security.sh` | Runs 10 security checks (SSH isolation, no shared mounts, firewall rules) |
| `backup-vm.sh` | Backs up VM disk image and XML config to a compressed tarball |
| `vm.conf` | Shared config file sourced by all scripts (gitignored — copy from `vm.conf.example`) |

## Architecture

```
Host (Linux)
├── virbr0 bridge (192.168.122.1)
│   ├── iptables INPUT: DROP all new VM→Host connections
│   └── iptables FORWARD: DROP VM→LAN (RFC 1918)
└── VM (Ubuntu 24.04, 192.168.122.100)
    ├── systemd-networkd (not NetworkManager)
    ├── Static IP via /etc/systemd/network/10-enp1s0.network
    ├── DNS locked: /etc/resolv.conf is chattr +i
    └── IPv4 preferred via /etc/gai.conf (NAT doesn't support IPv6)
```

The core problem these scripts solve: **Docker's iptables rules interfere with libvirt's bridge networking**, causing the VM's tap device to not attach to `virbr0`. The `qemu-hook.sh` (permanent fix) and `fix-vm-network.sh` / `start-vm.sh` (runtime fix) all address this by manually running `brctl addif virbr0 <tap>`.

## Common Commands

```bash
# Start the VM (recommended — handles all quirks)
./start-vm.sh

# SSH into the VM (VM_USER from vm.conf)
ssh <vm-user>@192.168.122.100

# Run security tests (all 10 should pass)
./test-vm-security.sh

# Fix networking if VM has no internet
./fix-vm-network.sh

# Stop / force-stop the VM
virsh shutdown claude-vm
virsh destroy claude-vm
```

## Important Patterns

- All scripts use `set -euo pipefail` (except `test-vm-security.sh` which omits `-e` since it expects some commands to fail).
- VM-side commands are executed via `ssh -o BatchMode=yes -o ConnectTimeout=5` with heredoc scripts. Scripts gracefully fall back to printing manual instructions if SSH fails.
- The tap device name changes on each VM start (vnet3, vnet4, etc.) — scripts extract it dynamically from `virsh dumpxml` output.
