#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // Unified Day-0 APT Headless OS Bootstrap (Debian / Ubuntu / Bianbu)
# Path: riscv-data-kit/src/os/bootstrap-apt.sh
#
# Description:
#   Idempotent Day-0 OS normalization across Debian, Ubuntu, and SpacemiT Bianbu
#   RISC-V nodes:
#     • First-run parallel fastest-mirror probing & signed HTTPS APT convergence
#       (persisted in `/etc/rvdk/mirrors.env`, preserving `apt.armbian.com` &
#       vendor repos) plus global anycast DNS & registry touch-plane hygiene
#     • Monotonic cold-RTC clock recovery, GeoDNS persistent NTP (`systemd-timesyncd`
#       / `chrony`), UTF-8 locale hygiene & non-interactive `sudo` availability
#     • Strict RFC-1123 hostname convergence with atomic `/etc/hosts` rewrite
#     • Non-interactive POSIX user provisioning (safe under `curl | sudo bash`),
#       automatic SSH `authorized_keys` inheritance, & `visudo`-verified sudoers
#     • Headless `multi-user.target` lock, `snapd` pin/purge, & distro GUI purge
#       (honoring `--debloat-only` and `--keep-gui`)
#     • Persistent `rvdk-net-guard` IPv4 IP-Options Prerouting Drop Guard
#       (`ip hdrlength > 20B`) & MPTCP Lockdown ordered safely with `nftables.service`
# ==============================================================================

set -Eeuo pipefail

ORIG_ARGS=("$@")
DISTRO_FLAVOR="${RVDK_APT_DISTRO_DEFAULT:-auto}"
TARGET_USER=""
TARGET_HOSTNAME=""
NOPASSWD_SUDO="false"
DEBLOAT_ONLY="false"
KEEP_GUI="false"
FIX_LOCALE="true"
PROMPT_PASSWORD="auto"   # auto (prompt if no SSH authorized_keys) | true | false
SKIP_NET_GUARD="false"
if [[ "${RVDK_SKIP_NET_GUARD:-0}" == "1" || "${RVDK_SKIP_NET_GUARD:-false}" == "true" ]]; then
    SKIP_NET_GUARD="true"
fi
DEFAULT_GROUPS=("sudo" "adm" "dialout" "plugdev" "render" "video")

export DEBIAN_FRONTEND=noninteractive
APT_FLAGS=(-y -o DPkg::Lock::Timeout=120 -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

_SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    _SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
_REPO_ROOT=""
[[ -n "$_SCRIPT_DIR" ]] && _REPO_ROOT="$(cd "${_SCRIPT_DIR}/.." && pwd)"

# @RVDK_INLINE_LIBS: common apt motd progbar
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:OS]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_skip()  { printf "\033[1;33m[SKIP]\033[0m %s\n" "$1"; }
        log_warn()  { printf "\033[1;33m[WARN]\033[0m %s\n" "$1"; }
        log_err()   { printf "\033[1;31m[ERR!]\033[0m %s\n" "$1" >&2; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
        rvdk_validate_username() { [[ "${1:-}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; }
        rvdk_validate_hostname() { [[ ${#1} -ge 1 && ${#1} -le 253 && "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$ ]]; }
        rvdk_sanitize_locale() { export LANG="C.UTF-8" LC_ALL="C.UTF-8"; }
        rvdk_resolve_caller() { REAL_USER="${SUDO_USER:-root}"; REAL_HOME="/root"; export REAL_USER REAL_HOME; }
        rvdk_atomic_write() {
            local _dst="$1" _mode="${2:-0644}" _own="${3:-}" _tmp
            mkdir -p "$(dirname "$_dst")"
            _tmp="$(mktemp "$(dirname "$_dst")/.$(basename "$_dst").rvdk.XXXXXX")"
            cat > "$_tmp"
            chmod "$_mode" "$_tmp"
            [[ -n "$_own" ]] && chown "$_own" "$_tmp"
            mv -f "$_tmp" "$_dst"
        }
        rvdk_sync_cold_clock() { :; }
    fi
fi
if [[ -z "${_RVDK_APT_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/apt.sh" ]]; then
        # shellcheck source=src/lib/apt.sh
        source "${_REPO_ROOT}/lib/apt.sh"
    fi
fi
if [[ -z "${_RVDK_MOTD_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/motd.sh" ]]; then
        # shellcheck source=src/lib/motd.sh
        source "${_REPO_ROOT}/lib/motd.sh"
    fi
fi
if [[ -z "${_RVDK_PROGBAR_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/lib/progbar.sh" ]]; then
        # shellcheck source=src/lib/progbar.sh
        source "${_REPO_ROOT}/lib/progbar.sh"
    else
        rvdk_prog_init() { :; }
        rvdk_prog()      { :; }
    fi
fi

rvdk_log_init "RVDK:OS"

if ! typeset -f rvdk_sudo_preserve >/dev/null 2>&1; then
    rvdk_sudo_preserve() {
        [[ $# -gt 0 ]] || return 1
        local -a _allowlist=(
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
        local preserve_csv=""
        local var_name
        for var_name in "${_allowlist[@]}"; do
            if [[ -n "${!var_name+x}" ]]; then
                preserve_csv+="${preserve_csv:+,}${var_name}"
            fi
        done

        local rc=0
        if [[ -z "$preserve_csv" ]]; then
            sudo "$@" || rc=$?
            return "$rc"
        fi

        local probe_err="" probe_rc=0
        probe_err="$(sudo --preserve-env="$preserve_csv" -n true 2>&1)" || probe_rc=$?
        if [[ "$probe_rc" -eq 0 ]]; then
            sudo --preserve-env="$preserve_csv" "$@" || rc=$?
            return "$rc"
        fi

        if [[ "$probe_err" =~ (not[[:space:]]+allowed|SETENV|preserve-env|unrecognized[[:space:]]+option|unknown[[:space:]]+option|illegal[[:space:]]+option|invalid[[:space:]]+option|unexpected[[:space:]]+argument) ]] \
            || sudo -n true >/dev/null 2>&1; then
            sudo "$@" || rc=$?
            return "$rc"
        fi

        if sudo -v; then
            if sudo --preserve-env="$preserve_csv" -n true >/dev/null 2>&1; then
                sudo --preserve-env="$preserve_csv" "$@" || rc=$?
                return "$rc"
            fi
            sudo "$@" || rc=$?
            return "$rc"
        fi
        return 1
    }
fi

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Options:
      --distro <debian|ubuntu|bianbu|auto>
                              Target APT OS flavor (default: ${DISTRO_FLAVOR})
  -u, --user <username>       POSIX operator username to create or converge
  -H, --hostname <hostname>   RFC-1123 system hostname to configure
  -n, --nopasswd              Enable passwordless sudo (NOPASSWD) for --user
      --prompt-password       Always prompt for password via /dev/tty on user creation
      --no-prompt-password    Keep password locked on user creation (alias: --lock-password)
      --debloat-only          Execute headless target, snapd & GUI purge, then exit
      --keep-gui              Preserve graphical target, snapd & desktop packages
      --keep-mirrors          Preserve existing APT/NTP/registry mirror configs
      --reprobe-mirrors       Force a fresh parallel fastest-mirror probe
      --skip-locale           Skip en_US.UTF-8 locale generation
      --skip-net-guard        Skip IPv4 IP-Options Prerouting Drop Guard (ip hdrlength > 20B) & MPTCP Lockdown
      --no-apt-update         Skip redundant apt-get update calls
      --noprogbar             Suppress persistent bottom progress bar
  -h, --help                  Show this help message and exit

Example:
  $0 --distro ubuntu --user rvadmin --hostname rv-node01 --nopasswd
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --distro)
            [[ -z "${2:-}" || "${2:-}" == --* ]] && log_fatal "Option '$1' requires a distro argument."
            DISTRO_FLAVOR="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
            shift 2
            ;;
        -u|--user)
            [[ -z "${2:-}" || "${2:-}" == --* ]] && log_fatal "Option '$1' requires a username argument."
            TARGET_USER="$2"
            shift 2
            ;;
        -H|--hostname)
            [[ -z "${2:-}" || "${2:-}" == --* ]] && log_fatal "Option '$1' requires a hostname argument."
            TARGET_HOSTNAME="$2"
            shift 2
            ;;
        -n|--nopasswd|--passwordless-sudo)
            NOPASSWD_SUDO="true"
            shift
            ;;
        --prompt-password)
            PROMPT_PASSWORD="true"
            shift
            ;;
        --no-prompt-password|--lock-password)
            PROMPT_PASSWORD="false"
            shift
            ;;
        --debloat-only)
            DEBLOAT_ONLY="true"
            KEEP_GUI="false"
            shift
            ;;
        --keep-gui)
            KEEP_GUI="true"
            shift
            ;;
        --keep-mirrors)
            export RVDK_KEEP_VENDOR_MIRRORS="1"
            shift
            ;;
        --reprobe-mirrors)
            export RVDK_REPROBE_MIRRORS="1"
            shift
            ;;
        --skip-locale)
            FIX_LOCALE="false"
            shift
            ;;
        --skip-net-guard)
            SKIP_NET_GUARD="true"
            export RVDK_SKIP_NET_GUARD="1"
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
            usage
            exit 0
            ;;
        *)
            log_fatal "Unknown argument: $1 (try --help)"
            ;;
    esac
