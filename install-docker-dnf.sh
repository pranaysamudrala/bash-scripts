#!/usr/bin/env bash
set -euo pipefail

# Require dnf
if ! command -v dnf >/dev/null 2>&1; then
  echo "This script requires dnf-based systems (e.g., Amazon Linux 2023, RHEL/CentOS Stream)."
  exit 1
fi

# Optional: prefer AL2023 if present
if [[ -r /etc/os-release ]]; then
  . /etc/os-release
  if [[ "${ID:-}" == "amzn" && "${VERSION_ID:-}" =~ ^2023 ]]; then
    echo "Amazon Linux 2023 detected."
  else
    echo "Non-AL2023 dnf-based system detected; proceeding with the same commands."
  fi
fi

sudo dnf update -y
sudo dnf -y install dnf-plugins-core
sudo dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
sudo sed -i 's/\$releasever/9/g' /etc/yum.repos.d/docker-ce.repo
sudo dnf -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo systemctl enable --now docker
echo "sudo usermod -aG docker $USER"
echo "newgrp docker"
