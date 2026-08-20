import os
import sys
import time
import json
import base64
import urllib.request
import urllib.parse
import hashlib
import ssl

def get_storage_path(filename):
    """Returns safe writable path on Android (ANDROID_PRIVATE) or local file path on desktop."""
    try:
        if "ANDROID_PRIVATE" in os.environ:
            base_dir = os.environ["ANDROID_PRIVATE"]
            os.makedirs(base_dir, exist_ok=True)
            return os.path.join(base_dir, filename)
        from kivy.app import App
        app = App.get_running_app()
        if app and hasattr(app, "user_data_dir") and app.user_data_dir:
            os.makedirs(app.user_data_dir, exist_ok=True)
            return os.path.join(app.user_data_dir, filename)
    except Exception:
        pass
    return filename

USER_CONFIG_FILE = "config.json"
SERVERS_FILE = "servers.json"
RECENT_PEERS_FILE = "recent_peers.json"

DEFAULT_PUBLIC_SERVERS = [
    {
        "name": "Public Relay (ntfy.sh)",
        "url": "https://ntfy.sh",
        "type": "public_relay",
        "description": "Default public E2EE relay (Zero setup)"
    },
    {
        "name": "Public RustDesk NY (rs-ny.rustdesk.com)",
        "url": "https://ntfy.sh",
        "host": "rs-ny.rustdesk.com",
        "port": 21116,
        "type": "rustdesk_public",
        "description": "Public RustDesk US East Relay"
    },
    {
        "name": "Public RustDesk SF (rs-sf.rustdesk.com)",
        "url": "https://ntfy.sh",
        "host": "rs-sf.rustdesk.com",
        "port": 21116,
        "type": "rustdesk_public",
        "description": "Public RustDesk US West Relay"
    }
]

def get_ssl_context():
    """Returns a permissive SSL context suitable for HTTP relays on mobile platforms."""
    try:
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx
    except Exception:
        return None

class ServerManager:
    def __init__(self):
        self.servers = []
        self.load_servers()

    def load_servers(self):
        """Loads public presets and user custom servers from servers.json if present."""
        self.servers = list(DEFAULT_PUBLIC_SERVERS)
        servers_path = get_storage_path(SERVERS_FILE)
        if os.path.exists(servers_path):
            try:
                with open(servers_path, "r") as f:
                    data = json.load(f)
                    custom_list = data.get("custom_servers", [])
                    for srv in custom_list:
                        if srv not in self.servers:
                            self.servers.append(srv)
            except Exception:
                pass

    def save_custom_server(self, name, host, port, pub_key, relay_url=None):
        """Saves a custom private server entry."""
        custom_entry = {
            "name": name if name else f"Custom ({host})",
            "host": host,
            "port": int(port) if port else 21116,
            "public_key": pub_key,
            "url": relay_url if relay_url else "https://ntfy.sh",
            "type": "custom_private",
            "description": "User Private Server"
        }
        
        self.servers = [s for s in self.servers if s["name"] != custom_entry["name"]]
        self.servers.append(custom_entry)
        
        custom_only = [s for s in self.servers if s.get("type") == "custom_private"]
        servers_path = get_storage_path(SERVERS_FILE)
        try:
            with open(servers_path, "w") as f:
                json.dump({"custom_servers": custom_only}, f, indent=4)
        except Exception:
            pass
        return custom_entry

def encrypt_payload(data_dict, pin):
    """Encrypts payload dictionary with SHA-256 key XOR algorithm."""
    raw_str = json.dumps(data_dict)
    key_bytes = hashlib.sha256(pin.encode('utf-8')).digest()
    data_bytes = raw_str.encode('utf-8')
    
    encrypted = bytearray()
    for i in range(len(data_bytes)):
        encrypted.append(data_bytes[i] ^ key_bytes[i % len(key_bytes)])
        
    return base64.b64encode(encrypted).decode('utf-8')

def decrypt_payload(b64_str, pin):
    """Decrypts XOR base64 payload into dict using PIN."""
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
    """Loads active user session config."""
    config_path = get_storage_path(USER_CONFIG_FILE)
    if os.path.exists(config_path):
        try:
            with open(config_path, "r") as f:
                return json.load(f)
        except Exception:
            return None
    return None

def save_user_config(user_name, room_pin, server_info=None):
    """Saves session config."""
    config_data = {
        "user_name": user_name,
        "room_pin": room_pin,
        "server_info": server_info,
        "last_connected": time.ctime()
    }
    config_path = get_storage_path(USER_CONFIG_FILE)
    try:
        with open(config_path, "w") as f:
            json.dump(config_data, f, indent=4)
    except Exception:
        pass

def load_recent_peers():
    """Loads recent connected devices / rooms."""
    path = get_storage_path(RECENT_PEERS_FILE)
    if os.path.exists(path):
        try:
            with open(path, "r") as f:
                return json.load(f)
        except Exception:
            return []
    return []

def save_recent_peer(room_pin, alias_name="Room"):
    """Saves a peer session entry to recent connections."""
    peers = load_recent_peers()
    entry = {
        "room_pin": room_pin,
        "alias": alias_name if alias_name else f"Room {room_pin}",
        "last_seen": time.strftime("%b %d, %H:%M")
    }
    peers = [p for p in peers if p.get("room_pin") != room_pin]
    peers.insert(0, entry)
    peers = peers[:10]
    path = get_storage_path(RECENT_PEERS_FILE)
    try:
        with open(path, "w") as f:
            json.dump(peers, f, indent=4)
    except Exception:
        pass
    return peers

def delete_recent_peer(room_pin):
    """Deletes a peer session entry from recent connections."""
    peers = load_recent_peers()
    peers = [p for p in peers if p.get("room_pin") != room_pin]
    path = get_storage_path(RECENT_PEERS_FILE)
    try:
        with open(path, "w") as f:
            json.dump(peers, f, indent=4)
    except Exception:
        pass
    return peers

def send_cloud_message(relay_url, room_pin, packet_dict):
    """Sends encrypted message packet over HTTP relay."""
    if not relay_url:
        relay_url = "https://ntfy.sh"
    topic = hashlib.sha256(f"text_talk_{room_pin}".encode('utf-8')).hexdigest()[:16]
    url = f"{relay_url.rstrip('/')}/{topic}"
    
    try:
        encrypted_payload = encrypt_payload(packet_dict, room_pin)
        data = encrypted_payload.encode('utf-8')
        
        req = urllib.request.Request(url, data=data, headers={'Content-Type': 'text/plain'})
        ctx = get_ssl_context()
        with urllib.request.urlopen(req, data=data, timeout=10, context=ctx) as response:
            return True
    except Exception as e:
        print(f"[!] Error sending cloud message: {e}")
        return False

def listen_cloud_messages(relay_url, room_pin, user_name, on_message_callback, stop_event=None):
    """Polls HTTP relay for incoming E2EE messages and triggers GUI callback."""
    if not relay_url:
        relay_url = "https://ntfy.sh"
    topic = hashlib.sha256(f"text_talk_{room_pin}".encode('utf-8')).hexdigest()[:16]
    url = f"{relay_url.rstrip('/')}/{topic}/raw"
    
    while True:
        if stop_event and stop_event.is_set():
            break
        try:
            req = urllib.request.Request(url)
            ctx = get_ssl_context()
            with urllib.request.urlopen(req, timeout=30, context=ctx) as response:
                for line in response:
                    if stop_event and stop_event.is_set():
                        break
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

                        if on_message_callback:
                            on_message_callback(sender, msg_type, packet)

        except Exception:
            time.sleep(2)
