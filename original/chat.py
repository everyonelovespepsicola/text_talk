import socket
import threading
import sys
import os
import time
import json
import base64
import urllib.request
import urllib.parse
import hashlib

# Enable readline command history & arrow key navigation
try:
    import readline
except ImportError:
    try:
        import gnureadline as readline
    except ImportError:
        readline = None

CYAN = "\033[96m"
GREEN = "\033[92m"
YELLOW = "\033[93m"
RED = "\033[91m"
MAGENTA = "\033[95m"
BOLD = "\033[1m"
RESET = "\033[0m"

USER_CONFIG_FILE = "config.json"
SERVER_CONFIG_FILE = "server_config.json"
HISTORY_FILE = ".chat_history"

def load_server_config():
    """Loads private server details exclusively from server_config.json."""
    if os.path.exists(SERVER_CONFIG_FILE):
        try:
            with open(SERVER_CONFIG_FILE, "r") as f:
                return json.load(f)
        except Exception as e:
            print(f"{RED}[!] Error reading {SERVER_CONFIG_FILE}: {e}{RESET}")
            sys.exit(1)
    else:
        print(f"{RED}[!] Error: {SERVER_CONFIG_FILE} not found! Please create it.{RESET}")
        sys.exit(1)

def setup_readline_history():
    """Configures readline to cycle through previous messages using UP/DOWN arrow keys."""
    if readline:
        try:
            if os.path.exists(HISTORY_FILE):
                readline.read_history_file(HISTORY_FILE)
            readline.set_history_length(500)
            readline.parse_and_bind("set editing-mode emacs")
            readline.parse_and_bind(r'"\e[A": previous-history')
            readline.parse_and_bind(r'"\e[B": next-history')
        except Exception:
            pass

def save_readline_history():
    """Saves terminal command history to disk."""
    if readline:
        try:
            readline.write_history_file(HISTORY_FILE)
        except Exception:
            pass

def encrypt_payload(data_dict, pin):
    raw_str = json.dumps(data_dict)
    key_bytes = hashlib.sha256(pin.encode('utf-8')).digest()
    data_bytes = raw_str.encode('utf-8')
    
    encrypted = bytearray()
    for i in range(len(data_bytes)):
        encrypted.append(data_bytes[i] ^ key_bytes[i % len(key_bytes)])
        
    return base64.b64encode(encrypted).decode('utf-8')

def decrypt_payload(b64_str, pin):
    try:
        encrypted = bytearray(base64.b64decode(b64_str))
        key_bytes = hashlib.sha256(pin.encode('utf-8')).digest()
        
        decrypted = bytearray()
        for i in range(len(encrypted)):
            decrypted.append(encrypted[i] ^ key_bytes[i % len(key_bytes)])
            
        return json.loads(decrypted.decode('utf-8'))
    except Exception:
        return None

def load_user_config():
    """Loads saved session from config.json."""
    if os.path.exists(USER_CONFIG_FILE):
        try:
            with open(USER_CONFIG_FILE, "r") as f:
                return json.load(f)
        except Exception:
            return None
    return None

def save_user_config(user_name, room_pin):
    """Saves active session to config.json."""
    config_data = {
        "user_name": user_name,
        "room_pin": room_pin,
        "last_connected": time.ctime()
    }
    try:
        with open(USER_CONFIG_FILE, "w") as f:
            json.dump(config_data, f, indent=4)
        print(f"{GREEN}[+] Session auto-saved to {USER_CONFIG_FILE}!{RESET}")
    except Exception as e:
        print(f"{RED}[!] Failed to save config: {e}{RESET}")

def play_chirp():
    """Generates an audible chirp sound alert."""
    print(f"{MAGENTA}{BOLD}>>> [AUDIO CHIRP RECEIVED! BEEP-BEEP!] <<<{RESET}\a")
    sys.stdout.flush()
    try:
        os.system("termux-vibrate -d 200 >/dev/null 2>&1")
        os.system("termux-notification-vibrate >/dev/null 2>&1")
    except Exception:
        pass

def listen_cloud_messages(relay_url, room_pin, user_name):
    topic = hashlib.sha256(f"text_talk_{room_pin}".encode('utf-8')).hexdigest()[:16]
    url = f"{relay_url}/{topic}/raw"
    
    while True:
        try:
            req = urllib.request.Request(url)
            with urllib.request.urlopen(req, timeout=30) as response:
                for line in response:
                    if line:
                        msg_str = line.decode('utf-8').strip()
                        if not msg_str:
                            continue
                        
                        packet = decrypt_payload(msg_str, room_pin)
                        if not packet:
                            continue
                            
                        sender = packet.get("sender", "Peer")
                        msg_type = packet.get("type")
                        
                        if sender == user_name:
                            continue

                        if msg_type == "text":
                            text = packet.get("text", "")
                            print(f"\r\033[K{CYAN}{BOLD}[{sender}]{RESET}: {text}")
                            if readline:
                                print(f"{GREEN}{user_name}{RESET} > {readline.get_line_buffer()}", end="", flush=True)
                            else:
                                print(f"{GREEN}{user_name}{RESET} > ", end="", flush=True)

                        elif msg_type == "chirp":
                            print(f"\r\033[K{MAGENTA}{BOLD}[{sender} CHIRPED YOU!]{RESET}")
                            play_chirp()
                            if readline:
                                print(f"{GREEN}{user_name}{RESET} > {readline.get_line_buffer()}", end="", flush=True)
                            else:
                                print(f"{GREEN}{user_name}{RESET} > ", end="", flush=True)

        except Exception:
            time.sleep(2)

