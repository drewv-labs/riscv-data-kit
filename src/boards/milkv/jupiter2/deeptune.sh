#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Layer 3: Milk-V Jupiter 2 (SpacemiT K3) Board DeepTune
# Path: riscv-data-kit/src/boards/milkv/jupiter2/deeptune.sh
#
# Description:
#   Board-specific DeepTune layer for the Milk-V Jupiter 2 (SpacemiT K3 Pico-ITX):
#     • Purges vendor desktop browser/multimedia packages preinstalled in
#       upstream SpacemiT K3 Ubuntu 26.04 images (`chromium`, `chromium-browser`,
#       `gstreamer1.0-plugins-bad`) while pinning critical SSH, Netplan, GRUB
#       UEFI, and `spacemit-hardware-support` packages as manual.
#     • Configures PCIe Gen3 x4 NVMe + onboard UFS (non-rotational `sd*`) block
#       queue alignment (`scheduler=none`, `rq_affinity=2`, `read_ahead_kb=256`,
#       `add_random=0`).
#     • Configures wired 1GbE RJ45 (`spacemit,k3-dwmac`) & 10GbE SFP+ hardware
#       rings, coalescing, and RPS/RFS flow steering (`rvdk-jupiter2-net-tune.service`).
# ==============================================================================
set -Eeuo pipefail

export DEBIAN_FRONTEND=noninteractive
APT_FLAGS=(-y -o DPkg::Lock::Timeout=120 -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

_SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    _SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
elif [[ -d "/usr/local/share/rvdk/engine/src/boards/milkv/jupiter2" ]]; then
    _SCRIPT_DIR="/usr/local/share/rvdk/engine/src/boards/milkv/jupiter2"
fi
_REPO_ROOT=""
[[ -n "$_SCRIPT_DIR" ]] && _REPO_ROOT="$(cd "${_SCRIPT_DIR}/../../.." && pwd)"

# @RVDK_INLINE_LIBS: common apt kit progbar
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:JUPITER2-DEEPTUNE]\033[0m %s\n" "$1"; }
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

rvdk_log_init "RVDK:JUPITER2-DEEPTUNE"

ACTION="apply"
TUNE_REQUEST="${RVDK_TUNE:-}"
FORCE_BOARD="false"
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
            FORCE_BOARD="true"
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
Layer 3 Board script: boards/milkv/jupiter2/deeptune.sh
EOF
            exit 0
            ;;
        *)
            log_fatal "Unknown argument: $1 (try --help)"
            ;;
    esac
done

_jupiter2_pkg_installed() {
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == "install ok installed" ]]
}

STORAGE_UDEV_RULE="/etc/udev/rules.d/60-rvdk-jupiter2-storage.rules"
NET_TUNE_BIN="/usr/local/sbin/rvdk-jupiter2-net-tune.sh"
NET_TUNE_UNIT="/etc/systemd/system/rvdk-jupiter2-net-tune.service"

if [[ "$ACTION" == "status" ]]; then
    log_info "Layer 3 Board (milkv/jupiter2):"
    _st_state="unconfigured"
    [[ -f "$STORAGE_UDEV_RULE" ]] && _st_state="configured (${STORAGE_UDEV_RULE})"
    _net_state="unconfigured"
    if command -v systemctl >/dev/null 2>&1 && systemctl is-enabled --quiet rvdk-jupiter2-net-tune.service 2>/dev/null; then
        _net_state="enabled (rvdk-jupiter2-net-tune.service)"
    fi
    _bloat_state="absent (reclaimed)"
    if _jupiter2_pkg_installed chromium || _jupiter2_pkg_installed chromium-browser; then
        _bloat_state="installed"
    fi
    printf "  • NVMe / UFS Queue  : %s\n" "$_st_state"
    printf "  • Wired NIC Tune    : %s\n" "$_net_state"
    printf "  • Desktop Browser   : %s\n" "$_bloat_state"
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

typeset -f rvdk_kit_resolve >/dev/null 2>&1 && rvdk_kit_resolve

DT_MODEL="${RVDK_DT_MODEL:-Unknown}"
if [[ "$DT_MODEL" == "Unknown" && -r /proc/device-tree/model ]]; then
    DT_MODEL="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo "Unknown")"
fi
DT_MODEL_LC="$(tr '[:upper:]' '[:lower:]' <<< "$DT_MODEL")"

if [[ "$FORCE_BOARD" != "true" && "${RVDK_BOARD:-}" != "milkv/jupiter2" ]]; then
    case "$DT_MODEL_LC" in
        *"jupiter 2"*|*"jupiter2"*|*"jupiter-2"*|*"k3-pico"*|*"k3 pico"*|*"spacemit k3"*|*"spacemit-k3"*) ;;
        *) log_fatal "Target '${DT_MODEL}' is not a Milk-V Jupiter 2 (pass --force to override)." ;;
    esac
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
    ai|ml|edge-ai|edge-ml)   TUNE_LABEL="ai" ;;
    iot|edge-iot|sensor|mcu) TUNE_LABEL="iot" ;;
    data)                    TUNE_LABEL="data" ;;
    *)                       log_fatal "Invalid --tune '${TUNE_REQUEST}' (expected: data | ai | iot)" ;;
