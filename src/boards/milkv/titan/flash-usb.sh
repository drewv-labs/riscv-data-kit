#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // Milk-V Titan (UR-DP1000) Bootable USB-A Ubuntu 24.04 Flasher
# Path: riscv-data-kit/src/boards/milkv/titan/flash-usb.sh
#
# Thin board entrypoint delegating to `lib/flash.sh` using `media.json`:
#   • Fetches & SHA-256 verifies multi-volume Ubuntu 24.04 (.img.7z.001..003)
#     or flashes a local --image (.img/.zst/.xz/.gz/.bz2/.7z/.7z.001)
#   • Enforces strict removable USB media + 512e logical sector + fit guards
#   • Relocates backup GPT header to true USB tail for EDK2 UEFI + growpart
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
    printf "  and run: rvdk flash milkv/titan usb <disk>\n" >&2
    exit 1
fi
set -Eeuo pipefail

if [[ -z "${BASH_SOURCE[0]:-}" || ! -f "${BASH_SOURCE[0]}" ]]; then
    printf "\033[1;31m[RVDK:FATAL]\033[0m Board media flashers cannot be piped via stdin.\n" >&2
    printf "  Install the host CLI ('curl -fsSL https://rvdk.drewv-labs.dev/install-cli.sh | sudo bash')\n" >&2
    printf "  and run: rvdk flash milkv/titan usb <disk>\n" >&2
    exit 1
fi

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_REPO_ROOT="$(cd "${_SCRIPT_DIR}/../../.." && pwd)"

exec bash "${_REPO_ROOT}/lib/flash.sh" --board "milkv/titan" --medium "usb" "$@"
