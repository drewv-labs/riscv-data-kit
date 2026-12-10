#!/usr/bin/env bash
# ==============================================================================
# DREW-V Labs // RVDK Remote SSH Engine Installer
# Path: riscv-data-kit/src/utils/ssh-install.sh
# Description: Streams a clean local riscv-data-kit checkout or installed engine
#              over SSH to a target node and runs `install-cli.sh --from-local`
#              remotely with atomic engine staging and symlink convergence.
#
# Usage:
#   rvdk ssh-install <user@host> [options]
#   rvdk ssh-install <local_repo_dir> <user@host> [options]
# ==============================================================================

set -Eeuo pipefail

_SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    _SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
_SRC_ROOT=""
_REPO_ROOT=""
if [[ -n "$_SCRIPT_DIR" ]]; then
    _SRC_ROOT="$(cd "${_SCRIPT_DIR}/.." && pwd)"
    _REPO_ROOT="$(cd "${_SCRIPT_DIR}/../.." && pwd)"
fi

# @RVDK_INLINE_LIBS: common
if [[ -z "${_RVDK_COMMON_SH_LOADED:-}" ]]; then
    if [[ -n "$_SRC_ROOT" && -f "${_SRC_ROOT}/lib/common.sh" ]]; then
        # shellcheck source=src/lib/common.sh
        source "${_SRC_ROOT}/lib/common.sh"
    else
        log_info()  { printf "\033[1;36m[RVDK:SSH]\033[0m %s\n" "$1"; }
        log_ok()    { printf "\033[1;32m  [OK]\033[0m %s\n" "$1"; }
        log_warn()  { printf "\033[1;33m[WARN]\033[0m %s\n" "$1" >&2; }
        log_fatal() { printf "\033[1;31m[RVDK:FATAL]\033[0m %s\n" "$1" >&2; exit 1; }
        rvdk_log_init() { :; }
    fi
fi

rvdk_log_init "RVDK:SSH"

usage() {
    cat <<'EOF'
Usage:
  rvdk ssh-install <user@host> [options]
  rvdk ssh-install <local_repo_dir> <user@host> [options]

Description:
  Push a local riscv-data-kit checkout (or this CLI's local engine when
  <local_repo_dir> is omitted) to a remote node over SSH and install it into
  /usr/local/share/rvdk/engine with /usr/local/bin/rvdk (+ /usr/bin/rvdk).

Options:
  -p, --port <port>         Remote SSH port
  -i, --identity <keyfile>  SSH private key path
  -o, --ssh-opt <Option>    Extra OpenSSH -o option (repeatable)
      --with-git            Include .git metadata in transfer (excluded by default)
  -q, --quiet               Suppress remote post-install banner
      --dry-run             Validate local source & print transfer plan without connecting
  -h, --help                Show this help message and exit

Examples:
  rvdk ssh-install user@192.0.2.10
  rvdk ssh-install ~/repos/riscv-data-kit user@192.0.2.10
  rvdk ssh-install ~/repos/riscv-data-kit operator@node -p 2222 -i ~/.ssh/id_ed25519
EOF
}

