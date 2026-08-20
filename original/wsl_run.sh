#!/usr/bin/env bash
set -e

# Export clean Linux PATH
export PATH="$HOME/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin"

# Auto-install pip if missing
if ! command -v pip3 &> /dev/null && ! command -v pip &> /dev/null; then
    echo "[+] Installing user-level pip in WSL..."
    curl -sSL https://bootstrap.pypa.io/get-pip.py -o /tmp/get-pip.py
    python3 /tmp/get-pip.py --user --break-system-packages >/dev/null 2>&1 || true
fi

# Auto-install Buildozer & Cython if missing
if ! command -v buildozer &> /dev/null; then
    echo "[+] Installing user-level Buildozer & Cython in WSL..."
    python3 -m pip install --user --break-system-packages buildozer cython >/dev/null 2>&1 || true
fi

# Navigate to script directory
DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
cd "$DIR"

echo "[+] Launching Buildozer Android APK compilation..."
buildozer android debug
