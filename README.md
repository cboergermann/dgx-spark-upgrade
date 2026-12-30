# DGX Spark Upgrade

Reference script for upgrading a DGX Spark / GB10 running Ubuntu 24.04 ARM64 with an NVIDIA kernel 7.0 to:

- NVIDIA driver `620.85.02` (`nvidia-driver-620-open`)
- CUDA Toolkit `13.5.1-1` (`cuda-toolkit-13-5`)

## Warning

This script changes system packages, removes some NVIDIA packages, and writes an APT preferences file. It does not automatically reboot or roll back changes. Review the script and run `--plan` before `--upgrade`. Create a backup, ensure local console access, and stop vLLM/Ray/GPU workloads before upgrading.

## Usage

```bash
sudo bash dgx-spark-upgrade.sh --plan
sudo bash dgx-spark-upgrade.sh --upgrade
sudo reboot
sudo bash dgx-spark-upgrade.sh --verify
```

- `--plan`: simulate the APT transaction without changing packages or permanent APT preferences.
- `--upgrade`: update APT metadata, simulate the transaction, request confirmation, and install the target packages.
- `--verify`: check host/package state, the running driver, Docker GPU access, and a small CUDA test after reboot.

Logs are written to `/var/log/dgx-spark-upgrade/`.

## Requirements

- Ubuntu 24.04 ARM64 with NVIDIA kernel 7.0
- NVIDIA GB10
- Secure Boot enabled with the expected Canonical module signature
- Root privileges
- Docker for the verification mode

Review and test the script on your own system before using it.
