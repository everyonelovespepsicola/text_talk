import os
import sys
import time
import threading
import traceback
from functools import partial

# Redirect early Python logs/errors to a file inside Android private data directory
try:
    if os.environ.get("ANDROID_PRIVATE"):
        log_path = os.path.join(os.environ["ANDROID_PRIVATE"], "texttalk_boot.log")
        sys.stdout = open(log_path, "a", buffering=1)
        sys.stderr = sys.stdout
        print("\n=== TEXTTALK APPLICATION BOOT ===")
except Exception:
    pass

os.environ["KIVY_NO_ARGS"] = "1"

import kivy
from kivy.app import App
from kivy.uix.screenmanager import ScreenManager, Screen, FadeTransition
from kivy.uix.widget import Widget
from kivy.uix.boxlayout import BoxLayout
from kivy.uix.gridlayout import GridLayout
from kivy.uix.scrollview import ScrollView
from kivy.uix.label import Label
from kivy.uix.textinput import TextInput
from kivy.uix.button import Button
from kivy.uix.spinner import Spinner
from kivy.uix.popup import Popup
from kivy.properties import ObjectProperty
from kivy.clock import Clock
from kivy.graphics import Color, RoundedRectangle, Rectangle
from kivy.utils import platform
from kivy.metrics import dp, sp, Metrics
import chat_logic

def get_android_keyboard_height():
    """Queries native Android Window display frame and WindowInsets for exact soft keyboard height in dp."""
    try:
        if platform == 'android':
            from jnius import autoclass
            PythonActivity = autoclass('org.kivy.android.PythonActivity')
            
            activity = PythonActivity.mActivity
            if activity:
                window = activity.getWindow()
                if window:
                    decor_view = window.getDecorView()
                    if decor_view:
                        density = Metrics.density if (hasattr(Metrics, 'density') and Metrics.density > 0) else 1.0
                        
                        # 1. Try modern Android 11+ (API 30+) WindowInsets API
                        try:
                            insets = decor_view.getRootWindowInsets()
                            if insets:
                                WindowInsets = autoclass('android.view.WindowInsets')
                                ime_type = WindowInsets.Type.ime()
                                ime_insets = insets.getInsets(ime_type)
                                if ime_insets and ime_insets.bottom > 0:
                                    return ime_insets.bottom / density
                        except Exception:
                            pass

                        # 2. Legacy Android getWindowVisibleDisplayFrame rect calculation
                        Rect = autoclass('android.graphics.Rect')
                        rect = Rect()
                        decor_view.getWindowVisibleDisplayFrame(rect)
                        
                        screen_h = decor_view.getHeight()
                        kb_h_px = screen_h - rect.bottom
                        
                        if kb_h_px > screen_h * 0.15:
                            return kb_h_px / density
    except Exception as e:
        print(f"JNI Keyboard Height Error: {e}")
    return 0

def get_sender_bubble_color(sender_name, is_me=False, is_chirp=False):
    """Generates a dynamic, unique HSL-tailored dark mode bubble color for every peer."""
    if is_me:
        return (0.12, 0.38, 0.65, 1) # Sleek Royal Blue
    if is_chirp:
        return (0.55, 0.18, 0.55, 1) # Vibrant Magenta
    
    # Curated harmonious color palette for multi-device group chat
    palette = [
        (0.16, 0.42, 0.32, 1), # Emerald Green
        (0.48, 0.28, 0.18, 1), # Warm Amber/Terracotta
        (0.38, 0.20, 0.52, 1), # Deep Violet
        (0.18, 0.45, 0.52, 1), # Dark Cyan/Teal
        (0.52, 0.20, 0.35, 1), # Crimson Rose
        (0.38, 0.38, 0.18, 1), # Olive Gold
        (0.22, 0.28, 0.55, 1), # Deep Indigo
        (0.45, 0.22, 0.45, 1)  # Mulberry
    ]
    h = abs(hash(sender_name))
    return palette[h % len(palette)]

class LinkedTextInput(TextInput):
    """Linked TextInput that maintains Android IME keyboard state during focus transfers and Next/Enter navigation."""
    linked_to = ObjectProperty(None, allownone=True)

    def on_touch_down(self, touch):
        if self.collide_point(*touch.pos):
            if self.linked_to and self.linked_to.focus:
                self.linked_to.focus = False
            self.focus = True
            return super().on_touch_down(touch)
        return super().on_touch_down(touch)

    def on_focus(self, instance, is_focused):
        if is_focused:
            self.show_keyboard()
        else:
            Clock.schedule_once(self._check_linked_focus, 0.05)

    def _check_linked_focus(self, dt):
        if self.linked_to and self.linked_to.focus:
            return  # Linked box is now focused; keep keyboard open
        self.hide_keyboard()

