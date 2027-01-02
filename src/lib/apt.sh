#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Idempotent APT Cache, Mirror & Package Helper Library
# Path: riscv-data-kit/src/lib/apt.sh
#
# Honors:
#   RVDK_NO_APT_UPDATE=1|true        Skip redundant `apt-get update` when index
#                                    lists already exist in /var/lib/apt/lists/.
#   RVDK_APT_STAMP_FILE=<path>       Touched whenever `apt-get update` actually
#                                    runs so parent pipelines (`rvdk` Day-0) can
#                                    skip redundant updates on subsequent steps.
#   RVDK_KEEP_VENDOR_MIRRORS=1|true  Preserve existing APT mirrors instead of
#                                    probing & setting the fastest signed HTTPS
#                                    endpoints on first run.
#   RVDK_REPROBE_MIRRORS=1|true      Force a fresh parallel fastest-mirror probe
#                                    even if /etc/rvdk/mirrors.env exists.
# ==============================================================================

[[ -n "${_RVDK_APT_SH_LOADED:-}" ]] && return 0
_RVDK_APT_SH_LOADED=1

if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    _RVDK_APT_LIB_DIR=""
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
        _RVDK_APT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    fi
    if [[ -n "$_RVDK_APT_LIB_DIR" && -f "${_RVDK_APT_LIB_DIR}/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_RVDK_APT_LIB_DIR}/common.sh"
    fi
    unset _RVDK_APT_LIB_DIR
fi

_rvdk_apt_log_ok() {
    if typeset -f log_ok >/dev/null 2>&1; then
        log_ok "$1"
    else
        printf "\033[1;32m  [OK]\033[0m %s\n" "$1"
    fi
}

_rvdk_apt_log_skip() {
    if typeset -f log_skip >/dev/null 2>&1; then
        log_skip "$1"
    else
        printf "\033[1;33m[SKIP]\033[0m %s\n" "$1"
    fi
}

_rvdk_apt_log_warn() {
    if typeset -f log_warn >/dev/null 2>&1; then
        log_warn "$1"
    else
        printf "\033[1;33m[WARN]\033[0m %s\n" "$1"
    fi
}

_rvdk_apt_ensure_common_loaded() {
    if ! typeset -f rvdk_known_mirror_bases_regex >/dev/null 2>&1; then
        local _apt_lib_dir=""
        if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
            _apt_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
            if [[ -f "${_apt_lib_dir}/common.sh" ]]; then
                # shellcheck source=src/lib/common.sh
                source "${_apt_lib_dir}/common.sh"
            fi
        fi
    fi
}

rvdk_apt_has_lists() {
    local lists_dir="${RVDK_APT_LISTS_DIR:-/var/lib/apt/lists}"
    compgen -G "${lists_dir}/*Packages*" >/dev/null 2>&1 || \
    compgen -G "${lists_dir}/*InRelease" >/dev/null 2>&1
}

# Remove dangling RVDK-managed local PGDG APT source lists whose backing
# file:// repository lacks a Packages index (e.g. rvdk-local-pgdg-19.list
# left behind after a cache purge or partial reset).
rvdk_apt_prune_stale_local_repos() {
    local sources_dir="${1:-${RVDK_APT_SOURCES_DIR:-/etc/apt/sources.list.d}}"
    [[ -d "$sources_dir" && ! -L "$sources_dir" ]] || return 0

    local -a list_files=()
    local candidate
    while IFS= read -r candidate; do
        [[ -n "$candidate" ]] && list_files+=("$candidate")
    done < <(find "$sources_dir" -maxdepth 1 \( -type f -o -type l \) \( \
        -name 'rvdk-local-pgdg.list' -o -name 'rvdk-local-pgdg-*.list' \
    \) 2>/dev/null | LC_ALL=C sort)

    local list_file repo_dir has_idx idx
    for list_file in ${list_files[@]+"${list_files[@]}"}; do
        [[ -f "$list_file" && ! -L "$list_file" ]] || continue
        repo_dir="$(awk '
            /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
            {
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^file:\/+/) {
                        sub(/^file:\/+/, "/", $i)
                        print $i
                        exit
                    }
                }
            }
        ' "$list_file" 2>/dev/null || true)"
        repo_dir="${repo_dir%/}"
        [[ -n "$repo_dir" && "$repo_dir" != "/" ]] || continue

        has_idx="false"
        if [[ -d "$repo_dir" && ! -L "$repo_dir" ]]; then
            for idx in Packages Packages.gz Packages.xz Packages.bz2 Packages.lzma Packages.zst; do
                if [[ -f "${repo_dir}/${idx}" && ! -L "${repo_dir}/${idx}" ]]; then
                    has_idx="true"
                    break
                fi
            done
        fi

        if [[ "$has_idx" != "true" ]]; then
            _rvdk_apt_log_warn "Removing stale local PGDG APT source list ${list_file} (missing Packages index in ${repo_dir})"
            rm -f "$list_file"
        fi
    done
}

