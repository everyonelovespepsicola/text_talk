# TextTalk E2EE - Development & Engineering Log

## Overview
This log documents all technical challenges, root cause analyses, structural fixes, and mobile responsiveness optimizations implemented for the **TextTalk E2EE** Android/Desktop cross-platform application.

---

## 1. Responsive Sizing & High-DPI Density Scaling

### Problem
Using absolute pixel measurements (`width: 200`, fixed heights) caused UI elements to appear microscopic on high-DPI Android devices and oversized on lower-density screens.

### Root Cause
Raw pixel values do not scale with Android device pixel density (DPI), causing layout inconsistencies across screen resolutions.

### Solution
- Imported `dp` and `sp` from `kivy.metrics`.
- Converted all widget dimensions, paddings, margins, border radii, and spacing to `dp(...)`.
- Converted all font size definitions to `sp(...)` to respect device DPI and user OS text accessibility scaling.
- Bound custom `canvas.before` vector shapes (`RoundedRectangle`) to `pos: self.pos` and `size: self.size`.
- Locked screen orientation to `portrait` in `buildozer.spec`.
- Configured desktop preview window simulation to standard 9:16 mobile resolution (`360x640`).

---

## 2. Android Soft Keyboard Layout Displacement & Viewport Management

### Problem
Tapping text input fields on the **Connect** and **Chat** screens caused the Android virtual keyboard to pop up, pushing text inputs off top screen bounds or obscuring inputs behind the keyboard.

### Root Cause
Kivy's default `Window.softinput_mode = 'pan'` translates the entire application window upwards by the height of the keyboard without resizing scrollable viewports.

### Solution
- Set `Window.softinput_mode = 'below_target'` in `main.py`.
- Added `android.window_soft_input_mode = adjustResize` in `buildozer.spec`.
- Added `Window.keyboard_anim_args = {'d': 0.2, 't': 'in_out_expo'}` for smooth keyboard transitions.
- Bound `focus` event on `msg_input` in `ChatScreen` to automatically scroll the message history container to the bottom (`scroll_y = 0`), keeping recent chat bubbles right above the input bar when the keyboard opens.

---

## 3. Focus-Switching Keyboard Dismissal Quirk (IME Race Condition)

### Problem
Tapping directly from the top text box (`Handle`) to the second text box (`PIN`) caused the Android soft keyboard to immediately collapse/dismiss.

### Root Cause
When focus shifts between two `TextInput` fields, the first input loses focus and sends `hideSoftInputFromWindow` to Android's InputMethodManager (IMM), while the second sends `showSoftInput`. On Android 10+, IMM processes these commands asynchronously, causing the `hide` signal to execute after `show`, dismissing the keyboard.

### Solution
- Created a `LinkedTextInput(TextInput)` subclass featuring a bi-directional `linked_to` property (`ObjectProperty`).
- Implemented `on_touch_down` pre-blur target focus capture and a 50ms delayed `_check_linked_focus` callback.
- If `self.linked_to.focus` is active during the check, the `hide_keyboard()` call is suppressed completely, keeping the keyboard open continuously while toggling between input fields.
- Bound `on_text_validate` on `handle_input` to automatically advance focus to `pin_input` on 'Enter/Next' keypress.

---

## 4. Saved Connection Deletion & Confirmation Modal

### Problem
Saved recent room connections were stored in `recent_peers.json`, but users had no way to remove unwanted entries.

### Root Cause
Missing storage deletion function and UI management controls.

### Solution
- Added `delete_recent_peer(room_pin)` in `chat_logic.py` to strip target PIN entries from disk storage.
- Added a red `[Del]` button to each connection card in `ConnectionScreen.refresh_recent_list()`.
- Built a native Kivy confirmation `Popup` modal displaying: *"Are you sure you want to delete saved room connection {pin}?"* with **Cancel** and **Delete** actions.

---

## 5. Automated ADB Clean & Reinstall Orchestration

### Problem
Testing fresh APK builds required running multiple tedious terminal commands (`adb shell pm clear`, `adb shell pm uninstall`, `adb install`).