done

if [[ "$NOPASSWD_SUDO" == "true" && -z "$TARGET_USER" ]]; then
    log_fatal "--nopasswd requires --user <username> to be specified."
fi
if [[ -n "$TARGET_USER" ]] && ! rvdk_validate_username "$TARGET_USER"; then
    log_fatal "Invalid POSIX username format: '${TARGET_USER}' (expected lowercase [a-z_][a-z0-9_-]{0,31})."
fi
if [[ -n "$TARGET_HOSTNAME" ]] && ! rvdk_validate_hostname "$TARGET_HOSTNAME"; then
    log_fatal "Invalid RFC-1123 hostname: '${TARGET_HOSTNAME}'."
fi

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]] && command -v sudo >/dev/null 2>&1; then
        log_info "Escalating privileges via sudo..."
        _rvdk_sudo_rc=0
        rvdk_sudo_preserve bash "${BASH_SOURCE[0]}" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"} || _rvdk_sudo_rc=$?
        exit "$_rvdk_sudo_rc"
    else
        log_fatal "This script must be run as root."
    fi
fi

rvdk_sanitize_locale
rvdk_resolve_caller
rvdk_sync_cold_clock

# Auto-detect APT distro flavor if set to auto
if [[ "$DISTRO_FLAVOR" == "auto" ]]; then
    if [[ -r /etc/os-release ]]; then
        _os_id="$(awk -F= '/^ID=/ {gsub(/["'\'']/, "", $2); print tolower($2)}' /etc/os-release)"
        case "$_os_id" in
            bianbu) DISTRO_FLAVOR="bianbu" ;;
            ubuntu) DISTRO_FLAVOR="ubuntu" ;;
            *)      DISTRO_FLAVOR="debian" ;;
        esac
    else
        DISTRO_FLAVOR="debian"
    fi
fi

case "$DISTRO_FLAVOR" in
    debian|ubuntu|bianbu) ;;
    *) log_fatal "Unsupported --distro '${DISTRO_FLAVOR}' (expected debian, ubuntu, bianbu, or auto)." ;;
esac

_DISTRO_TITLE="$(printf '%s' "${DISTRO_FLAVOR:0:1}" | tr '[:lower:]' '[:upper:]')${DISTRO_FLAVOR:1}"
rvdk_prog_init "${_DISTRO_TITLE} Day-0 OS normalization..."