_rvdk_apt_run_update() {
    rvdk_apt_prune_stale_local_repos

    local min_epoch=1767225600
    local now_epoch=""
    now_epoch="$(date -u +%s 2>/dev/null || echo 0)"
    [[ "$now_epoch" =~ ^[0-9]+$ ]] || now_epoch=0

    if (( now_epoch < min_epoch )) && typeset -f rvdk_sync_cold_clock >/dev/null 2>&1; then
        rvdk_sync_cold_clock || true
        now_epoch="$(date -u +%s 2>/dev/null || echo 0)"
        [[ "$now_epoch" =~ ^[0-9]+$ ]] || now_epoch=0
    fi

    if (( now_epoch < min_epoch )); then
        _rvdk_apt_log_warn "System UTC clock (${now_epoch}) predates 2026-01-01 after cold-clock sync; running apt-get update with Acquire::Check-Valid-Until=false"
        apt-get -o Acquire::Check-Valid-Until=false -o DPkg::Lock::Timeout=120 update -q
        return $?
    fi

    apt-get -o DPkg::Lock::Timeout=120 update -q
}

# Extract the first concrete APT suite configured for URLs matching <base_re>
# across both one-line `.list` and Deb822 `.sources` files.
# Usage: _rvdk_apt_detect_suite_for_regex <base_re> <fallback_suite> [files...]
_rvdk_apt_detect_suite_for_regex() {
    local base_re="$1"
    local fallback_suite="$2"
    shift 2 || true

    local found=""
    if (( $# > 0 )); then
        found="$(RVDK_MATCH_RE="$base_re" awk '
            function flush_stanza() {
                if (st_match && st_suite != "") {
                    print st_suite
                    printed = 1
                    exit 0
                }
                st_match = 0
                st_suite = ""
            }
            BEGIN {
                re = "https?://(" ENVIRON["RVDK_MATCH_RE"] ")([[:space:]/]|$)"
                st_match = 0
                st_suite = ""
                printed = 0
            }
            FNR == 1 {
                flush_stanza()
            }
            /^[[:space:]]*#/ { next }
            /^[[:space:]]*$/ {
                flush_stanza()
                next
            }
            $1 == "deb" || $1 == "deb-src" {
                for (i = 2; i <= NF; i++) {
                    if ($i ~ re) {
                        if ((i + 1) <= NF) {
                            print $(i + 1)
                            printed = 1
                            exit 0
                        }
                    }
                }
                next
            }
            /^[[:space:]]*[Uu][Rr][Ii][Ss]?[[:space:]]*:/ {
                if ($0 ~ re) st_match = 1
                next
            }
            /^[[:space:]]*[Ss][Uu][Ii][Tt][Ee][Ss]?[[:space:]]*:/ {
                line = $0
                sub(/^[[:space:]]*[Ss][Uu][Ii][Tt][Ee][Ss]?[[:space:]]*:[[:space:]]*/, "", line)
                split(line, toks, /[[:space:]]+/)
                if (toks[1] != "" && st_suite == "") st_suite = toks[1]
                next
            }
            END {
                if (!printed) flush_stanza()
            }
        ' "$@" 2>/dev/null || true)"
    fi

    if [[ -n "$found" && "$found" =~ ^[A-Za-z0-9._-]+$ ]]; then
        printf '%s\n' "$found"
    else
        printf '%s\n' "$fallback_suite"
    fi
}

# Return 0 if any non-comment line in [files...] matches https?://(<base_re>)([[:space:]/]|$).
_rvdk_apt_sources_match_regex() {
    local base_re="$1"
    shift || true
    (( $# > 0 )) || return 1
    RVDK_MATCH_RE="$base_re" awk '
        BEGIN { re = "https?://(" ENVIRON["RVDK_MATCH_RE"] ")([[:space:]/]|$)" }
        /^[[:space:]]*#/ { next }
        $0 ~ re { found = 1; exit }
        END { exit !found }
    ' "$@" 2>/dev/null
}

# Rewrite APT source stream ($1=in_file, $2=scheme, optional target bases
# $3=debian, $4=debian-security, $5=ubuntu-ports, $6=ubuntu) to stdout from
# factory CN, plain-HTTP, or previously-selected OS mirrors onto the chosen
# fastest signed endpoints. Uses `@` as the `sed` delimiter and zero inner
# capture groups for deterministic `\1` / `\2` backreferences.
_rvdk_apt_rewrite_stream() {
    local in_file="$1"
    local scheme="$2"
    local deb_base="${3:-}"
    local deb_sec_base="${4:-}"
    local ub_ports_base="${5:-}"
    local ub_base="${6:-}"

    _rvdk_apt_ensure_common_loaded
    if ! typeset -f rvdk_cn_mirror_hosts_regex >/dev/null 2>&1 || ! typeset -f rvdk_known_mirror_bases_regex >/dev/null 2>&1; then
        cat "$in_file"
        return 0
    fi

    [[ -n "$deb_base" ]] && rvdk_validate_mirror_base "$deb_base" || deb_base="$(rvdk_mirror_default_for debian)"
    [[ -n "$deb_sec_base" ]] && rvdk_validate_mirror_base "$deb_sec_base" || deb_sec_base="$(rvdk_mirror_default_for debian-security)"
    [[ -n "$ub_ports_base" ]] && rvdk_validate_mirror_base "$ub_ports_base" || ub_ports_base="$(rvdk_mirror_default_for ubuntu-ports)"
    [[ -n "$ub_base" ]] && rvdk_validate_mirror_base "$ub_base" || ub_base="$(rvdk_mirror_default_for ubuntu)"

    local cn_hosts="" deb_sec_re="" deb_re="" ub_ports_re="" ub_re=""
    cn_hosts="$(rvdk_cn_mirror_hosts_regex)"
    deb_sec_re="$(rvdk_known_mirror_bases_regex debian-security)"
    deb_re="$(rvdk_known_mirror_bases_regex debian)"
    ub_ports_re="$(rvdk_known_mirror_bases_regex ubuntu-ports)"
    ub_re="$(rvdk_known_mirror_bases_regex ubuntu)"

    local -a sed_exprs=(
        -e "/^[[:space:]]*#/! s@https?://(${deb_sec_re})([[:space:]/]|$)@${scheme}://${deb_sec_base}\\2@g"
        -e "/^[[:space:]]*#/! s@https?://(${deb_re})([[:space:]/]|$)@${scheme}://${deb_base}\\2@g"
        -e "/^[[:space:]]*#/! s@https?://(${ub_ports_re})([[:space:]/]|$)@${scheme}://${ub_ports_base}\\2@g"
        -e "/^[[:space:]]*#/! s@https?://(${ub_re})([[:space:]/]|$)@${scheme}://${ub_base}\\2@g"
        -e "/^[[:space:]]*#/! s@https?://(${cn_hosts})/armbian([[:space:]/]|$)@${scheme}://apt.armbian.com\\2@g"
    )
    if [[ "$scheme" == "https" ]]; then
        sed_exprs+=(
            -e '/^[[:space:]]*#/! s@http://apt\.armbian\.com([[:space:]/]|$)@https://apt.armbian.com\1@g'
            -e '/^[[:space:]]*#/! s@http://security\.ubuntu\.com/ubuntu([[:space:]/]|$)@https://security.ubuntu.com/ubuntu\1@g'
        )
    fi

    sed -E "${sed_exprs[@]}" "$in_file"
}

# On first run (or --reprobe / RVDK_REPROBE_MIRRORS=1), concurrently probe
# globally distributed official HTTPS mirrors for the host's active APT repo
# families, persist the winners in /etc/rvdk/mirrors.env, and converge APT
# sources onto the fastest signed endpoints. Subsequent runs load the cached
# probe selection with zero network probes and emit [SKIP] when converged.
rvdk_apt_normalize_mirrors() {
    local quiet_skip="false"
    local reprobe="false"
    local first_boot="false"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --quiet-skip) quiet_skip="true"; shift ;;
            --reprobe)    reprobe="true"; shift ;;
            --first-boot) first_boot="true"; shift ;;
            *)            shift ;;
        esac
    done

    [[ "${RVDK_REPROBE_MIRRORS:-0}" == "1" || "${RVDK_REPROBE_MIRRORS:-false}" == "true" ]] && reprobe="true"

    [[ "$(uname -s)" == "Linux" ]] || return 0
    command -v apt-get >/dev/null 2>&1 || return 0

    if [[ "${RVDK_KEEP_VENDOR_MIRRORS:-0}" == "1" || "${RVDK_KEEP_VENDOR_MIRRORS:-false}" == "true" ]]; then
        [[ "$quiet_skip" == "true" ]] || _rvdk_apt_log_skip "Preserving existing APT mirrors (--keep-mirrors)"
        export _RVDK_APT_MIRRORS_CHECKED="1"
        return 0
    fi

    _rvdk_apt_ensure_common_loaded

    local os_release="${RVDK_OS_RELEASE_FILE:-/etc/os-release}"
    local os_id="debian" os_codename="" ubuntu_codename="" arch=""
    if [[ -r "$os_release" ]]; then
        os_id="$(awk -F= '/^ID=/ {gsub(/["'\'']/, "", $2); print tolower($2); exit}' "$os_release" 2>/dev/null || echo debian)"
        os_codename="$(awk -F= '/^VERSION_CODENAME=/ {gsub(/["'\'']/, "", $2); print tolower($2); exit}' "$os_release" 2>/dev/null || true)"
        ubuntu_codename="$(awk -F= '/^UBUNTU_CODENAME=/ {gsub(/["'\'']/, "", $2); print tolower($2); exit}' "$os_release" 2>/dev/null || true)"
        [[ -z "$os_codename" && -n "$ubuntu_codename" ]] && os_codename="$ubuntu_codename"
    fi
    arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"

    local ca_bundle="${RVDK_CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}"
    local scheme="http" need_ca_upgrade="false"
    if [[ -s "$ca_bundle" ]]; then
        scheme="https"
    else
        need_ca_upgrade="true"
    fi
    local scheme_upper=""
    scheme_upper="$(printf '%s' "$scheme" | tr '[:lower:]' '[:upper:]')"

    local sources_list="${RVDK_APT_SOURCES_LIST:-/etc/apt/sources.list}"
    local sources_dir="${RVDK_APT_SOURCES_DIR:-/etc/apt/sources.list.d}"
    local apt_lists_dir="${RVDK_APT_LISTS_DIR:-/var/lib/apt/lists}"
    local backup_dir="${RVDK_BACKUP_ROOT:-${RVDK_STATE_DIR:-/var/lib/rvdk}/backups}/apt"

    local src_files=() f
    [[ -f "$sources_list" ]] && src_files+=("$sources_list")
    if [[ -d "$sources_dir" ]]; then
        while IFS= read -r f; do
            [[ -n "$f" ]] && src_files+=("$f")
        done < <(find "$sources_dir" -maxdepth 1 -type f \( -name '*.list' -o -name '*.sources' \) 2>/dev/null | LC_ALL=C sort)
    fi

    # Detect which OS repo families are active in this host's APT configuration
    local deb_sec_re="" deb_re="" ub_ports_re="" ub_re=""
    deb_sec_re="$(rvdk_known_mirror_bases_regex debian-security)"
    deb_re="$(rvdk_known_mirror_bases_regex debian)"
    ub_ports_re="$(rvdk_known_mirror_bases_regex ubuntu-ports)"
    ub_re="$(rvdk_known_mirror_bases_regex ubuntu)"

    local need_debian="false" need_debian_sec="false" need_ubuntu_ports="false" need_ubuntu="false"
    if (( ${#src_files[@]} > 0 )); then
        _rvdk_apt_sources_match_regex "$deb_re" "${src_files[@]}" && need_debian="true"
        _rvdk_apt_sources_match_regex "$deb_sec_re" "${src_files[@]}" && need_debian_sec="true"
        _rvdk_apt_sources_match_regex "$ub_ports_re" "${src_files[@]}" && need_ubuntu_ports="true"
        _rvdk_apt_sources_match_regex "$ub_re" "${src_files[@]}" && need_ubuntu="true"
    fi

    # Vendor Debian images (e.g. Orange Pi RV2) frequently omit `${suite}-security`;
    # probe debian-security too when we will append it below.
    local deb_effective_codename="$os_codename"
    if [[ "$os_id" == "debian" && -f "$sources_list" && -z "$deb_effective_codename" ]]; then
        deb_effective_codename="$(awk '!/^[[:space:]]*#/ && $1 == "deb" { for (i=2; i<=NF; i++) if ($i ~ /\/debian\/?$/) { print $(i+1); exit } }' "$sources_list" 2>/dev/null || true)"
    fi
    local will_add_deb_sec="false"
    if [[ "$os_id" == "debian" && -f "$sources_list" && -n "$deb_effective_codename" \
        && "$deb_effective_codename" != "sid" && "$deb_effective_codename" != "unstable" && "$deb_effective_codename" != "experimental" ]]; then
        if [[ "$arch" != "riscv64" || ( "$deb_effective_codename" != "bookworm" && "$deb_effective_codename" != "bullseye" ) ]]; then
            local _has_sec="false"
            for f in ${src_files[@]+"${src_files[@]}"}; do
                if awk -v s="${deb_effective_codename}-security" '!/^[[:space:]]*#/ && (index($0, "debian-security") || index($0, s)) { found=1 } END { exit !found }' "$f" 2>/dev/null; then
                    _has_sec="true"
                    break
                fi
            done
            if [[ "$_has_sec" == "false" ]] && awk '!/^[[:space:]]*#/ && $1 == "deb" && index($0, "/debian") { found=1 } END { exit !found }' "$sources_list" 2>/dev/null; then
                will_add_deb_sec="true"
                need_debian_sec="true"
            fi
        fi
    fi

    # Load persisted fastest-mirror probe cache (/etc/rvdk/mirrors.env)
    rvdk_mirrors_load_cache || true

    if [[ "$first_boot" == "true" && "$reprobe" != "true" && "${RVDK_MIRRORS_PROBED:-0}" == "1" ]]; then
        [[ "$quiet_skip" == "true" ]] || _rvdk_apt_log_skip "Mirrors already probed ($(rvdk_mirrors_env_path))"
        export _RVDK_APT_MIRRORS_CHECKED="1"
        return 0
    fi

    # Probe active OS repo families ONLY on first run, scheme upgrade, missing
    # family entry, or explicit --reprobe / RVDK_REPROBE_MIRRORS=1.
    local need_probe_any="false"
    if [[ "$reprobe" == "true" || "${RVDK_MIRRORS_PROBED:-0}" != "1" || "${RVDK_MIRRORS_SCHEME:-}" != "$scheme" ]]; then
        need_probe_any="true"
    elif [[ "$need_debian" == "true" && -z "${RVDK_MIRROR_DEBIAN:-}" ]] \
      || [[ "$need_debian_sec" == "true" && -z "${RVDK_MIRROR_DEBIAN_SECURITY:-}" ]] \
      || [[ "$need_ubuntu_ports" == "true" && -z "${RVDK_MIRROR_UBUNTU_PORTS:-}" ]] \
      || [[ "$need_ubuntu" == "true" && -z "${RVDK_MIRROR_UBUNTU:-}" ]]; then
        need_probe_any="true"
    fi

    local any_probed="false"
    local -a probe_summary=()
    if [[ "$need_probe_any" == "true" ]] && [[ "$need_debian" == "true" || "$need_debian_sec" == "true" || "$need_ubuntu_ports" == "true" || "$need_ubuntu" == "true" ]]; then
        local _probe_res="" _win="" _ms="" _suite=""
        if [[ "$need_debian" == "true" ]] && [[ "$reprobe" == "true" || "${RVDK_MIRRORS_PROBED:-0}" != "1" || "${RVDK_MIRRORS_SCHEME:-}" != "$scheme" || -z "${RVDK_MIRROR_DEBIAN:-}" ]]; then
            _suite="$(_rvdk_apt_detect_suite_for_regex "$deb_re" "${deb_effective_codename:-trixie}" ${src_files[@]+"${src_files[@]}"})"
            if _probe_res="$(rvdk_probe_fastest_mirror debian "$scheme" "dists/${_suite}/InRelease" "$arch")"; then
                _win="${_probe_res%% *}"
                _ms="${_probe_res#* }"
                RVDK_MIRROR_DEBIAN="$_win"
                RVDK_MIRROR_DEBIAN_MS="$_ms"
                any_probed="true"
                probe_summary+=("debian=${_win} (${_ms}ms)")
            fi
        fi
        if [[ "$need_debian_sec" == "true" ]] && [[ "$reprobe" == "true" || "${RVDK_MIRRORS_PROBED:-0}" != "1" || "${RVDK_MIRRORS_SCHEME:-}" != "$scheme" || -z "${RVDK_MIRROR_DEBIAN_SECURITY:-}" ]]; then
            local _sec_fb="trixie-security"
            if [[ -n "$deb_effective_codename" && "$deb_effective_codename" != "sid" && "$deb_effective_codename" != "unstable" && "$deb_effective_codename" != "experimental" ]]; then
                _sec_fb="${deb_effective_codename}-security"
            fi
            _suite="$(_rvdk_apt_detect_suite_for_regex "$deb_sec_re" "$_sec_fb" ${src_files[@]+"${src_files[@]}"})"
            if _probe_res="$(rvdk_probe_fastest_mirror debian-security "$scheme" "dists/${_suite}/InRelease" "$arch")"; then
                _win="${_probe_res%% *}"
                _ms="${_probe_res#* }"
                RVDK_MIRROR_DEBIAN_SECURITY="$_win"
                RVDK_MIRROR_DEBIAN_SECURITY_MS="$_ms"
                any_probed="true"
                probe_summary+=("debian-security=${_win} (${_ms}ms)")
            fi
        fi
        if [[ "$need_ubuntu_ports" == "true" ]] && [[ "$reprobe" == "true" || "${RVDK_MIRRORS_PROBED:-0}" != "1" || "${RVDK_MIRRORS_SCHEME:-}" != "$scheme" || -z "${RVDK_MIRROR_UBUNTU_PORTS:-}" ]]; then
            _suite="$(_rvdk_apt_detect_suite_for_regex "$ub_ports_re" "${ubuntu_codename:-${os_codename:-noble}}" ${src_files[@]+"${src_files[@]}"})"
            if _probe_res="$(rvdk_probe_fastest_mirror ubuntu-ports "$scheme" "dists/${_suite}/InRelease" "$arch")"; then
                _win="${_probe_res%% *}"
                _ms="${_probe_res#* }"
                RVDK_MIRROR_UBUNTU_PORTS="$_win"
                RVDK_MIRROR_UBUNTU_PORTS_MS="$_ms"
                any_probed="true"
                probe_summary+=("ubuntu-ports=${_win} (${_ms}ms)")
            fi
        fi
        if [[ "$need_ubuntu" == "true" ]] && [[ "$reprobe" == "true" || "${RVDK_MIRRORS_PROBED:-0}" != "1" || "${RVDK_MIRRORS_SCHEME:-}" != "$scheme" || -z "${RVDK_MIRROR_UBUNTU:-}" ]]; then
            _suite="$(_rvdk_apt_detect_suite_for_regex "$ub_re" "${ubuntu_codename:-${os_codename:-noble}}" ${src_files[@]+"${src_files[@]}"})"
            if _probe_res="$(rvdk_probe_fastest_mirror ubuntu "$scheme" "dists/${_suite}/InRelease" "$arch")"; then
                _win="${_probe_res%% *}"
                _ms="${_probe_res#* }"
                RVDK_MIRROR_UBUNTU="$_win"
                RVDK_MIRROR_UBUNTU_MS="$_ms"
                any_probed="true"
                probe_summary+=("ubuntu=${_win} (${_ms}ms)")
            fi
        fi

        if [[ "$any_probed" == "true" ]]; then
            RVDK_MIRRORS_PROBED="1"
            RVDK_MIRRORS_SCHEME="$scheme"
            RVDK_MIRRORS_PROBED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)"
            rvdk_mirrors_save_cache
            _rvdk_apt_log_ok "Probed fastest ${scheme_upper} APT mirror(s): $(rvdk_join_by ", " "${probe_summary[@]}")"
        elif [[ "$first_boot" == "true" ]]; then
            _rvdk_apt_log_warn "First-boot mirror probe unreachable (offline); leaving APT sources unchanged until next online run"
            export _RVDK_APT_MIRRORS_CHECKED="1"
            return 0
        fi
    fi

    local deb_base="${RVDK_MIRROR_DEBIAN:-$(rvdk_mirror_default_for debian)}"
    local deb_sec_base="${RVDK_MIRROR_DEBIAN_SECURITY:-$(rvdk_mirror_default_for debian-security)}"
    local ub_ports_base="${RVDK_MIRROR_UBUNTU_PORTS:-$(rvdk_mirror_default_for ubuntu-ports)}"
    local ub_base="${RVDK_MIRROR_UBUNTU:-$(rvdk_mirror_default_for ubuntu)}"

    local changed="false" rewritten bname
    for f in ${src_files[@]+"${src_files[@]}"}; do
        [[ -f "$f" ]] || continue
        rewritten="$(_rvdk_apt_rewrite_stream "$f" "$scheme" "$deb_base" "$deb_sec_base" "$ub_ports_base" "$ub_base")"

        if ! printf '%s\n' "$rewritten" | cmp -s - "$f" 2>/dev/null; then
            mkdir -p "$backup_dir"
            bname="$(printf '%s' "$f" | sed 's@^/@@; s@/@__@g')"
            [[ -f "${backup_dir}/${bname}.orig" ]] || cp -a "$f" "${backup_dir}/${bname}.orig" 2>/dev/null || true
            printf '%s\n' "$rewritten" | rvdk_atomic_write "$f" 0644
            changed="true"
        fi
    done

    # Append missing `${suite}-security` entry on Debian vendor images using probed fastest security mirror
    if [[ "$will_add_deb_sec" == "true" && -f "$sources_list" ]]; then
        mkdir -p "$backup_dir"
        bname="$(printf '%s' "$sources_list" | sed 's@^/@@; s@/@__@g')"
        [[ -f "${backup_dir}/${bname}.orig" ]] || cp -a "$sources_list" "${backup_dir}/${bname}.orig" 2>/dev/null || true
        local sec_opt=""
        if grep -Eq '^[[:space:]]*deb[[:space:]]+\[signed-by=/usr/share/keyrings/debian-archive-keyring\.gpg\]' "$sources_list" 2>/dev/null; then
            sec_opt="[signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] "
        fi
        local sec_comps="main contrib non-free non-free-firmware"
        [[ "$deb_effective_codename" == "bullseye" ]] && sec_comps="main contrib non-free"
        {
            cat "$sources_list"
            printf 'deb %s%s://%s %s-security %s\n' "$sec_opt" "$scheme" "$deb_sec_base" "$deb_effective_codename" "$sec_comps"
        } | rvdk_atomic_write "$sources_list" 0644
        changed="true"
    fi

    # Purge any leftover CN cached index files in /var/lib/apt/lists/ whose mirror
    # host is no longer configured in active APT sources (preserves active vendor
    # repos such as RockOS mirror.iscas.ac.cn/rockos/* and any regionally probed
    # active mirror so Pass-2 stays [SKIP]).
    local stale_cn_lists="false"
    if [[ -d "$apt_lists_dir" ]]; then
        local _cn_tok
        for _cn_tok in huaweicloud tsinghua aliyun ustc.edu bfsu.edu 163.com tencent iscas.ac.cn cn.archive.ubuntu; do
            if [[ -n "$(find "$apt_lists_dir" -maxdepth 1 -type f -name "*${_cn_tok}*" -print -quit 2>/dev/null)" ]]; then
                local _tok_active="false"
                for f in ${src_files[@]+"${src_files[@]}"}; do
                    [[ -f "$f" ]] || continue
                    if awk -v tok="$_cn_tok" '!/^[[:space:]]*#/ && index($0, tok) { found=1; exit } END { exit !found }' "$f" 2>/dev/null; then
                        _tok_active="true"
                        break
                    fi
                done
                if [[ "$_tok_active" != "true" ]]; then
                    stale_cn_lists="true"
                    break
                fi
            fi
        done
    fi

    export _RVDK_APT_MIRRORS_CHECKED="1"

    if [[ "$changed" == "true" || "$stale_cn_lists" == "true" ]]; then
        rm -rf "${apt_lists_dir:?}"/* 2>/dev/null || true
        export RVDK_NO_APT_UPDATE="0"
        if [[ "$need_ca_upgrade" == "true" ]]; then
            _rvdk_apt_run_update || true
            DEBIAN_FRONTEND=noninteractive apt-get -y -o DPkg::Lock::Timeout=120 install ca-certificates >/dev/null 2>&1 || true
            if [[ -s "$ca_bundle" ]]; then
                export _RVDK_APT_MIRRORS_CHECKED="0"
                rvdk_apt_normalize_mirrors --quiet-skip --reprobe
                return 0
            fi
        fi
        _rvdk_apt_log_ok "Normalized APT sources onto fastest signed ${scheme_upper} mirrors (${os_id})"
    elif [[ "$quiet_skip" != "true" ]]; then
        _rvdk_apt_log_skip "APT mirrors already converged on fastest signed ${scheme_upper} endpoints"
    fi
}

rvdk_apt_mark_updated() {
    export RVDK_NO_APT_UPDATE="1"
    if [[ -n "${RVDK_APT_STAMP_FILE:-}" ]]; then
        touch "$RVDK_APT_STAMP_FILE" 2>/dev/null || true
    fi
}

rvdk_apt_update() {
    if [[ "${_RVDK_APT_MIRRORS_CHECKED:-0}" != "1" ]]; then
        rvdk_apt_normalize_mirrors --quiet-skip
    fi
    if [[ "${RVDK_NO_APT_UPDATE:-0}" == "1" || "${RVDK_NO_APT_UPDATE:-false}" == "true" ]]; then
        if rvdk_apt_has_lists; then
            return 0
        fi
    fi
    _rvdk_apt_run_update || return $?
    rvdk_apt_mark_updated
}

rvdk_pkg_installed() {
    dpkg-query -W -f='${Status}\n' "$1" 2>/dev/null | grep -qx "install ok installed"
}

rvdk_apt_ensure() {
    local missing=()
    local pkg
    for pkg in "$@"; do
        [[ -z "$pkg" ]] && continue
        if ! rvdk_pkg_installed "$pkg"; then
            missing+=("$pkg")
        fi
    done

    [[ ${#missing[@]} -eq 0 ]] && return 0

    local flags=(-y -o DPkg::Lock::Timeout=120 -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")
    if [[ -n "${APT_FLAGS[0]+x}" ]]; then
        flags=("${APT_FLAGS[@]}")
    fi

    rvdk_apt_update
    if ! apt-get install "${flags[@]}" "${missing[@]}"; then
        # Self-heal if --no-apt-update was passed with stale mirror indices
        RVDK_NO_APT_UPDATE="0" rvdk_apt_update
        apt-get install "${flags[@]}" "${missing[@]}"
    fi
}