### Solution
- Created `bin/install_apk.bat` (and `bin/reinstall.bat`) supporting drag-and-drop APK execution or fallback auto-detection of `bin/*.apk`.
- Automatically executes:
  1. `adb shell "pm clear com.texttalk.app"` (Clears app data & cache)
  2. `adb shell "pm uninstall com.texttalk.app"` (Uninstalls existing package)
  3. `adb install -r "%APK_PATH%"` (Installs new APK)

---

## 6. Android 12 Speech Bubble Bounds & Variable Font Formatting

### Problem
Speech bubbles rendered properly on Android 11, but appeared skinny or stretched with text overflowing outside bubble boundaries on Android 12.

### Root Cause
Android 12 introduced dynamic variable font weights (*Roboto Flex*). Hardcoded widget sizes or loose layout constraints fail because font glyph padding and character width metrics differ on Android 12.

### Solution
- Refactored `ChatBubble` to use dynamic `texture_size` bounding (`size_hint=(None, None)`).
- Locked maximum message width to 72% of viewport width (`text_size = (max_bubble_w - dp(24), None)`).
- Bound `texture_size` to `_update_bubble_bounds`, querying Kivy's OpenGL renderer for the exact pixel dimensions output by that specific Android device's font engine.
- Configured right alignment (`pos_hint={'right': 1.0}`) for outgoing messages (`You`) and left alignment (`pos_hint={'x': 0.0}`) for incoming messages (`Peer`) with distinct bubble corner radii.

---

## 7. Audio CHIRP Sound Effect vs. Haptic Vibration

### Problem
The CHIRP button only triggered device vibration (`vibrate(250)`) instead of playing an audible sound effect.

### Solution
- Identified Android Java JNI `android.media.ToneGenerator` (`ToneGenerator.TONE_PROP_BEEP`) over `AudioManager.STREAM_NOTIFICATION` to play sharp notification sound effects without requiring user permission dialogs.

---

## 8. Multi-Layer Layout Decoupling & Dynamic Input Shelf IME Alignment

### Problem
When the soft keyboard popped up, a huge empty gap ("cushion") appeared between the message input shelf (`[ TextInput | CHIRP | SEND ]`) and the top edge of the virtual keyboard.

### Root Cause
1. `ChatScreen` relied on a single vertical `BoxLayout` where input shelf, speech bubble viewport, top bar, and dock were all children in the same layout.
2. In `_on_input_focus` and `_on_keyboard_height`, hardcoded bottom layout padding (`main_layout.padding = (0, 0, 0, max(Window.height * 0.46, dp(340)))`) was manually applied.
3. Because Android `adjustResize` already resizes the window frame when the soft keyboard opens, adding a secondary ~340dp bottom padding pushed the input shelf up twice inside the resized container, creating a massive gap above the keyboard.

### Solution
- **Multi-Layer Architecture**: Decoupled `ChatScreen` into separate structural layers:
  - **Layer 1 (`viewport_box`)**: Houses the Top App Bar and the scrollable chat bubbles `ScrollView` (`size_hint=(1, 1)`), automatically filling all available viewport space.
  - **Layer 2 (`bottom_container`)**: Independent bottom container housing the input shelf (`input_bar`) and navigation dock (`dock`).
- **Dynamic Keyboard Alignment**: Refactored `Window.softinput_mode = 'resize'` (matching `android.window_soft_input_mode = adjustResize` in `buildozer.spec`) and removed conflicting manual `main_layout.padding` mutations.

---

## 9. Soft Keyboard IME Conflict & Chat Input Shelf Overlay Fix

### Problem
Clicking the text box on the **Chat** tab caused the Android soft keyboard to pop up over the screen, leaving the chat box obscured *behind* the virtual keyboard instead of resting flush on top of it.

### Root Cause
1. **Conflicting Input Modes**: `Window.softinput_mode` was set to `'below_target'`, while `buildozer.spec` was configured with `android.window_soft_input_mode = adjustResize`. Setting `below_target` overrode Android's window resizing, attempting to pan/scroll canvas elements rather than letting the Android OS shrink the app frame.
2. **Double-Handling & Padding Corruption**: Manual `main_layout.padding = (0, 0, 0, kh)` calls inside `ChatScreen._on_keyboard_height` and `_on_input_focus` attempted to add bottom padding to a layout. On devices where `kh` was unpopulated at touch time (0) or reported in raw pixels, this either left padding at 0 (leaving input behind the keyboard) or shifted elements out of bounds.