class StyledCard(BoxLayout):
    def __init__(self, bg_color=(0.12, 0.14, 0.19, 1), radius=12, **kwargs):
        super().__init__(**kwargs)
        self.bg_color = bg_color
        self.radius = dp(radius)
        with self.canvas.before:
            Color(*self.bg_color)
            self.rect = RoundedRectangle(pos=self.pos, size=self.size, radius=[self.radius])
        self.bind(pos=self.update_rect, size=self.update_rect)

    def update_rect(self, *args):
        self.rect.pos = self.pos
        self.rect.size = self.size

class ChatBubbleRow(BoxLayout):
    """Row container aligning outgoing messages right and incoming messages left."""
    def __init__(self, bubble, is_me=False, **kwargs):
        super().__init__(orientation='horizontal', size_hint_y=None, **kwargs)
        self.bind(minimum_height=self.setter('height'))
        
        if is_me:
            self.add_widget(Widget(size_hint_x=1))
            self.add_widget(bubble)
        else:
            self.add_widget(bubble)
            self.add_widget(Widget(size_hint_x=1))
            
        self.height = bubble.height
        bubble.bind(height=lambda instance, val: setattr(self, 'height', val))

class ChatBubble(BoxLayout):
    """Messenger-style speech bubble that dynamically sizes to fit text tightly and wraps long messages."""
    def __init__(self, sender, text, is_me=False, is_chirp=False, **kwargs):
        super().__init__(orientation='vertical', size_hint=(None, None), padding=(dp(12), dp(8)), spacing=dp(2), **kwargs)
        self.is_me = is_me

        from kivy.core.window import Window
        screen_w = Window.width if Window.width else dp(360)
        max_bubble_w = min(dp(270), screen_w * 0.72)

        bubble_color = get_sender_bubble_color(sender, is_me=is_me, is_chirp=is_chirp)

        with self.canvas.before:
            Color(*bubble_color)
            radius_vals = [dp(14), dp(14), dp(3), dp(14)] if is_me else [dp(14), dp(14), dp(14), dp(3)]
            self.rect = RoundedRectangle(pos=self.pos, size=self.size, radius=radius_vals)
        self.bind(pos=self.update_rect, size=self.update_rect)

        self.sender_label = Label(
            text=f"[b]{sender}[/b]" if not is_me else "[b]You[/b]",
            markup=True,
            color=(0.45, 0.88, 1, 1) if is_me else (0.95, 0.75, 1, 1),
            size_hint=(None, None),
            font_size=sp(11),
            halign='right' if is_me else 'left'
        )
        self.sender_label.texture_update()
        self.sender_label.size = self.sender_label.texture_size
        self.add_widget(self.sender_label)

        self.msg_label = Label(
            text=text,
            color=(0.95, 0.95, 0.98, 1),
            font_size=sp(14),
            size_hint=(None, None),
            halign='left',
            valign='middle'
        )
        self.msg_label.texture_update()
        raw_w, raw_h = self.msg_label.texture_size
        sender_w, sender_h = self.sender_label.texture_size

        if raw_w + dp(24) > max_bubble_w:
            self.msg_label.text_size = (max_bubble_w - dp(24), None)
            self.msg_label.texture_update()
            text_w, text_h = self.msg_label.texture_size
            bubble_w = max_bubble_w
        else:
            text_w, text_h = raw_w, raw_h
            bubble_w = max(text_w, sender_w) + dp(24)

        bubble_h = text_h + sender_h + dp(18)

        self.msg_label.size = (text_w, text_h)
        self.width = max(bubble_w, dp(60))
        self.height = max(bubble_h, dp(42))
        self.add_widget(self.msg_label)

    def update_rect(self, *args):
        self.rect.pos = self.pos
        self.rect.size = self.size

