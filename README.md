# Teleback

Automatic photo and video backup from your Android phone's gallery to Telegram channels in 10-item media albums — **100% locally on your phone with zero cloud hosting**.

## Architecture

```text
Teleback/
├── mobile_app/    # Standalone Flutter Android app (direct Telegram Bot API + getUpdates + SQLite + WorkManager)
└── backend/       # Optional FastAPI webhook server (if you ever want centralized multi-user hosting)
```

The Android app (`mobile_app/`) communicates **directly** with the Telegram Bot API (`https://api.telegram.org`) from your device:
- **No cloud server**, **no ngrok**, and **no webhook** required.
- Uses `getUpdates` polling in-app to link your Telegram account (`/start <token>`) and auto-detect channels (`my_chat_member`).
- Uploads directly via `sendPhoto`, `sendVideo`, and `sendMediaGroup` (up to 10 items per album, with automatic `retry_after` handling and individual-file fallback).

---

## 1. Build in the Cloud (GitHub Actions & Codespaces — Recommended)

You do not need to run heavy Android/Gradle builds locally:

1. **Push to GitHub:**
   ```bash
   git init
   git add .
   git commit -m "Initial Teleback commit"
   git branch -M main
   git remote add origin https://github.com/<YOUR_USERNAME>/Teleback.git
   git push -u origin main
   ```
2. **Download Ready APK from GitHub Actions:**
   - Every push to `main` (or manual click via **Actions → Build Android APK → Run workflow**) runs `pytest`, `flutter analyze`, `flutter test`, and builds split APKs in the cloud.
   - Download `teleback-android-apks` and install `app-arm64-v8a-release.apk` on modern Android phones (e.g., OnePlus 8).
3. **Edit & Build in GitHub Codespaces:**
   - Click **Code → Codespaces → Create codespace on main** on GitHub.
   - `.devcontainer/devcontainer.json` uses `ghcr.io/cirruslabs/flutter:stable` with Flutter + Android SDK + Python 3.12 preinstalled.

---

## 2. Build & Run Locally (Optional)

```bash
cd mobile_app
flutter pub get
flutter run
```

To build a release APK to share with anyone:

```bash
cd mobile_app
flutter build apk --release
```

---

## 2. In-App Setup Flow (Per User, On Device)

1. **Grant All Permissions:** On launch, tap **Grant All Permissions** in the app to allow:
   - Photos & Videos (`READ_MEDIA_IMAGES` / `READ_MEDIA_VIDEO` / `READ_EXTERNAL_STORAGE`)
   - Notifications (`POST_NOTIFICATIONS`)
   - Unrestricted Background Sync (`REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`)
2. **Add Your Telegram Bot (1-Time):**
   - Tap **Open @BotFather in Telegram**, run `/newbot`, and copy your Bot Token.
   - Paste the token into Teleback and tap **Verify & Save Bot** (auto-fetches bot username via `getMe`).
3. **Connect Telegram Account:**
   - Tap **Connect Telegram Account** (opens Telegram app directly via `tg://resolve`) and press **Start**.
4. **Connect Your Telegram Channel:**
   - Return to Teleback and tap **Connect Your Telegram Channel** (opens Telegram directly to pick/create a private channel and add your bot as administrator).
5. **Map Gallery Folders & Filters:**
   - Tap **Select Gallery Folder** on any channel card and choose `Only Photos`, `Only Videos`, or `Both`.
   - Multiple channels can watch the same gallery folder with different media filters (duplicate tracking in SQLite is scoped per `(channel_id, asset_id)`).
   - Toggle **Wi-Fi Only Background Sync** as desired (WorkManager syncs every 15 minutes).

---

## 3. Optional: Self-Hosted FastAPI Backend (`backend/`)

If you ever want to host a centralized webhook server or a self-hosted Telegram Local Bot API Server for 2 GB video uploads, see [backend/main.py](backend/main.py) and [backend/docker-compose.yml](backend/docker-compose.yml):

```bash
cd backend
cp .env.example .env
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
pytest test_main.py
```