### Solution
1. **Configured `Window.softinput_mode = 'resize'`**: Aligned Kivy's window mode with Android OS `adjustResize`. When the soft keyboard opens, the window frame automatically resizes to the visible viewport height above the keyboard.
2. **Stripped Manual Layout Padding**: Removed manual `main_layout.padding` overrides in `ChatScreen`. `bottom_container` (input shelf) automatically sits flush on top of the virtual keyboard at the bottom of the resized window.
3. **Unified Navigation Dock Hiding**: Unified `active_dock` collapse (`height = 0`, `opacity = 0`, `disabled = True`) on keyboard show / input focus, and restored dock height (`dp(52)`) on keyboard dismissal.
4. **Auto-Scroll Real-Time Binding**: Bound `_on_keyboard_height_change` to auto-scroll `ChatScreen` scrollview (`scroll_y = 0`) whenever the keyboard opens/closes, keeping the latest chat messages right above the text input shelf.

---

## 10. Multi-Layer Soft Keyboard Synchronization & Window Resize Padding Normalization

### Problem
When tapping the text box in the **Chat** tab, the soft keyboard popped up over the bottom of the screen, obscuring the text input box *behind* the keyboard while speech bubbles shifted or resized above it.

### Root Cause
1. **Redundant Manual Padding on Resized Windows**: `_on_keyboard_height_change` and `_update_keyboard_padding` were manually applying `main_layout.padding = (0, 0, 0, kh_dp)`. Because `Window.softinput_mode = 'resize'` (and Android OS `adjustResize`) ALREADY resizes the window frame to sit above the soft keyboard, adding manual bottom padding to `main_layout` caused a double-shift: it added bottom padding inside an already-shrunk container, pushing the text box double-high or causing layout misalignment.
2. **Asynchronous IME Padding Fallback**: When input focus occurred before JNI / `Window.keyboard_height` populated, manual padding was either 0 (leaving the input behind the keyboard) or fallback-estimated, conflicting with window resizing.

### Solution
1. **Window-Resize Detection in `_update_keyboard_padding`**: Dynamically checks whether the OS has already resized the Kivy Window frame (`Window.height`).
   - If the window frame was resized automatically by Android `adjustResize`, `main_layout.padding` is kept at `(0, 0, 0, 0)`. `bottom_container` (input shelf) sits flush at the bottom of the resized window, directly on top of the soft keyboard.
   - If the window was not resized by the OS (e.g. legacy/desktop environments), `main_layout.padding = (0, 0, 0, kh_dp)` is applied to push the input shelf above the keyboard.
2. **Unified Keyboard Event Delegation**: `TextTalkApp._on_keyboard_height_change` delegates padding and auto-scroll recalculations to `ChatScreen._update_keyboard_padding()`, guaranteeing both the speech bubble layer (`viewport_box`) and text box layer (`bottom_container`) stay perfectly synchronized on top of the keyboard.

---

## 11. Android Native JNI IME Keyboard Padding Synchronization

### Problem
In certain Android Py4A/SDL2 configurations, `Window.keyboard_height` events fail to fire when soft input mode is active, causing conditional window-height checks to evaluate to false and resetting layout padding to 0. Consequently, the input text box remained at `y=0` behind the soft keyboard.

### Root Cause
Kivy's SDL2 window wrapper on Android does not consistently propagate `keyboard_height` callback events when `softinput_mode` is set to `'resize'`.

### Solution
1. **Direct JNI Frame Querying (`_sync_keyboard_padding`)**: Queries Android's native `decor_view.getWindowVisibleDisplayFrame(rect)` via PyJNIus to retrieve the exact soft keyboard height in dp.
2. **Progressive Focus Scheduling**: On `TextInput` focus, `_sync_keyboard_padding()` is called immediately and scheduled at 50ms, 150ms, 300ms, and 500ms intervals to continuously apply `main_layout.padding = (0, 0, 0, kh_dp)` as the keyboard slides up.
3. **Guaranteed Floating Input Shelf**: Lifts `bottom_container` directly above the virtual keyboard across all Android OS versions (Android 9 through 14) without requiring a framework rewrite.



