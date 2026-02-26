#!/usr/bin/env bash
set -euo pipefail

# post-install-vm.sh — Run inside the Ubuntu VM after installation
# Installs spice guest tools and Claude Code.

echo "=== Post-Install: Claude Code VM Setup ==="
echo ""

# 1. Update system packages
echo "Updating system packages..."
sudo apt-get update && sudo apt-get upgrade -y
echo ""

# 2. Install spice guest tools (clipboard sharing, auto display resize)
echo "Installing SPICE guest tools..."
sudo apt-get install -y spice-vdagent spice-webdavd
echo "SPICE tools installed. Clipboard sharing and display resize should work after reboot."
echo ""

# 3. Install Claude Code
echo "Installing Claude Code..."

# Install Node.js via NodeSource (Claude Code requires Node >= 18)
if ! command -v node &>/dev/null || [ "$(node -v | cut -d. -f1 | tr -d 'v')" -lt 18 ]; then
    echo "Installing Node.js 22.x..."
    curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -
    sudo apt-get install -y nodejs
fi

echo "Node.js version: $(node -v)"
echo "npm version: $(npm -v)"

# Install Claude Code globally via npm
sudo npm install -g @anthropic-ai/claude-code

echo ""

# 4. Verify installation
echo "Verifying Claude Code installation..."
claude --version
echo ""

# 5. Done
echo "=== Setup complete ==="
echo ""
echo "To get started:"
echo "  1. Run: claude"
echo "  2. It will open your browser to authenticate with your Anthropic account"
echo "  3. After authenticating, you're ready to use Claude Code in the VM"
echo ""
echo "Tip: You may want to reboot once for SPICE tools to fully activate:"
echo "  sudo reboot"
