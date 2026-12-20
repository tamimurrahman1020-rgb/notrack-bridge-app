# NoTrack Bridge App (Flutter)

Android Flutter app that opens `https://notrack.ai/chat` in a WebView for manual login, then provides a custom in-app chat UI. Messages typed in the app are injected into the website chat, and replies are observed from the page DOM and shown back in the app.

> Important: notrack.ai has no public API (as requested/confirmed). This app uses WebView + JavaScript DOM automation, so it can break if the website UI changes. Also confirm the website's Terms of Service allows this kind of automation.

## What it does

- Loads `https://notrack.ai/chat` in WebView
- You login manually inside the WebView
- Tap **"Login done? Open app chat UI"**
- Type messages in the app UI
- App injects the message into the website input and triggers send
- App watches page DOM changes and shows detected replies

## Project notes

This workspace contains the core Flutter source files (`lib/`, `pubspec.yaml`, Android manifest). On a machine with Flutter installed, create the full platform scaffolding and then copy/keep these files.

## Setup (recommended)

```bash
# 1) Create a full Flutter project scaffold
flutter create notrack_bridge_app_scaffold
cd notrack_bridge_app_scaffold

# 2) Copy this project's source over it
# (copy lib/, pubspec.yaml, android/app/src/main/AndroidManifest.xml)

# 3) Get deps
flutter pub get

# 4) Run on Android device/emulator
flutter run
```

If you want to use this folder directly, you can also run `flutter create .` inside `notrack_bridge_app/` (on a machine with Flutter) to generate missing platform files.

## How the bridge works

- `webview_flutter` loads the website and keeps the logged-in session.
- A JS observer is injected (`BridgeScripts.installObserver()`):
  - finds input/send controls heuristically
  - observes DOM mutations
  - posts page state/messages to Flutter via `JavaScriptChannel` (`Bridge`)
- Sending uses `window.__ntBridgeSend(text)` which:
  - sets input value / contenteditable text
  - dispatches input events
  - clicks send button (or submits form / presses Enter fallback)

## Tuning selectors (when site changes)

The bridge script contains the selectors below. They were verified against the
current notrack.ai/chat DOM:

- Input: `#field` (a `textarea`), with fallbacks to other textareas / contenteditable / text inputs
- Send button: `#goBtn` (has `aria-label="Send"` / `title="Send (Enter)"`), with fallbacks to
  `button[aria-label*="send" i]`, `button[title*="send" i]`, `button[type="submit"]`, form buttons
- Messages: `.row` divs; class contains `usr` for the user, and `ag-a`/`ag-b`/`ag-c`/`syn` for AI speakers.
  Message text is read from the `.message-body` child when present.

Edit the JS inside `lib/services/bridge_service.dart` (`findInput`, `findSendButton`,
`collectMessages`) if the site changes.

## Known limitations

- No official API: DOM automation is fragile.
- Login/session is handled by the website inside WebView.
- Message role detection (user vs AI) is heuristic.
- Streaming replies depend on how the site renders messages.
- Some websites may restrict embedded WebView behavior.

## Next improvements

- Add site-specific selectors after inspecting notrack.ai DOM.
- Add robust message ID/diff tracking (instead of replacing message window).
- Add "wait for reply complete" detection (streaming end).
- Add persistent local chat history in app.
- Add settings screen for selectors/debug.