# Helper: Global anycast DNS & developer/container registry CN touch-plane hygiene
converge_global_touch_plane() {
    if [[ "${RVDK_KEEP_VENDOR_MIRRORS:-0}" == "1" || "${RVDK_KEEP_VENDOR_MIRRORS:-false}" == "true" ]]; then
        return 0
    fi

    # 1. Converge global anycast DNS surface (1.1.1.1, 8.8.8.8, 1.0.0.1)
    local cn_dns_re='(114\.114\.114\.114|114\.114\.115\.115|223\.5\.5\.5|223\.6\.6\.6|119\.29\.29\.29|182\.254\.116\.116|180\.76\.76\.76|1\.2\.4\.8|210\.2\.4\.8)'
    local dns_changed="false" dns_f new_dns
    if [[ ! -L /etc/resolv.conf && -f /etc/resolv.conf ]]; then
        local has_cn_dns="false"
        if grep -Eq "^[[:space:]]*nameserver[[:space:]]+${cn_dns_re}([[:space:]]|$)" /etc/resolv.conf 2>/dev/null; then
            has_cn_dns="true"
        fi

        if [[ "$has_cn_dns" == "true" ]]; then
            new_dns="$(awk -v re="$cn_dns_re" '
                BEGIN {
                    us[1] = "1.1.1.1"; us[2] = "8.8.8.8"; us[3] = "1.0.0.1"
                }
                /^[[:space:]]*nameserver[[:space:]]+/ {
                    ip = $2
                    if (ip ~ ("^" re "$")) {
                        had_cn = 1
                        next
                    }
                    if (!seen[ip]++ && kept < 3) {
                        lines[++n] = $0
                        kept++
                    }
                    next
                }
                { lines[++n] = $0 }
                END {
                    for (i = 1; i <= n; i++) print lines[i]
                    if (had_cn) {
                        for (j = 1; j <= 3 && kept < 3; j++) {
                            if (!seen[us[j]]++) {
                                print "nameserver " us[j]
                                kept++
                            }
                        }
                    }
                }
            ' /etc/resolv.conf)"
            if ! printf '%s\n' "$new_dns" | cmp -s - /etc/resolv.conf 2>/dev/null; then
                mkdir -p /var/lib/rvdk/backups/dns
                [[ -f /var/lib/rvdk/backups/dns/resolv.conf.orig ]] || cp -a /etc/resolv.conf /var/lib/rvdk/backups/dns/resolv.conf.orig 2>/dev/null || true
                printf '%s\n' "$new_dns" | rvdk_atomic_write /etc/resolv.conf 0644
                dns_changed="true"
            fi
        fi
    fi

    local resolved_reload="false"
    for dns_f in /etc/systemd/resolved.conf /etc/systemd/resolved.conf.d/*.conf; do
        [[ -f "$dns_f" ]] || continue
        [[ "$dns_f" == "/etc/systemd/resolved.conf.d/10-rvdk-dns.conf" ]] && continue
        if grep -Eq "^[[:space:]]*(Fallback)?DNS=.*${cn_dns_re}" "$dns_f" 2>/dev/null; then
            mkdir -p /var/lib/rvdk/backups/dns
            [[ -f "/var/lib/rvdk/backups/dns/$(basename "$dns_f").orig" ]] || cp -a "$dns_f" "/var/lib/rvdk/backups/dns/$(basename "$dns_f").orig" 2>/dev/null || true
            new_dns="$(sed -E "/^[[:space:]]*#/! s@^([[:space:]]*(Fallback)?DNS=).*${cn_dns_re}.*@\\11.1.1.1 8.8.8.8 1.0.0.1@" "$dns_f")"
            printf '%s\n' "$new_dns" | rvdk_atomic_write "$dns_f" 0644
            resolved_reload="true"
            dns_changed="true"
        fi
    done

    if [[ -f /etc/systemd/resolved.conf || -x /lib/systemd/systemd-resolved || -x /usr/lib/systemd/systemd-resolved ]]; then
        local resolved_dropin="/etc/systemd/resolved.conf.d/10-rvdk-dns.conf"
        local want_resolved_dropin="# Managed by RVDK (os/bootstrap-apt.sh)
[Resolve]
FallbackDNS=1.1.1.1 8.8.8.8 1.0.0.1"
        if ! printf '%s\n' "$want_resolved_dropin" | cmp -s - "$resolved_dropin" 2>/dev/null; then
            printf '%s\n' "$want_resolved_dropin" | rvdk_atomic_write "$resolved_dropin" 0644
            resolved_reload="true"
            dns_changed="true"
        fi
    fi

    if [[ "$resolved_reload" == "true" ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet systemd-resolved.service 2>/dev/null && systemctl restart systemd-resolved.service 2>/dev/null || true
    fi
    [[ "$dns_changed" == "true" ]] && log_ok "Converged global anycast DNS resolver surface (1.1.1.1, 8.8.8.8, 1.0.0.1)"

    # 2. Scrub factory CN PyPI / npm / Cargo / Go / HuggingFace mirror overrides
    local cn_reg_re='(pypi\.tuna\.tsinghua\.edu\.cn|mirrors\.(tuna\.tsinghua\.edu\.cn|aliyun\.com|ustc\.edu\.cn|bfsu\.edu\.cn|cloud\.tencent\.com|zju\.edu\.cn|nju\.edu\.cn|sjtug\.sjtu\.edu\.cn|163\.com|sohu\.com)|repo\.huaweicloud\.com|pypi\.douban(io)?\.com|npmmirror\.com|registry\.npm\.taobao\.org|goproxy\.(cn|io)|rsproxy\.cn|hf-mirror\.com)'
    local reg_changed="false" rf filtered_rf bname rf_mode rf_owner
    local reg_candidates=(
        /etc/pip.conf
        /etc/xdg/pip/pip.conf
        /root/.pip/pip.conf
        /root/.config/pip/pip.conf
        /etc/skel/.pip/pip.conf
        /etc/skel/.config/pip.conf
        /etc/npmrc
        /root/.npmrc
        /etc/skel/.npmrc
        /root/.cargo/config
        /root/.cargo/config.toml
        /etc/skel/.cargo/config
        /etc/skel/.cargo/config.toml
    )
    local hp
    for hp in /home/*/.pip/pip.conf /home/*/.config/pip/pip.conf /home/*/.npmrc /home/*/.cargo/config /home/*/.cargo/config.toml; do
        [[ -f "$hp" ]] && reg_candidates+=("$hp")
    done

    for rf in "${reg_candidates[@]}"; do
        [[ -f "$rf" ]] || continue
        if grep -Eq "$cn_reg_re" "$rf" 2>/dev/null; then
            mkdir -p /var/lib/rvdk/backups/registries
            bname="$(printf '%s' "$rf" | sed 's|^/||; s|/|__|g')"
            [[ -f "/var/lib/rvdk/backups/registries/${bname}.orig" ]] || cp -a "$rf" "/var/lib/rvdk/backups/registries/${bname}.orig" 2>/dev/null || true
            if [[ "$rf" == */.cargo/config || "$rf" == */.cargo/config.toml ]]; then
                filtered_rf="$(RVDK_CN_REG_RE="$cn_reg_re" awk '
                    function trim(s) {
                        sub(/^[[:space:]]+/, "", s)
                        sub(/[[:space:]]+$/, "", s)
                        return s
                    }
                    function unquote(s) {
                        s = trim(s)
                        if ((s ~ /^".*"$/) || (s ~ /^\047.*\047$/)) {
                            s = substr(s, 2, length(s) - 2)
                        }
                        return s
                    }
                    function split_dotted(s, out,    q, rest, i, ch) {
                        s = trim(s)
                        out[1] = ""
                        out[2] = ""
                        if (s ~ /^"/ || s ~ /^\047/) {
                            q = substr(s, 1, 1)
                            rest = substr(s, 2)
                            i = index(rest, q)
                            if (i > 0) {
                                out[1] = substr(rest, 1, i - 1)
                                rest = trim(substr(rest, i + 1))
                                if (substr(rest, 1, 1) == ".") {
                                    out[2] = unquote(substr(rest, 2))
                                    return 1
                                }
                            }
                        } else {
                            i = index(s, ".")
                            if (i > 0) {
                                out[1] = unquote(substr(s, 1, i - 1))
                                out[2] = unquote(substr(s, i + 1))
                                return 1
                            }
                        }
                        return 0
                    }
                    function extract_val(s) {
                        s = trim(s)
                        if (s ~ /^"[^"]*"/) {
                            match(s, /^"[^"]*"/)
                            return substr(s, RSTART + 1, RLENGTH - 2)
                        }
                        if (s ~ /^\047[^\047]*\047/) {
                            match(s, /^\047[^\047]*\047/)
                            return substr(s, RSTART + 1, RLENGTH - 2)
                        }
                        sub(/[[:space:]]*(#.*)?$/, "", s)
                        return trim(s)
                    }
                    BEGIN {
                        re = ENVIRON["RVDK_CN_REG_RE"]
                        cur_sec = ""
                        cur_src = ""
                    }
                    {
                        lines[NR] = $0
                        raw = trim($0)

                        if (raw ~ /^\[/) {
                            hdr = raw
                            sub(/^\[+/, "", hdr)
                            sub(/\][[:space:]]*(#.*)?$/, "", hdr)
                            gsub(/[[:space:]]+/, "", hdr)
                            cur_sec = hdr
                            cur_src = ""
                            if (hdr ~ /^source\./) {
                                cur_src = unquote(substr(hdr, 8))
                                cur_sec = "source." cur_src
                            } else if (hdr ~ /^registries\./) {
                                cur_sec = "registries." unquote(substr(hdr, 12))
                            }
                            sec_of[NR] = cur_sec
                            is_hdr[NR] = 1
                            next
                        }

                        sec_of[NR] = cur_sec
                        is_hdr[NR] = 0
                        if (raw == "" || raw ~ /^#/) next

                        eff_sec = cur_sec
                        eff_src = cur_src
                        key_name = ""
                        rw_val = ""
                        eq_pos = index(raw, "=")
                        if (eq_pos > 0) {
                            lhs = trim(substr(raw, 1, eq_pos - 1))
                            rhs = trim(substr(raw, eq_pos + 1))

                            if (cur_sec == "") {
                                if (lhs ~ /^source\./) {
                                    rest = substr(lhs, 8)
                                    if (rhs ~ /^\{/) {
                                        eff_src = unquote(rest)
                                        eff_sec = "source." eff_src
                                        key_name = "__inline__"
                                    } else if (split_dotted(rest, parts)) {
                                        eff_src = parts[1]
                                        key_name = parts[2]
                                        eff_sec = "source." eff_src
                                    }
                                } else if (lhs ~ /^registries\./) {
                                    rest = substr(lhs, 12)
                                    if (rhs ~ /^\{/) {
                                        eff_sec = "registries." unquote(rest)
                                        key_name = "__inline__"
                                    } else if (split_dotted(rest, parts)) {
                                        eff_sec = "registries." parts[1]
                                        key_name = parts[2]
                                    }
                                }
                            } else if (cur_sec == "source") {
                                if (rhs ~ /^\{/) {
                                    eff_src = unquote(lhs)
                                    eff_sec = "source." eff_src
                                    key_name = "__inline__"
                                } else if (split_dotted(lhs, parts)) {
                                    eff_src = parts[1]
                                    key_name = parts[2]
                                    eff_sec = "source." eff_src
                                }
                            } else {
                                key_name = unquote(lhs)
                            }

                            if (key_name == "replace-with") {
                                rw_val = extract_val(rhs)
                            } else if (rhs ~ /^\{/ && match(rhs, /replace-with[[:space:]]*=[[:space:]]*("[^"]*"|\047[^\047]*\047|[^,}[:space:]]+)/)) {
                                rw_sub = substr(rhs, RSTART, RLENGTH)
                                sub(/^replace-with[[:space:]]*=[[:space:]]*/, "", rw_sub)
                                rw_val = extract_val(rw_sub)
                            }
                        }

                        line_eff_sec[NR] = eff_sec
                        line_eff_src[NR] = eff_src

                        if (raw ~ re) {
                            line_bad[NR] = 1
                            if (eff_sec != "" && eff_sec != "source.crates-io") {
                                bad_sec[eff_sec] = 1
                                if (eff_src != "") bad_src[eff_src] = 1
                            }
                        }

                        if (rw_val != "") {
                            line_rw[NR] = rw_val
                            if (eff_sec != "" && eff_sec != "source.crates-io" && eff_src != "") {
                                src_rw[eff_src] = rw_val
                            }
                        }
                    }
                    END {
                        changed = 1
                        while (changed) {
                            changed = 0
                            for (s in src_rw) {
                                if (!(s in bad_src) && (src_rw[s] in bad_src)) {
                                    bad_src[s] = 1
                                    bad_sec["source." s] = 1
                                    changed = 1
                                }
                            }
                        }

                        for (i = 1; i <= NR; i++) {
                            if (is_hdr[i]) continue
                            sec = sec_of[i]
                            esec = line_eff_sec[i]
                            if ((sec in bad_sec) || (esec in bad_sec) || line_bad[i] || ((i in line_rw) && (line_rw[i] in bad_src))) {
                                drop_line[i] = 1
                                if (sec != "") sec_touched[sec] = 1
                            } else {
                                raw = trim(lines[i])
                                if (raw != "" && raw !~ /^#/ && sec != "") {
                                    sec_has_active[sec] = 1
                                }
                            }
                        }

                        skip_sec = 0
                        for (i = 1; i <= NR; i++) {
                            sec = sec_of[i]
                            if (is_hdr[i]) {
                                if ((sec in bad_sec) || ((sec in sec_touched) && !(sec in sec_has_active))) {
                                    skip_sec = 1
                                    continue
                                }
                                skip_sec = 0
                                print lines[i]
                                continue
                            }
                            if (skip_sec || drop_line[i]) continue
                            print lines[i]
                        }
                    }
                ' "$rf" || true)"
            else
                filtered_rf="$(grep -Ev "$cn_reg_re" "$rf" || true)"
            fi
            if printf '%s\n' "$filtered_rf" | awk '!/^[[:space:]]*(#|$|\[.*\][[:space:]]*$)/ { active=1 } END { exit !active }' 2>/dev/null; then
                rf_mode="$(stat -c '0%a' "$rf" 2>/dev/null || echo 0644)"
                rf_owner="$(stat -c '%u:%g' "$rf" 2>/dev/null || echo "")"
                printf '%s\n' "$filtered_rf" | rvdk_atomic_write "$rf" "$rf_mode" "$rf_owner"
            else
                rm -f "$rf"
            fi
            reg_changed="true"
        fi
    done

    local env_f
    for env_f in /etc/environment /etc/profile.d/*.sh; do
        [[ -f "$env_f" ]] || continue
        if grep -Eq "^[[:space:]]*(export[[:space:]]+)?(GOPROXY|RUSTUP_DIST_SERVER|RUSTUP_UPDATE_ROOT|PIP_INDEX_URL|UV_INDEX_URL|HF_ENDPOINT)=.*${cn_reg_re}" "$env_f" 2>/dev/null; then
            mkdir -p /var/lib/rvdk/backups/registries
            bname="$(printf '%s' "$env_f" | sed 's|^/||; s|/|__|g')"
            [[ -f "/var/lib/rvdk/backups/registries/${bname}.orig" ]] || cp -a "$env_f" "/var/lib/rvdk/backups/registries/${bname}.orig" 2>/dev/null || true
            filtered_rf="$(grep -Ev "^[[:space:]]*(export[[:space:]]+)?(GOPROXY|RUSTUP_DIST_SERVER|RUSTUP_UPDATE_ROOT|PIP_INDEX_URL|UV_INDEX_URL|HF_ENDPOINT)=.*${cn_reg_re}" "$env_f" || true)"
            rf_mode="$(stat -c '0%a' "$env_f" 2>/dev/null || echo 0644)"
            printf '%s\n' "$filtered_rf" | rvdk_atomic_write "$env_f" "$rf_mode"
            reg_changed="true"
        fi
    done
    [[ "$reg_changed" == "true" ]] && log_ok "Scrubbed factory CN developer registry overrides (restored upstream TLS registries)"
    return 0
}

# Helper: headless target, snapd & distro GUI debloat
run_headless_debloat() {
    [[ "$KEEP_GUI" == "true" ]] && return 0

    rvdk_prog 55 "Enforcing headless target & purging desktop bloat (${DISTRO_FLAVOR})..."
    log_info "Enforcing headless ${_DISTRO_TITLE} server configuration..."

    if command -v systemctl >/dev/null 2>&1; then
        if [[ "$(systemctl get-default 2>/dev/null || true)" != "multi-user.target" ]]; then
            if [[ -d /run/systemd/system ]]; then
                systemctl set-default multi-user.target
                systemctl disable --now apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
                systemctl mask apt-daily.service apt-daily-upgrade.service 2>/dev/null || true
                systemctl stop gdm3 lightdm sddm 2>/dev/null || true
                log_ok "Boot target locked to headless multi-user.target"
            elif systemctl set-default multi-user.target >/dev/null 2>&1; then
                systemctl disable apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
                systemctl mask apt-daily.service apt-daily-upgrade.service 2>/dev/null || true
                log_ok "Boot target locked to headless multi-user.target (offline)"
            else
                log_skip "Non-systemd rootfs; skipped systemctl set-default multi-user.target"
            fi
        else
            log_skip "Boot target is already multi-user.target"
        fi
    fi

    if [[ "$DISTRO_FLAVOR" == "ubuntu" || "$DISTRO_FLAVOR" == "bianbu" ]]; then
        if command -v snap >/dev/null 2>&1 || dpkg-query -W -f='${Status}\n' snapd 2>/dev/null | grep -qx "install ok installed"; then
            rvdk_prog 64 "Purging snapd & snap mounts..."
            if command -v snap >/dev/null 2>&1; then
                local s
                for s in firefox snap-store gnome-42-2204 gtk-common-themes core22 bare snapd; do
                    snap remove --purge "$s" 2>/dev/null || true
                done
            fi
            systemctl stop snapd.socket snapd.service 2>/dev/null || true
            apt-get purge "${APT_FLAGS[@]}" snapd 2>/dev/null || true
            rm -rf /snap /var/snap /var/lib/snapd /var/cache/snapd /usr/lib/snapd /root/snap /home/*/snap
            log_ok "Purged snapd and snap mounts"
        else
            log_skip "snapd already purged"
        fi

        local nosnap_pref="/etc/apt/preferences.d/nosnap.pref"
        local want_nosnap="Package: snapd
Pin: release a=*
Pin-Priority: -10"
        if ! printf '%s\n' "$want_nosnap" | cmp -s - "$nosnap_pref" 2>/dev/null; then
            printf '%s\n' "$want_nosnap" | rvdk_atomic_write "$nosnap_pref" 0644
            log_ok "Pinned snapd to Priority -10 in ${nosnap_pref}"
        else
            log_skip "APT nosnap preference pin already present"
        fi
    fi

    local gui_bloat=()
    case "$DISTRO_FLAVOR" in
        bianbu)
            gui_bloat=(
                bianbu-desktop bianbu-desktop-minimal bianbu-desktop-en bianbu-desktop-zh
                ubuntu-desktop ubuntu-desktop-minimal gnome-shell gdm3 lightdm xwayland
                chromium-browser firefox apport whoopsie unattended-upgrades packagekit modemmanager
            )
            ;;
        ubuntu)
            gui_bloat=(
                ubuntu-desktop ubuntu-desktop-minimal gnome-shell gdm3 xwayland
                apport whoopsie unattended-upgrades packagekit modemmanager
            )
            ;;
        debian)
            gui_bloat=(
                task-desktop task-gnome-desktop task-xfce-desktop task-wayland-desktop
                gnome-shell gdm3 lightdm xwayland packagekit modemmanager unattended-upgrades
            )
            ;;
    esac

    local purge_list=() pkg
    for pkg in "${gui_bloat[@]}"; do
        if dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -qx "install ok installed"; then
            purge_list+=("$pkg")
        fi
    done

    if [[ ${#purge_list[@]} -gt 0 ]]; then
        rvdk_prog 74 "Purging ${_DISTRO_TITLE} desktop GUI packages..."
        # Snapshot whether desktop packages (e.g. ubuntu-settings) provided a
        # library-level `renderer: NetworkManager` Netplan rule so removing GUI
        # bloat cannot silently strand Ethernet interfaces as unmanaged on reboot.
        local _had_nm_lib_netplan="false"
        if grep -rqE '^[[:space:]]*renderer:[[:space:]]*NetworkManager([[:space:]]|$)' /usr/lib/netplan /lib/netplan 2>/dev/null; then
            _had_nm_lib_netplan="true"
        fi
        # Pin SSH & active networking stack packages as manually installed before
        # removing ubuntu-desktop/server meta-packages so `apt-get autoremove --purge`
        # can never reap openssh-server, netplan.io, systemd-resolved, or active
        # NetworkManager (Ubuntu 26.04 marks network-manager & systemd-resolved
        # Auto-Installed: 1 under ubuntu-desktop).
        if command -v apt-mark >/dev/null 2>&1; then
            local -a _pin_pkgs=(openssh-server netplan.io systemd-resolved cloud-guest-utils)
            if [[ "$_had_nm_lib_netplan" == "true" ]] \
               || { command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager.service 2>/dev/null; }; then
                _pin_pkgs+=(network-manager)
            fi
            local _pin_pkg _pin_status
            for _pin_pkg in "${_pin_pkgs[@]}"; do
                _pin_status="$(dpkg-query -W -f='${Status}\n' "$_pin_pkg" 2>/dev/null || true)"
                if [[ "$_pin_status" == "install ok installed" ]]; then
                    apt-mark manual "$_pin_pkg" >/dev/null 2>&1 || true
                fi
            done
        fi
        # Stop active display managers and reap lingering DM user sessions (e.g.
        # lightdm's user@<uid> slice on Debian/RockOS) before purging so package
        # postrm `deluser lightdm` does not fail with EBUSY (userdel exit 8).
        local _dm_pkg _dm_user _dm_wait
        for _dm_pkg in "${purge_list[@]}"; do
            case "$_dm_pkg" in
                lightdm|gdm3|sddm)
                    if command -v systemctl >/dev/null 2>&1; then
                        systemctl stop "${_dm_pkg}.service" >/dev/null 2>&1 || true
                        [[ "$_dm_pkg" == "gdm3" ]] && systemctl stop gdm.service >/dev/null 2>&1 || true
                    fi
                    _dm_user="$_dm_pkg"
                    [[ "$_dm_pkg" == "gdm3" ]] && _dm_user="Debian-gdm"
                    if id -u "$_dm_user" >/dev/null 2>&1; then
                        command -v loginctl >/dev/null 2>&1 && loginctl terminate-user "$_dm_user" >/dev/null 2>&1 || true
                        command -v pkill >/dev/null 2>&1 && pkill -u "$_dm_user" >/dev/null 2>&1 || true
                        if command -v pgrep >/dev/null 2>&1; then
                            for _dm_wait in 1 2 3 4 5 6; do
                                pgrep -u "$_dm_user" >/dev/null 2>&1 || break
                                sleep 0.5
                            done
                            pgrep -u "$_dm_user" >/dev/null 2>&1 && command -v pkill >/dev/null 2>&1 && pkill -9 -u "$_dm_user" >/dev/null 2>&1 || true
                        fi
                    fi
                    ;;
            esac
        done
        apt-get purge "${APT_FLAGS[@]}" "${purge_list[@]}"
        apt-get autoremove "${APT_FLAGS[@]}" --purge
        apt-get clean
        if [[ "$_had_nm_lib_netplan" == "true" ]] \
           && command -v netplan >/dev/null 2>&1 \
           && [[ -d /etc/netplan ]] \
           && command -v systemctl >/dev/null 2>&1 \
           && systemctl is-active --quiet NetworkManager.service 2>/dev/null \
           && ! grep -rqE '^[[:space:]]*renderer:[[:space:]]*NetworkManager([[:space:]]|$)' /usr/lib/netplan /lib/netplan /etc/netplan 2>/dev/null; then
            cat <<'EOF' | rvdk_atomic_write "/etc/netplan/01-rvdk-network-manager-all.yaml" 0600
# Preserved by RVDK after desktop package removal so NetworkManager keeps
# managing wired NICs across reboots when ubuntu-settings is purged.
network:
  version: 2
  renderer: NetworkManager
EOF
            netplan generate >/dev/null 2>&1 || true
            log_ok "Preserved NetworkManager Netplan renderer in /etc/netplan/01-rvdk-network-manager-all.yaml"
        fi
        log_ok "Purged ${_DISTRO_TITLE} GUI & background daemon bloat: ${purge_list[*]}"
    else
        log_skip "${_DISTRO_TITLE} desktop GUI & background bloat already absent"
    fi
}

if [[ "$DEBLOAT_ONLY" == "true" ]]; then
    declare -F rvdk_apt_normalize_mirrors >/dev/null 2>&1 && rvdk_apt_normalize_mirrors --quiet-skip
    run_headless_debloat
    declare -F rvdk_converge_apt_motd >/dev/null 2>&1 && rvdk_converge_apt_motd
    rvdk_prog 100 "${_DISTRO_TITLE} headless debloat complete"
    log_info "Day-0 ${_DISTRO_TITLE} --debloat-only complete."
    exit 0
fi

# ==============================================================================
# 0. FASTEST SIGNED HTTPS APT MIRRORS, SUDO, PERSISTENT GEODNS NTP & UTF-8 LOCALE
# ==============================================================================
rvdk_prog 5 "Probing fastest HTTPS mirrors, GeoDNS NTP & UTF-8 locale..."
if declare -F rvdk_apt_normalize_mirrors >/dev/null 2>&1; then
    rvdk_apt_normalize_mirrors
    if ! rvdk_apt_has_lists; then
        rvdk_apt_update
    fi
fi
converge_global_touch_plane

if ! command -v sudo >/dev/null 2>&1; then
    log_info "Installing missing 'sudo' package..."
    rvdk_apt_ensure sudo
    log_ok "Installed 'sudo'"
fi

if ! command -v btop >/dev/null 2>&1; then
    log_info "Installing 'btop' live system monitor..."
    if rvdk_apt_ensure btop; then
        log_ok "Installed 'btop' (run 'btop' in another session to monitor forge progress)"
    else
        log_warn "Unable to install optional 'btop' package from configured APT repositories; continuing"
    fi
fi

# Ensure batteryless RISC-V SBCs run persistent NTP pointed at global GeoDNS pools
if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    TIMESYNCD_DROPIN_FILE="/etc/systemd/timesyncd.conf.d/10-rvdk-ntp.conf"
    WANT_TIMESYNCD_DROPIN="# Managed by RVDK (os/bootstrap-apt.sh)
[Time]
NTP=0.pool.ntp.org 1.pool.ntp.org 2.pool.ntp.org 3.pool.ntp.org
FallbackNTP=time.cloudflare.com time.google.com"

    NTP_CONF_CHANGED="false"
    if [[ "${RVDK_KEEP_VENDOR_MIRRORS:-0}" != "1" && "${RVDK_KEEP_VENDOR_MIRRORS:-false}" != "true" ]]; then
        if ! printf '%s\n' "$WANT_TIMESYNCD_DROPIN" | cmp -s - "$TIMESYNCD_DROPIN_FILE" 2>/dev/null; then
            printf '%s\n' "$WANT_TIMESYNCD_DROPIN" | rvdk_atomic_write "$TIMESYNCD_DROPIN_FILE" 0644
            NTP_CONF_CHANGED="true"
        fi

        for _chrony_cfg in /etc/chrony/chrony.conf /etc/chrony.conf; do
            [[ -f "$_chrony_cfg" ]] || continue
            if grep -Eq '^[[:space:]]*(pool|server)[[:space:]]+([^[:space:]]*\.cn\.pool\.ntp\.org|ntp[0-9]*\.aliyun\.com|ntp[0-9]*\.tencent\.com|time[0-9]*\.cloud\.tencent\.com|ntp\.ntsc\.ac\.cn|time\.ustc\.edu\.cn)' "$_chrony_cfg" 2>/dev/null; then
                mkdir -p /var/lib/rvdk/backups/ntp
                [[ -f "/var/lib/rvdk/backups/ntp/$(basename "$_chrony_cfg").orig" ]] || cp -a "$_chrony_cfg" "/var/lib/rvdk/backups/ntp/$(basename "$_chrony_cfg").orig" 2>/dev/null || true
                _new_chrony="$(sed -E 's@^([[:space:]]*(pool|server)[[:space:]]+)([^[:space:]]*\.cn\.pool\.ntp\.org|ntp[0-9]*\.aliyun\.com|ntp[0-9]*\.tencent\.com|time[0-9]*\.cloud\.tencent\.com|ntp\.ntsc\.ac\.cn|time\.ustc\.edu\.cn)@pool pool.ntp.org@' "$_chrony_cfg")"
                printf '%s\n' "$_new_chrony" | rvdk_atomic_write "$_chrony_cfg" 0644
                systemctl restart chrony.service 2>/dev/null || systemctl restart chronyd.service 2>/dev/null || true
                NTP_CONF_CHANGED="true"
            fi
        done
    fi

    _ACTIVE_NTP=""
    for _ntp_svc in systemd-timesyncd.service chrony.service chronyd.service ntpsec.service ntp.service ntpd.service; do
        if systemctl is-active --quiet "$_ntp_svc" 2>/dev/null; then
            _ACTIVE_NTP="$_ntp_svc"
            break
        fi
    done
    if [[ -n "$_ACTIVE_NTP" ]]; then
        if [[ "$NTP_CONF_CHANGED" == "true" && "$_ACTIVE_NTP" == "systemd-timesyncd.service" ]]; then
            systemctl restart systemd-timesyncd.service 2>/dev/null || true
            log_ok "Configured GeoDNS NTP pools (${TIMESYNCD_DROPIN_FILE}) and reloaded systemd-timesyncd"
        elif [[ "$NTP_CONF_CHANGED" == "true" ]]; then
            log_ok "Configured GeoDNS NTP pools (${_ACTIVE_NTP})"
        else
            log_skip "GeoDNS NTP time synchronization already active (${_ACTIVE_NTP})"
        fi
    else
        log_info "Enabling persistent GeoDNS NTP synchronization (systemd-timesyncd)..."
        if [[ ! -x /lib/systemd/systemd-timesyncd && ! -x /usr/lib/systemd/systemd-timesyncd ]]; then
            rvdk_apt_ensure systemd-timesyncd
        fi
        systemctl unmask systemd-timesyncd.service >/dev/null 2>&1 || true
        systemctl enable --now systemd-timesyncd.service >/dev/null 2>&1 || true
        command -v timedatectl >/dev/null 2>&1 && timedatectl set-ntp true >/dev/null 2>&1 || true
        log_ok "Enabled persistent GeoDNS NTP synchronization (systemd-timesyncd.service)"
    fi

    # Refresh systemd clock-epoch / fake-hwclock / timesync floor so clean & unclean reboots never regress to factory image build dates
    _now_epoch="$(date -u +%s 2>/dev/null || echo 0)"
    if [[ "$_now_epoch" =~ ^[0-9]+$ ]] && (( _now_epoch >= 1767225600 )); then
        if [[ -d /usr/lib && ! -L /usr/lib ]]; then
            touch /usr/lib/clock-epoch 2>/dev/null || true
            chmod 0644 /usr/lib/clock-epoch 2>/dev/null || true
        fi
        if [[ -f /etc/fake-hwclock.data ]] || command -v fake-hwclock >/dev/null 2>&1; then
            date -u '+%Y-%m-%d %H:%M:%S' | rvdk_atomic_write /etc/fake-hwclock.data 0644 2>/dev/null || true
        fi
        if [[ -d /var/lib/systemd/timesync ]]; then
            touch /var/lib/systemd/timesync/clock 2>/dev/null || true
        fi
    fi
fi

if [[ "$FIX_LOCALE" == "true" ]]; then
    if { locale -a 2>/dev/null || true; } | grep -qiE '^en_US\.utf-?8$'; then
        export LANG="en_US.UTF-8" LC_ALL="en_US.UTF-8"
        log_skip "Locale en_US.UTF-8 is already generated"
    else
        log_info "Generating en_US.UTF-8 locale..."
        rvdk_apt_ensure locales
        if [[ -f /etc/locale.gen ]]; then
            _new_loc="$(sed 's/^# *en_US\.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen)"
            printf '%s\n' "$_new_loc" | rvdk_atomic_write /etc/locale.gen 0644
        fi
        locale-gen en_US.UTF-8
        update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 2>/dev/null || true
        _gen_locales="$(locale -a 2>/dev/null || true)"
        if grep -qx 'en_US\.UTF-8' <<< "$_gen_locales"; then
            export LANG="en_US.UTF-8" LC_ALL="en_US.UTF-8"
        elif grep -qx 'en_US\.utf8' <<< "$_gen_locales"; then
            export LANG="en_US.utf8" LC_ALL="en_US.utf8"
        elif grep -qiE '^C\.utf-?8$' <<< "$_gen_locales"; then
            export LANG="C.UTF-8" LC_ALL="C.UTF-8"
        fi
        log_ok "Configured en_US.UTF-8 locale"
    fi
fi

# ==============================================================================
# 1. USER, SSH KEYS, PASSWORD POLICY, GROUPS & NOPASSWD SUDO PROVISIONING
# ==============================================================================
_rvdk_has_controlling_tty() {
    # On Linux, /dev/tty is mode 0666 so `-r /dev/tty` is true even without a
    # controlling terminal (cron, CI, `ssh -T`). Probing an open in a subshell
    # fails cleanly with ENXIO when no TTY is attached.
    (: < /dev/tty) 2>/dev/null
}

rvdk_prog 20 "Converging user & sudoers (${TARGET_USER:-skip})..."
if [[ -n "$TARGET_USER" ]]; then
    log_info "Processing user configuration for '${TARGET_USER}'..."
    USER_CREATED="false"

    if id -u "$TARGET_USER" >/dev/null 2>&1; then
        log_skip "User '${TARGET_USER}' already exists"
    else
        log_info "Creating operator user '${TARGET_USER}'..."
        useradd -m -s /bin/bash "$TARGET_USER"
        USER_CREATED="true"
        log_ok "Created user '${TARGET_USER}'"
    fi

    # Inherit SSH authorized_keys from invoking sudo user or root before deciding
    # password state so key-seeded headless bringups stay non-interactive.
    TARGET_HOME="$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || echo "/home/${TARGET_USER}")"
    TARGET_GRP="$(id -gn "$TARGET_USER" 2>/dev/null || echo "$TARGET_USER")"
    if [[ -d "$TARGET_HOME" && ! -s "${TARGET_HOME}/.ssh/authorized_keys" ]]; then
        SRC_AUTH_KEYS=""
        if [[ -n "${REAL_HOME:-}" && -s "${REAL_HOME}/.ssh/authorized_keys" ]]; then
            SRC_AUTH_KEYS="${REAL_HOME}/.ssh/authorized_keys"
        elif [[ -s /root/.ssh/authorized_keys ]]; then
            SRC_AUTH_KEYS="/root/.ssh/authorized_keys"
        fi
        if [[ -n "$SRC_AUTH_KEYS" ]]; then
            install -d -m 0700 -o "$TARGET_USER" -g "$TARGET_GRP" "${TARGET_HOME}/.ssh"
            install -m 0600 -o "$TARGET_USER" -g "$TARGET_GRP" "$SRC_AUTH_KEYS" "${TARGET_HOME}/.ssh/authorized_keys"
            log_ok "Seeded ${TARGET_HOME}/.ssh/authorized_keys from ${SRC_AUTH_KEYS}"
        fi
    fi

    if [[ "$USER_CREATED" == "true" ]]; then
        HAS_AUTH_KEYS="false"
        [[ -s "${TARGET_HOME}/.ssh/authorized_keys" ]] && HAS_AUTH_KEYS="true"

        SHOULD_PROMPT_PW="false"
        if [[ "$PROMPT_PASSWORD" == "true" ]]; then
            SHOULD_PROMPT_PW="true"
        elif [[ "$PROMPT_PASSWORD" == "auto" && "$HAS_AUTH_KEYS" != "true" ]]; then
            SHOULD_PROMPT_PW="true"
        fi

        if [[ "$SHOULD_PROMPT_PW" == "true" ]]; then
            if _rvdk_has_controlling_tty; then
                if [[ "$HAS_AUTH_KEYS" != "true" ]]; then
                    log_info "No SSH authorized_keys found for '${TARGET_USER}'; set a login password:"
                else
                    log_info "Set a login password for '${TARGET_USER}':"
                fi
                if passwd "$TARGET_USER" < /dev/tty; then
                    log_ok "Configured login password for '${TARGET_USER}'"
                else
                    passwd -l "$TARGET_USER" >/dev/null 2>&1 || true
                    log_warn "Password prompt for '${TARGET_USER}' did not complete; password remains locked (run 'sudo passwd ${TARGET_USER}' or install ~/.ssh/authorized_keys before logging in)"
                fi
            else
                passwd -l "$TARGET_USER" >/dev/null 2>&1 || true
                if [[ "$HAS_AUTH_KEYS" != "true" ]]; then
                    log_warn "No controlling TTY and no SSH authorized_keys for '${TARGET_USER}'; password locked (run 'sudo passwd ${TARGET_USER}' or install ~/.ssh/authorized_keys before logging in)"
                else
                    log_skip "No controlling TTY for --prompt-password; keeping '${TARGET_USER}' password locked (SSH keys present)"
                fi
            fi
        else
            passwd -l "$TARGET_USER" >/dev/null 2>&1 || true
            if [[ "$HAS_AUTH_KEYS" == "true" ]]; then
                log_skip "SSH authorized_keys present for '${TARGET_USER}'; keeping password locked for key-only auth"
            else
                log_ok "Locked password for headless user '${TARGET_USER}' (--no-prompt-password)"
            fi
        fi
    fi

    for grp in "${DEFAULT_GROUPS[@]}"; do
        if getent group "$grp" >/dev/null 2>&1; then
            if id -nG "$TARGET_USER" | tr ' ' '\n' | grep -qx "$grp"; then
                log_skip "User '${TARGET_USER}' is already in group '${grp}'"
            else
                usermod -aG "$grp" "$TARGET_USER"
                log_ok "Added '${TARGET_USER}' to group '${grp}'"
            fi
        fi
    done
fi

if [[ "$NOPASSWD_SUDO" == "true" ]]; then
    SUDOERS_FILE="/etc/sudoers.d/010_${TARGET_USER}-nopasswd"
    SUDOERS_RULE="${TARGET_USER} ALL=(ALL) NOPASSWD: ALL"

    if [[ -f "$SUDOERS_FILE" ]] && grep -qxF "$SUDOERS_RULE" "$SUDOERS_FILE" && [[ "$(stat -c "%a" "$SUDOERS_FILE")" == "440" ]]; then
        log_skip "Passwordless sudo already active at ${SUDOERS_FILE}"
    else
        mkdir -p /etc/sudoers.d
        _TMP_SUDO_CLEANUP=""
        _rvdk_cleanup_tmp_sudo() {
            if [[ -n "${_TMP_SUDO_CLEANUP:-}" ]]; then
                rm -f "$_TMP_SUDO_CLEANUP" 2>/dev/null || true
                _TMP_SUDO_CLEANUP=""
            fi
        }
        if declare -F rvdk_register_cleanup >/dev/null 2>&1; then
            rvdk_register_cleanup _rvdk_cleanup_tmp_sudo
        elif [[ -z "$(trap -p EXIT 2>/dev/null || true)" ]]; then
            trap '_rvdk_cleanup_tmp_sudo' EXIT
            trap '_rvdk_cleanup_tmp_sudo; trap - INT; kill -INT $$' INT
            trap '_rvdk_cleanup_tmp_sudo; trap - TERM; kill -TERM $$' TERM
        fi
        [[ -z "${_RVDK_TMPFILES+x}" ]] && _RVDK_TMPFILES=()

        TMP_SUDO="$(mktemp "/etc/sudoers.d/.010_${TARGET_USER}.rvdk.XXXXXX")"
        _TMP_SUDO_CLEANUP="$TMP_SUDO"
        _RVDK_TMPFILES+=("$TMP_SUDO")

        if ! printf '%s\n' "$SUDOERS_RULE" > "$TMP_SUDO" \
            || ! chmod 0440 "$TMP_SUDO" \
            || ! chown root:root "$TMP_SUDO"; then
            _rvdk_cleanup_tmp_sudo
            log_fatal "Failed to stage sudoers temp file ${TMP_SUDO}!"
        fi

        if visudo -cf "$TMP_SUDO" >/dev/null 2>&1; then
            if ! mv -f "$TMP_SUDO" "$SUDOERS_FILE"; then
                _rvdk_cleanup_tmp_sudo
                log_fatal "Failed to install ${SUDOERS_FILE}!"
            fi
            _TMP_SUDO_CLEANUP=""
            log_ok "Configured passwordless sudo in ${SUDOERS_FILE}"
        else
            _rvdk_cleanup_tmp_sudo
            log_fatal "Generated sudoers rule failed visudo syntax validation!"
        fi
    fi
fi

# ==============================================================================
# 2. HOSTNAME CONFIGURATION (RFC-1123 + ATOMIC /etc/hosts CONVERGENCE)
# ==============================================================================
rvdk_prog 40 "Configuring system hostname (${TARGET_HOSTNAME:-current})..."
if [[ -n "$TARGET_HOSTNAME" ]]; then
    CURRENT_HOSTNAME="$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo localhost)"

    if [[ "$CURRENT_HOSTNAME" == "$TARGET_HOSTNAME" ]]; then
        log_skip "System hostname is already '${TARGET_HOSTNAME}'"
    else
        if command -v hostnamectl >/dev/null 2>&1 && systemctl is-system-running >/dev/null 2>&1; then
            hostnamectl set-hostname "$TARGET_HOSTNAME"
        else
            printf '%s\n' "$TARGET_HOSTNAME" | rvdk_atomic_write /etc/hostname 0644
            hostname "$TARGET_HOSTNAME" 2>/dev/null || true
        fi
        log_ok "Updated system hostname: '${CURRENT_HOSTNAME}' -> '${TARGET_HOSTNAME}'"
    fi

    if awk -v h="$TARGET_HOSTNAME" '!/^[[:space:]]*#/ { for (i=2; i<=NF; i++) if ($i == h) found=1 } END { exit !found }' /etc/hosts 2>/dev/null; then
        log_skip "'${TARGET_HOSTNAME}' is already mapped in /etc/hosts"
    else
        NEW_HOSTS="$(awk -v old="$CURRENT_HOSTNAME" -v new="$TARGET_HOSTNAME" '
            BEGIN { updated = 0 }
            /^[[:space:]]*#/ { print; next }
            $1 == "127.0.1.1" {
                printf "127.0.1.1\t%s\n", new
                updated = 1
                next
            }
            old != "" && old != "localhost" {
                changed = 0
                for (i = 2; i <= NF; i++) {
                    if ($i == old) { $i = new; changed = 1; updated = 1 }
                }
                if (changed) { print; next }
            }
            { print }
            END {
                if (!updated) {
                    printf "127.0.1.1\t%s\n", new
                }
            }
        ' /etc/hosts)"
        printf '%s\n' "$NEW_HOSTS" | rvdk_atomic_write /etc/hosts 0644
        log_ok "Converged /etc/hosts mapping for '${TARGET_HOSTNAME}'"
    fi
fi

# ==============================================================================
# 3. HEADLESS TARGET, SNAPD ERADICATION & DESKTOP GUI PURGE
# ==============================================================================
run_headless_debloat

# ==============================================================================
# 4. RVDK IPv4 IP-OPTIONS PREROUTING DROP GUARD (`ip hdrlength > 20B`) & MPTCP LOCKDOWN
#    Ordered After=nftables.service + nftables ExecStartPost/ExecReload hooks so
#    `flush ruleset` in /etc/nftables.conf cannot wipe `table ip rvdk_net_guard`.
# ==============================================================================
rvdk_prog 85 "Converging rvdk-net-guard IPv4 IP-options & MPTCP guard..."

# Retire legacy synthetic cve-2026-98432* units/files/tables on upgrade
LEGACY_GUARD_REMOVED="false"
if [[ -f /etc/systemd/system/cve-2026-98432-guard.service ]]; then
    if [[ -d /run/systemd/system ]]; then
        systemctl disable --now cve-2026-98432-guard.service >/dev/null 2>&1 || true
    elif command -v systemctl >/dev/null 2>&1; then
        systemctl disable cve-2026-98432-guard.service >/dev/null 2>&1 || true
    fi
    rm -f /etc/systemd/system/cve-2026-98432-guard.service
    LEGACY_GUARD_REMOVED="true"
fi
for _legacy_gf in \
    /etc/sysctl.d/99-cve-2026-98432-tcp.conf \
    /etc/nftables.d/10-cve-2026-98432.nft \
    /etc/nftables.d/cve-2026-98432.nft \
    /etc/systemd/system/nftables.service.d/90-rvdk-cve-2026-98432.conf; do
    if [[ -f "$_legacy_gf" ]]; then
        rm -f "$_legacy_gf"
        LEGACY_GUARD_REMOVED="true"
    fi
done
if [[ -d /run/systemd/system ]] && command -v nft >/dev/null 2>&1 && nft list table ip cve_2026_98432 >/dev/null 2>&1; then
    nft delete table ip cve_2026_98432 2>/dev/null || true
    LEGACY_GUARD_REMOVED="true"
fi
if [[ "$LEGACY_GUARD_REMOVED" == "true" && -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload 2>/dev/null || true
fi

if [[ "$SKIP_NET_GUARD" == "true" ]]; then
    log_skip "Skipped rvdk-net-guard IPv4 IP-options & MPTCP lockdown (--skip-net-guard)"
else
    SYSCTL_GUARD_FILE="/etc/sysctl.d/99-rvdk-net-guard.conf"
    NFT_GUARD_FILE="/etc/nftables.d/10-rvdk-ip-options.nft"
    UNIT_GUARD_FILE="/etc/systemd/system/rvdk-net-guard.service"
    NFT_DROPIN_DIR="/etc/systemd/system/nftables.service.d"
    NFT_DROPIN_FILE="${NFT_DROPIN_DIR}/90-rvdk-net-guard.conf"

    WANT_SYSCTL_GUARD="# Managed by RVDK (os/bootstrap-apt.sh)
# IPv4 IP-Options Prerouting Drop Guard (ip hdrlength > 20B) & MPTCP Lockdown
-net.mptcp.enabled = 0
-net.ipv4.tcp_migrate_req = 0"

    WANT_NFT_GUARD="add table ip rvdk_net_guard
flush table ip rvdk_net_guard
add chain ip rvdk_net_guard pre { type filter hook prerouting priority -300; policy accept; }
add rule ip rvdk_net_guard pre meta l4proto tcp ip hdrlength gt 5 counter drop"

    WANT_UNIT_GUARD="[Unit]
Description=RVDK IPv4 IP-Options Prerouting Drop Guard (ip hdrlength > 20B) & MPTCP Lockdown
DefaultDependencies=no
After=nftables.service
Before=network-pre.target
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/nft -f ${NFT_GUARD_FILE}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target"

    WANT_NFT_DROPIN="[Service]
ExecStartPost=-/usr/sbin/nft -f ${NFT_GUARD_FILE}
ExecReload=
ExecReload=/usr/sbin/nft -f /etc/nftables.conf
ExecReload=-/usr/sbin/nft -f ${NFT_GUARD_FILE}"

    GUARD_CHANGED="false"
    if ! printf '%s\n' "$WANT_SYSCTL_GUARD" | cmp -s - "$SYSCTL_GUARD_FILE" 2>/dev/null; then
        printf '%s\n' "$WANT_SYSCTL_GUARD" | rvdk_atomic_write "$SYSCTL_GUARD_FILE" 0644
        sysctl -e -p "$SYSCTL_GUARD_FILE" >/dev/null 2>&1 || sysctl -p "$SYSCTL_GUARD_FILE" >/dev/null 2>&1 || true
        GUARD_CHANGED="true"
    fi

    if ! command -v nft >/dev/null 2>&1; then
        rvdk_apt_ensure nftables
    fi

    mkdir -p /etc/nftables.d "$NFT_DROPIN_DIR"

    if ! printf '%s\n' "$WANT_NFT_GUARD" | cmp -s - "$NFT_GUARD_FILE" 2>/dev/null; then
        printf '%s\n' "$WANT_NFT_GUARD" | rvdk_atomic_write "$NFT_GUARD_FILE" 0644
        GUARD_CHANGED="true"
    fi

    if ! printf '%s\n' "$WANT_UNIT_GUARD" | cmp -s - "$UNIT_GUARD_FILE" 2>/dev/null; then
        printf '%s\n' "$WANT_UNIT_GUARD" | rvdk_atomic_write "$UNIT_GUARD_FILE" 0644
        GUARD_CHANGED="true"
    fi

    if ! printf '%s\n' "$WANT_NFT_DROPIN" | cmp -s - "$NFT_DROPIN_FILE" 2>/dev/null; then
        printf '%s\n' "$WANT_NFT_DROPIN" | rvdk_atomic_write "$NFT_DROPIN_FILE" 0644
        GUARD_CHANGED="true"
    fi

    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        if [[ "$GUARD_CHANGED" == "true" ]] \
           || ! systemctl is-active --quiet rvdk-net-guard.service 2>/dev/null \
           || ! systemctl is-enabled --quiet rvdk-net-guard.service 2>/dev/null \
           || ! nft list table ip rvdk_net_guard >/dev/null 2>&1; then
            nft -f "$NFT_GUARD_FILE"
            systemctl daemon-reload
            systemctl enable --now rvdk-net-guard.service >/dev/null
            log_ok "Configured persistent rvdk-net-guard IPv4 IP-Options Prerouting Drop Guard (ip hdrlength > 20B) & MPTCP Lockdown"
        else
            log_skip "rvdk-net-guard IPv4 IP-Options Prerouting Drop Guard & MPTCP Lockdown already converged"
        fi
    else
        if command -v systemctl >/dev/null 2>&1; then
            if ! systemctl is-enabled --quiet rvdk-net-guard.service 2>/dev/null; then
                if systemctl enable rvdk-net-guard.service >/dev/null 2>&1; then
                    GUARD_CHANGED="true"
                else
                    log_warn "Non-systemd/chroot rootfs; could not offline-enable rvdk-net-guard.service"
                fi
            fi
        fi
        if [[ "$GUARD_CHANGED" == "true" ]]; then
            log_ok "Configured offline rvdk-net-guard IPv4 IP-Options Prerouting Drop Guard (ip hdrlength > 20B) & MPTCP Lockdown"
        else
            log_skip "rvdk-net-guard IPv4 IP-Options Prerouting Drop Guard & MPTCP Lockdown already converged (offline)"
        fi
    fi
fi

# ==============================================================================
# 5. UNIFIED RVDK LOGIN HEADER (`/etc/update-motd.d/10-rvdk-motd`)
# ==============================================================================
rvdk_prog 95 "Converging RVDK login MOTD header..."
if declare -F rvdk_converge_apt_motd >/dev/null 2>&1; then
    rvdk_converge_apt_motd
fi

rvdk_prog 100 "${_DISTRO_TITLE} Day-0 OS normalization complete"
log_info "Day-0 ${_DISTRO_TITLE} bootstrap complete."