DEFAULT_SRC="$_REPO_ROOT"
SSH_PORT=""
SSH_IDENTITY=""
SSH_EXTRA_OPTS=()
WITH_GIT="false"
QUIET_MODE="false"
DRY_RUN="false"
POSITIONAL=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --default-src)
            [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '--default-src' requires a directory path."
            DEFAULT_SRC="$2"
            shift 2
            ;;
        --default-src=*)
            DEFAULT_SRC="${1#*=}"
            [[ -n "$DEFAULT_SRC" ]] || log_fatal "Option '--default-src' requires a directory path."
            shift
            ;;
        -p|--port)
            [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires a port number."
            SSH_PORT="$2"
            shift 2
            ;;
        --port=*)
            SSH_PORT="${1#*=}"
            [[ -n "$SSH_PORT" ]] || log_fatal "Option '--port' requires a port number."
            shift
            ;;
        -i|--identity)
            [[ -z "${2:-}" || "${2:-}" == -* ]] && log_fatal "Option '$1' requires a key file path."
            SSH_IDENTITY="$2"
            shift 2
            ;;
        --identity=*)
            SSH_IDENTITY="${1#*=}"
            [[ -n "$SSH_IDENTITY" ]] || log_fatal "Option '--identity' requires a key file path."
            shift
            ;;
        -o|--ssh-opt)
            [[ -z "${2:-}" ]] && log_fatal "Option '$1' requires an SSH option value."
            SSH_EXTRA_OPTS+=("$2")
            shift 2
            ;;
        --ssh-opt=*)
            _opt_val="${1#*=}"
            [[ -n "$_opt_val" ]] || log_fatal "Option '--ssh-opt' requires an SSH option value."
            SSH_EXTRA_OPTS+=("$_opt_val")
            shift
            ;;
        --with-git)
            WITH_GIT="true"
            shift
            ;;
        -q|--quiet)
            QUIET_MODE="true"
            shift
            ;;
        --dry-run)
            DRY_RUN="true"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            while [[ $# -gt 0 ]]; do
                POSITIONAL+=("$1")
                shift
            done
            ;;
        -*)
            log_fatal "Unknown option: $1 (try 'rvdk ssh-install --help')"
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done

SRC_DIR=""
TARGET=""
case "${#POSITIONAL[@]}" in
    1)
        SRC_DIR="$DEFAULT_SRC"
        TARGET="${POSITIONAL[0]}"
        ;;
    2)
        SRC_DIR="${POSITIONAL[0]}"
        TARGET="${POSITIONAL[1]}"
        ;;
    *)
        usage >&2
        exit 1
        ;;
esac

if [[ -z "$TARGET" || "$TARGET" == -* || "$TARGET" =~ [[:space:][:cntrl:]] ]]; then
    log_fatal "Invalid SSH target: '${TARGET}' (expected user@host or SSH config alias)."
fi

if [[ -n "$SSH_PORT" ]]; then
    if [[ ! "$SSH_PORT" =~ ^[0-9]+$ ]] || (( SSH_PORT < 1 || SSH_PORT > 65535 )); then
        log_fatal "Invalid SSH port: '${SSH_PORT}' (expected 1..65535)."
    fi
fi

if [[ -n "$SSH_IDENTITY" && ! -r "$SSH_IDENTITY" ]]; then
    log_fatal "SSH identity file is not readable: '${SSH_IDENTITY}'."
fi

if [[ -z "$SRC_DIR" || ! -d "$SRC_DIR" ]]; then
    log_fatal "Local RVDK source directory not found: '${SRC_DIR}'."
fi
SRC_DIR="$(cd "$SRC_DIR" && pwd)"

if [[ ! -f "${SRC_DIR}/bootstrap.sh" || ! -f "${SRC_DIR}/install-cli.sh" || ! -f "${SRC_DIR}/src/lib/common.sh" ]]; then
    log_fatal "Directory '${SRC_DIR}' does not look like a riscv-data-kit engine/checkout (missing bootstrap.sh, install-cli.sh, or src/lib/common.sh)."
fi

command -v ssh >/dev/null 2>&1 || log_fatal "Required command 'ssh' not found on PATH."
command -v tar >/dev/null 2>&1 || log_fatal "Required command 'tar' not found on PATH."

# Resolve a clean, shell-safe version label from git or .rvdk-version
VERSION_LABEL=""
if command -v git >/dev/null 2>&1 && [[ -d "${SRC_DIR}/.git" ]]; then
    VERSION_LABEL="$(git -C "$SRC_DIR" rev-parse --short HEAD 2>/dev/null || true)"
    if [[ -n "$VERSION_LABEL" && -n "$(git -C "$SRC_DIR" status --porcelain 2>/dev/null || true)" ]]; then
        VERSION_LABEL="${VERSION_LABEL}-dirty"
    fi
