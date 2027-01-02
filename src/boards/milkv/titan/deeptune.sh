#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Layer 3: Milk-V Titan (UR-DP1000) Board DeepTune
# Path: riscv-data-kit/src/boards/milkv/titan/deeptune.sh
#
# Description:
#   Board-specific DeepTune layer for the Milk-V Titan (UltraRISC UR-DP1000):
#     • Purges vendor desktop/CAD/astronomy showcase packages shipped manually
#       in upstream Milk-V Titan Ubuntu images (stellarium, kicad, opencascade,
#       wxgtk) + orphaned dependencies.
#     • Under `--tune data` when no discrete PCIe GPU or Wi-Fi adapter is seated
#       (Titan has no onboard HDMI/display or wireless silicon), purges unused
#       `linux-firmware` (~702 MiB) and blacklists idle `drm`; automatically
#       preserves/restores `drm` under `--tune ai` or when a discrete GPU/Wi-Fi
#       device is present.
#     • Configures UR-DP1000 dual-cluster NVMe queue affinity (`scheduler=none`,
#       `rq_affinity=2`, `read_ahead_kb=256`, `add_random=0`).
#     • Configures onboard 1GbE `st_gmac` hardware rings (1024/1024), interrupt
#       coalescing (`rx-usecs=31` / `tx-usecs=128`), and PLIC IRQ isolation off
#       CPU 0 (NVMe PCI-MSI target) onto CPU 7 (Cluster 1) + RPS `fe`.
# ==============================================================================
set -Eeuo pipefail

export DEBIAN_FRONTEND=noninteractive
APT_FLAGS=(-y -o DPkg::Lock::Timeout=120 -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

_SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    _SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
elif [[ -d "/usr/local/share/rvdk/engine/src/boards/milkv/titan" ]]; then
    _SCRIPT_DIR="/usr/local/share/rvdk/engine/src/boards/milkv/titan"
fi
_REPO_ROOT=""
[[ -n "$_SCRIPT_DIR" ]] && _REPO_ROOT="$(cd "${_SCRIPT_DIR}/../../.." && pwd)"

# @RVDK_INLINE_LIBS: common apt progbar
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:TITAN-DEEPTUNE]\033[0m %s\n" "$1"; }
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
if [[ -z "${_RVDK_APT_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/apt.sh" ]]; then
        # shellcheck source=src/lib/apt.sh
        source "${_REPO_ROOT}/lib/apt.sh"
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

rvdk_log_init "RVDK:TITAN-DEEPTUNE"

ACTION="apply"
TUNE_REQUEST="${RVDK_TUNE:-}"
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
Usage: sudo rvdk deeptune [--tune <data|ai|iot>] [status] [--noprogbar]
Layer 3 Board script: boards/milkv/titan/deeptune.sh
EOF
            exit 0
            ;;
        *)
            log_fatal "Unknown argument: $1 (try --help)"
            ;;
    esac
done

_titan_has_discrete_gpu_or_wifi() {
    if command -v lspci >/dev/null 2>&1; then
        # 0300=VGA, 0302=3D controller, 0280=Network/Wi-Fi controller
        if grep -qE '\[(0300|0302|0280)\]' < <(lspci -nn 2>/dev/null || true); then
            return 0
        fi
    fi
    return 1
}

_titan_pkg_installed() {
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == "install ok installed" ]]
}

NVME_UDEV_RULE="/etc/udev/rules.d/60-rvdk-titan-nvme.rules"
MODPROBE_TITAN="/etc/modprobe.d/90-rvdk-titan-deeptune.conf"
NET_TUNE_BIN="/usr/local/sbin/rvdk-titan-net-tune.sh"
NET_TUNE_UNIT="/etc/systemd/system/rvdk-titan-net-tune.service"

if [[ "$ACTION" == "status" ]]; then
    log_info "Layer 3 Board (milkv/titan):"
    _nvme_state="unconfigured"
    [[ -f "$NVME_UDEV_RULE" ]] && _nvme_state="configured (${NVME_UDEV_RULE})"
    _net_state="unconfigured"
    if systemctl is-enabled --quiet rvdk-titan-net-tune.service 2>/dev/null; then
        _net_state="enabled (rvdk-titan-net-tune.service)"
    fi
    _fw_state="absent (reclaimed)"
    if _titan_pkg_installed linux-firmware; then
        _fw_state="installed"
    fi
    printf "  • Titan NVMe Queue  : %s\n" "$_nvme_state"
    printf "  • Titan st_gmac IRQ : %s\n" "$_net_state"
    printf "  • linux-firmware    : %s\n" "$_fw_state"
    exit 0
fi

