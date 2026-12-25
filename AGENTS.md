# Agent Project Rules & Directives

## Question-Only Trigger (`???`)
- **Three or More Question Marks = Question Only:** Whenever the user's message contains `???` (three or more consecutive question marks), treat the request as a **question only**. You may inspect files or run read-only lookups to answer accurately, but do NOT modify, create, delete, build, deploy, or commit files until the user explicitly asks you to make changes.

## Repository Scope (`original/`)
- **Do Not Work on `original/`:** The `original/` directory is an old project retained only for reference. Do NOT modify, build, test, or otherwise work on files inside `original/` unless explicitly directed by the user.

## Automatic Git Commits
- **Every Code Change:** After modifying, creating, or deleting any file in this repository, you MUST stage and commit the changes immediately using `git add .` and `git commit`.
- **Detailed Summary:** The git commit message MUST include a detailed, descriptive summary of what was added, modified, or fixed.
  - Example format:
    ```bash
    git commit -m "feat(p2p): update socket engine chunking logic

    - Added 64KB chunk buffer size for image transfers
    - Fixed fallback trigger to relay server on timeout
    - Updated error handling for socket disconnects"
    ```

## Background Script Monitoring & Log Tails
- **Background Tasks:** Whenever you launch a background script, process, or long-running command (using `run_command` async or background tasks), you MUST display the exact PowerShell tail log command in your chat response so the user can follow along live.
- Example snippet to print in chat response:
  ```powershell
  Get-Content -Path "<path_to_log_file>" -Wait -Tail 20
  ```

## Test-Only Build & Internal App Test Harness (`test-only.ps1`)
- **Purpose:** `test-only.ps1` (at the repository root) runs static analysis (`flutter analyze --no-fatal-infos`), executes `flutter test`, builds a test-instrumented binary compiled with `--dart-define=TEXTTALK_TEST_MODE=true` into `bin/texttalk-test-<platform>/` (never overwriting `bin/texttalk-*-release/`), and runs the app's built-in self-test harness (`TestHarnessSuite`).
- **Default Windows Test Build + Self-Test:**
  ```powershell
  .\test-only.ps1
  ```
- **Target Other Platforms (`windows`, `apk`, `web`, `all`):**
  ```powershell
  .\test-only.ps1 -Platform web
  .\test-only.ps1 -Platform apk
  .\test-only.ps1 -Platform all -BuildMode Release
  ```
- **Useful Flags:**
  - `-SkipAnalyze`: Skip `flutter analyze`.
  - `-SkipFlutterTest`: Skip `flutter test`.
  - `-SkipSelfTest`: Build the test binary without running `--auto-test`.
- **Testing Inside the App:**
  - Launch `bin\texttalk-test-windows\text_talk_flutter.exe` normally to see the extra `[TEST]` dock tab (`TestHarnessTab`), where you can run the 6 inside-the-app tests interactively, toggle the `InMemoryRelayBus` for offline loopback testing, or open a test chat room.
  - Run headless automated verification directly against the compiled binary:
    ```powershell
    .\bin\texttalk-test-windows\text_talk_flutter.exe --auto-test --report=.\bin\texttalk-test-windows\test_report.txt
    ```
