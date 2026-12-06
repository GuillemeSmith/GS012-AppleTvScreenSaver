# Apple TV Souvenirs

**100% standalone Apple TV (tvOS) animated screensaver and photo/video mosaic frame** — synced directly with your Google Drive folder, controlled from your phone over local Wi-Fi, with Master-only security and optional Home Assistant automation.

No Raspberry Pi, Mac, or always-on PC bridge is required.

---

## Features

- **100% Standalone on Apple TV (`tvos_app/`)**: Runs an embedded local web portal (`http://<APPLE_TV_IP>:8090`), connects directly to Google Drive APIs, caches videos locally, and streams full-screen animated mosaics (mixed photos & videos, portrait trio/duo, Bento, 2×2 grid, Ken Burns effect, optional clock).
- **Master-Only Security (Hardware Keychain)**:
  - Credentials (`Client ID`, `Client Secret`, Google OAuth tokens) and password hashes (PBKDF2-HMAC-SHA256) are stored in the tvOS hardware-backed Keychain.
  - First-time web access requires a **one-time 6-digit Master activation code** shown physically on your TV screen.
  - Only the Master can connect/disconnect Google Drive, view the gallery, delete media, or change settings.
  - Public/non-LAN IP addresses are blocked, mutation endpoints check Same-Origin/Host headers, and failed logins are rate-limited.
- **Optional Guest Upload-Only Mode**: Temporarily let family or party guests upload photos and videos from their phone on your Wi-Fi without seeing your existing gallery, settings, or Google Drive credentials.
- **Bilingual UI (English / French)**: Defaults to **English**, with instant switching between **English** and **Français** directly on the Apple TV or in the web portal.
- **Muted by Default**: Video sound starts **muted by default** (can be toggled on anytime from the Apple TV settings overlay or the web portal).
- **Home Assistant Integration**: Launch the slideshow automatically via Apple TV deep links (`souvenirs://open`) or `media_player.select_source`.

---

## 1. Installation

### Step A — Download or Build `AppleTVSouvenirs.ipa`

1. Push to `main` (or open the **Actions** tab on GitHub → **Build Apple TV Souvenirs (tvOS IPA)** → **Run workflow**).
2. Wait for the workflow to complete and download the **`AppleTVSouvenirs-tvOS-IPA`** artifact.
3. Unzip the archive to get **`AppleTVSouvenirs.ipa`**.

### Step B — Sideload onto Apple TV with `atvloadly` (Wireless + Auto-Renewal)