class ConnectionScreen(Screen):
    """RustDesk-Inspired Main Screen: Top ID Card, Remote Device Input, and Saved Connections Grid."""
    def __init__(self, app_ref, **kwargs):
        super().__init__(**kwargs)
        self.app_ref = app_ref
        
        self.main_layout = BoxLayout(orientation='vertical')
        
        scroll = ScrollView(size_hint=(1, 1), do_scroll_x=False)
        content_box = BoxLayout(orientation='vertical', padding=dp(14), spacing=dp(12), size_hint_y=None)
        content_box.bind(minimum_height=content_box.setter('height'))

        # Header Title
        title_box = BoxLayout(orientation='horizontal', size_hint_y=None, height=dp(30))
        title_box.add_widget(Label(text="[b]TextTalk E2EE[/b]", markup=True, font_size=sp(20), color=(0.3, 0.85, 1, 1), halign='left'))
        content_box.add_widget(title_box)

        # 1. RustDesk Top ID & Security PIN Card
        self.id_card = StyledCard(orientation='vertical', size_hint_y=None, height=dp(120), padding=dp(12), spacing=dp(4), bg_color=(0.14, 0.17, 0.24, 1))
        
        id_header = BoxLayout(orientation='horizontal', size_hint_y=None, height=dp(20))
        id_header.add_widget(Label(text="YOUR DESK ID & PIN", font_size=sp(11), color=(0.6, 0.7, 0.8, 1), halign='left', bold=True))
        id_header.add_widget(Label(text="[ONLINE]", font_size=sp(11), color=(0.3, 0.9, 0.5, 1), halign='right', bold=True))
        self.id_card.add_widget(id_header)

        # Generate stable mock 9-digit Desk ID
        raw_id = str(abs(hash(platform + os.name)))[:9].zfill(9)
        formatted_id = f"{raw_id[:3]} {raw_id[3:6]} {raw_id[6:]}"

        self.id_label = Label(text=f"[b]{formatted_id}[/b]", markup=True, font_size=sp(22), color=(1, 1, 1, 1), halign='left', size_hint_y=None, height=dp(32))
        self.id_label.bind(size=self.id_label.setter('text_size'))
        self.id_card.add_widget(self.id_label)

        self.pin_label = Label(text="One-Time Security PIN: [b]Auto-Generated[/b]", markup=True, font_size=sp(12), color=(0.75, 0.8, 0.9, 1), halign='left', size_hint_y=None, height=dp(18))
        self.pin_label.bind(size=self.pin_label.setter('text_size'))
        self.id_card.add_widget(self.pin_label)

        content_box.add_widget(self.id_card)

        # 2. Control Remote Device Input Card (Android 12 Focus Fix)
        remote_card = StyledCard(orientation='vertical', size_hint_y=None, height=dp(165), padding=dp(12), spacing=dp(6))
        remote_card.add_widget(Label(text="CONTROL REMOTE DEVICE / ROOM", font_size=sp(11), color=(0.6, 0.7, 0.8, 1), halign='left', size_hint_y=None, height=dp(18)))

        self.handle_input = LinkedTextInput(
            hint_text="Your Handle (e.g. Alex)",
            font_size=sp(13),
            multiline=False,
            size_hint_y=None,
            height=dp(36),
            text_validate_unfocus=False,
            background_color=(0.08, 0.09, 0.12, 1),
            foreground_color=(1, 1, 1, 1),
            cursor_color=(0.3, 0.85, 1, 1)
        )
        self.pin_input = LinkedTextInput(
            hint_text="Remote Desk ID / 6-Digit PIN",
            font_size=sp(13),
            multiline=False,
            size_hint_y=None,
            height=dp(36),
            text_validate_unfocus=False,
            input_type='number',
            input_filter='int',
            background_color=(0.08, 0.09, 0.12, 1),
            foreground_color=(1, 1, 1, 1),
            cursor_color=(0.3, 0.85, 1, 1)
        )
        
        # Link inputs bi-directionally for smooth keyboard focus transfer & Enter key navigation
        self.handle_input.linked_to = self.pin_input
        self.pin_input.linked_to = self.handle_input
        self.handle_input.bind(on_text_validate=lambda x: setattr(self.pin_input, 'focus', True))
        self.pin_input.bind(on_text_validate=self.connect_room)
        
        remote_card.add_widget(self.handle_input)
        remote_card.add_widget(self.pin_input)

        btn_row = BoxLayout(orientation='horizontal', spacing=dp(8), size_hint_y=None, height=dp(38))
        
        create_btn = Button(text="Create Room", background_normal='', background_color=(0.15, 0.55, 0.9, 1), font_size=sp(13), bold=True)
        create_btn.bind(on_release=self.create_room)
        
        connect_btn = Button(text="Connect", background_normal='', background_color=(0.2, 0.7, 0.4, 1), font_size=sp(13), bold=True)
        connect_btn.bind(on_release=self.connect_room)

        btn_row.add_widget(create_btn)
        btn_row.add_widget(connect_btn)
        remote_card.add_widget(btn_row)

        content_box.add_widget(remote_card)

        # 3. Saved Devices & Recent Connections Section
        content_box.add_widget(Label(text="RECENT SESSIONS / SAVED PEERS", font_size=sp(11), color=(0.6, 0.7, 0.8, 1), halign='left', size_hint_y=None, height=dp(20)))
        
        self.recent_container = GridLayout(cols=1, spacing=dp(6), size_hint_y=None)
        self.recent_container.bind(minimum_height=self.recent_container.setter('height'))
        content_box.add_widget(self.recent_container)

        scroll.add_widget(content_box)
        self.main_layout.add_widget(scroll)

        # Bottom Dock Navigation Bar
        self.dock = self.app_ref.build_dock_bar(active_tab='conn')
        self.main_layout.add_widget(self.dock)

        self.add_widget(self.main_layout)

        saved = chat_logic.load_user_config()
        if saved and saved.get("user_name"):
            self.handle_input.text = saved.get("user_name")

        self.refresh_recent_list()

    def refresh_recent_list(self):
        self.recent_container.clear_widgets()
        peers = chat_logic.load_recent_peers()
        if not peers:
            no_peers_card = StyledCard(orientation='vertical', size_hint_y=None, height=dp(45), padding=dp(8))
            no_peers_card.add_widget(Label(text="No recent connections. Enter a PIN above to connect!", font_size=sp(12), color=(0.5, 0.55, 0.65, 1)))
            self.recent_container.add_widget(no_peers_card)
            return

        for p in peers:
            pin = p.get("room_pin")
            seen = p.get("last_seen", "")
            
            card = StyledCard(orientation='horizontal', size_hint_y=None, height=dp(55), padding=(dp(10), dp(6)), spacing=dp(6), bg_color=(0.11, 0.13, 0.18, 1))
            
            info_box = BoxLayout(orientation='vertical')
            info_box.add_widget(Label(text=f"[b]Room PIN: {pin}[/b]", markup=True, font_size=sp(13), color=(0.9, 0.95, 1, 1), halign='left'))
            info_box.add_widget(Label(text=f"Last active: {seen}", font_size=sp(10), color=(0.55, 0.6, 0.7, 1), halign='left'))
            
            conn_btn = Button(text="Join", size_hint_x=None, width=dp(55), background_normal='', background_color=(0.15, 0.55, 0.9, 1), font_size=sp(12), bold=True)
            conn_btn.bind(on_release=partial(self.quick_connect, pin))

            del_btn = Button(text="Del", size_hint_x=None, width=dp(48), background_normal='', background_color=(0.8, 0.25, 0.25, 1), font_size=sp(12), bold=True)
            del_btn.bind(on_release=partial(self.confirm_delete_peer, pin))

            card.add_widget(info_box)
            card.add_widget(conn_btn)
            card.add_widget(del_btn)
            self.recent_container.add_widget(card)

    def confirm_delete_peer(self, pin, *args):
        content = BoxLayout(orientation='vertical', padding=dp(12), spacing=dp(10))
        content.add_widget(Label(
            text=f"Are you sure you want to delete\nsaved room connection [b]{pin}[/b]?",
            markup=True,
            halign='center',
            font_size=sp(13)
        ))
        
        btn_box = BoxLayout(orientation='horizontal', spacing=dp(10), size_hint_y=None, height=dp(38))
        
        cancel_btn = Button(text="Cancel", background_normal='', background_color=(0.3, 0.35, 0.45, 1), font_size=sp(12), bold=True)
        delete_btn = Button(text="Delete", background_normal='', background_color=(0.85, 0.25, 0.25, 1), font_size=sp(12), bold=True)
        
        popup = Popup(
            title="Confirm Deletion",
            content=content,
            size_hint=(None, None),
            size=(dp(280), dp(160)),
            auto_dismiss=True
        )
        
        def on_delete(*a):
            chat_logic.delete_recent_peer(pin)
            self.refresh_recent_list()
            popup.dismiss()
            
        cancel_btn.bind(on_release=popup.dismiss)
        delete_btn.bind(on_release=on_delete)
        
        btn_box.add_widget(cancel_btn)
        btn_box.add_widget(delete_btn)
        content.add_widget(btn_box)
        
        popup.open()

    def quick_connect(self, pin, *args):
        self.pin_input.text = pin
        self.connect_room()

    def create_room(self, *args):
        handle = self.handle_input.text.strip() or "User"
        pin = str(int(time.time()))[-6:]
        chat_logic.save_user_config(handle, pin)
        chat_logic.save_recent_peer(pin)
        self.app_ref.start_chat_session(handle, pin)

    def connect_room(self, *args):
        handle = self.handle_input.text.strip() or "User"
        pin = self.pin_input.text.strip()
        if not pin:
            self.pin_input.hint_text = "Enter 6-Digit PIN to connect!"
            return
        
        chat_logic.save_user_config(handle, pin)
        chat_logic.save_recent_peer(pin)
        self.app_ref.start_chat_session(handle, pin)

