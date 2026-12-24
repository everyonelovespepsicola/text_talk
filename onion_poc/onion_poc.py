#!/usr/bin/env python3
"""
TextTalk Onion (.onion) P2P Proof of Concept & ADB Benchmark

Tests real device-to-device Tor v3 Onion Service networking between:
  - Node A (PC): Windows tor.exe on PC network
  - Node B (Android): Android libTor.so pushed via ADB to /data/local/tmp/tor_poc/tor
                      running natively over the phone's LTE/Wi-Fi radio.

ADB USB port forwarding/reversing is ONLY used to bridge localhost control/app
harness sockets inside the phone (SocksPort/ControlPort/app port). All actual
chat & chunk traffic between <pc>.onion and <phone>.onion travels over the live
public Tor network (PC <-> 6 Tor relays <-> Phone LTE).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import socket
import statistics
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Optional

ROOT_DIR = Path(__file__).resolve().parent
WIN_TOR_EXE = ROOT_DIR / "bin" / "win" / "tor" / "tor.exe"
ANDROID_ARM64_TOR = ROOT_DIR / "bin" / "android-arm64" / "tor" / "libTor.so"
ANDROID_ARMV7_TOR = ROOT_DIR / "bin" / "android-armv7" / "tor" / "libTor.so"
WORK_DIR = ROOT_DIR / "work"

PC_SOCKS_PORT = 19150
PC_CTRL_PORT = 19151
PC_APP_PORT = 18889

PHONE_REMOTE_DIR = "/data/local/tmp/tor_poc"
PHONE_SOCKS_PORT = 9050
PHONE_CTRL_PORT = 9051
PHONE_APP_PORT = 18890

# Localhost ports on PC mapped to Phone Tor via adb forward
ADB_PHONE_SOCKS_LOCAL = 19250
ADB_PHONE_CTRL_LOCAL = 19251


def run_adb(serial: str, *args: str, check: bool = True, timeout: int = 30) -> subprocess.CompletedProcess[str]:
    cmd = ["adb", "-s", serial, *args]
    return subprocess.run(cmd, capture_output=True, text=True, check=check, timeout=timeout)


def detect_adb_device(preferred: Optional[str] = None) -> str:
    res = subprocess.run(["adb", "devices"], capture_output=True, text=True, check=True)
    devices: list[str] = []
    for line in res.stdout.splitlines()[1:]:
        parts = line.strip().split()
        if len(parts) >= 2 and parts[1] == "device":
            devices.append(parts[0])
    if not devices:
        raise RuntimeError("No online ADB devices found. Connect a phone with USB/Wi-Fi debugging.")
    if preferred:
        if preferred not in devices:
            raise RuntimeError(f"Requested ADB device {preferred!r} not found. Online: {devices}")
        return preferred
    # Prefer moto g power / USB serial first if multiple
    for dev in devices:
        if not dev.startswith("adb-"):
            return dev
    return devices[0]


def socks5_connect(proxy_host: str, proxy_port: int, target_host: str, target_port: int, timeout: float = 45.0) -> socket.socket:
    """Connect to a .onion hostname through Tor SOCKS5 (ATYP=0x03 remote DNS)."""
    sock = socket.create_connection((proxy_host, proxy_port), timeout=timeout)
    sock.settimeout(timeout)
    try:
        # Greeting: VER=5, NMETHODS=1, NO AUTH=0
        sock.sendall(b"\x05\x01\x00")
        resp = sock.recv(2)
        if len(resp) < 2 or resp[0] != 5 or resp[1] != 0:
            raise OSError(f"SOCKS5 greeting failed: {resp!r}")

        host_bytes = target_host.encode("ascii")
        if len(host_bytes) > 255:
            raise ValueError("Target hostname too long")
        req = b"\x05\x01\x00\x03" + bytes([len(host_bytes)]) + host_bytes + target_port.to_bytes(2, "big")
        sock.sendall(req)

        head = _recv_exact(sock, 4)
        if head[1] != 0:
            raise OSError(f"SOCKS5 connect to {target_host}:{target_port} failed with code {head[1]}")
        atyp = head[3]
        if atyp == 1:
            _recv_exact(sock, 4 + 2)
        elif atyp == 3:
            alen = _recv_exact(sock, 1)[0]
            _recv_exact(sock, alen + 2)
        elif atyp == 4:
            _recv_exact(sock, 16 + 2)
        else:
            raise OSError(f"Unknown SOCKS5 ATYP {atyp}")
        return sock
    except Exception:
        sock.close()
        raise


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError(f"Socket closed while reading {n} bytes (got {len(buf)})")
        buf.extend(chunk)
    return bytes(buf)


class TorControlClient:
    """Minimal Tor ControlPort client (CookieAuthentication=0 on loopback)."""

    def __init__(self, host: str, port: int):
        self.host = host
        self.port = port

    def command(self, cmd: str, timeout: float = 10.0) -> list[str]:
        with socket.create_connection((self.host, self.port), timeout=timeout) as s:
            s.settimeout(timeout)
            f = s.makefile("rwb", buffering=0)
            self._send_line(f, "AUTHENTICATE")
            auth_lines = self._read_reply(f)
            if not auth_lines or not auth_lines[-1].startswith("250"):
                raise RuntimeError(f"Tor AUTHENTICATE failed: {auth_lines}")
            self._send_line(f, cmd)
            lines = self._read_reply(f)
            if not lines or not lines[-1].startswith("250"):
                raise RuntimeError(f"Tor command {cmd!r} failed: {lines}")
            return lines

    def wait_until_bootstrapped(self, label: str, timeout: float = 90.0) -> float:
        start = time.perf_counter()
        last_pct = -1
        while time.perf_counter() - start < timeout:
            try:
                lines = self.command("GETINFO status/bootstrap-phase", timeout=3.0)
                text = " ".join(lines)
                if "PROGRESS=" in text:
                    pct_part = text.split("PROGRESS=", 1)[1].split()[0]
                    pct = int(pct_part)
                    if pct != last_pct:
                        last_pct = pct
                        summary = ""
                        if "SUMMARY=" in text:
                            summary = text.split("SUMMARY=", 1)[1].strip()
                        print(f"  [{label}] Tor bootstrap {pct}% {summary}", flush=True)
                    if pct >= 100:
                        return time.perf_counter() - start
            except Exception:
                pass
            time.sleep(0.5)
        raise TimeoutError(f"[{label}] Tor failed to bootstrap within {timeout}s (last={last_pct}%)")

    def add_ephemeral_onion(self, virtual_port: int, target_port: int) -> str:
        """Creates an ephemeral v3 .onion pointing virtual_port -> 127.0.0.1:target_port."""
        # Note: Keep control connection OPEN? Wait — Tor's ADD_ONION without Detach disappears on QUIT/disconnect.
        # Pass Flags=Detach so the script does not have to hold a ControlPort socket open for the PoC session!
        lines = self.command(
            f"ADD_ONION NEW:ED25519-V3 Flags=Detach Port={virtual_port},127.0.0.1:{target_port}",
            timeout=15.0,
        )
        for line in lines:
            if line.startswith("250-ServiceID="):
                service_id = line.split("=", 1)[1].strip()
                return f"{service_id}.onion"
        raise RuntimeError(f"ADD_ONION did not return ServiceID: {lines}")

    @staticmethod
    def _send_line(f, line: str) -> None:
        f.write((line + "\r\n").encode("ascii"))

    @staticmethod
    def _read_reply(f) -> list[str]:
        lines: list[str] = []
        while True:
            raw = f.readline()
            if not raw:
                raise EOFError("ControlPort closed")
            line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
            lines.append(line)
            if len(line) >= 4 and line[3] == " ":
                return lines


class JsonPeerServer:
    """
    Lightweight TCP server simulating TextTalk's JSON-line peer protocol.
    Echoes chat pings with ACKs, logs received chat messages, and verifies file chunks.
    """

    def __init__(self, label: str, port: int):
        self.label = label
        self.port = port
        self._stop = threading.Event()
        self._server: Optional[socket.socket] = None
        self._thread: Optional[threading.Thread] = None
        self.received_messages: list[dict] = []

    def start(self) -> None:
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", self.port))
        srv.listen(8)
        srv.settimeout(0.5)
        self._server = srv
        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()

    def _accept_loop(self) -> None:
        assert self._server is not None
        while not self._stop.is_set():
            try:
                conn, _ = self._server.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            t = threading.Thread(target=self._handle_conn, args=(conn,), daemon=True)
            t.start()

    def _handle_conn(self, conn: socket.socket) -> None:
        with conn:
            conn.settimeout(60.0)
            f = conn.makefile("rwb", buffering=0)
            file_chunks: dict[str, bytearray] = {}
            while not self._stop.is_set():
                try:
                    line = f.readline()
                except (OSError, EOFError):
                    break
                if not line:
                    break
                try:
                    pkt = json.loads(line.decode("utf-8"))
                except Exception:
                    continue
                ptype = pkt.get("type")
                if ptype == "text":
                    self.received_messages.append(pkt)
                    if not pkt.get("silent"):
                        print(f"\n  << [{self.label} RECV OVER .ONION] {pkt.get('sender')}: {pkt.get('text')}", flush=True)
                    ack = {
                        "type": "ack",
                        "msg_id": pkt.get("msg_id"),
                        "receiver": self.label,
                        "server_ts": time.time(),
                    }
                    f.write((json.dumps(ack) + "\n").encode("utf-8"))
                elif ptype == "chunk_start":
                    fid = pkt["file_id"]
                    file_chunks[fid] = bytearray()
                elif ptype == "chunk_data":
                    fid = pkt["file_id"]
                    data = bytes.fromhex(pkt["hex"])
                    file_chunks.setdefault(fid, bytearray()).extend(data)
                elif ptype == "chunk_end":
                    fid = pkt["file_id"]
                    blob = bytes(file_chunks.pop(fid, b""))
                    sha = hashlib.sha256(blob).hexdigest()
                    ack = {
                        "type": "file_done",
                        "file_id": fid,
                        "bytes": len(blob),
                        "sha256": sha,
                    }
                    f.write((json.dumps(ack) + "\n").encode("utf-8"))

    def stop(self) -> None:
        self._stop.set()
        if self._server:
            try:
                self._server.close()
            except OSError:
                pass


def start_pc_tor(clean: bool) -> subprocess.Popen[str]:
    if not WIN_TOR_EXE.exists():
        raise FileNotFoundError(f"Missing Windows tor.exe at {WIN_TOR_EXE}")
    data_dir = WORK_DIR / "pc_tor_data"
    if clean and data_dir.exists():
        shutil.rmtree(data_dir, ignore_errors=True)
    data_dir.mkdir(parents=True, exist_ok=True)
    torrc = WORK_DIR / "pc_torrc"
    torrc.write_text(
        f"SocksPort 127.0.0.1:{PC_SOCKS_PORT}\n"
        f"ControlPort 127.0.0.1:{PC_CTRL_PORT}\n"
        f"CookieAuthentication 0\n"
        f"DataDirectory {data_dir}\n",
        encoding="utf-8",
    )
    return subprocess.Popen(
        [str(WIN_TOR_EXE), "-f", str(torrc)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        text=True,
    )


def ensure_phone_tor_deployed(serial: str) -> None:
    abi_list = run_adb(serial, "shell", "getprop", "ro.product.cpu.abilist").stdout.strip()
    if "arm64-v8a" in abi_list and ANDROID_ARM64_TOR.exists():
        local_bin = ANDROID_ARM64_TOR
    elif "armeabi-v7a" in abi_list and ANDROID_ARMV7_TOR.exists():
        local_bin = ANDROID_ARMV7_TOR
    else:
        raise RuntimeError(f"No matching Tor binary for device {serial} ABI {abi_list!r}")

    # Check if already present with exact size
    local_size = local_bin.stat().st_size
    remote_ls = run_adb(serial, "shell", f"wc -c {PHONE_REMOTE_DIR}/tor 2>/dev/null || echo 0").stdout.strip()
    remote_size = int(remote_ls.split()[0]) if remote_ls.split()[0].isdigit() else 0
    if remote_size != local_size:
        print(f"  [ADB {serial}] Pushing Tor binary ({local_size / (1024*1024):.1f} MB)...", flush=True)
        run_adb(serial, "shell", f"mkdir -p {PHONE_REMOTE_DIR}/data")
        run_adb(serial, "push", str(local_bin), f"{PHONE_REMOTE_DIR}/tor")
        run_adb(serial, "shell", f"chmod 755 {PHONE_REMOTE_DIR}/tor")


def start_phone_tor(serial: str, clean: bool) -> None:
    # Stop any leftover tor process in /data/local/tmp
    run_adb(serial, "shell", "pkill -f '/data/local/tmp/tor_poc/tor' 2>/dev/null || true", check=False)
    if clean:
        run_adb(serial, "shell", f"rm -rf {PHONE_REMOTE_DIR}/data/*")
    run_adb(serial, "shell", f"mkdir -p {PHONE_REMOTE_DIR}/data")

    torrc_content = (
        f"SocksPort 127.0.0.1:{PHONE_SOCKS_PORT}\\n"
        f"ControlPort 127.0.0.1:{PHONE_CTRL_PORT}\\n"
        f"CookieAuthentication 0\\n"
        f"DataDirectory {PHONE_REMOTE_DIR}/data\\n"
    )
    run_adb(serial, "shell", f"printf '{torrc_content}' > {PHONE_REMOTE_DIR}/torrc")
    # Start detached inside Android
    run_adb(
        serial,
        "shell",
        f"nohup {PHONE_REMOTE_DIR}/tor -f {PHONE_REMOTE_DIR}/torrc > {PHONE_REMOTE_DIR}/tor.log 2>&1 </dev/null &",
    )

    run_adb(serial, "forward", f"tcp:{ADB_PHONE_SOCKS_LOCAL}", f"tcp:{PHONE_SOCKS_PORT}")
    run_adb(serial, "forward", f"tcp:{ADB_PHONE_CTRL_LOCAL}", f"tcp:{PHONE_CTRL_PORT}")
    run_adb(serial, "reverse", f"tcp:{PHONE_APP_PORT}", f"tcp:{PHONE_APP_PORT}")


def cleanup_phone(serial: str) -> None:
    run_adb(serial, "shell", "pkill -f '/data/local/tmp/tor_poc/tor' 2>/dev/null || true", check=False)
    run_adb(serial, "forward", "--remove", f"tcp:{ADB_PHONE_SOCKS_LOCAL}", check=False)
    run_adb(serial, "forward", "--remove", f"tcp:{ADB_PHONE_CTRL_LOCAL}", check=False)
    run_adb(serial, "reverse", "--remove", f"tcp:{PHONE_APP_PORT}", check=False)


def describe_phone_network(serial: str) -> str:
    routes = run_adb(serial, "shell", "ip route get 1.1.1.1 2>/dev/null || true", check=False).stdout.strip()
    model = run_adb(serial, "shell", "getprop ro.product.model", check=False).stdout.strip()
    return f"{model} ({serial}) | route: {routes or 'unknown'}"


def send_chat_pings(sock: socket.socket, count: int, sender: str) -> list[float]:
    f = sock.makefile("rwb", buffering=0)
    rtts_ms: list[float] = []
    for i in range(count):
        msg_id = f"ping_{i}_{int(time.time() * 1000)}"
        pkt = {
            "type": "text",
            "msg_id": msg_id,
            "sender": sender,
            "text": f"Onion ping #{i + 1}",
            "silent": True,
        }
        t0 = time.perf_counter()
        f.write((json.dumps(pkt) + "\n").encode("utf-8"))
        ack_line = f.readline()
        rtt_ms = (time.perf_counter() - t0) * 1000.0
        if not ack_line:
            raise EOFError("Peer closed socket waiting for ACK")
        ack = json.loads(ack_line.decode("utf-8"))
        if ack.get("msg_id") != msg_id:
            raise RuntimeError(f"Mismatched ACK: {ack}")
        rtts_ms.append(rtt_ms)
    return rtts_ms


def send_chunked_blob(sock: socket.socket, total_bytes: int, chunk_size: int = 32768) -> tuple[float, float, bool]:
    f = sock.makefile("rwb", buffering=0)
    payload = os.urandom(total_bytes)
    expected_sha = hashlib.sha256(payload).hexdigest()
    file_id = f"blob_{total_bytes}_{int(time.time())}"

    t0 = time.perf_counter()
    f.write((json.dumps({"type": "chunk_start", "file_id": file_id}) + "\n").encode("utf-8"))
    for offset in range(0, len(payload), chunk_size):
        chunk = payload[offset : offset + chunk_size]
        f.write((json.dumps({"type": "chunk_data", "file_id": file_id, "hex": chunk.hex()}) + "\n").encode("utf-8"))
    f.write((json.dumps({"type": "chunk_end", "file_id": file_id}) + "\n").encode("utf-8"))

    ack_line = f.readline()
    elapsed = time.perf_counter() - t0
    ack = json.loads(ack_line.decode("utf-8"))
    ok = ack.get("sha256") == expected_sha and ack.get("bytes") == total_bytes
    kbps = (total_bytes / 1024.0) / elapsed if elapsed > 0 else 0.0
    return elapsed, kbps, ok


def run_benchmark(socks_port: int, target_onion: str, target_port: int, label: str, sender: str, blob_kb: int) -> socket.socket:
    print(f"\n--- {label}: dialing {target_onion}:{target_port} ---", flush=True)
    t_dial = time.perf_counter()
    sock = None
    last_err: Optional[Exception] = None
    # New v3 .onion services can take 5-25s for initial descriptor upload/propagation
    for attempt in range(1, 6):
        try:
            sock = socks5_connect("127.0.0.1", socks_port, target_onion, target_port, timeout=30.0)
            break
        except Exception as exc:
            last_err = exc
            print(f"  Attempt {attempt}/5 waiting for .onion descriptor/circuit ({exc})...", flush=True)
            time.sleep(3.0)
    if sock is None:
        raise RuntimeError(f"Could not dial {target_onion}: {last_err}")

    dial_sec = time.perf_counter() - t_dial
    print(f"  Connected! Rendezvous time: {dial_sec:.2f}s", flush=True)

    rtts = send_chat_pings(sock, count=5, sender=sender)
    print(
        f"  5x Text Ping RTT (ms): min={min(rtts):.0f}  avg={statistics.mean(rtts):.0f}  max={max(rtts):.0f}",
        flush=True,
    )

    elapsed, kbps, sha_ok = send_chunked_blob(sock, total_bytes=blob_kb * 1024)
    print(
        f"  {blob_kb} KB Chunked File over .onion: {elapsed:.2f}s ({kbps:.1f} KB/s) | SHA-256 ok={sha_ok}",
        flush=True,
    )
    return sock


def interactive_chat_loop(pc_to_phone_sock: socket.socket) -> None:
    print("\n=== INTERACTIVE ONION CHAT (PC -> Phone LTE .onion) ===")
    print("Type a message and press Enter to send over live Tor .onion! Type /quit to exit.\n", flush=True)
    f = pc_to_phone_sock.makefile("rwb", buffering=0)
    seq = 0
    while True:
        try:
            msg = input("PC> ").strip()
        except EOFError:
            break
        if not msg:
            continue
        if msg in {"/quit", "/exit"}:
            break
        seq += 1
        pkt = {
            "type": "text",
            "msg_id": f"chat_{seq}_{int(time.time() * 1000)}",
            "sender": "PC",
            "text": msg,
        }
        t0 = time.perf_counter()
        f.write((json.dumps(pkt) + "\n").encode("utf-8"))
        ack = json.loads(f.readline().decode("utf-8"))
        rtt_ms = (time.perf_counter() - t0) * 1000.0
        print(f"  [Delivered & ACKed via Phone LTE .onion in {rtt_ms:.0f} ms -> {ack.get('receiver')}]", flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description="TextTalk Onion P2P Proof-of-Concept & ADB Benchmark")
    parser.add_argument("-s", "--serial", help="ADB device serial (auto-detects USB phone first)")
    parser.add_argument("--clean", action="store_true", help="Wipe cached Tor consensus data for cold bootstrap timing")
    parser.add_argument("--blob-kb", type=int, default=128, help="Test file transfer size in KB (default: 128)")
    parser.add_argument("--interactive", action="store_true", help="Keep socket open for interactive chat after benchmark")
    args = parser.parse_args()

    serial = detect_adb_device(args.serial)
    print(f"Target Phone: {describe_phone_network(serial)}", flush=True)

    pc_server = JsonPeerServer("PC", PC_APP_PORT)
    phone_server = JsonPeerServer("Phone-LTE", PHONE_APP_PORT)
    pc_tor_proc: Optional[subprocess.Popen[str]] = None
    live_sock: Optional[socket.socket] = None

    try:
        pc_server.start()
        phone_server.start()

        print("\n[1/4] Starting Tor on PC & Phone (LTE)...", flush=True)
        ensure_phone_tor_deployed(serial)
        pc_tor_proc = start_pc_tor(clean=args.clean)
        start_phone_tor(serial, clean=args.clean)

        pc_ctrl = TorControlClient("127.0.0.1", PC_CTRL_PORT)
        phone_ctrl = TorControlClient("127.0.0.1", ADB_PHONE_CTRL_LOCAL)

        pc_boot = pc_ctrl.wait_until_bootstrapped("PC", timeout=90.0)
        phone_boot = phone_ctrl.wait_until_bootstrapped("Phone-LTE", timeout=90.0)
        print(f"  Bootstrap complete -> PC: {pc_boot:.2f}s | Phone LTE: {phone_boot:.2f}s", flush=True)

        print("\n[2/4] Publishing ephemeral v3 .onion services...", flush=True)
        pc_onion = pc_ctrl.add_ephemeral_onion(8889, PC_APP_PORT)
        phone_onion = phone_ctrl.add_ephemeral_onion(8889, PHONE_APP_PORT)
        print(f"  PC .onion       : {pc_onion}:8889", flush=True)
        print(f"  Phone LTE .onion: {phone_onion}:8889", flush=True)

        print("\n[3/4] Running Bidirectional P2P Tests over Live Tor...", flush=True)
        live_sock = run_benchmark(
            PC_SOCKS_PORT,
            phone_onion,
            8889,
            "PC -> Phone LTE (.onion)",
            "PC",
            args.blob_kb,
        )

        # Warm second dial / reverse direction (Phone LTE -> PC)
        rev_sock = run_benchmark(
            ADB_PHONE_SOCKS_LOCAL,
            pc_onion,
            8889,
            "Phone LTE -> PC (.onion)",
            "Phone-LTE",
            args.blob_kb,
        )
        rev_sock.close()

        print("\n[4/4] Summary: Dual .onion P2P succeeded with 0 central servers & 0 STUN!", flush=True)

        if args.interactive and live_sock is not None:
            interactive_chat_loop(live_sock)

        return 0
    finally:
        if live_sock is not None:
            try:
                live_sock.close()
            except OSError:
                pass
        pc_server.stop()
        phone_server.stop()
        if pc_tor_proc is not None:
            pc_tor_proc.terminate()
            try:
                pc_tor_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pc_tor_proc.kill()
        cleanup_phone(serial)


if __name__ == "__main__":
    sys.exit(main())
