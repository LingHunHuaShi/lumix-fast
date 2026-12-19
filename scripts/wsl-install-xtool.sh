#!/usr/bin/env bash
# Install Swift 6.4 (via swiftly), usbmuxd, and xtool (extracted AppImage to avoid WSL2 FUSE hangs)
# on Ubuntu 24.04 inside WSL2.
#
# Usage (inside WSL2 Ubuntu):
#   bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-install-xtool.sh

set -euo pipefail

SWIFT_VERSION="${SWIFT_VERSION:-6.4}"
SWIFT_FULL_VERSION="${SWIFT_FULL_VERSION:-6.4.4}"
ARCH="$(uname -m)"
if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
    SWIFT_INSTALL_MODE="${SWIFT_INSTALL_MODE:-system}"
else
    SUDO="sudo"
    SWIFT_INSTALL_MODE="${SWIFT_INSTALL_MODE:-swiftly}"
fi

echo "=== [1/5] Checking OS & architecture ==="
echo "Arch: ${ARCH}"
if [ -r /etc/os-release ]; then
    . /etc/os-release
    echo "OS: ${PRETTY_NAME:-unknown}"
fi

echo ""
echo "=== [2/5] Installing Ubuntu system dependencies (Swift + usbmuxd + USB tools) ==="
${SUDO} apt-get update
${SUDO} env DEBIAN_FRONTEND=noninteractive apt-get install -y \
    binutils \
    build-essential \
    ca-certificates \
    curl \
    git \
    gnupg2 \
    libc6-dev \
    libcurl4-openssl-dev \
    libedit2 \
    libfuse2t64 \
    libimobiledevice-utils \
    libncurses-dev \
    libpython3-dev \
    libsqlite3-0 \
    libxml2-dev \
    libz3-dev \
    pkg-config \
    rsync \
    tzdata \
    unzip \
    usbmuxd \
    usbutils \
    xz-utils \
    zlib1g-dev

echo ""
echo "=== [3/5] Installing Swift ${SWIFT_VERSION} (mode: ${SWIFT_INSTALL_MODE}) ==="
if [ -f /etc/profile.d/swift.sh ]; then
    # shellcheck disable=SC1091
    source /etc/profile.d/swift.sh
fi
SWIFTLY_ENV="${HOME}/.local/share/swiftly/env.sh"
if [ -f "${SWIFTLY_ENV}" ]; then
    # shellcheck disable=SC1090
    source "${SWIFTLY_ENV}"
fi

if command -v swift >/dev/null 2>&1 && swift --version 2>/dev/null | grep -q "Swift version ${SWIFT_VERSION}"; then
    echo "[OK] Swift ${SWIFT_VERSION} already installed: $(swift --version | head -n 1)"
elif [ "${SWIFT_INSTALL_MODE}" = "system" ]; then
    UBUNTU_DIR="ubuntu2404"
    UBUNTU_TAG="ubuntu24.04"
    if [ "${ARCH}" = "aarch64" ]; then
        UBUNTU_DIR="ubuntu2404-aarch64"
        UBUNTU_TAG="ubuntu24.04-aarch64"
    fi
    SWIFT_TARBALL="swift-${SWIFT_FULL_VERSION}-RELEASE-${UBUNTU_TAG}.tar.gz"
    SWIFT_URL="https://download.swift.org/swift-${SWIFT_FULL_VERSION}-release/${UBUNTU_DIR}/swift-${SWIFT_FULL_VERSION}-RELEASE/${SWIFT_TARBALL}"
    SWIFT_CACHE="/tmp/${SWIFT_TARBALL}"
    echo "Downloading ${SWIFT_URL} (~1 GB, resumable)..."
    curl -fL --retry 5 --retry-delay 3 -C - "${SWIFT_URL}" -o "${SWIFT_CACHE}"
    echo "Extracting Swift ${SWIFT_FULL_VERSION} to /opt/swift/${SWIFT_FULL_VERSION}..."
    ${SUDO} rm -rf "/opt/swift/${SWIFT_FULL_VERSION}"
    ${SUDO} mkdir -p "/opt/swift/${SWIFT_FULL_VERSION}"
    ${SUDO} tar -xzf "${SWIFT_CACHE}" --strip-components=1 -C "/opt/swift/${SWIFT_FULL_VERSION}"
    ${SUDO} ln -sfn "/opt/swift/${SWIFT_FULL_VERSION}" /opt/swift/current
    rm -f "${SWIFT_CACHE}"

    ${SUDO} tee /etc/profile.d/swift.sh >/dev/null <<'EOF'