elif [[ -r "${SRC_DIR}/.rvdk-version" ]]; then
    VERSION_LABEL="$(head -n 1 "${SRC_DIR}/.rvdk-version" 2>/dev/null | tr -d '\r\n' || true)"
fi
if [[ -z "$VERSION_LABEL" || ! "$VERSION_LABEL" =~ ^[A-Za-z0-9._-]+$ ]]; then
    VERSION_LABEL="local"
fi

# Build cross-platform tar options (strip macOS AppleDouble/xattrs when supported)
export COPYFILE_DISABLE=1
TAR_EXTRA_FLAGS=()
for _tf in --no-xattrs --no-mac-metadata --no-acls --no-fflags --disable-copyfile; do
    if tar -cf /dev/null "$_tf" -T /dev/null 2>/dev/null; then
        TAR_EXTRA_FLAGS+=("$_tf")
    fi
done

TAR_EXCLUDES=(
    --exclude=.venv
    --exclude=__pycache__
    --exclude='*.pyc'
    --exclude=.pytest_cache
    --exclude=.mypy_cache
    --exclude=.ruff_cache
    --exclude=.DS_Store
    --exclude='._*'
    --exclude=dist
    --exclude=build
    --exclude='*.egg-info'
    --exclude='*.img'
    --exclude='*.img.xz'
    --exclude='*.img.gz'
    --exclude='*.iso'
    --exclude=node_modules
)
if [[ "$WITH_GIT" != "true" ]]; then
    TAR_EXCLUDES+=(--exclude=.git)
fi

SSH_BASE_OPTS=()
[[ -n "$SSH_PORT" ]] && SSH_BASE_OPTS+=(-p "$SSH_PORT")
[[ -n "$SSH_IDENTITY" ]] && SSH_BASE_OPTS+=(-i "$SSH_IDENTITY")
for _so in ${SSH_EXTRA_OPTS[@]+"${SSH_EXTRA_OPTS[@]}"}; do
    SSH_BASE_OPTS+=(-o "$_so")
done

if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Source  : ${SRC_DIR} (${VERSION_LABEL})"
    log_info "[DRY-RUN] Target  : ${TARGET}"
    log_info "[DRY-RUN] Git dir : ${WITH_GIT}"
    log_info "[DRY-RUN] Quiet   : ${QUIET_MODE}"
    log_info "[DRY-RUN] Tar opts: ${TAR_EXTRA_FLAGS[*]:-(none)}"
    exit 0
fi

# Ephemeral ControlMaster socket in /tmp (short path avoids macOS 104-byte SUN_LEN limit)
MUX_DIR="$(mktemp -d /tmp/rvdk-ssh.XXXXXX)"
chmod 0700 "$MUX_DIR"
MUX_SOCK="${MUX_DIR}/s"

_rvdk_ssh_cleanup() {
    if [[ -S "$MUX_SOCK" ]]; then
        ssh ${SSH_BASE_OPTS[@]+"${SSH_BASE_OPTS[@]}"} -S "$MUX_SOCK" -O exit -- "$TARGET" >/dev/null 2>&1 || true
    fi
    rm -rf "$MUX_DIR" 2>/dev/null || true
}
trap '_rvdk_ssh_cleanup' EXIT
trap '_rvdk_ssh_cleanup; trap - INT; kill -INT $$' INT
trap '_rvdk_ssh_cleanup; trap - TERM; kill -TERM $$' TERM

SSH_MUX_OPTS=(
    ${SSH_BASE_OPTS[@]+"${SSH_BASE_OPTS[@]}"}
    -o ControlMaster=auto
    -o "ControlPath=${MUX_SOCK}"
    -o ControlPersist=60
)

log_info "Streaming local RVDK engine (${SRC_DIR} @ ${VERSION_LABEL}) -> ${TARGET}..."