esac

rvdk_prog_init "Jupiter 2 Board DeepTune (--tune ${TUNE_LABEL}): inspecting vendor bloat & storage/NIC queues..."
log_info "Converging Milk-V Jupiter 2 (SpacemiT K3) Board DeepTune (--tune ${TUNE_LABEL})..."

# ==============================================================================
# 1. PURGE VENDOR UBUNTU 26.04 DESKTOP SHOWCASE BLOAT (PRESERVING K3 BSP)
# ==============================================================================
rvdk_prog 30 "Jupiter 2 Board DeepTune: purging vendor desktop browser/multimedia bloat..."
JUPITER2_BLOAT_PKGS=(
    chromium
    chromium-browser
    gstreamer1.0-plugins-bad
)

JUPITER2_INSTALLED_BLOAT=()
for pkg in "${JUPITER2_BLOAT_PKGS[@]}"; do
    if _jupiter2_pkg_installed "$pkg"; then
        JUPITER2_INSTALLED_BLOAT+=("$pkg")
    fi
done

if [[ ${#JUPITER2_INSTALLED_BLOAT[@]} -gt 0 ]] && command -v apt-get >/dev/null 2>&1; then
    if command -v apt-mark >/dev/null 2>&1; then
        _pin_list=(
            openssh-server
            netplan.io
            systemd-resolved
            cloud-guest-utils
            grub-efi-riscv64
            flash-kernel
            spacemit-hardware-support
        )
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager.service 2>/dev/null; then
            _pin_list+=(network-manager)
        fi
        for _pin in "${_pin_list[@]}"; do
            if _jupiter2_pkg_installed "$_pin"; then
                apt-mark manual "$_pin" >/dev/null 2>&1 || true
            fi
        done
    fi
    log_info "Purging ${#JUPITER2_INSTALLED_BLOAT[@]} Jupiter 2 vendor desktop packages..."
    apt-get purge "${APT_FLAGS[@]}" "${JUPITER2_INSTALLED_BLOAT[@]}"
    apt-get autoremove "${APT_FLAGS[@]}" --purge
    apt-get clean
    log_ok "Purged Jupiter 2 desktop bloat: ${JUPITER2_INSTALLED_BLOAT[*]}"
else
    log_skip "Milk-V Jupiter 2 vendor desktop bloat already absent"
fi

# ==============================================================================
# 2. PCIe GEN3 x4 NVMe & ONBOARD UFS BLOCK QUEUE ALIGNMENT
# ==============================================================================
rvdk_prog 60 "Jupiter 2 Board DeepTune: aligning NVMe & UFS block queues..."
WANT_STORAGE_RULE='# Managed by RVDK (boards/milkv/jupiter2/deeptune.sh)
# Milk-V Jupiter 2: PCIe Gen3 x4 NVMe + onboard UFS (rotational==0) low-latency queue policy
ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/scheduler}="none", ATTR{queue/rq_affinity}="2", ATTR{queue/read_ahead_kb}="256", ATTR{queue/add_random}="0"
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none", ATTR{queue/rq_affinity}="2", ATTR{queue/read_ahead_kb}="256", ATTR{queue/add_random}="0"'

if ! printf '%s\n' "$WANT_STORAGE_RULE" | cmp -s - "$STORAGE_UDEV_RULE" 2>/dev/null; then
    printf '%s\n' "$WANT_STORAGE_RULE" | rvdk_atomic_write "$STORAGE_UDEV_RULE" 0644
    udevadm control --reload-rules 2>/dev/null || true
    log_ok "Installed Jupiter 2 NVMe/UFS queue udev rule (${STORAGE_UDEV_RULE})"
else
    log_skip "Jupiter 2 NVMe/UFS queue udev rule already converged"
fi

for qdir in /sys/block/nvme*n*/queue /sys/block/sd[a-z]/queue; do
    [[ -d "$qdir" ]] || continue
    if [[ "$qdir" == /sys/block/sd*/queue ]]; then
        [[ -r "${qdir}/rotational" && "$(cat "${qdir}/rotational" 2>/dev/null || echo 1)" == "0" ]] || continue
    fi
    [[ -w "${qdir}/scheduler" ]]     && echo none > "${qdir}/scheduler" 2>/dev/null || true
    [[ -w "${qdir}/rq_affinity" ]]   && echo 2    > "${qdir}/rq_affinity" 2>/dev/null || true
    [[ -w "${qdir}/read_ahead_kb" ]] && echo 256  > "${qdir}/read_ahead_kb" 2>/dev/null || true
    [[ -w "${qdir}/add_random" ]]    && echo 0    > "${qdir}/add_random" 2>/dev/null || true
done

# ==============================================================================
# 3. WIRED NIC (1GbE RJ45 + 10GbE SFP+) RING, COALESCING & RFS/RPS TUNING
# ==============================================================================
rvdk_prog 85 "Jupiter 2 Board DeepTune: converging wired NIC rings & RFS..."
read -r -d '' WANT_NET_SCRIPT <<'EOF' || true
#!/usr/bin/env bash
# Managed by RVDK (boards/milkv/jupiter2/deeptune.sh)
# Milk-V Jupiter 2 wired NIC (1GbE RJ45 / 10GbE SFP+) ring, coalescing, and RFS/RPS tuning.
set -euo pipefail

declare -a NICS=()
for nic_dir in /sys/class/net/end* /sys/class/net/eth* /sys/class/net/enp* /sys/class/net/enP*; do
    [[ -d "$nic_dir" ]] || continue
    [[ -d "${nic_dir}/wireless" ]] && continue
    NICS+=("$(basename "$nic_dir")")
done
(( ${#NICS[@]} > 0 )) || exit 0

[[ -w /proc/sys/net/core/rps_sock_flow_entries ]] && echo 32768 > /proc/sys/net/core/rps_sock_flow_entries 2>/dev/null || true

for nic in "${NICS[@]}"; do
    speed="$(cat "/sys/class/net/${nic}/speed" 2>/dev/null || echo 0)"
    [[ "$speed" =~ ^[0-9]+$ ]] || speed=0
    if command -v ethtool >/dev/null 2>&1; then
        if (( speed >= 10000 )); then
            ethtool -G "$nic" rx 2048 tx 2048 2>/dev/null || ethtool -G "$nic" rx 1024 tx 1024 2>/dev/null || true
            ethtool -C "$nic" rx-usecs 16 tx-usecs 64 2>/dev/null || true
        else
            ethtool -G "$nic" rx 1024 tx 1024 2>/dev/null || true
            ethtool -C "$nic" rx-usecs 32 tx-usecs 128 2>/dev/null || true
        fi
    fi
    # 10GbE spreads softirqs across CPUs 1..7 (fe); 1GbE stays inside I/O harts 1..3 (0e)
    rps_mask="0e"
    (( speed >= 10000 )) && rps_mask="fe"
    for rps in /sys/class/net/"$nic"/queues/rx-*/rps_cpus; do
        [[ -w "$rps" ]] && echo "$rps_mask" > "$rps" 2>/dev/null || true
    done
    for rfc in /sys/class/net/"$nic"/queues/rx-*/rps_flow_cnt; do
        [[ -w "$rfc" ]] && echo 32768 > "$rfc" 2>/dev/null || true
    done
done
EOF

WANT_NET_UNIT='[Unit]
Description=RVDK Milk-V Jupiter 2 Wired NIC (1GbE / 10GbE SFP+) Ring & RFS Tuning
After=network-online.target systemd-networkd.service spacemit-k3-irq-affinity.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rvdk-jupiter2-net-tune.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target'

if command -v systemctl >/dev/null 2>&1; then
    NET_CHANGED="false"
    if ! printf '%s\n' "$WANT_NET_SCRIPT" | cmp -s - "$NET_TUNE_BIN" 2>/dev/null; then
        printf '%s\n' "$WANT_NET_SCRIPT" | rvdk_atomic_write "$NET_TUNE_BIN" 0755
        NET_CHANGED="true"
    fi
    if ! printf '%s\n' "$WANT_NET_UNIT" | cmp -s - "$NET_TUNE_UNIT" 2>/dev/null; then
        printf '%s\n' "$WANT_NET_UNIT" | rvdk_atomic_write "$NET_TUNE_UNIT" 0644
        NET_CHANGED="true"
    fi
    if [[ "$NET_CHANGED" == "true" ]] || ! systemctl is-enabled --quiet rvdk-jupiter2-net-tune.service 2>/dev/null; then
        systemctl daemon-reload
        systemctl enable rvdk-jupiter2-net-tune.service >/dev/null
        systemctl restart rvdk-jupiter2-net-tune.service
        log_ok "Converged Milk-V Jupiter 2 wired NIC tuning (rvdk-jupiter2-net-tune.service)"
    else
        log_skip "Milk-V Jupiter 2 wired NIC tuning service already converged"
    fi
else
    log_skip "systemd absent; skipping rvdk-jupiter2-net-tune.service"
fi

rvdk_prog 100 "Jupiter 2 Board DeepTune (--tune ${TUNE_LABEL}) complete"
