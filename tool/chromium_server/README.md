# Termux Chromium Bridge Server

Android app ছাড়াই notrack.ai চ্যাটকে OpenAI-compatible local API হিসেবে চালায়
(headless Chromium + DevTools Protocol)।

## চালানো

```bash
tool/chromium_server/start.sh    # ব্যাকগ্রাউন্ডে চালু (supervisor সহ)
tool/chromium_server/stop.sh     # বন্ধ
tail -f /tmp/opencode/notrack_server.log   # লগ
```

সার্ভার: `http://127.0.0.1:8787/v1` (OpenCode provider কনফিগের মতোই)।
Health: `curl http://127.0.0.1:8787/health`
Debug (API key সহ): `curl -H "Authorization: Bearer <key>" http://127.0.0.1:8787/api/debug`

## Environment override

| Variable | Default |
| --- | --- |
| `NOTRACK_BRIDGE_PORT` | `8787` |
| `NOTRACK_BRIDGE_KEY` | OpenCode-এ ব্যবহৃত কী |
| `NOTRACK_CDP_PORT` | `9333` |
| `NOTRACK_CHROMIUM_PROFILE` | `/tmp/opencode/notrack-chromium-profile` |
| `NOTRACK_CHROMIUM` | `/usr/lib/chromium/chromium` |
| `NOTRACK_URL` | `https://notrack.ai/chat` |

## কীভাবে কাজ করে

- `main.dart` — Chromium bridge + local API server চালু করে।
- `chromium_bridge.dart` — notrack.ai পেজে JS ইনজেক্ট করে মেসেজ পাঠায় ও
  উত্তরের জন্য DOM পোল করে (অ্যাপের `HeadlessBridge`-এর মতোই লজিক)।
- `cdp.dart` — Chrome DevTools Protocol ক্লায়েন্ট (WebSocket)।
- Chromium প্রোফাইল ডিরেক্টরিতে কুকি থাকে, তাই সেশন পরের বারও থাকে।
