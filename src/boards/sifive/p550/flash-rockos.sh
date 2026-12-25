#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // SiFive HiFive Premier P550 (EIC7700X) RockOS Fastboot Flasher
# Path: riscv-data-kit/src/boards/sifive/p550/flash-rockos.sh
#
# Downloads, SHA-256 verifies, decompresses, optionally SSH-key pre-seeds,
# and flashes official RockOS (`boot` + `root` ext4 images) to the SiFive
# HiFive Premier P550 onboard 128GB eMMC over U-Boot USB fastboot (`3452:7700`).
# Also downloads & verifies `bootloader_secboot_ddr5_hifive-p550.bin` for SPI
# NOR upgrade (`es_burn write 0x90000000 flash`).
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
    printf "  and run: rvdk flash sifive/p550 rockos\n" >&2
    exit 1
fi
set -Eeuo pipefail

if [[ -z "${BASH_SOURCE[0]:-}" || ! -f "${BASH_SOURCE[0]}" ]]; then
    printf "\033[1;31m[RVDK:FATAL]\033[0m Board media flashers cannot be piped via stdin.\n" >&2
    printf "  Install the host CLI ('curl -fsSL https://rvdk.drewv-labs.dev/install-cli.sh | sudo bash')\n" >&2
    printf "  and run: rvdk flash sifive/p550 rockos\n" >&2
    exit 1
fi

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_REPO_ROOT="$(cd "${_SCRIPT_DIR}/../../.." && pwd)"

