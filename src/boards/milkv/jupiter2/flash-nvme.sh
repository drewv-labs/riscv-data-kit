#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // Milk-V Jupiter 2 (SpacemiT K3) NVMe Ubuntu 26.04 Image Flasher
# Path: riscv-data-kit/src/boards/milkv/jupiter2/flash-nvme.sh
#
# Thin board entrypoint delegating to `lib/flash.sh` using `media.json`:
#   • Fetches & SHA-256 verifies official SpacemiT K3 Ubuntu 26.04 (.img.zst)
#     or flashes a local --image (.img/.zst/.xz/.gz/.bz2/.7z)
#   • Enforces 4Kn (4096B LBA) logical sector guard matching K3 GPT layout
#   • Supports external USB/Thunderbolt NVMe enclosures on macOS & Linux
#   • Relocates 4096B backup GPT header to true NVMe tail for EDK2 UEFI + growpart
#   • Pre-seeds SSH keys offline (`--ssh-key auto`) and clears CIDATA expiry
# ==============================================================================

if [[ -n "${ZSH_VERSION:-}" ]]; then
    case "${0:-}" in
        zsh|-zsh|*/zsh|*/-zsh|zsh[0-9]*|*/zsh[0-9]*) ;;
        *)
            if [[ -f "${0:-}" ]]; then
                exec bash "$0" "$@"
            fi
            ;;
    esac
    printf "\033[1;31m[RVDK:FATAL]\033[0m Board media flashers cannot be piped via stdin.\n" >&2
    printf "  Install the host CLI ('curl -fsSL https://rvdk.drewv-labs.dev/install-cli.sh | sudo bash')\n" >&2
    printf "  and run: rvdk flash milkv/jupiter2 nvme <disk>\n" >&2
    exit 1
fi
set -Eeuo pipefail

if [[ -z "${BASH_SOURCE[0]:-}" || ! -f "${BASH_SOURCE[0]}" ]]; then
    printf "\033[1;31m[RVDK:FATAL]\033[0m Board media flashers cannot be piped via stdin.\n" >&2
    printf "  Install the host CLI ('curl -fsSL https://rvdk.drewv-labs.dev/install-cli.sh | sudo bash')\n" >&2
    printf "  and run: rvdk flash milkv/jupiter2 nvme <disk>\n" >&2
    exit 1
fi

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_REPO_ROOT="$(cd "${_SCRIPT_DIR}/../../.." && pwd)"

exec bash "${_REPO_ROOT}/lib/flash.sh" --board "milkv/jupiter2" --medium "nvme" "$@"