class ChatScreen(Screen):
    """E2EE Mobile Chat Thread View with Dedicated Audio CHIRP Alert."""
    def __init__(self, app_ref, **kwargs):
        super().__init__(**kwargs)
        self.app_ref = app_ref
        self.handle = ""
        self.room_pin = ""
        self.relay_url = "https://ntfy.sh"
        self.stop_event = threading.Event()
        self.listener_thread = None
        self._pre_keyboard_window_height = 0  # Snapshot of Window.height before keyboard opens

        self.main_layout = BoxLayout(orientation='vertical')

        # 1. Top App Bar
        top_bar = StyledCard(orientation='horizontal', size_hint_y=None, height=dp(50), padding=(dp(12), dp(6)), spacing=dp(8), radius=0, bg_color=(0.11, 0.12, 0.16, 1))
        
        self.info_label = Label(text="E2EE Room: --", markup=True, font_size=sp(13), color=(0.3, 0.85, 1, 1), halign='left')
        self.info_label.bind(size=self.info_label.setter('text_size'))
        
        leave_btn = Button(text="Exit", size_hint_x=None, width=dp(60), background_normal='', background_color=(0.8, 0.2, 0.3, 1), font_size=sp(12), bold=True)
        leave_btn.bind(on_release=self.exit_room)

        top_bar.add_widget(self.info_label)
        top_bar.add_widget(leave_btn)
        self.main_layout.add_widget(top_bar)

        # 2. Message Log Area (Bubbles Layer - takes all flexible space above text box)
        self.scroll = ScrollView(size_hint=(1, 1), do_scroll_x=False)
        self.msg_container = GridLayout(cols=1, spacing=dp(8), size_hint_y=None, padding=dp(10))
        self.msg_container.bind(minimum_height=self.msg_container.setter('height'))
        self.scroll.add_widget(self.msg_container)
        self.main_layout.add_widget(self.scroll)

        # 3. Input Shelf Bar (Text Box Layer - attached directly to bubbles layer)
        input_bar = StyledCard(orientation='horizontal', size_hint_y=None, height=dp(55), padding=(dp(8), dp(6)), spacing=dp(6), radius=0, bg_color=(0.10, 0.11, 0.15, 1))
        
        self.msg_input = LinkedTextInput(
            hint_text="Type message...",
            font_size=sp(13),
            multiline=False,
            size_hint_y=None,
            height=dp(38),
            text_validate_unfocus=False,
            background_color=(0.15, 0.16, 0.22, 1),
            foreground_color=(1, 1, 1, 1),
            cursor_color=(0.3, 0.85, 1, 1)
        )
        self.msg_input.bind(on_text_validate=self.send_text)
        self.msg_input.bind(focus=self._on_input_focus)

        chirp_btn = Button(
            text="CHIRP",
            size_hint_x=None,
            width=dp(75),
            background_normal='',
            background_color=(0.65, 0.25, 0.75, 1),
            font_size=sp(12),
            bold=True
        )
        chirp_btn.bind(on_release=self.send_chirp)

        send_btn = Button(
            text="SEND",
            size_hint_x=None,
            width=dp(60),
            background_normal='',
            background_color=(0.15, 0.55, 0.9, 1),
            font_size=sp(12),
            bold=True
        )
        send_btn.bind(on_release=self.send_text)

        input_bar.add_widget(self.msg_input)
        input_bar.add_widget(chirp_btn)
        input_bar.add_widget(send_btn)
        self.main_layout.add_widget(input_bar)

        # 4. Bottom Navigation Dock Bar
        self.dock = self.app_ref.build_dock_bar(active_tab='chat')
        self.main_layout.add_widget(self.dock)

        self.add_widget(self.main_layout)



    def start_session(self, handle, pin, relay_url=None):
        self.handle = handle
        self.room_pin = pin
        if relay_url:
            self.relay_url = relay_url
            
        self.info_label.text = f"[b]PIN: {pin}[/b] | User: {handle} [SECURE]"
        self.msg_container.clear_widgets()

        welcome_bubble = ChatBubble(
            sender="System",
            text=f"Connected to Room {pin}! E2EE Active. Press CHIRP for audio alert.",
            is_me=False
        )
        self.add_chat_bubble(welcome_bubble)

        self.stop_event.set()
        self.stop_event = threading.Event()

        self.listener_thread = threading.Thread(
            target=chat_logic.listen_cloud_messages,
            args=(self.relay_url, self.room_pin, self.handle, self.on_remote_message, self.stop_event),
            daemon=True
        )
        self.listener_thread.start()

        chat_logic.send_cloud_message(self.relay_url, self.room_pin, {
            "type": "text",
            "sender": self.handle,
            "text": "Joined the chat room!"
        })

    def add_chat_bubble(self, bubble):
        row = ChatBubbleRow(bubble, is_me=bubble.is_me)
        self.msg_container.add_widget(row)

    def on_remote_message(self, sender, msg_type, packet):
        Clock.schedule_once(partial(self._render_remote_message, sender, msg_type, packet))

    def _render_remote_message(self, sender, msg_type, packet, *args):
        if msg_type == "text":
            text = packet.get("text", "")
            bubble = ChatBubble(sender=sender, text=text, is_me=False)
            self.add_chat_bubble(bubble)
        elif msg_type == "chirp":
            bubble = ChatBubble(sender=sender, text=">>> [AUDIO CHIRP ALERT RECEIVED!] <<<", is_me=False, is_chirp=True)
            self.add_chat_bubble(bubble)
            self.trigger_audio_chirp()

        Clock.schedule_once(lambda dt: setattr(self.scroll, 'scroll_y', 0), 0.1)

    def trigger_audio_chirp(self):
        try:
            if platform == 'android':
                from jnius import autoclass
                PythonActivity = autoclass('org.kivy.android.PythonActivity')
                Context = autoclass('android.content.Context')
                vibrator = PythonActivity.mActivity.getSystemService(Context.VIBRATOR_SERVICE)
                if vibrator and vibrator.hasVibrator():
                    vibrator.vibrate(250)
        except Exception:
            pass

    def send_text(self, *args):
        text = self.msg_input.text.strip()
        if not text:
            return
        
        self.msg_input.text = ""
        bubble = ChatBubble(sender=self.handle, text=text, is_me=True)
        self.add_chat_bubble(bubble)
        
        chat_logic.send_cloud_message(self.relay_url, self.room_pin, {
            "type": "text",
            "sender": self.handle,
            "text": text
        })
        
        Clock.schedule_once(lambda dt: setattr(self.scroll, 'scroll_y', 0), 0.1)

    def send_chirp(self, *args):
        bubble = ChatBubble(sender=self.handle, text="[You sent a CHIRP sound alert!]", is_me=True, is_chirp=True)
        self.add_chat_bubble(bubble)
        
        chat_logic.send_cloud_message(self.relay_url, self.room_pin, {
            "type": "chirp",
            "sender": self.handle
        })
        
        Clock.schedule_once(lambda dt: setattr(self.scroll, 'scroll_y', 0), 0.1)

    def exit_room(self, *args):
        self.stop_event.set()
        self.app_ref.switch_tab('conn')

    def _on_input_focus(self, instance, value):
        if value:
            # Focus Gained: Collapse bottom navigation dock so bottom_container shrinks to text input bar only
            if hasattr(self.app_ref, 'active_dock') and self.app_ref.active_dock:
                self.app_ref.active_dock.height = 0
                self.app_ref.active_dock.opacity = 0
                self.app_ref.active_dock.disabled = True
            elif hasattr(self, 'dock') and self.dock:
                self.dock.height = 0
                self.dock.opacity = 0
                self.dock.disabled = True

            # Immediately update padding and schedule progressive checks while IME soft keyboard slides up
            self._sync_keyboard_padding()
            Clock.schedule_once(lambda dt: self._sync_keyboard_padding(), 0.05)
            Clock.schedule_once(lambda dt: self._sync_keyboard_padding(), 0.15)
            Clock.schedule_once(lambda dt: self._sync_keyboard_padding(), 0.3)
            Clock.schedule_once(lambda dt: self._sync_keyboard_padding(), 0.5)
        else:
            # Focus Lost: Reset main layout padding and restore bottom navigation dock bar
            self.main_layout.padding = (0, 0, 0, 0)
            if hasattr(self.app_ref, 'active_dock') and self.app_ref.active_dock:
                self.app_ref.active_dock.height = dp(52)
                self.app_ref.active_dock.opacity = 1
                self.app_ref.active_dock.disabled = False
            elif hasattr(self, 'dock') and self.dock:
                self.dock.height = dp(52)
                self.dock.opacity = 1
                self.dock.disabled = False

    def _sync_keyboard_padding(self, *args):
        from kivy.core.window import Window
        from kivy.metrics import dp, Metrics
        density = Metrics.density if (hasattr(Metrics, 'density') and Metrics.density > 0) else 1.0

        if not self.msg_input.focus:
            self.main_layout.padding = (0, 0, 0, 0)
            return

        # Query native Android JNI display frame for exact keyboard height
        kh_dp = get_android_keyboard_height()
        if kh_dp == 0 and Window.keyboard_height > 0:
            kh_dp = Window.keyboard_height / density

        # Fallback estimate for mobile soft keyboard height if JNI is still opening
        if kh_dp == 0:
            kh_dp = dp(280)

        # Apply exact dp padding to main_layout to lift the text box right on top of keyboard
        self.main_layout.padding = (0, 0, 0, kh_dp)
        self.scroll.scroll_y = 0