# @RVDK_INLINE_LIBS: common
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:P550-ROCKOS]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_skip()  { printf "\033[1;33m[SKIP]\033[0m %s\n" "$1"; }
        log_warn()  { printf "\033[1;33m[WARN]\033[0m %s\n" "$1" >&2; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
        rvdk_resolve_caller() {
            REAL_USER="${SUDO_USER:-$(id -un 2>/dev/null || echo root)}"
            REAL_HOME="${HOME:-/root}"
            export REAL_USER REAL_HOME
        }
        rvdk_sha256_file() {
            if command -v sha256sum >/dev/null 2>&1; then
                sha256sum "$1" | awk '{print tolower($1)}'
            else
                shasum -a 256 "$1" | awk '{print tolower($1)}'
            fi
        }
    fi
fi

if [[ -z "${_RVDK_FLASH_SH_LOADED:-}" && -f "${_REPO_ROOT}/lib/flash.sh" ]]; then
    # shellcheck source=src/lib/flash.sh
    source "${_REPO_ROOT}/lib/flash.sh"
fi

rvdk_log_init "RVDK:P550-ROCKOS"

if [[ "$(uname -s)" == "Darwin" ]]; then
    for _hb_dir in /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin /usr/local/sbin; do
        if [[ -d "$_hb_dir" && ":${PATH}:" != *":${_hb_dir}:"* ]]; then
            PATH="${PATH}:${_hb_dir}"
        fi
    done
    unset _hb_dir
    export PATH
fi

_P550_WORK_COPY=""
_p550_rockos_cleanup() {
    if [[ -n "${_P550_WORK_COPY:-}" && -d "${_P550_WORK_COPY}" ]]; then
        rm -rf "${_P550_WORK_COPY}" 2>/dev/null || true
        _P550_WORK_COPY=""
    fi
    if [[ "${_RVDK_CLEANUP_RUNNING:-0}" != "1" ]]; then
        if typeset -f _rvdk_cleanup_tmpfiles >/dev/null 2>&1; then
            _rvdk_cleanup_tmpfiles || true
        fi
    fi
}

_p550_register_cleanup() {
    if typeset -f rvdk_register_cleanup >/dev/null 2>&1; then
        rvdk_register_cleanup _p550_rockos_cleanup
    elif [[ -z "$(trap -p EXIT 2>/dev/null || true)" ]]; then
        trap '_p550_rockos_cleanup' EXIT
        trap '_p550_rockos_cleanup; trap - EXIT INT; kill -INT $$' INT
        trap '_p550_rockos_cleanup; trap - EXIT TERM; kill -TERM $$' TERM
    fi
}

usage() {
    cat <<'EOF'
Usage:
  rvdk flash sifive/p550 rockos [options]
  bash src/boards/sifive/p550/flash-rockos.sh [options]

Downloads, SHA-256 verifies, decompresses, and flashes RockOS (`boot` + `root`
ext4 partitions) onto SiFive HiFive Premier P550 onboard 128GB eMMC over U-Boot
USB fastboot (VID:PID 3452:7700).

Options:
  -i, --image <dir>            Local directory containing pre-staged RockOS files
      --sha256 <hex64>         Expected SHA-256 digest override for root image
      --allow-remote-sha256    Accepted for CLI parity
      --insecure-skip-sha256   Bypass mandatory SHA-256 verification (NOT recommended)
      --ssh-key <path|auto>    Pre-seed OpenSSH pubkey offline into root ext4 (debian / UID 1000)
      --ssh-user <name>        Target account for --ssh-key pre-seeding (default: debian)
      --nor-only               Download/verify RockOS SPI NOR bootloader only and print es_burn steps
      --blk-only               Flash eMMC boot + root partitions via fastboot (default)
      --skip-ec                Accepted for CLI parity
  -n, --dry-run                Validate manifest, host tools, and flash plan without downloads/writes
      --force                  Accepted for CLI parity
  -y, --yes                    Skip interactive confirmation prompt
  -h, --help                   Show this help message

U-Boot Pre-Flash Sequence (115200 8N1 on 3rd FTDI UART port):
  1. Stage bootloader_secboot_ddr5_hifive-p550.bin onto FAT32 USB (or mmc 0:1)
     and burn to SPI NOR:
       => fatload mmc 0:1 0x90000000 bootloader_secboot_ddr5_hifive-p550.bin
       => es_burn write 0x90000000 flash
       => reset
  2. Reset U-Boot env (preserves factory MAC), create RockOS GPT, enter fastboot:
       => env default -a -f; env save; reset
       => run gpt_partition
       => fastboot usb 0
  3. Connect USB-A data cable to the upper port of rear dual USB-A connector #10
     and run: rvdk flash p550 rockos --ssh-key auto
EOF
}

_p550_fb_devices() {
    local fb_bin="$1"
    if [[ "${EUID:-$(id -u)}" -eq 0 || "$(uname -s)" == "Darwin" ]]; then
        "$fb_bin" devices 2>/dev/null || true
    else
        sudo "$fb_bin" devices 2>/dev/null || true
    fi
}

_p550_run_fb() {
    local fb_bin="$1"
    shift
    if [[ "${EUID:-$(id -u)}" -eq 0 || "$(uname -s)" == "Darwin" ]]; then
        "$fb_bin" "$@"
    else
        sudo "$fb_bin" "$@"
    fi
}

_p550_download_verified() {
    local dst="$1"
    local url="$2"
    local fallback_url="$3"
    local expected_sha="$4"
    local skip_sha="$5"

    if [[ -f "$dst" && ! -L "$dst" ]]; then
        if [[ "$skip_sha" == "true" ]]; then
            log_skip "Reusing cached $(basename "$dst") (--insecure-skip-sha256)"
            return 0
        fi
        local got_sha
        got_sha="$(rvdk_sha256_file "$dst")"
        if [[ "$got_sha" == "$expected_sha" ]]; then
            log_skip "Verified cached $(basename "$dst") (${got_sha:0:16}...)"
            return 0
        fi
        log_warn "Cached $(basename "$dst") SHA-256 mismatch; re-downloading..."
        rm -f "$dst"
    fi

    mkdir -p "$(dirname "$dst")"
    local tmp="${dst}.part"
    rm -f "$tmp"
    log_info "Downloading $(basename "$dst")..."
    if command -v aria2c >/dev/null 2>&1 && [[ -n "$fallback_url" ]]; then
        aria2c -c -x 8 -s 16 -k 4M --summary-interval=15 --console-log-level=notice \
            -d "$(dirname "$dst")" -o "$(basename "$tmp")" "$url" "$fallback_url" \
            || curl --proto '=https' --tlsv1.2 -fL --retry 3 -o "$tmp" "$url" \
            || curl --proto '=https' --tlsv1.2 -fL --retry 3 -o "$tmp" "$fallback_url"
    else
        curl --proto '=https' --tlsv1.2 -fL --retry 3 -o "$tmp" "$url" \
            || { [[ -n "$fallback_url" ]] && curl --proto '=https' --tlsv1.2 -fL --retry 3 -o "$tmp" "$fallback_url"; }
    fi
    mv -f "$tmp" "$dst"

    if [[ "$skip_sha" != "true" ]]; then
        local actual_sha
        actual_sha="$(rvdk_sha256_file "$dst")"
        if [[ "$actual_sha" != "$expected_sha" ]]; then
            rm -f "$dst"
            log_fatal "SHA-256 MISMATCH on $(basename "$dst")! Expected ${expected_sha}, got ${actual_sha}."
        fi
        log_ok "Verified $(basename "$dst") SHA-256: ${actual_sha:0:16}..."
    fi
}

main() {
    local image_dir=""
    local cli_sha256=""
    local skip_sha256="false"
    local cli_ssh_key="${RVDK_FLASH_SSH_KEY:-}"
    local cli_ssh_user="${RVDK_FLASH_SSH_USER:-debian}"
    local nor_only="false"
    local dry_run="false"
    local skip_confirm="false"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -i|--image)              [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; image_dir="$2"; shift 2 ;;
            --sha256)                [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; cli_sha256="$2"; shift 2 ;;
            --allow-remote-sha256)   shift ;;
            --insecure-skip-sha256)  skip_sha256="true"; shift ;;
            --ssh-key)               [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; cli_ssh_key="$2"; shift 2 ;;
            --ssh-key=*)             cli_ssh_key="${1#*=}"; [[ -z "$cli_ssh_key" ]] && log_fatal "Option '--ssh-key=' requires an argument."; shift ;;
            --ssh-user)              [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument."; cli_ssh_user="$2"; shift 2 ;;
            --ssh-user=*)            cli_ssh_user="${1#*=}"; [[ -z "$cli_ssh_user" ]] && log_fatal "Option '--ssh-user=' requires an argument."; shift ;;
            --nor-only)              nor_only="true"; shift ;;
            --blk-only|--skip-ec|--force) shift ;;
            -n|--dry-run)            dry_run="true"; shift ;;
            -y|--yes)                skip_confirm="true"; shift ;;
            -h|--help)               usage; return 0 ;;
            *)                       log_fatal "Unknown argument: $1 (try --help)" ;;
        esac
    done

    _p550_register_cleanup
    rvdk_resolve_caller

    local manifest_path="${_SCRIPT_DIR}/media.json"
    [[ -f "$manifest_path" ]] || log_fatal "Board manifest not found: ${manifest_path}"
    command -v python3 >/dev/null 2>&1 || log_fatal "python3 is required to parse ${manifest_path}."

    local os_type
    os_type="$(uname -s)"

    local parsed
    parsed="$(python3 - "$manifest_path" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    doc = json.load(fh)
