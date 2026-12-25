# bash-scripts

Shell scripts for setting up, checking and hardening Linux servers, containers and clusters.

![Bash](https://img.shields.io/badge/Bash-4EAA25?logo=gnubash&logoColor=white)
![Docker](https://img.shields.io/badge/Docker-2496ED?logo=docker&logoColor=white)
![Linux](https://img.shields.io/badge/Linux-FCC624?logo=linux&logoColor=black)

Every script stands alone, so you can copy just one. Each has `--help`. Downloads are checked against a SHA-256 checksum or a signed package repository, and TLS checks are never turned off.

## 📦 Scripts

### Install

| Script | What it does |
| --- | --- |
| [`install-docker.sh`](./install-docker.sh) | Installs Docker Engine, Compose and Buildx on [almost any Linux](#-supported-systems) |
| [`install-devsecops-tools.sh`](./install-devsecops-tools.sh) | Installs kubectl, Helm, Trivy, Gitleaks, Hadolint, ShellCheck, Syft, Grype, Cosign and yq (Terraform on request), at pinned versions |
| [`install-node-exporter.sh`](./install-node-exporter.sh) | Runs the Prometheus Node Exporter as a locked-down systemd service, on localhost unless you say otherwise |
| [`install-git-hooks.sh`](./install-git-hooks.sh) | Adds a pre-commit hook that stops secrets from being committed |

### Check (read-only, changes nothing)

| Script | What it does |
| --- | --- |
| [`server-audit.sh`](./server-audit.sh) | Checks SSH, users, firewall, open ports, updates, kernel settings and file permissions |
| [`docker-audit.sh`](./docker-audit.sh) | Finds privileged containers, mounted Docker sockets, secrets in variables, missing limits |
| [`k8s-audit.sh`](./k8s-audit.sh) | Finds risky pods, cluster admins, exposed services and missing network policies |
| [`scan-repo.sh`](./scan-repo.sh) | Scans a code folder for secrets, vulnerable packages, Dockerfile and shell mistakes |
| [`tls-check.sh`](./tls-check.sh) | Warns before certificates expire, and about untrusted ones |
| [`login-report.sh`](./login-report.sh) | Shows who logged in over SSH and who is trying to break in |

They exit with `1` when they find a problem, so they work in cron and CI.

### Harden

| Script | What it does |
| --- | --- |
| [`harden-ssh.sh`](./harden-ssh.sh) | Turns off root and password logins. Shows a preview first, refuses to lock you out, and can undo itself |

## 🚀 Usage

Install Docker straight from GitHub:

```bash
curl -fsSL https://raw.githubusercontent.com/pranaysamudrala/bash-scripts/main/install-docker.sh | sh
```

Or clone and run:

```bash
git clone https://github.com/pranaysamudrala/bash-scripts.git
cd bash-scripts
./install-docker.sh --dry-run    # see what it would do
./install-docker.sh
```

Afterwards, **log out and back in** (or run `newgrp docker`) to use `docker` without `sudo`.

A first look at a new server:

```bash
sudo ./server-audit.sh           # what is wrong
sudo ./harden-ssh.sh             # preview the SSH changes
sudo ./harden-ssh.sh --apply     # then make them
```

> 💡 It's good practice to read a script before piping it into a shell.

## 🐧 Supported systems

`install-docker.sh` is tested by installing Docker in a container of each system, starting the daemon and running `hello-world` with it ([`tests/distro-test.sh`](./tests/distro-test.sh)).

| Source of the packages | Tested | Should also work |
| --- | --- | --- |
| Docker's own repository | Ubuntu 22.04, 24.04, 26.04 · Debian 12, 13 · Kali · Linux Mint 22 · Devuan · Oracle Linux 8, 9, 10 · Rocky 8, 9, 10 · AlmaLinux 9, 10 · CentOS Stream 10 · RHEL (UBI 9) · Fedora 43, 44 | Pop!_OS, Zorin, elementary, LMDE, Raspberry Pi OS, Nobara, Fedora Silverblue |
| The distro's repository | Amazon Linux 2, 2023 · openSUSE Leap 15.6, 16 and Tumbleweed · Arch · Manjaro · Alpine · Void · Photon · Azure Linux · openEuler · Mageia | SLES, EndeavourOS, Gentoo, Solus |
| Docker's static binaries (`--static`) | Debian 13, Alpine 3.22 | Any other Linux. This is also the fallback for unknown systems |

All tests ran on x86-64. ARM uses the same steps with ARM packages. NixOS is configured by file, so the script only tells you which line to add. CentOS 7 and Debian 11 are past their end of life and their package mirrors are gone.

`install-docker-dnf.sh` is only there so old links keep working. It runs `install-docker.sh`.

## 🧭 Planned

- [ ] `install-aws-cli.sh`
