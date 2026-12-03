# Kerlyss - Modern Music Streaming & Library Player

🌐 **Official Website:** [d1gna0.github.io/Kerlyss](https://d1gna0.github.io/Kerlyss/)

Kerlyss is a music player for **Windows** and **Android**. You do not need a music collection to use it: search for **any song online and stream it**, import your Spotify playlists, or play your own audio files. Everything lives in one library.

---

## ✨ What you can do

### 🌍 Listen to any song online
- **Discover**: search for a song, artist or album and press play. No account and no downloads needed.
- **For You**: song suggestions based on what you like. Not interested in one? Use the menu to hide the song or the artist.
- **Spotify import**: paste a Spotify playlist link and Kerlyss rebuilds it in your library, ready to stream.
- Songs are found through YouTube, Deezer and Jamendo (free music). The audio itself is streamed from YouTube, or from Jamendo for free music.
- Found a song you like? Heart it, add it to a playlist, or **download it** to listen offline.

### 🎧 Your own music too
- Play your own audio files, on top of the online songs, in the same library and queue.
- Downloaded songs are available offline.

### 🎚️ A proper player
- Queue with **Play next** (right after the current song, in the order you added them) and **Add to queue** (at the end). Re-order or remove songs in the queue view.
- **Swipe a song right to play it next, left to add it to the queue.**
- Shuffle, repeat, sleep timer, equalizer, gapless playback.
- Playlists and favorites.

### ☁️ Sync and updates
- Optional **Google Drive sync** keeps your playlists, favorites and settings on all your devices. It uses a file in your own Google Drive. There is no Kerlyss server.
- Built-in updates with a **stable** and a **beta** channel (Settings → check for updates).

> Kerlyss does not host any music. It finds and plays publicly available streams, so a stream can sometimes fail or be unavailable. Please follow the terms of the services you use.

---

## 📥 Download & Install

The latest version can always be found on our **[Releases Page](https://github.com/D1gNa0/Kerlyss/releases/latest)**.

### Android Installation

1.  Download the `Kerlyss-Android.apk` file from the latest release.
2.  Open your Android "Settings" and search for **"Install Unknown Apps"**.
3.  Grant permission to your Browser (e.g., Chrome) or your File Manager app.
4.  Tap the downloaded `.apk` file and select **Install**.

> **⚠️ Security Note**
> Because Kerlyss is not yet on the Google Play Store, you may see a **"Play Protect"** warning during installation. This is normal for independently distributed apps. You can safely click "More details" and then **"Install Anyway"** to proceed.

### Windows Installation

1.  Download the `Kerlyss-Windows.zip` file from the latest release.
2.  Extract the contents of the `.zip` file to a permanent folder that you can write to, for example `Documents\Kerlyss` or `C:\Users\<you>\Tools\Kerlyss`.
3.  Run `kerlyss.exe` to start the application.

> **Do not use `C:\Program Files`.** The built-in updater has to replace the program files, and Windows does not allow that in `Program Files` without administrator rights. In a normal folder, updates install by themselves when you close the app.

---

## 🔄 Updating

Open **Settings** and check for updates. The update downloads inside the app, and the progress bar shows on every screen.

- **Windows:** when the download is done, the update installs automatically when you close Kerlyss. Or press **Restart to update** to install it right away.
- **Android:** when the download is done, Android asks you to confirm the install.

---

## ✅ Verifying Authenticity (Checksums)

To ensure the file you downloaded has not been tampered with, you can verify its SHA-256 checksum. Each release includes a `checksums.txt` file.

#### On Windows (PowerShell):
```powershell
Get-FileHash Kerlyss-Android.apk -Algorithm SHA256
```

#### On macOS / Linux:
```bash
shasum -a 256 Kerlyss-Android.apk
```

Compare the output hash with the one listed in `checksums.txt`. They must match exactly.