def send_cloud_message(relay_url, room_pin, packet_dict):
    topic = hashlib.sha256(f"text_talk_{room_pin}".encode('utf-8')).hexdigest()[:16]
    url = f"{relay_url}/{topic}"
    
    try:
        encrypted_payload = encrypt_payload(packet_dict, room_pin)
        data = encrypted_payload.encode('utf-8')
        
        req = urllib.request.Request(url, data=data, headers={'Content-Type': 'text/plain'})
        with urllib.request.urlopen(req) as response:
            pass
    except Exception as e:
        print(f"{RED}[!] Error sending: {e}{RESET}")

def print_banner(srv_ip):
    os.system('clear' if os.name == 'posix' else 'cls')
    print(f"{CYAN}{BOLD}" + "="*50)
    print("      GLOBAL TWO-WAY TERMINAL CHAT & CHIRP      ")
    print("="*50 + f"{RESET}")
    print(f"{GREEN}[i] Server IP: {YELLOW}{srv_ip}{RESET}")
    print(f"{GREEN}[i] Encryption: {MAGENTA}{BOLD}END-TO-END (E2EE ACTIVE 🔒){RESET}")
    print(f"{GREEN}[i] Terminal Input: {YELLOW}UP/DOWN Arrow History Enabled ⬆️⬇️{RESET}\n")

def main():
    setup_readline_history()
    srv_cfg = load_server_config()
    print_banner(srv_cfg.get("server_ip"))
    
    saved_cfg = load_user_config()
    user_name = ""
    room_pin = ""

    if saved_cfg:
        print(f"{GREEN}{BOLD}[+] SAVED SESSION FOUND!{RESET}")
        print(f"    User: {YELLOW}{saved_cfg.get('user_name')}{RESET}")
        print(f"    Saved Room PIN: {MAGENTA}{saved_cfg.get('room_pin')}{RESET}")
        
        use_saved = input(f"\n{YELLOW}Auto-login to saved session? (Y/n): {RESET}").strip().lower()
        if use_saved in ["", "y", "yes"]:
            user_name = saved_cfg.get("user_name")
            room_pin = saved_cfg.get("room_pin")
            print(f"\n{GREEN}[+] Auto-logging in as {user_name} (PIN: {room_pin})...{RESET}\n")

    if not room_pin:
        print(f"{BOLD}Select Mode:{RESET}")
        print(f"  {GREEN}[1]{RESET} Create New Chat Room (Generates 6-Digit PIN)")
        print(f"  {GREEN}[2]{RESET} Join Chat Room by 6-Digit PIN")
        
        mode = input(f"\n{YELLOW}Enter choice (1 or 2): {RESET}").strip()
        user_name = input(f"{YELLOW}Enter your Handle/Username: {RESET}").strip() or "User"
        
        if mode == "1":
            room_pin = str(int(time.time()))[-6:]
            print(f"\n{GREEN}{BOLD}[+] Chat Room Created Successfully!{RESET}")
            print(f"{MAGENTA}{BOLD}==========================================")
            print(f"   YOUR 6-DIGIT CHAT PIN:  {YELLOW}{room_pin}{MAGENTA}")
            print(f"=========================================={RESET}")
            print(f"{YELLOW}[i] Share this PIN with your peer!{RESET}\n")

        elif mode == "2":
            room_pin = input(f"{YELLOW}Enter 6-Digit Chat PIN to Join: {RESET}").strip()
            print(f"\n{GREEN}{BOLD}[+] Joined Room {room_pin}! Connected!{RESET}\n")
        else:
            print(f"{RED}[!] Invalid choice. Exiting.{RESET}")
            sys.exit(1)

        save_user_config(user_name, room_pin)

    relay_url = srv_cfg.get("relay_fallback", "https://ntfy.sh")

    t = threading.Thread(target=listen_cloud_messages, args=(relay_url, room_pin, user_name), daemon=True)
    t.start()

    send_cloud_message(relay_url, room_pin, {"type": "text", "sender": user_name, "text": "👋 Connected!"})

    print(f"{MAGENTA}{BOLD}" + "-"*50)
    print(" COMMANDS:")
    print("  Press UP / DOWN arrows to cycle through previous messages")
    print("  Type '/chirp' to send a retro audio chirp alert")
    print("  Type '/reset' to clear saved login config")
    print("  Type '/quit' to exit chat")
    print("-" * 50 + f"{RESET}\n")

    while True:
        try:
            msg = input(f"{GREEN}{user_name}{RESET} > ").strip()
            if not msg:
                continue

            save_readline_history()

            if msg.lower() == "/quit":
                print(f"{YELLOW}Exiting chat... Goodbye!{RESET}")
                break

            elif msg.lower() == "/reset":
                if os.path.exists(USER_CONFIG_FILE):
                    os.remove(USER_CONFIG_FILE)
                print(f"{YELLOW}[!] Saved session removed. Restart script to set up a new room.{RESET}")
                break

            elif msg.lower() == "/chirp":
                send_cloud_message(relay_url, room_pin, {"type": "chirp", "sender": user_name})
                print(f"{MAGENTA}[You sent a CHIRP sound alert!]{RESET}")

            else:
                send_cloud_message(relay_url, room_pin, {"type": "text", "sender": user_name, "text": msg})

        except (KeyboardInterrupt, EOFError):
            print(f"\n{YELLOW}Exiting...{RESET}")
            break

if __name__ == "__main__":
    main()
