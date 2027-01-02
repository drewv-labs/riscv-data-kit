#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK CLI & Engine Installer
# Path: riscv-data-kit/install-cli.sh
# Description: Stages the riscv-data-kit engine and caches strictly in system
#              space (/usr/local/share/rvdk/engine, /etc/rvdk, /var/cache/rvdk)
#              with zero ~/.rvdk user-home footprint, and links /usr/bin/rvdk +
#              /usr/local/bin/rvdk without modifying OS/BSP state.
#
# Usage:
#   curl -fsSL https://rvdk.drewv-labs.dev/install-cli.sh | sudo bash
# ==============================================================================

# Re-exec under bash if invoked via zsh (requires a file path on disk)
if [[ -n "${ZSH_VERSION:-}" ]]; then
    case "${0:-}" in
        zsh|-zsh|*/zsh|*/-zsh|zsh[0-9]*|*/zsh[0-9]*) ;;
        *)
            if [[ -f "${0:-}" ]]; then
                exec bash "$0" "$@"
            fi
            ;;
    esac
    printf '[FAIL] %s\n' "This script requires bash. When piping over stdin, run: curl ... | sudo bash" >&2
    exit 1
fi
set -Eeuo pipefail

if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    SCRIPT_SELF="${BASH_SOURCE[0]}"
elif [[ -n "${ZSH_VERSION:-}" && "${0:-}" != "zsh" && "${0:-}" != "-zsh" && -f "${0:-}" ]]; then
    SCRIPT_SELF="$0"
else
    SCRIPT_SELF=""
fi

for _arg in "$@"; do
    if [[ "$_arg" == "-h" || "$_arg" == "--help" ]]; then
        cat <<'EOF'
Usage:
  curl -fsSL https://rvdk.drewv-labs.dev/install-cli.sh | sudo bash [-s -- --quiet]

Options:
  -q, --quiet               Suppress post-install banner
      --branch <branch>     Track a specific git branch (default: main)
      --ref <tag|commit>    Pin engine checkout to an immutable tag or commit SHA
      --from-local <dir>    Stage engine directly from a local directory (offline / ssh-install)
      --version-label <id>  Record version/commit label when installing from a non-git local dir
  -h, --help                Show this help message and exit
EOF
        exit 0
    fi
done

_REPO_ROOT=""
if [[ -n "$SCRIPT_SELF" && -f "$SCRIPT_SELF" ]]; then
    _REPO_ROOT="$(cd "$(dirname "$SCRIPT_SELF")" && pwd)"
fi

# @RVDK_INLINE_LIBS: common
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_REPO_ROOT" && -f "${_REPO_ROOT}/src/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_REPO_ROOT}/src/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:CLI]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
        rvdk_sanitize_locale() { export LANG="C" LC_ALL="C"; }
        rvdk_resolve_caller() { REAL_USER="${SUDO_USER:-root}"; REAL_GRP="root"; REAL_HOME="/root"; }
        rvdk_atomic_write() {
            local _dst="$1" _mode="${2:-0644}" _tmp
            _tmp="$(mktemp "$(dirname "$_dst")/.$(basename "$_dst").rvdk.XXXXXX")"
            cat > "$_tmp"
            chmod "$_mode" "$_tmp"
            mv -f "$_tmp" "$_dst"
        }
        rvdk_sync_cold_clock() { :; }
        rvdk_sudo_preserve() { sudo "$@"; }
    fi
fi

if [[ $EUID -ne 0 ]]; then
    if [[ -n "$SCRIPT_SELF" && -f "$SCRIPT_SELF" ]] && command -v sudo >/dev/null 2>&1; then
        _rvdk_sudo_rc=0
        rvdk_sudo_preserve bash "$SCRIPT_SELF" "$@" || _rvdk_sudo_rc=$?
        exit "$_rvdk_sudo_rc"
    else
        echo "[RVDK:FATAL] Pipe into 'sudo bash': curl -fsSL https://rvdk.drewv-labs.dev/install-cli.sh | sudo bash" >&2
        exit 1
    fi
fi

# Enforce 022 umask so system directories and cloned scripts remain 0755/0644
# even on hardened root environments with umask 077/027.
umask 022

