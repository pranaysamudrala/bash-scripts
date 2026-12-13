# bash-scripts

Practical shell scripts for setting up Linux servers quickly. Each script detects the OS, stops on the first error (`set -euo pipefail`) and prints what it is doing.

![Bash](https://img.shields.io/badge/Bash-4EAA25?logo=gnubash&logoColor=white)
![Docker](https://img.shields.io/badge/Docker-2496ED?logo=docker&logoColor=white)
![Linux](https://img.shields.io/badge/Linux-FCC624?logo=linux&logoColor=black)

## 📦 Scripts

| Script | Supported OS | What it does |
| --- | --- | --- |
| [`install-docker.sh`](./install-docker.sh) | Ubuntu / Debian (`apt`) and RHEL / Amazon Linux (`dnf`) | Detects the package manager, installs Docker Engine, enables and starts the service, and adds your user to the `docker` group |
| [`install-docker-dnf.sh`](./install-docker-dnf.sh) | Amazon Linux 2023, RHEL, CentOS Stream | Version for `dnf` only. Detects AL2023 and falls back to the same steps on other `dnf` systems |

## 🚀 Usage

Run straight from GitHub:

```bash
curl -fsSL https://raw.githubusercontent.com/pranaysamudrala/bash-scripts/main/install-docker.sh | bash
```

Or clone and run:

```bash
git clone https://github.com/pranaysamudrala/bash-scripts.git
cd bash-scripts
chmod +x install-docker.sh
./install-docker.sh
```

After it finishes, **log out and back in** (or run `newgrp docker`) so you can use `docker` without `sudo`, then check the install:

```bash
docker run --rm hello-world
```

> 💡 It's good practice to read a script before piping it into `bash`.

## 🧭 Planned

- [ ] `install-kubectl.sh`, `install-helm.sh`
- [ ] `install-aws-cli.sh`
- [ ] Node Exporter / systemd exporter setup for Prometheus
