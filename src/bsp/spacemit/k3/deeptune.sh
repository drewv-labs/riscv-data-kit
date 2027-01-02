#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Layer 2: SpacemiT K3 (8x X100 RVA23) Silicon SoC DeepTune
# Path: riscv-data-kit/src/bsp/spacemit/k3/deeptune.sh
#
# Description:
#   Idempotent, reversible silicon-level deep-tuning shared across all SpacemiT
#   K3 8-core X100 (4-Wide OoO @ 2.4 GHz, RVA23 + 1024-bit RVV 1.0 + 60 TOPS
#   A100 AI engine) RISC-V boards (Milk-V Jupiter 2, Firefly AIBOX-K3):
#     • `data` tune (default):
#       Unloads & blacklists the IMG BXM-4-64-MC1 GPU (`pvrsrvkm`) and discrete
#       PCIe NPU (`hailo_pci`, `hailo1x_pci`) modules alongside Bluetooth
#       (`hci_uart`, `btbcm`, `btusb`, `btrtl`, `btintel`, `bluetooth`), ALSA
#       audio codecs, and (when the primary NIC is wired) onboard Realtek Wi-Fi 6
#       (`rtw89_8852be`, `rtw89_8852b`, `rtw89_pci`, `rtw89_core`).
#     • `ai` tune:
#       Suppresses unused Bluetooth/audio/wired-idle Wi-Fi noise while unblocking
#       and reloading IMG BXM-4-64-MC1 (`pvrsrvkm`) and discrete PCIe NPU drivers
#       (`hailo_pci`, `hailo1x_pci`) alongside the native 60 TOPS A100 / 1024-bit
#       RVV 1.0 compute path.
#     • `iot` tune:
#       Disables heavy GPU/NPU/HDMI modules (`pvrsrvkm`, `hailo_pci`,
#       `hailo1x_pci`, `radeon`, `spacemit_drm`, `snd_soc_hdmi_codec`),
#       preserves wireless/Bluetooth/I2C/SPI/UART/CAN-FD transports, and selects
#       `schedutil` cpufreq governor (`ondemand` -> `performance` fallback).
#     • 8-Hart X100 PLIC/AIA & RPS Interrupt Balancer
#       (`spacemit-k3-irq-affinity.service`):
#       Isolates GbE/10GbE NICs, xHCI USB 3.2, and UFS (`ufshcd`) interrupts off
#       `cpu0` (timer housekeeping) onto I/O harts (`cpu1..3`), leaving `cpu4..7`
#       clean for PostgreSQL `io_uring` workers (`data`) or RVV 1.0 / A100 AI
#       inference (`ai`).
# ==============================================================================
set -Eeuo pipefail

MODPROBE_SOC="/etc/modprobe.d/90-rvdk-spacemit-k3-deeptune.conf"
IRQ_SCRIPT="/usr/local/sbin/rvdk-spacemit-k3-irq-tune"
IRQ_UNIT="/etc/systemd/system/spacemit-k3-irq-affinity.service"
PERF_GOV_UNIT="/etc/systemd/system/spacemit-k3-cpufreq-performance.service"
IOT_GOV_UNIT="/etc/systemd/system/spacemit-k3-cpufreq-iot.service"

_SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    _SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
_REPO_ROOT=""
[[ -n "$_SCRIPT_DIR" ]] && _REPO_ROOT="$(cd "${_SCRIPT_DIR}/../../.." && pwd)"