if ! typeset -f rvdk_assert_safe_managed_dir >/dev/null 2>&1; then
    rvdk_assert_safe_managed_dir() {
        local raw_path="${1:-}"
        local var_name="${2:-PATH}"

        if [[ -z "$raw_path" || "$raw_path" != /* ]]; then
            log_fatal "Unsafe ${var_name}: '${raw_path}' must be a non-empty absolute path."
        fi
        if [[ "$raw_path" =~ [[:cntrl:]] ]]; then
            log_fatal "Unsafe ${var_name}: '${raw_path}' contains control characters."
        fi

        local norm="$raw_path"
        while [[ "$norm" == *//* ]]; do
            norm="${norm//\/\///}"
        done
        while [[ "$norm" != "/" && "$norm" == */ ]]; do
            norm="${norm%/}"
        done

        if [[ "$norm" == "/" ]]; then
            log_fatal "Unsafe ${var_name}: '${raw_path}' resolves to root '/'."
        fi

        local comp_count=0 seg rest="${norm#/}"
        while [[ -n "$rest" ]]; do
            if [[ "$rest" == */* ]]; then
                seg="${rest%%/*}"
                rest="${rest#*/}"
            else
                seg="$rest"
                rest=""
            fi
            [[ -z "$seg" ]] && continue
            if [[ "$seg" == "." || "$seg" == ".." ]]; then
                log_fatal "Unsafe ${var_name}: '${raw_path}' contains '.' or '..' traversal segment."
            fi
            comp_count=$(( comp_count + 1 ))
        done

        if [[ -L "$raw_path" || -L "$norm" ]]; then
            log_fatal "Unsafe ${var_name}: '${raw_path}' is a symbolic link."
        fi

        if (( comp_count < 2 )); then
            log_fatal "Unsafe ${var_name}: '${raw_path}' must have at least 2 path components."
        fi

        if [[ -n "${REAL_HOME:-}" ]]; then
            local norm_home="$REAL_HOME"
            while [[ "$norm_home" == *//* ]]; do
                norm_home="${norm_home//\/\///}"
            done
            while [[ "$norm_home" != "/" && "$norm_home" == */ ]]; do
                norm_home="${norm_home%/}"
            done
            if [[ "$norm" == "$norm_home" ]]; then
                log_fatal "Unsafe ${var_name}: '${raw_path}' resolves to user home '${norm_home}'."
            fi
        fi

        case "$norm" in
            /usr|/usr/local|/usr/local/share|/var|/var/cache|/var/lib|/etc|/home|/root|/opt|/tmp)
                log_fatal "Unsafe ${var_name}: '${raw_path}' is a protected system directory."
                ;;
        esac

        return 0
    }
fi

rvdk_log_init "RVDK:CLI"
rvdk_sanitize_locale
rvdk_resolve_caller

LEGACY_HOME_RVDK="${REAL_HOME}/.rvdk"
SYS_ETC_DIR="/etc/rvdk"
CACHE_DIR="${RVDK_CACHE_DIR:-/var/cache/rvdk}"
ENGINE_DIR="${RVDK_ENGINE_DIR:-/usr/local/share/rvdk/engine}"
rvdk_assert_safe_managed_dir "$CACHE_DIR" "RVDK_CACHE_DIR"
rvdk_assert_safe_managed_dir "$ENGINE_DIR" "RVDK_ENGINE_DIR"
while [[ "$CACHE_DIR" == *//* ]]; do CACHE_DIR="${CACHE_DIR//\/\///}"; done
while [[ "$CACHE_DIR" != "/" && "$CACHE_DIR" == */ ]]; do CACHE_DIR="${CACHE_DIR%/}"; done
while [[ "$ENGINE_DIR" == *//* ]]; do ENGINE_DIR="${ENGINE_DIR//\/\///}"; done
while [[ "$ENGINE_DIR" != "/" && "$ENGINE_DIR" == */ ]]; do ENGINE_DIR="${ENGINE_DIR%/}"; done
ENGINE_PARENT="$(dirname "$ENGINE_DIR")"
REPO_URL="${RVDK_REPO_URL:-https://github.com/drewv-labs/riscv-data-kit.git}"
REPO_BRANCH="${RVDK_BRANCH:-main}"
REPO_REF="${RVDK_REF:-}"
LOCAL_SRC_DIR=""
VERSION_LABEL=""
QUIET_MODE="false"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -q|--quiet)
            QUIET_MODE="true"
            shift
            ;;
        --branch)
            [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '--branch' requires a branch name."
            REPO_BRANCH="$2"
            shift 2
            ;;
        --branch=*)
            REPO_BRANCH="${1#*=}"
            [[ -n "$REPO_BRANCH" ]] || log_fatal "Option '--branch' requires a branch name."
            shift
            ;;
        --ref)
            [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '--ref' requires a tag or commit SHA."
            REPO_REF="$2"
            shift 2
            ;;
        --ref=*)
            REPO_REF="${1#*=}"
            [[ -n "$REPO_REF" ]] || log_fatal "Option '--ref' requires a tag or commit SHA."
            shift
            ;;
        --from-local)
            [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '--from-local' requires a directory path."
            LOCAL_SRC_DIR="$2"
            shift 2
            ;;
        --from-local=*)
            LOCAL_SRC_DIR="${1#*=}"
            [[ -n "$LOCAL_SRC_DIR" ]] || log_fatal "Option '--from-local' requires a directory path."
            shift
            ;;
        --version-label)
            [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '--version-label' requires a version string."
            VERSION_LABEL="$2"
            shift 2
            ;;
        --version-label=*)
            VERSION_LABEL="${1#*=}"
            [[ -n "$VERSION_LABEL" ]] || log_fatal "Option '--version-label' requires a version string."
            shift
            ;;
        *)
            log_fatal "Unknown argument: $1 (try --help)"
            ;;
    esac
done

if [[ ! "$REPO_BRANCH" =~ ^[a-zA-Z0-9._/-]+$ || "$REPO_BRANCH" == -* || "$REPO_BRANCH" == *".."* ]]; then
    log_fatal "Invalid RVDK_BRANCH name: '${REPO_BRANCH}'."