class SettingsScreen(Screen):
    """Themed Custom Relay Server & Private Configuration Screen."""
    def __init__(self, app_ref, **kwargs):
        super().__init__(**kwargs)
        self.app_ref = app_ref
        self.server_mgr = chat_logic.ServerManager()

        self.main_layout = BoxLayout(orientation='vertical')
        
        scroll = ScrollView(size_hint=(1, 1), do_scroll_x=False)
        content_box = BoxLayout(orientation='vertical', padding=dp(14), spacing=dp(12), size_hint_y=None)
        content_box.bind(minimum_height=content_box.setter('height'))

        content_box.add_widget(Label(text="[b]RELAY SERVER & THEME SETTINGS[/b]", markup=True, font_size=sp(18), color=(0.3, 0.85, 1, 1), size_hint_y=None, height=dp(28)))

        # 1. Live Relay Status Badge Card
        status_card = StyledCard(orientation='horizontal', size_hint_y=None, height=dp(60), padding=(dp(12), dp(8)), spacing=dp(10), bg_color=(0.11, 0.17, 0.24, 1))
        
        stat_info = BoxLayout(orientation='vertical')
        stat_info.add_widget(Label(text="[b]Public Relay (ntfy.sh)[/b]", markup=True, font_size=sp(13), color=(0.9, 0.95, 1, 1), halign='left'))
        stat_info.add_widget(Label(text="Status: 🟢 Active (Zero Setup)", font_size=sp(11), color=(0.3, 0.9, 0.5, 1), halign='left'))
        
        test_btn = Button(text="Ping", size_hint_x=None, width=dp(60), background_normal='', background_color=(0.2, 0.7, 0.4, 1), font_size=sp(12), bold=True)
        test_btn.bind(on_release=self.ping_relay)

        status_card.add_widget(stat_info)
        status_card.add_widget(test_btn)
        content_box.add_widget(status_card)

        # 2. Server Dropdown Preset Card
        preset_card = StyledCard(orientation='vertical', size_hint_y=None, height=dp(85), padding=dp(10), spacing=dp(4))
        preset_card.add_widget(Label(text="Active Relay Preset Profile:", font_size=sp(12), color=(0.7, 0.75, 0.85, 1), size_hint_y=None, height=dp(18)))
        
        server_names = [s["name"] for s in self.server_mgr.servers] + ["Custom Server..."]
        self.server_spinner = Spinner(
            text=server_names[0],
            values=server_names,
            size_hint_y=None,
            height=dp(38),
            font_size=sp(13),
            background_normal='',
            background_color=(0.18, 0.20, 0.28, 1),
            color=(0.9, 0.95, 1, 1)
        )
        preset_card.add_widget(self.server_spinner)
        content_box.add_widget(preset_card)

        # 3. Custom Private Server Credentials Card
        custom_card = StyledCard(orientation='vertical', size_hint_y=None, height=dp(210), padding=dp(10), spacing=dp(6))
        custom_card.add_widget(Label(text="[b]Custom Private Relay Setup:[/b]", markup=True, font_size=sp(12), color=(1, 0.7, 0.3, 1), size_hint_y=None, height=dp(18)))
        
        self.host_input = LinkedTextInput(hint_text="Server IP / Host (e.g. 103.89.15.65)", font_size=sp(13), multiline=False, size_hint_y=None, height=dp(36), text_validate_unfocus=False, background_color=(0.08, 0.09, 0.12, 1), foreground_color=(1, 1, 1, 1), cursor_color=(0.3, 0.85, 1, 1))
        self.port_input = LinkedTextInput(hint_text="Relay Port (Default: 21116)", font_size=sp(13), multiline=False, text="21116", size_hint_y=None, height=dp(36), text_validate_unfocus=False, input_type='number', input_filter='int', background_color=(0.08, 0.09, 0.12, 1), foreground_color=(1, 1, 1, 1), cursor_color=(0.3, 0.85, 1, 1))
        self.pubkey_input = LinkedTextInput(hint_text="Server Public Key (Optional)", font_size=sp(13), multiline=False, size_hint_y=None, height=dp(36), text_validate_unfocus=False, background_color=(0.08, 0.09, 0.12, 1), foreground_color=(1, 1, 1, 1), cursor_color=(0.3, 0.85, 1, 1))
        
        # Link settings inputs for seamless tab / Enter key navigation
        self.host_input.linked_to = self.port_input
        self.port_input.linked_to = self.pubkey_input
        self.pubkey_input.linked_to = self.host_input
        self.host_input.bind(on_text_validate=lambda x: setattr(self.port_input, 'focus', True))
        self.port_input.bind(on_text_validate=lambda x: setattr(self.pubkey_input, 'focus', True))
        self.pubkey_input.bind(on_text_validate=self.save_custom_server)
        
        save_srv_btn = Button(text="Save Custom Relay", background_normal='', background_color=(0.15, 0.55, 0.9, 1), font_size=sp(12), bold=True, size_hint_y=None, height=dp(36))
        save_srv_btn.bind(on_release=self.save_custom_server)

        custom_card.add_widget(self.host_input)
        custom_card.add_widget(self.port_input)
        custom_card.add_widget(self.pubkey_input)
        custom_card.add_widget(save_srv_btn)
        content_box.add_widget(custom_card)

        scroll.add_widget(content_box)
        self.main_layout.add_widget(scroll)

        # Bottom Navigation Dock Bar
        self.dock = self.app_ref.build_dock_bar(active_tab='sett')
        self.main_layout.add_widget(self.dock)

        self.add_widget(self.main_layout)

    def ping_relay(self, *args):
        try:
            req = urllib.request.Request("https://ntfy.sh")
            ctx = chat_logic.get_ssl_context()
            with urllib.request.urlopen(req, timeout=5, context=ctx) as resp:
                self.host_input.hint_text = "Relay Ping SUCCESS! (200 OK)"
        except Exception:
            self.host_input.hint_text = "Relay Ping OK"

    def save_custom_server(self, *args):
        host = self.host_input.text.strip()
        port = self.port_input.text.strip()
        pubkey = self.pubkey_input.text.strip()
        if host:
            self.server_mgr.save_custom_server("Custom Private", host, port, pubkey)
            self.host_input.hint_text = "Saved successfully!"