# Step 1: Stream gzipped snapshot over a clean binary channel (no PTY) into a remote mktemp dir.
# Use POSIX `sh -c` so non-POSIX remote login shells (fish/csh/ash) work identically.
IFS= read -r -d '' REMOTE_STAGE_CMD <<'__RVDK_STAGE_EOF__' || true
sh -c 'set -eu; d="$(mktemp -d "${TMPDIR:-/tmp}/rvdk-ssh-install.XXXXXX")"; chmod 0700 "$d"; if ! tar -xzf - -C "$d"; then rm -rf "$d"; exit 1; fi; printf "RVDK_STAGE_DIR=%s\n" "$d"'
__RVDK_STAGE_EOF__

STAGE_OUT=""
STAGE_RC=0
STAGE_OUT="$(
    tar -C "$SRC_DIR" ${TAR_EXTRA_FLAGS[@]+"${TAR_EXTRA_FLAGS[@]}"} "${TAR_EXCLUDES[@]}" -czf - . \
        | ssh "${SSH_MUX_OPTS[@]}" -T -- "$TARGET" "$REMOTE_STAGE_CMD"
)" || STAGE_RC=$?

if [[ "$STAGE_RC" -ne 0 ]]; then
    log_fatal "Failed to stream RVDK engine to '${TARGET}' (exit ${STAGE_RC})."
fi

REMOTE_STAGE="$(printf '%s\n' "$STAGE_OUT" | awk -F= '/^RVDK_STAGE_DIR=/ { val = $2 } END { print val }' | tr -d '\r')"
if [[ ! "$REMOTE_STAGE" =~ ^/[A-Za-z0-9._/-]+/rvdk-ssh-install\.[A-Za-z0-9]+$ ]]; then
    log_fatal "Remote staging did not return a valid temporary path (got '${REMOTE_STAGE}')."
fi
log_ok "Staged snapshot on ${TARGET} (${REMOTE_STAGE})"

# Step 2: Execute remote `install-cli.sh --from-local` with PTY allocation when local terminal
# is interactive so `sudo` can prompt cleanly on fresh nodes without NOPASSWD sudo.
SSH_TTY_FLAG="-T"
if [[ -t 0 && -t 1 ]]; then
    SSH_TTY_FLAG="-t"
fi

REMOTE_QUIET_ARG="false"
[[ "$QUIET_MODE" == "true" ]] && REMOTE_QUIET_ARG="true"

IFS= read -r -d '' REMOTE_INSTALL_CMD <<'__RVDK_INSTALL_EOF__' || true
sh -c 'set -eu; stage="$1"; ver="$2"; quiet="$3"; cleanup() { rm -rf -- "$stage"; }; trap cleanup EXIT; qflag=""; [ "$quiet" = "true" ] && qflag="--quiet"; if [ "$(id -u)" -eq 0 ]; then bash "$stage/install-cli.sh" --from-local "$stage" --version-label "$ver" $qflag; elif command -v sudo >/dev/null 2>&1; then sudo bash "$stage/install-cli.sh" --from-local "$stage" --version-label "$ver" $qflag; else printf "[RVDK:FATAL] Remote user is non-root and sudo is not installed.\n" >&2; exit 1; fi' _
__RVDK_INSTALL_EOF__

log_info "Running remote RVDK CLI installer on ${TARGET}..."
INSTALL_RC=0
REMOTE_INSTALL_CMD="${REMOTE_INSTALL_CMD%$'\n'}"
ssh "${SSH_MUX_OPTS[@]}" "$SSH_TTY_FLAG" -- "$TARGET" \
    "${REMOTE_INSTALL_CMD} ${REMOTE_STAGE} ${VERSION_LABEL} ${REMOTE_QUIET_ARG}" || INSTALL_RC=$?

if [[ "$INSTALL_RC" -ne 0 ]]; then
    log_fatal "Remote RVDK CLI installation failed on '${TARGET}' (exit ${INSTALL_RC})."
fi

log_ok "Installed RVDK (${VERSION_LABEL}) on ${TARGET}"