export PATH="/opt/swift/current/usr/bin:${PATH}"
EOF
    if ! grep -q '/opt/swift/current/usr/bin' /etc/bash.bashrc 2>/dev/null; then
        echo 'export PATH="/opt/swift/current/usr/bin:${PATH}"' | ${SUDO} tee -a /etc/bash.bashrc >/dev/null
    fi
    if [ -f /etc/environment ] && ! grep -q '/opt/swift/current/usr/bin' /etc/environment 2>/dev/null; then
        ${SUDO} sed -i 's|^PATH="\(.*\)"|PATH="/opt/swift/current/usr/bin:\1"|' /etc/environment || true
    fi
    export PATH="/opt/swift/current/usr/bin:${PATH}"
else
    if [ ! -f "${SWIFTLY_ENV}" ]; then
        TMP_SWIFTLY="$(mktemp -d)"
        trap 'rm -rf "${TMP_SWIFTLY}"' EXIT
        echo "Downloading swiftly for ${ARCH}..."
        curl -fL "https://download.swift.org/swiftly/linux/swiftly-${ARCH}.tar.gz" -o "${TMP_SWIFTLY}/swiftly.tar.gz"
        tar -zxf "${TMP_SWIFTLY}/swiftly.tar.gz" -C "${TMP_SWIFTLY}"
        "${TMP_SWIFTLY}/swiftly" init --assume-yes --skip-install
        rm -rf "${TMP_SWIFTLY}"
        trap - EXIT
    fi

    # shellcheck disable=SC1090
    source "${SWIFTLY_ENV}"

    if ! grep -q 'swiftly/env.sh' "${HOME}/.bashrc" 2>/dev/null; then
        {
            echo ""
            echo "# Swift toolchain (swiftly)"
            echo '[ -f "$HOME/.local/share/swiftly/env.sh" ] && . "$HOME/.local/share/swiftly/env.sh"'
        } >> "${HOME}/.bashrc"
    fi

    echo "Installing Swift ${SWIFT_VERSION} via swiftly (this may take a few minutes)..."
    swiftly install "${SWIFT_VERSION}" --use
fi
swift --version

echo ""
echo "=== [4/5] Installing latest xtool (extracted AppImage -> /opt/xtool) ==="
# Note: Extracting the AppImage avoids WSL2 FUSE deadlocks during large Xcode.xip extraction
# (see https://github.com/xtool-org/xtool/issues/316).
TMP_XTOOL="$(mktemp -d)"
trap 'rm -rf "${TMP_XTOOL}"' EXIT
XTOOL_URL="https://github.com/xtool-org/xtool/releases/latest/download/xtool-${ARCH}.AppImage"
echo "Downloading ${XTOOL_URL}..."
curl -fL --retry 5 --retry-delay 3 "${XTOOL_URL}" -o "${TMP_XTOOL}/xtool.AppImage"
chmod +x "${TMP_XTOOL}/xtool.AppImage"

echo "Extracting xtool AppImage (FUSE-free mode for WSL2 reliability)..."
(cd "${TMP_XTOOL}" && ./xtool.AppImage --appimage-extract >/dev/null)

${SUDO} rm -rf /opt/xtool
${SUDO} mv "${TMP_XTOOL}/squashfs-root" /opt/xtool
${SUDO} chmod -R a+rX /opt/xtool
${SUDO} ln -sf /opt/xtool/AppRun /usr/local/bin/xtool
rm -rf "${TMP_XTOOL}"
trap - EXIT

echo "[OK] Installed xtool:"
xtool --version || xtool --help | head -n 5

echo ""
echo "=== [5/5] Checking WSL systemd configuration for usbmuxd ==="
if [ ! -f /etc/wsl.conf ] || ! grep -q 'systemd=true' /etc/wsl.conf 2>/dev/null; then
    echo "Enabling systemd in /etc/wsl.conf so usbmuxd can run as a service..."
    ${SUDO} tee /etc/wsl.conf >/dev/null <<'EOF'
[boot]
systemd=true
EOF
    echo "[NOTE] Run 'wsl --shutdown' in Windows PowerShell once so systemd takes effect."
else
    echo "[OK] /etc/wsl.conf already has systemd=true."
fi

echo ""
echo "=================================================================="
echo "  WSL2 Swift + xtool installation complete!"
echo "=================================================================="
echo "Remaining manual steps (interactive):"
echo "  1. Download Xcode.xip (e.g. Xcode 27.1) in Windows browser:"
echo "       https://developer.apple.com/download/all/?q=Xcode"
echo "  2. Copy Xcode.xip into WSL2 Linux ext4 (MUCH faster than /mnt/c):"
echo "       mkdir -p ~/Downloads && cp /mnt/c/Users/<YourUser>/Downloads/Xcode_*.xip ~/Downloads/"
echo "  3. Run one-time interactive setup (Apple ID + 2FA + Xcode.xip path):"
echo "       xtool setup"
echo "  4. Verify iOS Swift SDK:"
echo "       swift sdk list   # should include 'darwin'"
echo "=================================================================="