# @RVDK_INLINE_LIBS: common kit progbar
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:SPACEMIT-K3-DEEPTUNE]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_skip()  { printf "\033[1;33m[SKIP]\033[0m %s\n" "$1"; }
        log_warn()  { printf "\033[1;33m[WARN]\033[0m %s\n" "$1"; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
        rvdk_atomic_write() {
            local _dst="$1" _mode="${2:-0644}" _own="${3:-}" _tmp
            mkdir -p "$(dirname "$_dst")"
            _tmp="$(mktemp "$(dirname "$_dst")/.$(basename "$_dst").rvdk.XXXXXX")"
            cat > "$_tmp"
            chmod "$_mode" "$_tmp"
            [[ -n "$_own" ]] && chown "$_own" "$_tmp"
            mv -f "$_tmp" "$_dst"
        }
        rvdk_sudo_preserve() {
            [[ $# -gt 0 ]] || return 1
            local -a _allow=(
                RVDK_ALLOW_CIDR
                RVDK_APT_DISTRO_DEFAULT
                RVDK_ARCH
                RVDK_BOARD
                RVDK_BOARD_QUIRKS
                RVDK_BOARD_TAG
                RVDK_BOOT_BACKUP_DIR
                RVDK_BRANCH
                RVDK_CACHE_DIR
                RVDK_DEEPTUNE_CHAIN
                RVDK_DEEPTUNE_ENV
                RVDK_DEEPTUNE_LAYERS
                RVDK_DT_MODEL
                RVDK_FLASH_FORCE_RAW
                RVDK_HOSTNAME
                RVDK_KEEP_VENDOR_MIRRORS
                RVDK_LOCALE
                RVDK_MAX_VALID_EPOCH
                RVDK_MIN_VALID_EPOCH
                RVDK_MMU
                RVDK_NO_APT_UPDATE
                RVDK_NO_PROGBAR
                RVDK_OS_ID
                RVDK_OS_VERSION_ID
                RVDK_P550_HDMI_STATE_FILE
                RVDK_PARENT_BADGE_SGR
                RVDK_PARENT_BAR_SGR
                RVDK_PARENT_LABEL
                RVDK_PARENT_PROGBAR
                RVDK_PARENT_STATE
                RVDK_PRIMARY_NIC
                RVDK_PROGBAR_SESSION
                RVDK_PROG_BASE
                RVDK_PROG_SPAN
                RVDK_REPROBE_MIRRORS
                RVDK_SECONDARY_NIC
                RVDK_SKIP_NET_GUARD
                RVDK_SOC
                RVDK_SOC_SLUG
                RVDK_SUB_STATE
                RVDK_TIMEZONE
                RVDK_TUNE
                RVDK_TUNE_MODE
            )
            local -a _present=()
            local _v _csv=""
            for _v in "${_allow[@]}"; do
                if [[ -n "${!_v+x}" ]]; then
                    _present+=("$_v")
                fi
            done
            local _rc=0
            if [[ ${#_present[@]} -eq 0 ]]; then
                sudo "$@" || _rc=$?
                return "$_rc"
            fi
            for _v in "${_present[@]}"; do
                _csv="${_csv:+${_csv},}${_v}"
            done
            local _probe_err="" _probe_rc=0
            _probe_err="$(sudo --preserve-env="$_csv" -n true 2>&1)" || _probe_rc=$?
            if [[ "$_probe_rc" -eq 0 ]]; then
                sudo --preserve-env="$_csv" "$@" || _rc=$?
                return "$_rc"
            fi
            if [[ "$_probe_err" =~ (not[[:space:]]+allowed|SETENV|preserve-env|unrecognized[[:space:]]+option|unknown[[:space:]]+option|illegal[[:space:]]+option|invalid[[:space:]]+option|unexpected[[:space:]]+argument) ]] \
                || sudo -n true >/dev/null 2>&1; then
                sudo "$@" || _rc=$?
                return "$_rc"
            fi
            if sudo -v; then
                if sudo --preserve-env="$_csv" -n true >/dev/null 2>&1; then
                    sudo --preserve-env="$_csv" "$@" || _rc=$?
                    return "$_rc"
                fi
                sudo "$@" || _rc=$?
                return "$_rc"
            fi
            return 1
        }
    fi
fi
if [[ -z "${_RVDK_KIT_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/kit.sh" ]]; then
        # shellcheck source=src/lib/kit.sh
        source "${_REPO_ROOT}/lib/kit.sh"
    fi
fi
if [[ -z "${_RVDK_PROGBAR_SH_LOADED:-}" ]]; then
    _PROGBAR_CANDIDATE="${RVDK_PROGBAR_LIB:-}"
    [[ -z "$_PROGBAR_CANDIDATE" && -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/progbar.sh" ]] && _PROGBAR_CANDIDATE="${_REPO_ROOT}/lib/progbar.sh"
    if [[ -n "$_PROGBAR_CANDIDATE" && -f "$_PROGBAR_CANDIDATE" ]]; then
        # shellcheck disable=SC1090
        source "$_PROGBAR_CANDIDATE"
    else
        rvdk_prog_init() { :; }
        rvdk_prog()      { :; }
    fi
fi

rvdk_log_init "RVDK:SPACEMIT-K3-DEEPTUNE"

ACTION="apply"
TUNE_REQUEST="${RVDK_TUNE:-}"
FORCE_SOC="false"
ORIG_ARGS=("$@")

while [[ $# -gt 0 ]]; do
    case "$1" in
        -t|--tune)
            [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires an argument: data | ai | iot"
            TUNE_REQUEST="$2"
            shift 2
            ;;
        --tune=*)
            TUNE_REQUEST="${1#*=}"
            shift
            ;;
        data|ai|ml|edge-ai|edge-ml|iot|edge-iot|sensor|mcu)
            TUNE_REQUEST="$1"
            shift
            ;;
        status|--status)
            ACTION="status"
            shift
            ;;
        --force)
            FORCE_SOC="true"
            shift
            ;;
        --no-apt-update|--skip-apt-update)
            export RVDK_NO_APT_UPDATE="1"
            shift
            ;;
        --noprogbar|--no-progbar)
            export RVDK_NO_PROGBAR="1"
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: sudo rvdk deeptune [--tune <data|ai|iot>] [status] [--force] [--noprogbar]
Layer 2 SoC script: bsp/spacemit/k3/deeptune.sh
EOF
            exit 0
            ;;
        *)
            log_fatal "Unknown argument: $1 (try --help)"
            ;;
    esac
done

if [[ -n "$TUNE_REQUEST" ]]; then
    _tune_pre="$(tr '[:upper:]' '[:lower:]' <<< "$TUNE_REQUEST")"
    case "$_tune_pre" in
        ai|ml|edge-ai|edge-ml|iot|edge-iot|sensor|mcu|data) ;;
        *) log_fatal "Invalid --tune '${_tune_pre}' (expected: data | ai | iot)" ;;
    esac
fi

_k3_validate_nic() {
    local nic="${1:-}"
    local label="${2:-PRIMARY_NIC}"
    local nic_re='^[a-zA-Z0-9._-]{1,15}$'
    if [[ ! "$nic" =~ $nic_re || "$nic" == "." || "$nic" == ".." ]]; then
        log_fatal "Invalid ${label} '${nic}' (expected Linux interface name matching ^[a-zA-Z0-9._-]{1,15}$)."
    fi
}

_k3_backup_file() {
    local src_path="${1:-}"
    local category="${2:-deeptune}"
    if typeset -f rvdk_backup_file >/dev/null 2>&1; then
        rvdk_backup_file "$src_path" "$category"
        return $?
    fi
    [[ "$src_path" == /* && -f "$src_path" && ! -L "$src_path" ]] || return 1
    [[ "$src_path" != *$'\n'* && "$src_path" != *$'\r'* && "$src_path" != *".."* ]] || return 1
    [[ "$category" =~ ^[a-z0-9_-]+$ ]] || return 1

    local backup_root="${RVDK_BACKUP_ROOT:-${RVDK_STATE_DIR:-/var/lib/rvdk}/backups}"
    local encoded="${src_path#/}"
    while [[ "$encoded" == /* ]]; do
        encoded="${encoded#/}"
    done
    encoded="${encoded//\//__}"
    local cat_dir="${backup_root}/${category}"
    local orig_path="${cat_dir}/${encoded}.orig"
    local sidecar_path="${cat_dir}/${encoded}.path"

    if [[ -L "$backup_root" || -L "$cat_dir" ]]; then
        log_fatal "Refusing symlink backup directory: ${cat_dir}"
    fi
    install -d -m 0755 "$cat_dir"
    if [[ ! -f "$orig_path" && ! -L "$orig_path" ]]; then
        cp -a "$src_path" "$orig_path"
    fi
    if [[ ! -f "$sidecar_path" && ! -L "$sidecar_path" ]]; then
        printf '%s\n' "$src_path" | rvdk_atomic_write "$sidecar_path" 0644
    fi
}

if [[ "$ACTION" != "status" ]]; then
    [[ -n "${RVDK_PRIMARY_NIC:-}" ]] && _k3_validate_nic "$RVDK_PRIMARY_NIC" "RVDK_PRIMARY_NIC"
    [[ -n "${RVDK_SECONDARY_NIC:-}" ]] && _k3_validate_nic "$RVDK_SECONDARY_NIC" "RVDK_SECONDARY_NIC"
    [[ -n "${SECONDARY_NIC:-}" ]] && _k3_validate_nic "$SECONDARY_NIC" "SECONDARY_NIC"
    if [[ -n "${SECONDARY_NIC:-}" && -z "${RVDK_SECONDARY_NIC:-}" ]]; then
        export RVDK_SECONDARY_NIC="$SECONDARY_NIC"
    fi
fi

if [[ "$ACTION" != "status" && "${EUID:-$(id -u)}" -ne 0 ]]; then
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]] && command -v sudo >/dev/null 2>&1; then
        _sudo_rc=0
        rvdk_sudo_preserve bash "${BASH_SOURCE[0]}" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"} || _sudo_rc=$?
        exit "$_sudo_rc"
    else
        log_fatal "Root privileges required. Pipe into 'sudo bash' or run via 'sudo rvdk deeptune'."
    fi
fi

typeset -f rvdk_kit_resolve >/dev/null 2>&1 && rvdk_kit_resolve

DT_MODEL="${RVDK_DT_MODEL:-Unknown}"
if [[ "$DT_MODEL" == "Unknown" && -r /proc/device-tree/model ]]; then
    DT_MODEL="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo "Unknown")"
fi
DT_MODEL_LC="$(tr '[:upper:]' '[:lower:]' <<< "$DT_MODEL")"

if [[ "$FORCE_SOC" != "true" && "${RVDK_SOC:-}" != "spacemit/k3" ]]; then
    case "$DT_MODEL_LC" in
        *"jupiter 2"*|*"jupiter2"*|*"jupiter-2"*|*"aibox-k3"*|*"firefly"*"k3"*|*"spacemit k3"*|*"spacemit-k3"*|*"k3-pico"*|*"k3 pico"*) ;;
        *) log_fatal "Target '${DT_MODEL}' is not a SpacemiT K3 SoC (pass --force to override)." ;;
    esac
fi

print_status() {
    local gpu_mod="unloaded"
    awk '$1 == "pvrsrvkm" { found=1 } END { exit !found }' /proc/modules 2>/dev/null && gpu_mod="loaded (pvrsrvkm)"
    if grep -qs '^blacklist pvrsrvkm$' "$MODPROBE_SOC" 2>/dev/null; then
        gpu_mod+=" [boot: blacklisted]"
    else
        gpu_mod+=" [boot: enabled]"
    fi

    local npu_mod="unloaded"
    awk '$1 == "hailo_pci" || $1 == "hailo1x_pci" { found=1 } END { exit !found }' /proc/modules 2>/dev/null && npu_mod="loaded (hailo_pci)"
    if grep -qsE '^blacklist hailo1?x?_pci$' "$MODPROBE_SOC" 2>/dev/null; then
        npu_mod+=" [boot: blacklisted]"
    else
        npu_mod+=" [boot: enabled]"
    fi

    local wifi_mod="unloaded"
    awk '$1 == "rtw89_8852be" || $1 == "rtw89_pci" { found=1 } END { exit !found }' /proc/modules 2>/dev/null && wifi_mod="loaded (rtw89_8852be)"
    if grep -qs '^blacklist rtw89_8852be$' "$MODPROBE_SOC" 2>/dev/null; then
        wifi_mod+=" [boot: blacklisted]"
    fi

    local irq_svc="inactive"
    if command -v systemctl >/dev/null 2>&1 && systemctl is-enabled --quiet spacemit-k3-irq-affinity.service 2>/dev/null; then
        irq_svc="enabled"
    fi

    local cpufreq_gov="firmware-fixed"
    if [[ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]]; then
        cpufreq_gov="$(tr -d '[:space:]' < /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "unknown")"
    fi

    log_info "Layer 2 SoC (spacemit/k3):"
    printf "  • IMG BXM-4-64 GPU  : %s\n" "$gpu_mod"
    printf "  • PCIe Hailo AI NPU : %s\n" "$npu_mod"
    printf "  • RTL8852BE Wi-Fi 6 : %s\n" "$wifi_mod"
    printf "  • CPUFreq Governor  : %s\n" "$cpufreq_gov"
    printf "  • 8-Hart X100 IRQs  : %s (%s)\n" "$irq_svc" "$IRQ_UNIT"
}

if [[ "$ACTION" == "status" ]]; then
    print_status
    exit 0
fi

if [[ -z "$TUNE_REQUEST" && -r /etc/rvdk/deeptune.env ]]; then
    if typeset -f rvdk_kv_load >/dev/null 2>&1; then
        RVDK_TUNE=""
        rvdk_kv_load /etc/rvdk/deeptune.env RVDK_TUNE
        TUNE_REQUEST="$RVDK_TUNE"
    else
        TUNE_REQUEST="$(awk -F= '/^RVDK_TUNE=/ {gsub(/["'\''[:space:]]/, "", $2); print $2; exit}' /etc/rvdk/deeptune.env 2>/dev/null || true)"
    fi
fi
TUNE_REQUEST="$(tr '[:upper:]' '[:lower:]' <<< "${TUNE_REQUEST:-data}")"

case "$TUNE_REQUEST" in
    ai|ml|edge-ai|edge-ml)   TUNE_MODE="ai";   TUNE_LABEL="ai" ;;
    iot|edge-iot|sensor|mcu) TUNE_MODE="iot";  TUNE_LABEL="iot" ;;
    data)                    TUNE_MODE="data"; TUNE_LABEL="data" ;;
    *)                       log_fatal "Invalid --tune '${TUNE_REQUEST}' (expected: data | ai | iot)" ;;
esac

_k3_select_iot_governor() {
    local avail_file="" cand_gov="" avail_list=""
    for avail_file in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_available_governors; do
        [[ -r "$avail_file" ]] || continue
        avail_list="$(cat "$avail_file" 2>/dev/null || true)"
        for cand_gov in schedutil ondemand performance; do
            if [[ " ${avail_list} " == *" ${cand_gov} "* ]]; then
                printf '%s\n' "$cand_gov"
                return 0
            fi
        done
    done
    printf 'schedutil\n'
}

_k3_apply_governor_live() {
    local target_gov="$1"
    local changed="false" g cur_g
    for g in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor; do
        [[ -w "$g" ]] || continue
        cur_g="$(tr -d '[:space:]' < "$g" 2>/dev/null || true)"
        if [[ "$cur_g" != "$target_gov" ]]; then
            if printf '%s\n' "$target_gov" > "$g" 2>/dev/null; then
                changed="true"
            fi
        fi
    done
    [[ "$changed" == "true" ]]
}

if [[ "${RVDK_OS_ID:-}" == "openwrt" || -f /etc/openwrt_release ]] || ! command -v systemctl >/dev/null 2>&1; then
    if [[ "$TUNE_MODE" == "iot" ]]; then
        IOT_GOV="$(_k3_select_iot_governor)"
        _k3_apply_governor_live "$IOT_GOV" || true
        log_ok "Applied SpacemiT K3 IoT cpufreq governor (${IOT_GOV}) on non-systemd rootfs"
    fi
    log_skip "Non-systemd rootfs (${RVDK_OS_ID:-procd}); skipping systemd SpacemiT K3 DeepTune units"
    exit 0
fi

PRIMARY_NIC="${RVDK_PRIMARY_NIC:-}"
if [[ -z "$PRIMARY_NIC" ]] && command -v ip >/dev/null 2>&1; then
    PRIMARY_NIC="$(ip -o -4 route show to default 2>/dev/null | awk '{print $5; exit}' || true)"
fi
[[ -z "$PRIMARY_NIC" ]] && PRIMARY_NIC="end0"
_k3_validate_nic "$PRIMARY_NIC" "PRIMARY_NIC"

SECONDARY_NIC="${RVDK_SECONDARY_NIC:-${SECONDARY_NIC:-}}"
if [[ -n "$SECONDARY_NIC" ]]; then
    _k3_validate_nic "$SECONDARY_NIC" "SECONDARY_NIC"
fi

PRIMARY_IS_WIFI="false"
if [[ "$PRIMARY_NIC" == wl* || -d "/sys/class/net/${PRIMARY_NIC}/wireless" ]]; then
    PRIMARY_IS_WIFI="true"
    log_warn "Primary NIC '${PRIMARY_NIC}' is wireless; keeping rtw89 Wi-Fi 6 drivers active to protect SSH"
fi

rvdk_prog_init "SpacemiT K3 DeepTune (--tune ${TUNE_LABEL}): converging accelerators & 8-hart X100 IRQs..."
log_info "Converging SpacemiT K3 Silicon DeepTune (--tune ${TUNE_LABEL} | NIC=${PRIMARY_NIC})..."

# ==============================================================================
# 1. WIRELESS / BLUETOOTH / AUDIO SUPPRESSION & REVERSIBLE GPU/NPU POLICY
# ==============================================================================
rvdk_prog 35 "SpacemiT K3 DeepTune: converging wireless, audio & GPU/NPU modules (--tune ${TUNE_LABEL})..."

_K3_WAS_WIFI_BLACKLISTED="false"
if grep -Eq '^blacklist rtw89_8852be$' "$MODPROBE_SOC" 2>/dev/null; then
    _K3_WAS_WIFI_BLACKLISTED="true"
fi

SOC_HDMI_AUDIO_MODS=(
    snd_soc_hdmi_codec
    snd_soc_simple_card
    snd_soc_simple_card_utils
    snd_soc_audio_graph_card
)

SOC_BT_MODS=(
    hci_uart
    btbcm
    btusb
    btrtl
    btintel
    bluetooth
)

SOC_WIFI_MODS=(
    rtw89_8852be
    rtw89_8852b
    rtw89_pci
    rtw89_core
)

if [[ "$TUNE_MODE" == "iot" ]]; then
    TARGET_MODS=(
        pvrsrvkm
        hailo_pci
        hailo1x_pci
        radeon
        spacemit_drm
        "${SOC_HDMI_AUDIO_MODS[@]}"
    )
else
    SOC_BASE_BLACKLIST=("${SOC_BT_MODS[@]}" "${SOC_HDMI_AUDIO_MODS[@]}")
    if [[ "$PRIMARY_IS_WIFI" == "false" ]]; then
        SOC_BASE_BLACKLIST=("${SOC_WIFI_MODS[@]}" "${SOC_BASE_BLACKLIST[@]}")
    fi
    TARGET_MODS=("${SOC_BASE_BLACKLIST[@]}")
    if [[ "$TUNE_MODE" == "data" ]]; then
        TARGET_MODS=(pvrsrvkm hailo_pci hailo1x_pci radeon "${TARGET_MODS[@]}")
    fi
fi

mkdir -p /etc/modprobe.d
if [[ "$TUNE_MODE" == "iot" ]]; then
    MODPROBE_DESC="GPU/NPU/HDMI/ALSA (preserving Wi-Fi 6/BT/I2C/SPI/UART/CAN-FD)"
else
    MODPROBE_DESC="Bluetooth/ALSA"
    [[ "$PRIMARY_IS_WIFI" == "false" ]] && MODPROBE_DESC+="/RTL8852BE-WiFi6"
    [[ "$TUNE_MODE" == "data" ]] && MODPROBE_DESC+=" and IMG BXM-4-64 GPU / Hailo PCIe NPU"
fi
WANT_MODPROBE="# Managed by RVDK (bsp/spacemit/k3/deeptune.sh | tune=${TUNE_LABEL})
# Suppresses SpacemiT K3 $(printf '%s' "$MODPROBE_DESC") modules."
for m in "${TARGET_MODS[@]}"; do
    WANT_MODPROBE+=$'\n'"blacklist ${m}"
done

if ! printf "%s\n" "$WANT_MODPROBE" | cmp -s - "$MODPROBE_SOC" 2>/dev/null; then
    printf "%s\n" "$WANT_MODPROBE" | rvdk_atomic_write "$MODPROBE_SOC" 0644
    log_ok "Updated SpacemiT K3 kernel module policy (--tune ${TUNE_LABEL}) in ${MODPROBE_SOC}"
else
    log_skip "SpacemiT K3 kernel module policy (${MODPROBE_SOC}) already converged for '${TUNE_LABEL}'"
fi

UNLOADED_MODS=()
for m in "${TARGET_MODS[@]}"; do
    if awk -v mod="$m" '$1 == mod { found=1 } END { exit !found }' /proc/modules 2>/dev/null; then
        if modprobe -r "$m" 2>/dev/null || rmmod "$m" 2>/dev/null; then
            UNLOADED_MODS+=("$m")
        fi
    fi
done
[[ ${#UNLOADED_MODS[@]} -gt 0 ]] && log_ok "Unloaded live SpacemiT K3 kernel modules: ${UNLOADED_MODS[*]}"

if [[ "$TUNE_MODE" == "ai" ]]; then
    for ai_mod in pvrsrvkm hailo_pci hailo1x_pci; do
        if ! awk -v mod="$ai_mod" '$1 == mod { found=1 } END { exit !found }' /proc/modules 2>/dev/null; then
            if modinfo "$ai_mod" >/dev/null 2>&1 && modprobe "$ai_mod" 2>/dev/null; then
                log_ok "Loaded accelerator module (${ai_mod}) live for '${TUNE_LABEL}' tune"
            fi
        else
            log_skip "Accelerator module (${ai_mod}) already loaded for '${TUNE_LABEL}' tune"
        fi
    done
elif [[ "$TUNE_MODE" == "iot" && "$_K3_WAS_WIFI_BLACKLISTED" == "true" ]]; then
    for wifi_mod in rtw89_core rtw89_pci rtw89_8852b rtw89_8852be; do
        if ! awk -v mod="$wifi_mod" '$1 == mod { found=1 } END { exit !found }' /proc/modules 2>/dev/null; then
            if modinfo "$wifi_mod" >/dev/null 2>&1 && modprobe "$wifi_mod" 2>/dev/null; then
                log_ok "Reloaded Wi-Fi 6 module (${wifi_mod}) live for '${TUNE_LABEL}' tune"
            fi
        fi
    done
fi

# ==============================================================================
# 1b. SPACEMIT K3 CPUFREQ GOVERNOR POLICY (`iot`: schedutil -> ondemand -> performance)
# ==============================================================================
if [[ "$TUNE_MODE" == "iot" ]]; then
    rvdk_prog 55 "SpacemiT K3 DeepTune: configuring low-power cpufreq governor..."
    IOT_GOV="$(_k3_select_iot_governor)"
    GOV_CHANGED="false"
    if [[ -f /etc/default/cpufrequtils && ! -L /etc/default/cpufrequtils ]] && ! grep -Eq "^GOVERNOR=\"?${IOT_GOV}\"?\$" /etc/default/cpufrequtils 2>/dev/null; then
        _k3_backup_file /etc/default/cpufrequtils deeptune
        if grep -Eq '^GOVERNOR=' /etc/default/cpufrequtils 2>/dev/null; then
            sed "s/^GOVERNOR=.*/GOVERNOR=\"${IOT_GOV}\"/" /etc/default/cpufrequtils | rvdk_atomic_write /etc/default/cpufrequtils 0644
        else
            {
                cat /etc/default/cpufrequtils
                printf '\nGOVERNOR="%s"\n' "$IOT_GOV"
            } | rvdk_atomic_write /etc/default/cpufrequtils 0644
        fi
        GOV_CHANGED="true"
    fi

    if _k3_apply_governor_live "$IOT_GOV"; then
        GOV_CHANGED="true"
    fi

    if systemctl is-enabled --quiet spacemit-k3-cpufreq-performance.service 2>/dev/null; then
        systemctl disable --now spacemit-k3-cpufreq-performance.service >/dev/null 2>&1 || true
        GOV_CHANGED="true"
    fi

    WANT_IOT_GOV_UNIT="[Unit]
Description=RVDK SpacemiT K3 IoT CPUFreq Governor (schedutil -> ondemand -> performance)
After=multi-user.target power-profiles-daemon.service ondemand.service cpufrequtils.service spacemit-k3-cpufreq-performance.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for c in /sys/devices/system/cpu/cpu[0-9]*/cpufreq; do [ -d \"\$c\" ] || continue; avail=\$(cat \"\$c/scaling_available_governors\" 2>/dev/null || true); for gov in schedutil ondemand performance; do case \" \$avail \" in *\" \$gov \"*) echo \"\$gov\" > \"\$c/scaling_governor\" 2>/dev/null || true; break ;; esac; done; done'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target"
    if ! printf '%s\n' "$WANT_IOT_GOV_UNIT" | cmp -s - "$IOT_GOV_UNIT" 2>/dev/null; then
        printf '%s\n' "$WANT_IOT_GOV_UNIT" | rvdk_atomic_write "$IOT_GOV_UNIT" 0644
        systemctl daemon-reload
        systemctl enable --now spacemit-k3-cpufreq-iot.service >/dev/null 2>&1 || true
        GOV_CHANGED="true"
    elif ! systemctl is-enabled --quiet spacemit-k3-cpufreq-iot.service 2>/dev/null; then
        systemctl enable --now spacemit-k3-cpufreq-iot.service >/dev/null 2>&1 || true
        GOV_CHANGED="true"
    fi

    if [[ "$GOV_CHANGED" == "true" ]]; then
        log_ok "Configured SpacemiT K3 cpufreq governor -> '${IOT_GOV}' (--tune iot)"
    else
        log_skip "SpacemiT K3 cpufreq governor already converged ('${IOT_GOV}')"
    fi
elif [[ -f "$IOT_GOV_UNIT" ]]; then
    systemctl disable --now spacemit-k3-cpufreq-iot.service >/dev/null 2>&1 || true
    rm -f "$IOT_GOV_UNIT"
    systemctl daemon-reload >/dev/null 2>&1 || true
    if [[ -f "$PERF_GOV_UNIT" ]]; then
        systemctl enable --now spacemit-k3-cpufreq-performance.service >/dev/null 2>&1 || true
    fi
    if [[ -f /etc/default/cpufrequtils && ! -L /etc/default/cpufrequtils ]] && ! grep -Eq '^GOVERNOR="?performance"?$' /etc/default/cpufrequtils 2>/dev/null; then
        _k3_backup_file /etc/default/cpufrequtils deeptune
        sed 's/^GOVERNOR=.*/GOVERNOR="performance"/' /etc/default/cpufrequtils | rvdk_atomic_write /etc/default/cpufrequtils 0644
    fi
    _k3_apply_governor_live "performance" || true
    log_ok "Restored SpacemiT K3 cpufreq performance governor (--tune ${TUNE_LABEL})"
fi

# ==============================================================================
# 2. 8-HART SPACEMIT X100 PLIC/AIA & RPS INTERRUPT BALANCER
# ==============================================================================
rvdk_prog 80 "SpacemiT K3 DeepTune: pinning I/O IRQs (cpu1..3) & isolating compute harts (cpu4..7)..."

SECONDARY_NIC_CANDIDATES=()
for _sec_nic in ${SECONDARY_NIC:+"$SECONDARY_NIC"} end1 eth1 enp1s0 enP1p1s0; do
    [[ "$_sec_nic" == "$PRIMARY_NIC" ]] && continue
    _dup_sec="false"
    for _existing_sec in ${SECONDARY_NIC_CANDIDATES[@]+"${SECONDARY_NIC_CANDIDATES[@]}"}; do
        if [[ "$_existing_sec" == "$_sec_nic" ]]; then
            _dup_sec="true"
            break
        fi
    done
    [[ "$_dup_sec" == "false" ]] && SECONDARY_NIC_CANDIDATES+=("$_sec_nic")
done
SECONDARY_NIC_PATTERN="$(IFS='|'; printf '%s' "${SECONDARY_NIC_CANDIDATES[*]}")"

printf -v _q_primary_nic '%q' "$PRIMARY_NIC"
printf -v _q_secondary_pat '%q' "$SECONDARY_NIC_PATTERN"
_k3_irq_header="$(cat <<'EOF'
#!/usr/bin/env bash
# Managed by RVDK (bsp/spacemit/k3/deeptune.sh)
# SpacemiT K3 8-hart X100 (8MB shared L2) IRQ & RPS affinity layout:
#   • cpu0      : Timer & kernel housekeeping
#   • cpu1..3   : Primary NIC (cpu1), secondary/10GbE NIC (cpu2), xHCI USB3 + UFS (cpu3) + RPS (0x0e)
#   • cpu4..7   : Isolated compute/PostgreSQL io_uring/RVV 1.0/A100 harts
set -Eeuo pipefail
EOF
)"
_k3_irq_body="$(cat <<'EOF'

pin_irq() {
    local pattern="$1"
    local cpu_list="$2"
    local irq
    while IFS= read -r irq; do
        [[ -n "$irq" && -w "/proc/irq/${irq}/smp_affinity_list" ]] || continue
        printf "%s" "$cpu_list" > "/proc/irq/${irq}/smp_affinity_list" 2>/dev/null || true
    done < <(awk -v pat="$pattern" '$0 ~ pat { sub(/:/, "", $1); print $1 }' /proc/interrupts 2>/dev/null)
}

pin_irq "$PRIMARY_NIC" "1"
if [[ -n "${SECONDARY_NIC_PATTERN:-}" ]]; then
    pin_irq "$SECONDARY_NIC_PATTERN" "2"
fi
pin_irq "xhci-hcd|ufshcd" "3"

for nic_dir in /sys/class/net/end* /sys/class/net/eth* /sys/class/net/enp* /sys/class/net/enP*; do
    [[ -d "$nic_dir" ]] || continue
    for rps_f in "${nic_dir}"/queues/rx-*/rps_cpus; do
        [[ -w "$rps_f" ]] && printf "0e" > "$rps_f" 2>/dev/null || true
    done
done
EOF
)"
WANT_IRQ_SCRIPT="${_k3_irq_header}"$'\n'"PRIMARY_NIC=${_q_primary_nic}"$'\n'"SECONDARY_NIC_PATTERN=${_q_secondary_pat}"$'\n'"${_k3_irq_body}"

WANT_IRQ_UNIT="[Unit]
Description=RVDK SpacemiT K3 8-Hart X100 Interrupt & RPS Affinity (${PRIMARY_NIC} + xHCI + UFS)
After=network-online.target multi-user.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${IRQ_SCRIPT}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target"

install -d -m 0755 /usr/local/sbin
IRQ_CHANGED="false"
if ! printf '%s\n' "$WANT_IRQ_SCRIPT" | cmp -s - "$IRQ_SCRIPT" 2>/dev/null; then
    printf '%s\n' "$WANT_IRQ_SCRIPT" | rvdk_atomic_write "$IRQ_SCRIPT" 0755
    IRQ_CHANGED="true"
fi
if ! printf "%s\n" "$WANT_IRQ_UNIT" | cmp -s - "$IRQ_UNIT" 2>/dev/null; then
    printf "%s\n" "$WANT_IRQ_UNIT" | rvdk_atomic_write "$IRQ_UNIT" 0644
    systemctl daemon-reload
    systemctl enable spacemit-k3-irq-affinity.service >/dev/null
    IRQ_CHANGED="true"
fi
[[ -f "$IRQ_SCRIPT" && ! -L "$IRQ_SCRIPT" ]] || log_fatal "Refusing non-regular or symlink IRQ helper: ${IRQ_SCRIPT}"
"$IRQ_SCRIPT"
if [[ "$IRQ_CHANGED" == "true" ]]; then
    log_ok "Pinned SpacemiT K3 IRQ/RPS affinity (${PRIMARY_NIC}->CPU1, NIC2->CPU2, xHCI/UFS->CPU3; CPU4..7 isolated)"
else
    log_skip "SpacemiT K3 8-hart X100 IRQ/RPS affinity balancer already converged"
fi

rvdk_prog 100 "SpacemiT K3 Silicon DeepTune (--tune ${TUNE_LABEL}) complete"
