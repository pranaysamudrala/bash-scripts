#!/bin/bash

set -euo pipefail

echo "[INFO] Detecting OS..."

if command -v apt >/dev/null 2>&1; then

    echo "[INFO] Ubuntu/Debian detected. Installing Docker..."

    sudo apt-get remove -y docker docker-engine docker.io containerd runc || true

    sudo apt update

    sudo apt install -y \
        ca-certificates \
        curl \
        gnupg

    sudo install -m 0755 -d /etc/apt/keyrings

    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | \
        sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg

    sudo chmod a+r /etc/apt/keyrings/docker.gpg

    echo \
      "deb [arch=$(dpkg --print-architecture) \
      signed-by=/etc/apt/keyrings/docker.gpg] \
      https://download.docker.com/linux/ubuntu \
      $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
      sudo tee /etc/apt/sources.list.d/docker.list >/dev/null

    sudo apt update

    sudo apt install -y \
        docker-ce \
        docker-ce-cli \
        containerd.io \
        docker-buildx-plugin \
        docker-compose-plugin

elif command -v dnf >/dev/null 2>&1; then

    echo "[INFO] DNF-based OS detected. Installing Docker..."

    curl -k -S -s \
      https://raw.githubusercontent.com/pranaysamudrala/bash-scripts/refs/heads/main/install-docker-dnf.sh | bash -

else

    echo "[ERROR] Unsupported OS. Neither apt nor dnf found."
    exit 1

fi

echo "[INFO] Enabling Docker..."

sudo systemctl enable docker
sudo systemctl start docker

echo "[INFO] Adding current user to docker group..."

sudo usermod -aG docker "$USER" || true

echo ""
echo "[SUCCESS] Docker installation completed."
echo ""
echo "Verify:"
echo "  docker --version"
echo "  docker compose version"
echo ""
echo "Re-login or run:"
echo "  newgrp docker"
