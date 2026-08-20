# Termux / Android Setup & Run Instructions

### 1. Prerequisite (Install Termux)
Download and install **Termux** on your Android device (from F-Droid or GitHub releases for the latest version).

### 2. Initial Setup in Termux
Open Termux on your phone and run:
```bash
pkg update && pkg upgrade -y
pkg install python -y
```

*(Optional for hardware vibration, sound player, & notifications)*:
```bash
pkg install termux-api -y
```

### 3. Copy `chat.py` to Phone & Run

You can copy `chat.py` to your phone or paste it directly.

Run the script in Termux:
```bash
python chat.py
```

---

### How to Use

1. When launched, the terminal will ask:
   ```text
   Select Mode:
     [1] Host (Start Server & Wait for Peer)
     [2] Client (Connect to Remote Host)
   ```
2. **Phone A (Host):**
   - Select `1`.
   - Enter your handle name.
   - The terminal will display your Local IP (or VPN IP) and wait for a connection.
3. **Phone B (Client):**
   - Select `2`.
   - Enter your handle name.
   - Type in Phone A's IP address to connect!

---

### Features in Chat
- **Two-way live texting**: Instant terminal messaging.
- **Audio Chirp Alert**: Type `/chirp` to send a retro audio chirp alert that beeps/vibrates the peer device!
- **Exit**: Type `/quit` to close connection.

---

### Connecting over Cellular / Different Wi-Fi Networks
If the two phones are not on the same Wi-Fi network, install **Tailscale** (free from Play Store) on both phones. Use the 100.x.x.x Tailscale IP provided to Phone A for direct end-to-end peer-to-peer texting over cellular internet anywhere in the world!