m = (doc.get("media") or {}).get("rockos") or {}
art = m.get("artifacts") or {}
def row(k):
    a = art.get(k) or {}
    return "|".join([
        str(a.get("file") or ""),
        str(a.get("url") or ""),
        str(a.get("fallback_url") or ""),
        str(a.get("sha256") or ""),
    ])
print("NAME|" + str(doc.get("name") or "SiFive HiFive Premier P550"))
print("REL|" + str(m.get("release") or "latest"))
print("BL|" + row("bootloader"))
print("BOOT|" + row("boot"))
print("ROOT|" + row("root"))
for note in (m.get("post_flash_notes") or []):
    print("NOTE|" + str(note))
PY
)"

    local board_name="" rel_tag=""
    local bl_file="" bl_url="" bl_fb="" bl_sha=""
    local boot_file="" boot_url="" boot_fb="" boot_sha=""
    local root_file="" root_url="" root_fb="" root_sha=""
    local -a post_notes=()
    local line tag rest
    while IFS= read -r line; do
        tag="${line%%|*}"
        rest="${line#*|}"
        case "$tag" in
            NAME) board_name="$rest" ;;
            REL)  rel_tag="$rest" ;;
            BL)   IFS='|' read -r bl_file bl_url bl_fb bl_sha <<< "$rest" ;;
            BOOT) IFS='|' read -r boot_file boot_url boot_fb boot_sha <<< "$rest" ;;
            ROOT) IFS='|' read -r root_file root_url root_fb root_sha <<< "$rest" ;;
            NOTE) post_notes+=("$rest") ;;
        esac
    done <<< "$parsed"

    [[ -n "$cli_sha256" ]] && root_sha="$(printf '%s' "$cli_sha256" | tr '[:upper:]' '[:lower:]')"

    local resolved_ssh_key=""
    if [[ -n "$cli_ssh_key" ]] && typeset -f _rvdk_resolve_ssh_pubkey >/dev/null 2>&1; then
        resolved_ssh_key="$(_rvdk_resolve_ssh_pubkey "$cli_ssh_key" "$REAL_HOME")"
    fi

    local fb_bin=""
    fb_bin="$(command -v fastboot || true)"
    local zstd_bin=""
    zstd_bin="$(command -v zstd || true)"
    local scope="eMMC boot+root fastboot"
    [[ "$nor_only" == "true" ]] && scope="SPI NOR bootloader stage only (--nor-only)"

    if [[ "$dry_run" == "true" ]]; then
        log_ok "[DRY-RUN] Preflight passed for sifive/p550 (rockos | fastboot | release=${rel_tag}, ${scope}, fastboot=${fb_bin:-missing}, zstd=${zstd_bin:-missing}${resolved_ssh_key:+, ssh_key=${resolved_ssh_key}}); zero downloads or USB writes performed."
        return 0
    fi

    if [[ "$nor_only" != "true" && -z "$fb_bin" ]]; then
        if [[ "$os_type" == "Darwin" ]]; then
            log_fatal "Missing 'fastboot' CLI required for P550 RockOS eMMC flashing. Run: brew install --cask android-platform-tools"
        else
            log_fatal "Missing 'fastboot' CLI required for P550 RockOS eMMC flashing. Run: sudo apt-get install fastboot"
        fi
    fi
    if [[ "$nor_only" != "true" && -z "$zstd_bin" ]]; then
        if [[ "$os_type" == "Darwin" ]]; then
            log_fatal "Missing 'zstd' required to decompress RockOS ext4 images. Run: brew install zstd"
        else
            log_fatal "Missing 'zstd' required to decompress RockOS ext4 images. Run: sudo apt-get install zstd"
        fi
    fi

    local cache_base=""
    if [[ -n "${RVDK_CACHE_DIR:-}" ]]; then
        cache_base="$RVDK_CACHE_DIR"
    elif [[ "$os_type" == "Darwin" ]]; then
        cache_base="${REAL_HOME}/Library/Caches/rvdk"
    elif [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        cache_base="/var/cache/rvdk"
    else
        cache_base="${XDG_CACHE_HOME:-${REAL_HOME}/.cache}/rvdk"
    fi

    local stage_dir="${image_dir:-${cache_base}/rockos-${rel_tag}}"
    mkdir -p "$stage_dir"

    _p550_download_verified "${stage_dir}/${bl_file}" "$bl_url" "$bl_fb" "$bl_sha" "$skip_sha256"
    if [[ "$nor_only" == "true" ]]; then
        log_ok "Staged verified RockOS SPI NOR bootloader: ${stage_dir}/${bl_file}"
        printf "\nIn U-Boot (115200 8N1 on 3rd FTDI UART port):\n"
        printf "  => fatload mmc 0:1 0x90000000 %s\n" "$bl_file"
        printf "  => es_burn write 0x90000000 flash\n"
        printf "  => reset\n"
        printf "  => env default -a -f; env save; reset\n"
        printf "  => run gpt_partition\n"
        printf "  => fastboot usb 0\n"
        return 0
    fi

    _p550_download_verified "${stage_dir}/${boot_file}" "$boot_url" "$boot_fb" "$boot_sha" "$skip_sha256"
    _p550_download_verified "${stage_dir}/${root_file}" "$root_url" "$root_fb" "$root_sha" "$skip_sha256"

    local boot_raw="${stage_dir}/${boot_file%.zst}"
    local root_raw="${stage_dir}/${root_file%.zst}"
    if [[ ! -f "$boot_raw" ]]; then
        log_info "Decompressing ${boot_file}..."
        zstd -d -f -k "${stage_dir}/${boot_file}" -o "$boot_raw"
    fi
    if [[ ! -f "$root_raw" ]]; then
        log_info "Decompressing ${root_file}..."
        zstd -d -f -k "${stage_dir}/${root_file}" -o "$root_raw"
    fi

    local root_to_flash="$root_raw"
    if [[ -n "$resolved_ssh_key" ]] && typeset -f _rvdk_seed_ext4_ssh_access >/dev/null 2>&1; then
        local debugfs_bin=""
        if [[ "$os_type" == "Darwin" ]] && typeset -f _rvdk_find_macos_e2fs_dir >/dev/null 2>&1; then
            local e2fs_dir=""
            e2fs_dir="$(_rvdk_find_macos_e2fs_dir || true)"
            [[ -n "$e2fs_dir" && -x "${e2fs_dir}/debugfs" ]] && debugfs_bin="${e2fs_dir}/debugfs"
        fi
        [[ -z "$debugfs_bin" ]] && debugfs_bin="$(command -v debugfs || echo /sbin/debugfs)"
        [[ -x "$debugfs_bin" ]] || log_fatal "e2fsprogs (debugfs) is required for --ssh-key pre-seeding."

        _P550_WORK_COPY="$(mktemp -d "${TMPDIR:-/tmp}/rvdk-p550-rockos-ssh.XXXXXX")"
        cp -p "$root_raw" "${_P550_WORK_COPY}/root.ext4"
        root_to_flash="${_P550_WORK_COPY}/root.ext4"
        _rvdk_seed_ext4_ssh_access "$debugfs_bin" "$root_to_flash" "$resolved_ssh_key" "$cli_ssh_user" \
            || log_warn "Offline --ssh-key pre-seeding on RockOS root.ext4 reported warnings."
    fi

    local fb_devs=""
    fb_devs="$(_p550_fb_devices "$fb_bin")"
    if [[ -z "$fb_devs" ]]; then
        log_fatal "No P550 fastboot USB device detected ('fastboot devices' returned empty). Run 'fastboot usb 0' in P550 U-Boot and connect the USB-A data cable to rear port #10 (upper)."
    fi
    log_info "Detected fastboot device: $(head -n1 <<< "$fb_devs")"

    if [[ "$skip_confirm" != "true" ]]; then
        printf "\033[1;33m[CONFIRM]\033[0m Flash RockOS (%s) boot + root to %s eMMC via fastboot? [y/N]: " "$rel_tag" "$board_name"
        local ans=""
        read -r ans || true
        case "$ans" in
            y|Y|yes|YES) ;;
            *) log_info "Flash aborted by operator."; return 0 ;;
        esac
    fi

    log_info "Flashing 'boot' partition ($(basename "$boot_raw"))..."
    _p550_run_fb "$fb_bin" flash boot "$boot_raw"
    log_ok "Flashed 'boot' partition"

    log_info "Flashing 'root' partition ($(basename "$root_to_flash"))..."
    _p550_run_fb "$fb_bin" flash root "$root_to_flash"
    log_ok "Flashed 'root' partition"

    log_ok "${board_name} RockOS (${rel_tag}) fastboot flash complete!"
    local n
    for n in ${post_notes[@]+"${post_notes[@]}"}; do
        printf '%s\n' "$n"
    done
}

main "$@"