if [[ -n "$TUNE_REQUEST" ]]; then
    _tune_pre="$(tr '[:upper:]' '[:lower:]' <<< "$TUNE_REQUEST")"
    case "$_tune_pre" in
        ai|ml|edge-ai|edge-ml|iot|edge-iot|sensor|mcu|data) ;;
        *) log_fatal "Invalid --tune '${_tune_pre}' (expected: data | ai | iot)" ;;
    esac
fi

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]] && command -v sudo >/dev/null 2>&1; then
        _sudo_rc=0
        rvdk_sudo_preserve bash "${BASH_SOURCE[0]}" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"} || _sudo_rc=$?
        exit "$_sudo_rc"
    else
        log_fatal "Root privileges required. Run via 'sudo rvdk deeptune'."
    fi
fi

PREV_TUNE_RAW=""
if [[ -r /etc/rvdk/deeptune.env ]]; then
    if typeset -f rvdk_kv_load >/dev/null 2>&1; then
        RVDK_TUNE=""
        rvdk_kv_load /etc/rvdk/deeptune.env RVDK_TUNE || true
        PREV_TUNE_RAW="${RVDK_TUNE:-}"
    else
        PREV_TUNE_RAW="$(awk -F= '/^RVDK_TUNE=/ {gsub(/["'\''[:space:]]/, "", $2); print $2; exit}' /etc/rvdk/deeptune.env 2>/dev/null || true)"
    fi
fi
[[ -z "$TUNE_REQUEST" ]] && TUNE_REQUEST="$PREV_TUNE_RAW"
TUNE_REQUEST="$(tr '[:upper:]' '[:lower:]' <<< "${TUNE_REQUEST:-data}")"

case "$TUNE_REQUEST" in
    ai|ml|edge-ai|edge-ml)   TUNE_MODE="ai";   TUNE_LABEL="ai" ;;
    iot|edge-iot|sensor|mcu) TUNE_MODE="iot";  TUNE_LABEL="iot" ;;
    data)                    TUNE_MODE="data"; TUNE_LABEL="data" ;;
    *)                       log_fatal "Invalid --tune '${TUNE_REQUEST}' (expected: data | ai | iot)" ;;
esac

rvdk_prog_init "Titan Board DeepTune (--tune ${TUNE_LABEL}): inspecting vendor bloat & IRQ topology..."
log_info "Converging Milk-V Titan (UR-DP1000) Board DeepTune (--tune ${TUNE_LABEL})..."

# ==============================================================================
# 1. PURGE MILK-V TITAN VENDOR SHOWCASE BLOAT (+ UNUSED FIRMWARE ON DATA-ONLY)
# ==============================================================================
rvdk_prog 25 "Titan Board DeepTune: purging vendor desktop/CAD showcase bloat..."
TITAN_SHOWCASE_PKGS=(
    stellarium
    stellarium-data
    kicad
    kicad-symbols
    kicad-footprints
    kicad-templates
    occt-misc
    python3-wxgtk4.0
)

HAS_DISCRETE_GPU_WIFI="false"
if _titan_has_discrete_gpu_or_wifi; then
    HAS_DISCRETE_GPU_WIFI="true"
fi

if [[ "$TUNE_MODE" == "data" && "$HAS_DISCRETE_GPU_WIFI" == "false" ]]; then
    TITAN_SHOWCASE_PKGS+=(linux-firmware)
fi

TITAN_INSTALLED_BLOAT=()
for pkg in "${TITAN_SHOWCASE_PKGS[@]}"; do
    if _titan_pkg_installed "$pkg"; then
        TITAN_INSTALLED_BLOAT+=("$pkg")
    fi
done