1. Download **`atvloadly`** from [github.com/bitxeno/atvloadly/releases](https://github.com/bitxeno/atvloadly/releases):
   - **Windows**: Install the native `atvloadly-*-setup.exe` app (recommended on Windows so mDNS/Wi-Fi Apple TV discovery works directly).
   - **Linux**: Run the `bitxeno/atvloadly:latest` Docker container with `/var/run/dbus` and `/var/run/avahi-daemon` mounted.
2. On your **Apple TV**: open **Settings → Remotes and Devices → Remote App and Devices** and pair your computer with `atvloadly`.
3. Sign in inside `atvloadly` with a free Apple Account *(a dedicated secondary Apple Account is recommended)* and install `AppleTVSouvenirs.ipa`.
4. `atvloadly` will automatically re-sign the app over Wi-Fi before the 7-day free certificate expires whenever your computer is on the same network.

### Step C — Allow Local Network Access on tvOS

On first launch (or in Apple TV **Settings → Apps → Apple TV Souvenirs → Local Network**), make sure **Local Network** permission is **Allowed** so phones on your Wi-Fi can reach port `8090`.

---

## 2. First-Time Setup (Master Password & Google Drive)

When the app launches for the first time, it shows a **QR code**, the local URL (`http://<APPLE_TV_IP>:8090`), live web server status (`Web server active (port 8090)`), and a **6-digit Master activation code**.

1. **Scan the QR code** with your phone on the same Wi-Fi (or open `http://<APPLE_TV_IP>:8090` in a browser).
2. **Activate Master Access**:
   - Enter the **6-digit code** displayed on the TV screen.
   - Choose a **Master password** (6–64 characters).
   - *(If you ever forget the Master password, open **Google Drive Connection** on the Apple TV and select **Reset Master Access** to generate a new 6-digit code on the TV.)*
3. **Connect Google Drive** (free, ~3 minutes):
   - Open [Google Cloud Console](https://console.cloud.google.com/) and create a free project.
   - Go to **APIs & Services → Library** and enable **Google Drive API**.
   - Go to **OAuth consent screen**, choose **External**, and add your Google account email under **Test users**.
   - Go to **Credentials → Create Credentials → OAuth client ID**, select **Desktop app**, and copy your **Client ID** and **Client Secret**.
   - Paste them into the Apple TV Souvenirs web portal, pick a folder name (default `AppleTV-Souvenirs`) or paste an existing Google Drive folder URL, and click **Connect Google Drive**.
   - Open the generated Google authorization link, sign in and grant access, then copy the final `http://localhost:...` redirect URL from your browser's address bar *(showing "Site can't be reached" is normal)* and paste it back into the portal to finish pairing.

---

## 3. Using the App

### Siri Remote Controls (on Apple TV)
- **Center Click / Up / Down**: Open the quick Settings overlay (auto-closes after 10 seconds of inactivity).
- **Left / Right (press or swipe)**: Previous / Next slide.
- **Play / Pause**: Pause / Resume slideshow.
- **Menu / Back**: Close overlay or exit app.

### Settings (Apple TV Overlay & Web Portal)
- **Language**: Switch between **English** (default) and **Français** (`🌐 Language: English` / `🌐 Langue : Français`).
- **Screen Layout**: Animated **Mosaic** (mixed photos & videos) or **Single** full-screen media.
- **Video Sound**: **Muted by default** (`Sound: Muted`); toggle anytime on TV or in Web Settings.
- **Photo Duration**: 5s, 8s, 12s, 15s, 20s, or 30s (or 2–120s in the web portal).
- **Shuffle / Clock**: Toggle random order and bottom-left clock display.

### Enabling Guest Uploads ("Invite" / Blind Drop-Off Mode)
By default, **nobody except the Master** can upload, view, or change anything on `http://<APPLE_TV_IP>:8090`. To let guests or invited friends send photos/videos from their phone during an event **without letting them view your gallery, Google Drive credentials, or settings**:

1. Open `http://<APPLE_TV_IP>:8090` on your phone and unlock with your **Master password**.
2. Tap **⚙️ Settings** in the top bar.
3. Under **Master Security**, enable **Allow guest uploads (blind drop-off only, no gallery/settings access)** and tap **Save**.
4. Share the QR code or `http://<APPLE_TV_IP>:8090` with your guests on the same Wi-Fi:
   - Unauthenticated guests only see the **Guest Drop-Off** upload card and can send photos/videos directly to your Google Drive folder and Apple TV slideshow.
   - They **cannot** browse existing photos/videos, delete anything, view settings, or access any Google Drive secrets.
5. When your event ends, uncheck **Allow guest uploads** and click **Save** (or tap **Sign out other devices** if needed).

---

## 4. Home Assistant Integration

Because tvOS does not allow third-party apps to replace the system Aerial screensaver directly, you can use Home Assistant with the official **Apple TV** integration to launch **Apple TV Souvenirs** automatically or from a dashboard button.

### Launch the App via `media_player.select_source`

```yaml
action: media_player.select_source
target:
  entity_id: media_player.apple_tv
data:
  source: "Apple TV Souvenirs"
```

### Launch via Deep Link (`souvenirs://open`)

The app registers the `souvenirs://open` URL scheme (which automatically unpauses and refreshes your Google Drive library on launch):

```yaml
action: media_player.play_media
target:
  entity_id: media_player.apple_tv
data:
  media_content_type: url
  media_content_id: "souvenirs://open"
```

### Example Automation — Start Souvenirs When Apple TV Sits Idle on the Home Screen

> **Note on tvOS**: Recent tvOS versions (`26+` / `27+`) report `idle` when sitting on the Home Screen or when no media app is actively playing, and do not report a separate `"screensaver"` state over Companion/MRP. An idle-duration trigger while `app_id` is not already `com.guillemesmith.appletvsouvenirs` works reliably:

```yaml
alias: "Apple TV — Launch Souvenirs after 5 min idle"
mode: single
trigger:
  - platform: state
    entity_id: media_player.apple_tv
    to: "idle"
    for:
      minutes: 5
condition:
  - condition: template
    value_template: >
      {{ state_attr('media_player.apple_tv', 'app_id') != 'com.guillemesmith.appletvsouvenirs' }}
action:
  - action: media_player.select_source
    target:
      entity_id: media_player.apple_tv
    data:
      source: "Apple TV Souvenirs"
```

You can also add a dashboard button calling `media_player.select_source` (or `souvenirs://open`) so anyone in your household can start the photo/video frame in one tap from Home Assistant.

---

## Legacy Bridge (`appletv_souvenirs/`)

The legacy Raspberry Pi Home Assistant add-on and Windows scripts (`appletv_souvenirs/`) remain in this repository for archival/WebDAV/AirPlay (`/tv`) use, but they are **no longer needed** for the standalone Apple TV app.