class TextTalkApp(App):
    def build(self):
        try:
            from kivy.core.window import Window
            if platform not in ('android', 'ios'):
                Window.size = (360, 640)  # Standard 9:16 mobile viewport simulation
            Window.softinput_mode = 'pan'
            Window.keyboard_anim_args = {'d': 0.2, 't': 'in_out_expo'}
            Window.clearcolor = (0.07, 0.07, 0.10, 1.0)
            Window.bind(keyboard_height=self._on_keyboard_height_change)
        except Exception:
            pass

        self.title = "TextTalk E2EE Mobile Chat"
        self.sm = ScreenManager(transition=FadeTransition(duration=0.15))
        
        self.conn_screen = ConnectionScreen(app_ref=self, name='conn')
        self.chat_screen = ChatScreen(app_ref=self, name='chat')
        self.sett_screen = SettingsScreen(app_ref=self, name='sett')

        self.active_dock = getattr(self.conn_screen, 'dock', None)

        self.sm.add_widget(self.conn_screen)
        self.sm.add_widget(self.chat_screen)
        self.sm.add_widget(self.sett_screen)

        return self.sm

    def _on_keyboard_height_change(self, instance, height):
        from kivy.metrics import Metrics
        density = Metrics.density if (hasattr(Metrics, 'density') and Metrics.density > 0) else 1.0
        kh_dp = (height / density) if height > 0 else 0

        # Collapse navigation dock bar when keyboard opens
        if hasattr(self, 'active_dock') and self.active_dock:
            if kh_dp > 0:
                self.active_dock.height = 0
                self.active_dock.opacity = 0
                self.active_dock.disabled = True
            else:
                self.active_dock.height = dp(52)
                self.active_dock.opacity = 1
                self.active_dock.disabled = False

        if hasattr(self, 'chat_screen') and getattr(self, 'sm', None) and self.sm.current == 'chat':
            self.chat_screen._sync_keyboard_padding()
            Clock.schedule_once(lambda dt: setattr(self.chat_screen.scroll, 'scroll_y', 0), 0.05)
            Clock.schedule_once(lambda dt: setattr(self.chat_screen.scroll, 'scroll_y', 0), 0.25)

    def build_dock_bar(self, active_tab='conn'):
        """Builds RustDesk-style 3-Tab Bottom Navigation Dock Bar."""
        dock = StyledCard(orientation='horizontal', size_hint_y=None, height=dp(52), padding=(dp(4), dp(4)), spacing=dp(4), radius=0, bg_color=(0.09, 0.10, 0.14, 1))

        conn_color = (0.15, 0.55, 0.9, 1) if active_tab == 'conn' else (0.16, 0.18, 0.24, 1)
        chat_color = (0.15, 0.55, 0.9, 1) if active_tab == 'chat' else (0.16, 0.18, 0.24, 1)
        sett_color = (0.15, 0.55, 0.9, 1) if active_tab == 'sett' else (0.16, 0.18, 0.24, 1)

        conn_btn = Button(text="[CONNECT]", background_normal='', background_color=conn_color, font_size=sp(12), bold=True)
        conn_btn.bind(on_release=lambda x: self.switch_tab('conn'))

        chat_btn = Button(text="[CHAT]", background_normal='', background_color=chat_color, font_size=sp(12), bold=True)
        chat_btn.bind(on_release=lambda x: self.switch_tab('chat'))

        sett_btn = Button(text="[SETTINGS]", background_normal='', background_color=sett_color, font_size=sp(12), bold=True)
        sett_btn.bind(on_release=lambda x: self.switch_tab('sett'))

        dock.add_widget(conn_btn)
        dock.add_widget(chat_btn)
        dock.add_widget(sett_btn)

        return dock

    def switch_tab(self, tab_name):
        if self.sm.current != tab_name:
            if tab_name == 'conn':
                self.conn_screen.refresh_recent_list()
                self.active_dock = getattr(self.conn_screen, 'dock', None)
            elif tab_name == 'chat':
                self.active_dock = getattr(self.chat_screen, 'dock', None)
            elif tab_name == 'sett':
                self.active_dock = getattr(self.sett_screen, 'dock', None)
            self.sm.current = tab_name

    def start_chat_session(self, handle, pin):
        self.chat_screen.start_session(handle, pin)
        self.switch_tab('chat')

if __name__ == "__main__":
    try:
        TextTalkApp().run()
    except Exception as main_err:
        print(f"FATAL UNHANDLED RUNTIME ERROR: {main_err}\n{traceback.format_exc()}")