if [[ ${#TITAN_INSTALLED_BLOAT[@]} -gt 0 ]]; then
    if command -v apt-mark >/dev/null 2>&1; then
        for _pin in openssh-server netplan.io systemd-resolved cloud-guest-utils; do
            if _titan_pkg_installed "$_pin"; then
                apt-mark manual "$_pin" >/dev/null 2>&1 || true
            fi
        done
    fi
    log_info "Purging ${#TITAN_INSTALLED_BLOAT[@]} Milk-V Titan showcase/unused packages..."
    apt-get purge "${APT_FLAGS[@]}" "${TITAN_INSTALLED_BLOAT[@]}"
    apt-get autoremove "${APT_FLAGS[@]}" --purge
    apt-get clean
    if [[ "$TUNE_MODE" == "data" && "$HAS_DISCRETE_GPU_WIFI" == "false" ]]; then
        rmdir /usr/lib/firmware/intel /usr/lib/firmware 2>/dev/null || true
    fi
    log_ok "Purged Titan showcase bloat: ${TITAN_INSTALLED_BLOAT[*]}"
else
    log_skip "Milk-V Titan vendor showcase bloat already absent"
fi

# Blacklist idle `drm` & mask phantom VT/console units on GPU-less Milk-V Titan
# (Titan has NO onboard HDMI/display; serial-getty@ttyS0 remains active for UART + BMC SOL)
TITAN_VT_UNITS=(
    getty@tty1.service
    console-setup.service
    keyboard-setup.service
    setvtrgb.service
)
if [[ "$HAS_DISCRETE_GPU_WIFI" == "false" ]]; then
    _vt_changed="false"
    for _vu in "${TITAN_VT_UNITS[@]}"; do
        _vstate="$(systemctl is-enabled "$_vu" 2>/dev/null || true)"
        if [[ "$_vstate" != "masked" && "$_vstate" != "masked-runtime" ]]; then
            systemctl stop "$_vu" 2>/dev/null || true
            systemctl disable "$_vu" >/dev/null 2>&1 || true
            systemctl mask "$_vu" >/dev/null 2>&1 || true
            _vt_changed="true"
        fi
    done
    if [[ "$_vt_changed" == "true" ]]; then
        log_ok "Masked phantom VT/console units on display-less Titan (serial-getty@ttyS0 preserved)"
    else
        log_skip "Phantom VT/console units already masked on display-less Titan"
    fi
else
    _vt_unmasked="false"
    for _vu in "${TITAN_VT_UNITS[@]}"; do
        if [[ "$(readlink "/etc/systemd/system/${_vu}" 2>/dev/null || true)" == "/dev/null" ]]; then
            systemctl unmask "$_vu" >/dev/null 2>&1 || true
            _vt_unmasked="true"
        fi
    done
    [[ "$_vt_unmasked" == "true" ]] && log_ok "Unmasked VT/console units for discrete PCIe GPU"
fi

if [[ "$TUNE_MODE" == "data" && "$HAS_DISCRETE_GPU_WIFI" == "false" ]]; then
    WANT_TITAN_MODPROBE="# Managed by RVDK (boards/milkv/titan/deeptune.sh | tune=data)
# Milk-V Titan has no onboard HDMI/display controller; suppress idle drm when no PCIe GPU is seated.
blacklist drm"
    if ! printf '%s\n' "$WANT_TITAN_MODPROBE" | cmp -s - "$MODPROBE_TITAN" 2>/dev/null; then
        printf '%s\n' "$WANT_TITAN_MODPROBE" | rvdk_atomic_write "$MODPROBE_TITAN" 0644
        modprobe -r drm 2>/dev/null || true
        log_ok "Blacklisted idle drm module for headless data-only Titan (${MODPROBE_TITAN})"
    else
        log_skip "Headless Titan drm blacklist already converged"
    fi
else
    if [[ -f "$MODPROBE_TITAN" ]]; then
        rm -f "$MODPROBE_TITAN"
        log_ok "Removed Titan drm blacklist for --tune ${TUNE_LABEL} / discrete PCIe GPU"
    fi
fi

# ==============================================================================
# 2. UR-DP1000 DUAL-CLUSTER NVME QUEUE ALIGNMENT (rq_affinity=2)
# ==============================================================================
rvdk_prog 60 "Titan Board DeepTune: aligning NVMe dual-cluster block queues..."
WANT_NVME_RULE='# Managed by RVDK (boards/milkv/titan/deeptune.sh)
# UR-DP1000 dual 4-hart L3 clusters: keep NVMe completions on submitting hart (rq_affinity=2)
ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/scheduler}="none", ATTR{queue/rq_affinity}="2", ATTR{queue/read_ahead_kb}="256", ATTR{queue/add_random}="0"'

if ! printf '%s\n' "$WANT_NVME_RULE" | cmp -s - "$NVME_UDEV_RULE" 2>/dev/null; then
    printf '%s\n' "$WANT_NVME_RULE" | rvdk_atomic_write "$NVME_UDEV_RULE" 0644
    udevadm control --reload-rules 2>/dev/null || true
    log_ok "Installed UR-DP1000 NVMe queue udev rule (${NVME_UDEV_RULE})"
else
    log_skip "UR-DP1000 NVMe queue udev rule already converged"
fi

for qdir in /sys/block/nvme*n*/queue; do
    [[ -d "$qdir" ]] || continue
    [[ -w "${qdir}/scheduler" ]]     && echo none > "${qdir}/scheduler" 2>/dev/null || true
    [[ -w "${qdir}/rq_affinity" ]]   && echo 2    > "${qdir}/rq_affinity" 2>/dev/null || true
    [[ -w "${qdir}/read_ahead_kb" ]] && echo 256  > "${qdir}/read_ahead_kb" 2>/dev/null || true
    [[ -w "${qdir}/add_random" ]]    && echo 0    > "${qdir}/add_random" 2>/dev/null || true
done

# ==============================================================================
# 3. ST_GMAC 1GBE RING EXPANSION, COALESCING & PLIC IRQ ISOLATION (CPU 7 / RPS fe)
# ==============================================================================
rvdk_prog 85 "Titan Board DeepTune: isolating st_gmac PLIC IRQ off CPU 0..."
read -r -d '' WANT_NET_SCRIPT <<'EOF' || true
#!/usr/bin/env bash
# Managed by RVDK (boards/milkv/titan/deeptune.sh)
# Milk-V Titan st_gmac hardware ring, coalescing, PLIC IRQ isolation (CPU 7), & RPS/RFS.
set -euo pipefail

NIC=""
for _ in $(seq 1 15); do
    NIC="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)"
    if [[ -z "$NIC" ]]; then
        for cand in eth0 end0 enp1s0; do
            if [[ -d "/sys/class/net/${cand}" ]]; then
                NIC="$cand"
                break
            fi
        done
    fi
    if [[ -n "$NIC" && -r "/sys/class/net/${NIC}/operstate" ]] && [[ "$(cat "/sys/class/net/${NIC}/operstate" 2>/dev/null || true)" == "up" ]]; then
        break
    fi
    sleep 1
done
[[ -n "$NIC" && -d "/sys/class/net/${NIC}" ]] || exit 0

if command -v ethtool >/dev/null 2>&1; then
    ethtool -G "$NIC" rx 1024 tx 1024 2>/dev/null || true
    ethtool -C "$NIC" rx-usecs 32 tx-usecs 128 2>/dev/null || true
fi

# Isolate st_gmac PLIC IRQ off CPU 0 (Synopsys DWC PCI-MSI NVMe target) onto CPU 7 (Cluster 1)
while IFS= read -r irq_num; do
    [[ -n "$irq_num" && -w "/proc/irq/${irq_num}/smp_affinity_list" ]] || continue
    echo 7 > "/proc/irq/${irq_num}/smp_affinity_list" 2>/dev/null || true
done < <(awk -v nic="$NIC" '$0 ~ nic {gsub(/:/,"",$1); print $1}' /proc/interrupts 2>/dev/null || true)

# Distribute RX softirqs across CPUs 1-7 (excluding CPU 0)
for rps in /sys/class/net/"$NIC"/queues/rx-*/rps_cpus; do
    [[ -w "$rps" ]] && echo fe > "$rps" 2>/dev/null || true
done
for rfc in /sys/class/net/"$NIC"/queues/rx-*/rps_flow_cnt; do
    [[ -w "$rfc" ]] && echo 32768 > "$rfc" 2>/dev/null || true
done
[[ -w /proc/sys/net/core/rps_sock_flow_entries ]] && echo 32768 > /proc/sys/net/core/rps_sock_flow_entries 2>/dev/null || true
EOF

WANT_NET_UNIT='[Unit]
Description=RVDK Milk-V Titan st_gmac Ring, Coalescing & PLIC IRQ Isolation
After=network-online.target systemd-networkd.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rvdk-titan-net-tune.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target'

NET_CHANGED="false"
if ! printf '%s\n' "$WANT_NET_SCRIPT" | cmp -s - "$NET_TUNE_BIN" 2>/dev/null; then
    printf '%s\n' "$WANT_NET_SCRIPT" | rvdk_atomic_write "$NET_TUNE_BIN" 0755
    NET_CHANGED="true"
fi
if ! printf '%s\n' "$WANT_NET_UNIT" | cmp -s - "$NET_TUNE_UNIT" 2>/dev/null; then
    printf '%s\n' "$WANT_NET_UNIT" | rvdk_atomic_write "$NET_TUNE_UNIT" 0644
    NET_CHANGED="true"
fi

if [[ "$NET_CHANGED" == "true" ]] || ! systemctl is-enabled --quiet rvdk-titan-net-tune.service 2>/dev/null; then
    systemctl daemon-reload
    systemctl enable rvdk-titan-net-tune.service >/dev/null
    systemctl restart rvdk-titan-net-tune.service
    log_ok "Converged Milk-V Titan st_gmac IRQ isolation & coalescing (rvdk-titan-net-tune.service)"
else
    log_skip "Milk-V Titan st_gmac IRQ isolation service already converged"
fi

rvdk_prog 100 "Titan Board DeepTune (--tune ${TUNE_LABEL}) complete"
