#!/usr/bin/env bash
# Daily build & deploy helper for LumixFast inside WSL2.
#
# By default, syncs the Windows workspace (/mnt/e/code-workspace/Lumix-App) into Linux ext4
# (~/lumix-build) before running `xtool dev`, avoiding WSL2 9P filesystem slowness during
# Swift compilation while preserving the `.build` incremental cache.
#
# Usage:
#   bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-dev.sh               # build + install + run on iPhone
#   bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-dev.sh build         # build .app bundle only
#   bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-dev.sh --relay       # use Windows port 27015 relay (Plan B)
#   bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-dev.sh --in-place    # build directly under /mnt/e

set -euo pipefail

# Load Swift PATH if available (system-wide or swiftly)
if [ -f /etc/profile.d/swift.sh ]; then
    # shellcheck disable=SC1091
    source /etc/profile.d/swift.sh
fi
if [ -f "${HOME}/.local/share/swiftly/env.sh" ]; then
    # shellcheck disable=SC1090
    source "${HOME}/.local/share/swiftly/env.sh"
fi

SRC_DIR="${LUMIX_SRC_DIR:-/mnt/e/code-workspace/Lumix-App}"
BUILD_DIR="${LUMIX_BUILD_DIR:-${HOME}/lumix-build}"
USE_RELAY=0
IN_PLACE=0
EXTRA_ARGS=()

for arg in "$@"; do
    case "$arg" in
        --relay)
            USE_RELAY=1
            ;;
        --in-place)
            IN_PLACE=1
            ;;
        *)
            EXTRA_ARGS+=("$arg")
            ;;
    esac
done

# Sanity checks
for cmd in swift xtool; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "[ERROR] '$cmd' not found. Run scripts/wsl-install-xtool.sh first." >&2
        exit 1
    fi
done

if ! swift sdk list 2>/dev/null | grep -qi darwin; then
    echo "[ERROR] Darwin iOS SDK not installed yet. Run 'xtool setup' first." >&2
    exit 1
fi

# Detect build-only mode (no USB / usbmuxd / sudo needed)
IS_BUILD_ONLY=0
for arg in "${EXTRA_ARGS[@]:-}"; do
    if [ "$arg" = "build" ]; then
        IS_BUILD_ONLY=1
    fi
done

if [ "$IS_BUILD_ONLY" -eq 0 ]; then
    # USB / usbmuxd setup
    if [ "$USE_RELAY" -eq 1 ]; then
        WIN_HOST="$(ip route list default | awk '{print $3}')"
        export USBMUXD_SOCKET_ADDRESS="${WIN_HOST}:27015"
        echo "[*] Relay mode enabled: USBMUXD_SOCKET_ADDRESS=${USBMUXD_SOCKET_ADDRESS}"
    else
        if ! pgrep -x usbmuxd >/dev/null 2>&1; then
            echo "[*] Starting usbmuxd..."
            if command -v systemctl >/dev/null 2>&1 && systemctl is-system-running >/dev/null 2>&1; then
                sudo systemctl start usbmuxd || sudo usbmuxd
            else
                sudo usbmuxd
            fi
            sleep 1
        fi
    fi

    echo "[*] Connected iOS devices:"
    if command -v idevice_id >/dev/null 2>&1; then
        DEVS="$(idevice_id -l || true)"
        if [ -z "$DEVS" ]; then
            echo "[!] No iOS device detected yet."
            echo "    - USBIPD mode: run '.\\scripts\\windows-attach-iphone.ps1' in Windows PowerShell."
            echo "    - Relay mode : re-run with '--relay' after '.\\scripts\\windows-setup-usbipd.ps1 -RelayMode'."
        else
            echo "$DEVS"
        fi
    fi
fi

# Sync workspace to Linux ext4 for fast Swift builds (unless --in-place)
if [ "$IN_PLACE" -eq 1 ]; then
    WORK_DIR="${SRC_DIR}"
    echo "[*] Building in-place at ${WORK_DIR}"
else
    mkdir -p "${BUILD_DIR}"
    echo "[*] Syncing ${SRC_DIR} -> ${BUILD_DIR} (preserving .build & xtool caches)..."
    rsync -a --delete \
        --exclude '.build' \
        --exclude 'xtool' \
        --exclude '.git' \
        --exclude '.bsp' \
        --exclude '*.xcodeproj' \
        "${SRC_DIR}/" "${BUILD_DIR}/"
    WORK_DIR="${BUILD_DIR}"
fi

cd "${WORK_DIR}"
echo "[*] Running: xtool dev ${EXTRA_ARGS[*]:-}"
exec xtool dev "${EXTRA_ARGS[@]}"
