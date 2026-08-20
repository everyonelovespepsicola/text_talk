#!/usr/bin/env bash
set -e

# Export clean Linux PATH & PEP 668 override for python-for-android
export PATH="$HOME/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin"
export PIP_BREAK_SYSTEM_PACKAGES=1

# Auto-install pip if missing
if ! command -v pip3 &> /dev/null && ! command -v pip &> /dev/null; then
    echo "[+] Installing user-level pip in WSL..."
    curl -sSL https://bootstrap.pypa.io/get-pip.py -o /tmp/get-pip.py
    python3 /tmp/get-pip.py --user --break-system-packages >/dev/null 2>&1 || true
fi

# Auto-install Buildozer & Cython
echo "[+] Ensuring latest Buildozer and Cython in WSL..."
python3 -m pip install --user --break-system-packages -U pip setuptools wheel virtualenv buildozer cython >/dev/null 2>&1 || true

# Navigate to project directory
TARGET_DIR="${1:-$PWD}"
echo "[+] Navigating to project directory: $TARGET_DIR"
cd "$TARGET_DIR"

if [ ! -f "buildozer.spec" ]; then
    echo "[!] Error: buildozer.spec not found in $TARGET_DIR"
    exit 1
fi

echo "[+] Launching Buildozer Android APK compilation (Stable p4a v2024.01.21)..."
yes | buildozer android debug