fi
if [[ -n "$REPO_REF" ]] && [[ ! "$REPO_REF" =~ ^[a-zA-Z0-9._/-]+$ || "$REPO_REF" == -* || "$REPO_REF" == *".."* ]]; then
    log_fatal "Invalid --ref value: '${REPO_REF}'."
fi
if [[ -n "$VERSION_LABEL" && ! "$VERSION_LABEL" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    log_fatal "Invalid --version-label value: '${VERSION_LABEL}'."
fi
if [[ -n "$LOCAL_SRC_DIR" ]]; then
    if [[ ! -d "$LOCAL_SRC_DIR" || -L "$LOCAL_SRC_DIR" ]]; then
        log_fatal "Invalid --from-local directory (missing or symlink): '${LOCAL_SRC_DIR}'."
    fi
    LOCAL_SRC_DIR="$(cd "$LOCAL_SRC_DIR" && pwd)"
    if [[ ! -f "${LOCAL_SRC_DIR}/bootstrap.sh" || ! -f "${LOCAL_SRC_DIR}/install-cli.sh" || ! -f "${LOCAL_SRC_DIR}/src/lib/common.sh" ]]; then
        log_fatal "--from-local directory '${LOCAL_SRC_DIR}' is missing RVDK engine entrypoints."
    fi
fi

# 0. Recover cold-RTC clocks (< 2026-01-01 floor) on batteryless Linux SBCs
#    monotonically before APT InRelease validation or git HTTPS transport runs.
rvdk_sync_cold_clock

# 0b. Probe fastest signed HTTPS mirrors on first run (or normalize factory CN
#     mirrors onto canonical global endpoints when offline / before curl exists)
#     BEFORE Day-0 prerequisite installs (`git`, `curl`, `bash`) touch APT/opkg/apk.
normalize_pkg_mirrors_early() {
    [[ "$(uname -s)" == "Linux" ]] || return 0
    if [[ "${RVDK_KEEP_VENDOR_MIRRORS:-0}" == "1" || "${RVDK_KEEP_VENDOR_MIRRORS:-false}" == "true" ]]; then
        return 0
    fi

    local cn_hosts=""
    if typeset -f rvdk_cn_mirror_hosts_regex >/dev/null 2>&1; then
        cn_hosts="$(rvdk_cn_mirror_hosts_regex)"
    fi
    [[ -n "$cn_hosts" ]] || return 0
    local scheme="http"
    [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/ssl/certs/ca-bundle.crt ]] && scheme="https"

    local has_probe_helpers="false"
    if typeset -f rvdk_known_mirror_bases_regex >/dev/null 2>&1 \
        && typeset -f rvdk_probe_fastest_mirror >/dev/null 2>&1 \
        && typeset -f rvdk_mirrors_load_cache >/dev/null 2>&1; then
        has_probe_helpers="true"
        rvdk_mirrors_load_cache || true
    fi

    if command -v apt-get >/dev/null 2>&1; then
        local src_files=() f
        [[ -f /etc/apt/sources.list ]] && src_files+=("/etc/apt/sources.list")
        if [[ -d /etc/apt/sources.list.d ]]; then
            while IFS= read -r f; do
                [[ -n "$f" ]] && src_files+=("$f")
            done < <(find /etc/apt/sources.list.d -maxdepth 1 -type f \( -name '*.list' -o -name '*.sources' \) 2>/dev/null | LC_ALL=C sort)
        fi

        local deb_base="deb.debian.org/debian"
        local deb_sec_base="security.debian.org/debian-security"
        local ub_ports_base="ports.ubuntu.com/ubuntu-ports"
        local ub_base="archive.ubuntu.com/ubuntu"
        local deb_sec_re="" deb_re="" ub_ports_re="" ub_re=""
        local early_probed="false"

        if [[ "$has_probe_helpers" == "true" && ${#src_files[@]} -gt 0 ]]; then
            deb_sec_re="$(rvdk_known_mirror_bases_regex debian-security)"
            deb_re="$(rvdk_known_mirror_bases_regex debian)"
            ub_ports_re="$(rvdk_known_mirror_bases_regex ubuntu-ports)"
            ub_re="$(rvdk_known_mirror_bases_regex ubuntu)"

            local os_codename="" ub_codename="" arch=""
            if [[ -r /etc/os-release ]]; then
                os_codename="$(awk -F= '/^VERSION_CODENAME=/ {gsub(/["'\'']/, "", $2); print tolower($2); exit}' /etc/os-release 2>/dev/null || true)"
                ub_codename="$(awk -F= '/^UBUNTU_CODENAME=/ {gsub(/["'\'']/, "", $2); print tolower($2); exit}' /etc/os-release 2>/dev/null || true)"
                [[ -z "$os_codename" && -n "$ub_codename" ]] && os_codename="$ub_codename"
            fi
            arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"

            if [[ "${RVDK_MIRRORS_PROBED:-0}" != "1" || "${RVDK_MIRRORS_SCHEME:-}" != "$scheme" ]]; then
                local _pres=""
                if RVDK_MATCH_RE="$deb_re" awk 'BEGIN{re="https?://(" ENVIRON["RVDK_MATCH_RE"] ")([[:space:]/]|$)"} !/^[[:space:]]*#/ && $0 ~ re {f=1;exit} END{exit !f}' "${src_files[@]}" 2>/dev/null; then
                    if _pres="$(rvdk_probe_fastest_mirror debian "$scheme" "dists/${os_codename:-trixie}/InRelease" "$arch")"; then
                        RVDK_MIRROR_DEBIAN="${_pres%% *}"
                        RVDK_MIRROR_DEBIAN_MS="${_pres#* }"
                        early_probed="true"
                    fi
                fi
                if RVDK_MATCH_RE="$deb_sec_re" awk 'BEGIN{re="https?://(" ENVIRON["RVDK_MATCH_RE"] ")([[:space:]/]|$)"} !/^[[:space:]]*#/ && $0 ~ re {f=1;exit} END{exit !f}' "${src_files[@]}" 2>/dev/null; then
                    local _sec_suite="trixie-security"
                    if [[ -n "$os_codename" && "$os_codename" != "sid" && "$os_codename" != "unstable" && "$os_codename" != "experimental" ]]; then
                        _sec_suite="${os_codename}-security"
                    fi
                    if _pres="$(rvdk_probe_fastest_mirror debian-security "$scheme" "dists/${_sec_suite}/InRelease" "$arch")"; then
                        RVDK_MIRROR_DEBIAN_SECURITY="${_pres%% *}"
                        RVDK_MIRROR_DEBIAN_SECURITY_MS="${_pres#* }"
                        early_probed="true"
                    fi
                fi
                if RVDK_MATCH_RE="$ub_ports_re" awk 'BEGIN{re="https?://(" ENVIRON["RVDK_MATCH_RE"] ")([[:space:]/]|$)"} !/^[[:space:]]*#/ && $0 ~ re {f=1;exit} END{exit !f}' "${src_files[@]}" 2>/dev/null; then
                    if _pres="$(rvdk_probe_fastest_mirror ubuntu-ports "$scheme" "dists/${ub_codename:-${os_codename:-noble}}/InRelease" "$arch")"; then
                        RVDK_MIRROR_UBUNTU_PORTS="${_pres%% *}"
                        RVDK_MIRROR_UBUNTU_PORTS_MS="${_pres#* }"
                        early_probed="true"
                    fi
                fi
                if RVDK_MATCH_RE="$ub_re" awk 'BEGIN{re="https?://(" ENVIRON["RVDK_MATCH_RE"] ")([[:space:]/]|$)"} !/^[[:space:]]*#/ && $0 ~ re {f=1;exit} END{exit !f}' "${src_files[@]}" 2>/dev/null; then
                    if _pres="$(rvdk_probe_fastest_mirror ubuntu "$scheme" "dists/${ub_codename:-${os_codename:-noble}}/InRelease" "$arch")"; then
                        RVDK_MIRROR_UBUNTU="${_pres%% *}"
                        RVDK_MIRROR_UBUNTU_MS="${_pres#* }"
                        early_probed="true"
                    fi
                fi
                if [[ "$early_probed" == "true" ]]; then
                    RVDK_MIRRORS_PROBED="1"
                    RVDK_MIRRORS_SCHEME="$scheme"
                    RVDK_MIRRORS_PROBED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)"
                    rvdk_mirrors_save_cache
                fi
            fi

            [[ -n "${RVDK_MIRROR_DEBIAN:-}" ]] && deb_base="$RVDK_MIRROR_DEBIAN"
            [[ -n "${RVDK_MIRROR_DEBIAN_SECURITY:-}" ]] && deb_sec_base="$RVDK_MIRROR_DEBIAN_SECURITY"
            [[ -n "${RVDK_MIRROR_UBUNTU_PORTS:-}" ]] && ub_ports_base="$RVDK_MIRROR_UBUNTU_PORTS"
            [[ -n "${RVDK_MIRROR_UBUNTU:-}" ]] && ub_base="$RVDK_MIRROR_UBUNTU"
        fi

        local changed="false" rendered bname backup_dir="/var/lib/rvdk/backups/apt"
        local -a sed_exprs=()
        if [[ -n "$deb_re" ]]; then
            sed_exprs=(
                -e "/^[[:space:]]*#/! s@https?://(${deb_sec_re})([[:space:]/]|$)@${scheme}://${deb_sec_base}\\2@g"
                -e "/^[[:space:]]*#/! s@https?://(${deb_re})([[:space:]/]|$)@${scheme}://${deb_base}\\2@g"
                -e "/^[[:space:]]*#/! s@https?://(${ub_ports_re})([[:space:]/]|$)@${scheme}://${ub_ports_base}\\2@g"
                -e "/^[[:space:]]*#/! s@https?://(${ub_re})([[:space:]/]|$)@${scheme}://${ub_base}\\2@g"
                -e "/^[[:space:]]*#/! s@https?://(${cn_hosts})/armbian([[:space:]/]|$)@${scheme}://apt.armbian.com\\2@g"
            )
        else
            sed_exprs=(
                -e "/^[[:space:]]*#/! s@https?://(${cn_hosts})/debian-security([[:space:]/]|$)@${scheme}://${deb_sec_base}\\2@g"
                -e "/^[[:space:]]*#/! s@https?://(${cn_hosts})/debian([[:space:]/]|$)@${scheme}://${deb_base}\\2@g"
                -e "/^[[:space:]]*#/! s@https?://(${cn_hosts})/ubuntu-ports([[:space:]/]|$)@${scheme}://${ub_ports_base}\\2@g"
                -e "/^[[:space:]]*#/! s@https?://(${cn_hosts})/ubuntu([[:space:]/]|$)@${scheme}://${ub_base}\\2@g"
                -e "/^[[:space:]]*#/! s@https?://(${cn_hosts})/armbian([[:space:]/]|$)@${scheme}://apt.armbian.com\\2@g"
            )
        fi
        if [[ "$scheme" == "https" ]]; then
            sed_exprs+=(-e '/^[[:space:]]*#/! s@http://apt\.armbian\.com([[:space:]/]|$)@https://apt.armbian.com\1@g')
        fi
        for f in ${src_files[@]+"${src_files[@]}"}; do
            [[ -f "$f" ]] || continue
            rendered="$(sed -E "${sed_exprs[@]}" "$f")"
            if ! printf '%s\n' "$rendered" | cmp -s - "$f" 2>/dev/null; then
                mkdir -p "$backup_dir"
                bname="$(printf '%s' "$f" | sed 's@^/@@; s@/@__@g')"
                [[ -f "${backup_dir}/${bname}.orig" ]] || cp -a "$f" "${backup_dir}/${bname}.orig" 2>/dev/null || true
                printf '%s\n' "$rendered" | rvdk_atomic_write "$f" 0644
                changed="true"
            fi
        done
        if [[ "$changed" == "true" ]]; then
            rm -rf /var/lib/apt/lists/* 2>/dev/null || true
            if [[ "$early_probed" == "true" ]]; then
                log_ok "Probed and configured fastest signed ${scheme} APT mirrors"
            else
                log_ok "Normalized factory APT mirrors onto canonical signed ${scheme} endpoints"
            fi
        fi
    fi

    local owrt_target="downloads.openwrt.org" owrt_known_re="" owrt_f owrt_rendered
    local has_owrt_feeds="false"
    for owrt_f in /etc/opkg/distfeeds.conf /etc/opkg/customfeeds.conf /etc/apk/repositories; do
        [[ -f "$owrt_f" ]] && has_owrt_feeds="true"
    done
    if [[ "$has_owrt_feeds" == "true" ]]; then
        if [[ "$has_probe_helpers" == "true" ]]; then
            owrt_known_re="$(rvdk_known_mirror_bases_regex openwrt)"
            if [[ "${RVDK_MIRRORS_PROBED:-0}" != "1" || "${RVDK_MIRRORS_SCHEME:-}" != "$scheme" || -z "${RVDK_MIRROR_OPENWRT:-}" ]]; then
                local _opres=""
                if _opres="$(rvdk_probe_fastest_mirror openwrt "$scheme" "releases/")"; then
                    RVDK_MIRROR_OPENWRT="${_opres%% *}"
                    RVDK_MIRROR_OPENWRT_MS="${_opres#* }"
                    RVDK_MIRRORS_PROBED="1"
                    RVDK_MIRRORS_SCHEME="$scheme"
                    RVDK_MIRRORS_PROBED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)"
                    rvdk_mirrors_save_cache
                fi
            fi
            [[ -n "${RVDK_MIRROR_OPENWRT:-}" ]] && owrt_target="$RVDK_MIRROR_OPENWRT"
        fi
        for owrt_f in /etc/opkg/distfeeds.conf /etc/opkg/customfeeds.conf /etc/apk/repositories; do
            [[ -f "$owrt_f" ]] || continue
            if [[ -n "$owrt_known_re" ]]; then
                owrt_rendered="$(sed -E "/^[[:space:]]*#/! s@https?://(${owrt_known_re})([[:space:]/]|$)@${scheme}://${owrt_target}\\2@g" "$owrt_f")"
            else
                owrt_rendered="$(sed -E "/^[[:space:]]*#/! s@https?://(${cn_hosts})/openwrt([[:space:]/]|$)@${scheme}://${owrt_target}\\2@g" "$owrt_f")"
            fi
            if ! printf '%s\n' "$owrt_rendered" | cmp -s - "$owrt_f" 2>/dev/null; then
                mkdir -p /var/lib/rvdk/backups/openwrt
                [[ -f "/var/lib/rvdk/backups/openwrt/$(basename "$owrt_f").orig" ]] || cp -a "$owrt_f" "/var/lib/rvdk/backups/openwrt/$(basename "$owrt_f").orig" 2>/dev/null || true
                printf '%s\n' "$owrt_rendered" | rvdk_atomic_write "$owrt_f" 0644
                log_ok "Normalized OpenWrt package feeds onto ${scheme}://${owrt_target}"
            fi
        done
    fi
}

# 1. Ensure bash, git (+ HTTPS transport), and curl are installed across Debian/Ubuntu/Bianbu & OpenWrt
NEED_GIT_HTTP="false"
if [[ -f /etc/openwrt_release ]] && command -v git >/dev/null 2>&1 && [[ ! -x /usr/lib/git-core/git-remote-https ]]; then
    NEED_GIT_HTTP="true"
fi

if [[ -z "$LOCAL_SRC_DIR" ]] && { ! command -v bash >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1 || [[ "$NEED_GIT_HTTP" == "true" ]]; }; then
    normalize_pkg_mirrors_early
    if command -v apt-get >/dev/null 2>&1; then
        log_info "Installing bash, git, and curl prerequisites (APT)..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get -o DPkg::Lock::Timeout=120 update -q || true
        apt-get -o DPkg::Lock::Timeout=120 install -y bash git ca-certificates curl
    elif command -v opkg >/dev/null 2>&1; then
        log_info "Installing bash, git-http, and curl prerequisites (OpenWrt opkg)..."
        opkg update
        opkg install bash git git-http curl ca-bundle
    elif command -v apk >/dev/null 2>&1; then
        log_info "Installing bash, git, and curl prerequisites (OpenWrt/Alpine apk)..."
        apk add --no-cache bash git curl ca-certificates
    else
        log_fatal "Missing git or curl. On macOS, run 'xcode-select --install' or 'brew install git curl'."
    fi
fi

# 2. Stage system-space directories (/etc/rvdk, /var/cache/rvdk, /usr/local/share/rvdk/engine)
mkdir -p "$SYS_ETC_DIR" "$CACHE_DIR" "$ENGINE_PARENT"
chmod 0755 "$SYS_ETC_DIR" /usr/local /usr/local/share "$ENGINE_PARENT" 2>/dev/null || true
if [[ "$(uname -s)" == "Darwin" ]]; then
    chown 0:admin "$CACHE_DIR" 2>/dev/null || chown 0:0 "$CACHE_DIR" 2>/dev/null || true
    chmod 1775 "$CACHE_DIR" 2>/dev/null || chmod 0755 "$CACHE_DIR" 2>/dev/null || true
else
    chown 0:0 "$CACHE_DIR" 2>/dev/null || true
    chmod 0755 "$CACHE_DIR" 2>/dev/null || true
fi

_rvdk_configure_sparse_checkout() {
    local repo_dir="$1"
    git -C "$repo_dir" config core.sparseCheckout true
    git -C "$repo_dir" config core.sparseCheckoutCone false
    mkdir -p "${repo_dir}/.git/info"
    printf '/*\n!/tests/\n' > "${repo_dir}/.git/info/sparse-checkout"
}

_rvdk_clone_engine_sparse() {
    local repo_url="$1"
    local engine_dir="$2"
    local repo_branch="${3:-}"
    local clone_help=""
    local -a clone_opts
    clone_opts=(--no-checkout)
    clone_help="$(git clone -h 2>&1 || true)"
    if [[ "$clone_help" == *"--filter"* || "$clone_help" == *"--[no-]filter"* ]]; then
        clone_opts=(--filter=blob:none --no-checkout)
    fi
    if [[ -n "$repo_branch" ]]; then
        clone_opts+=(--branch "$repo_branch")
    fi
    rm -rf "$engine_dir"
    git clone "${clone_opts[@]}" "$repo_url" "$engine_dir" -q
    _rvdk_configure_sparse_checkout "$engine_dir"
}

if [[ -n "$LOCAL_SRC_DIR" ]]; then
    if [[ "$LOCAL_SRC_DIR" != "$ENGINE_DIR" ]]; then
        log_info "Staging local RVDK engine from ${LOCAL_SRC_DIR} -> ${ENGINE_DIR}..."
        STAGE_DIR="$(mktemp -d "${ENGINE_PARENT}/.engine-stage.XXXXXX")"
        if ! cp -a "${LOCAL_SRC_DIR}/." "$STAGE_DIR"; then
            rm -rf "$STAGE_DIR" 2>/dev/null || true
            log_fatal "Failed to copy local RVDK engine from '${LOCAL_SRC_DIR}'."
        fi
        if [[ -n "$VERSION_LABEL" ]]; then
            printf '%s\n' "$VERSION_LABEL" > "${STAGE_DIR}/.rvdk-version"
        fi
        chown -R 0:0 "$STAGE_DIR" 2>/dev/null || true
        chmod -R a+rX "$STAGE_DIR" 2>/dev/null || true
        chmod 0755 "$STAGE_DIR"
        OLD_ENGINE_DIR=""
        if [[ -e "$ENGINE_DIR" ]]; then
            OLD_ENGINE_DIR="$(mktemp -d "${ENGINE_PARENT}/.engine-old.XXXXXX")"
            rmdir "$OLD_ENGINE_DIR"
            mv "$ENGINE_DIR" "$OLD_ENGINE_DIR"
        fi
        if mv "$STAGE_DIR" "$ENGINE_DIR"; then
            [[ -n "$OLD_ENGINE_DIR" ]] && rm -rf "$OLD_ENGINE_DIR"
        else
            [[ -n "$OLD_ENGINE_DIR" && ! -e "$ENGINE_DIR" ]] && mv "$OLD_ENGINE_DIR" "$ENGINE_DIR" 2>/dev/null || true
            rm -rf "$STAGE_DIR" 2>/dev/null || true
            log_fatal "Failed to atomically install staged RVDK engine into ${ENGINE_DIR}."
        fi
    elif [[ -n "$VERSION_LABEL" ]]; then
        printf '%s\n' "$VERSION_LABEL" > "${ENGINE_DIR}/.rvdk-version"
    fi
elif [[ -n "$REPO_REF" ]]; then
    if [[ -d "${ENGINE_DIR}/.git" ]]; then
        log_info "Pinning RVDK engine in ${ENGINE_DIR} to ref '${REPO_REF}'..."
        chown -R 0:0 "$ENGINE_DIR" 2>/dev/null || true
        git -C "$ENGINE_DIR" fetch --tags origin "$REPO_REF" -q 2>/dev/null || git -C "$ENGINE_DIR" fetch --tags origin -q
        _rvdk_configure_sparse_checkout "$ENGINE_DIR"
    else
        log_info "Cloning ${REPO_URL} into ${ENGINE_DIR} (pinned ref '${REPO_REF}')..."
        _rvdk_clone_engine_sparse "$REPO_URL" "$ENGINE_DIR"
        git -C "$ENGINE_DIR" fetch --tags origin "$REPO_REF" -q 2>/dev/null || true
    fi
    if git -C "$ENGINE_DIR" rev-parse --verify "${REPO_REF}^{commit}" >/dev/null 2>&1; then
        git -C "$ENGINE_DIR" checkout --detach --force "${REPO_REF}^{commit}" -q
    else
        git -C "$ENGINE_DIR" checkout --detach --force FETCH_HEAD -q
    fi
elif [[ -d "${ENGINE_DIR}/.git" ]]; then
    log_info "Updating RVDK engine in ${ENGINE_DIR} (${REPO_BRANCH})..."
    chown -R 0:0 "$ENGINE_DIR" 2>/dev/null || true
    git -C "$ENGINE_DIR" fetch origin "$REPO_BRANCH" -q
    _rvdk_configure_sparse_checkout "$ENGINE_DIR"
    git -C "$ENGINE_DIR" reset --hard "origin/${REPO_BRANCH}" -q
else
    log_info "Cloning ${REPO_URL} into ${ENGINE_DIR}..."
    _rvdk_clone_engine_sparse "$REPO_URL" "$ENGINE_DIR" "$REPO_BRANCH"
    git -C "$ENGINE_DIR" checkout -q "$REPO_BRANCH"
fi

chown -R 0:0 "$ENGINE_DIR" 2>/dev/null || true
chmod -R a+rX "$ENGINE_DIR" 2>/dev/null || true
chmod 0755 "$ENGINE_DIR"
chmod +x \
    "${ENGINE_DIR}/bootstrap.sh" \
    "${ENGINE_DIR}/install-cli.sh" \
    "${ENGINE_DIR}"/src/lib/*.sh \
    "${ENGINE_DIR}"/src/os/*.sh \
    "${ENGINE_DIR}"/src/bsp/*/*/*.sh \
    "${ENGINE_DIR}"/src/boards/*/*/*.sh \
    "${ENGINE_DIR}"/src/boards/*/*/quirks/*.sh \
    "${ENGINE_DIR}"/src/mods/postgresql/*/forge.sh \
    "${ENGINE_DIR}"/src/mods/*/forge.sh \
    "${ENGINE_DIR}"/src/utils/*.sh 2>/dev/null || true

# Promote & retire any legacy ~/.rvdk user-home directory into system space
if [[ -d "$LEGACY_HOME_RVDK" && "$ENGINE_DIR" != "${LEGACY_HOME_RVDK}/engine" ]]; then
    if [[ -f "${LEGACY_HOME_RVDK}/config.env" ]]; then
        if [[ ! -f "${SYS_ETC_DIR}/config.env" ]]; then
            cp -a "${LEGACY_HOME_RVDK}/config.env" "${SYS_ETC_DIR}/config.env"
            chown 0:0 "${SYS_ETC_DIR}/config.env" 2>/dev/null || true
            chmod 0640 "${SYS_ETC_DIR}/config.env" 2>/dev/null || true
        fi
        rm -f "${LEGACY_HOME_RVDK}/config.env" 2>/dev/null || true
    fi
    if [[ -d "${LEGACY_HOME_RVDK}/cache" ]]; then
        for _citem in "${LEGACY_HOME_RVDK}/cache/"*; do
            [[ -e "$_citem" ]] || continue
            _cbase="$(basename "$_citem")"
            [[ -e "${CACHE_DIR}/${_cbase}" ]] || mv -f "$_citem" "${CACHE_DIR}/${_cbase}" 2>/dev/null || true
        done
        rm -rf "${LEGACY_HOME_RVDK}/cache" 2>/dev/null || true
    fi
    rm -rf "${LEGACY_HOME_RVDK}/engine" 2>/dev/null || true
    rmdir "$LEGACY_HOME_RVDK" 2>/dev/null || true
fi

# Persist /etc/rvdk/kit.env cache on Linux target nodes right away if recognized
if [[ "$(uname -s)" == "Linux" && -f "${ENGINE_DIR}/src/lib/kit.sh" ]]; then
    # shellcheck source=src/lib/kit.sh
    source "${ENGINE_DIR}/src/lib/kit.sh"
    rvdk_kit_resolve --refresh || true
fi

# 3. Link /usr/local/bin/rvdk AND (on Linux) /usr/bin/rvdk so classic sudo,
#    Debian forky/sid sudo-rs, doas, OpenWrt, and root/user shells always resolve `rvdk`.
mkdir -p /usr/local/bin
chmod 0755 /usr/local /usr/local/bin 2>/dev/null || true
ln -sf "${ENGINE_DIR}/bootstrap.sh" /usr/local/bin/rvdk
LINKED_PATHS="/usr/local/bin/rvdk"
if [[ "$(uname -s)" == "Linux" && -d /usr/bin ]]; then
    if ln -sf "${ENGINE_DIR}/bootstrap.sh" /usr/bin/rvdk 2>/dev/null; then
        LINKED_PATHS="/usr/bin/rvdk & /usr/local/bin/rvdk"
    fi
fi
COMMIT_SHA="$(git -C "$ENGINE_DIR" rev-parse --short HEAD 2>/dev/null || true)"
if [[ -z "$COMMIT_SHA" && -r "${ENGINE_DIR}/.rvdk-version" ]]; then
    COMMIT_SHA="$(head -n 1 "${ENGINE_DIR}/.rvdk-version" 2>/dev/null | tr -d '\r\n' || true)"
fi
[[ -z "$COMMIT_SHA" ]] && COMMIT_SHA="main"
log_ok "Linked ${LINKED_PATHS} -> ${ENGINE_DIR}/bootstrap.sh (${COMMIT_SHA})"

if [[ "$QUIET_MODE" == "false" ]]; then
    DT_MODEL="${RVDK_DT_MODEL:-Unknown}"
    if [[ "$DT_MODEL" == "Unknown" ]]; then
        if [[ -r /proc/device-tree/model ]]; then
            DT_MODEL="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo "Unknown")"
        elif [[ "$(uname -s)" == "Darwin" ]]; then
            DT_MODEL="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || uname -m) (macOS Host)"
        fi
    fi

    OS_PRETTY="Unknown"
    if [[ -r /etc/os-release ]]; then
        OS_PRETTY="$(awk -F= '/^PRETTY_NAME=/ {sub(/^[^=]*=/, ""); gsub(/^["'\'']|["'\'']$/, ""); print; exit}' /etc/os-release 2>/dev/null || echo "Unknown")"
    elif [[ -r /etc/openwrt_release ]]; then
        OS_PRETTY="$(awk -F= '/^DISTRIB_DESCRIPTION=/ {sub(/^[^=]*=/, ""); gsub(/^["'\'']|["'\'']$/, ""); print; exit}' /etc/openwrt_release 2>/dev/null || echo "OpenWrt")"
    elif command -v sw_vers >/dev/null 2>&1; then
        OS_PRETTY="$(sw_vers -productName 2>/dev/null) $(sw_vers -productVersion 2>/dev/null) ($(uname -m))"
    fi

    cat <<EOF

======================================================================
 DREW-V Labs // RVDK CLI Installed (${COMMIT_SHA})
   Board : ${DT_MODEL}
   OS    : ${OS_PRETTY}
   Root  : ${ENGINE_DIR}

 Usage:
   sudo rvdk                      # Run full Day-0 (OS + Silicon BSP) bootstrap
   rvdk branch                    # Print short git commit hash of active RVDK engine
   rvdk kit                       # Inspect resolved Board/SoC/OS Kit cache
   sudo rvdk deeptune             # Multi-layer DeepTune (--tune data|ai|iot)
   sudo rvdk storage [status|...] # Live LVM elastic manager (grow, shrink, autotune)
   sudo rvdk cpugov <eco|perf>    # Toggle CPU governor (eco=schedutil/dynamic, perf=performance, status)
   sudo rvdk quirk <name|list>    # Toggle board quirks (e.g. hdmi, fusb)
   rvdk flash <board> <medium>    # Flash board media (e.g. rvdk flash p550 usb 4)
   sudo rvdk bsp                  # Run Silicon BSP hardening only
   sudo rvdk os                   # Run OS normalization & rvdk-net-guard only
   sudo rvdk postgresql           # Install PostgreSQL 18.7 io_uring (or postgresql/19-0-base)
   sudo rvdk mods/nvme-4kn        # Format 4Kn NVMe + LVM vg_rvdk + XFS/Btrfs
   sudo rvdk mods/btrfs-raid
   sudo rvdk mods/mosquitto
   sudo rvdk mods/ntfy            # Install ntfy pub/sub broker (cache or --force-build)
   sudo rvdk mods/nfs-vault
   sudo rvdk mods/tailscale       # Install static riscv64 Tailscale VPN [--ssh|--up]
   sudo rvdk utils/purge-user.sh  # Migrate state & purge factory default user
   sudo rvdk update               # Pull latest RVDK engine from GitHub
   sudo rvdk reset                # Tear down RVDK workload services, PG packages & DeepTune drop-ins
   sudo rvdk uninstall            # Remove RVDK CLI & caches (--purge for full wipe)
======================================================================
EOF
fi
