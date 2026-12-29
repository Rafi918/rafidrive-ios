# RafiDrive Uploader (iOS)

A native SwiftUI iOS app that uploads photos and files to a self-hosted
[RafiDrive](https://github.com/Rafi918/rafidrive) server. Arabic RTL,
Liquid Glass on iOS 26+ with fallback, no extra words. No secrets in
code: first launch asks for the server URL and token and stores them in
the Keychain.

**English** · [العربية](README.md) — the Arabic README is the full,
detailed document; this page is a summary.


## Download tab

Paste a link, open it in the in-app browser, pick a file from the
page link list (every type, no exceptions), leave the app — the
download finishes in the background, screen locked included. Large
files on Range-capable servers split into parallel 32 MiB segments
(up to 8 connections) on the same background session to beat
per-connection throttling;
research and limits in [`docs/DOWNLOAD_SPEED.md`](docs/DOWNLOAD_SPEED.md).
Pause/resume/cancel, live speed + ETA, completion notification,
save to vault or share/save to Files. Force-quit stops downloads
until reopen, exactly like uploads. Downloads appear directly in
the Files app (RafiDrive → Downloads), no manual save step.

Extras: clipboard link one-tap chip, batch downloads (many links
at once or "download all" from the page scan), link favorites,
in-app preview (video/image/PDF), SHA-256 per file, and Safari
share-to-download. In-app extraction: ZIP (incl. ZipCrypto
password), TAR, GZ, TAR.GZ. Honestly unsupported: RAR, 7z, BZ2,
XZ, ZIP-AES — heavy/proprietary decoders; the app says so instead
of failing silently.

## Screenshots

<p align="center">
  <img src="docs/screenshots/01-gallery.png" width="260" alt="Gallery">
  <img src="docs/screenshots/02-upload.png" width="260" alt="Background upload">
  <img src="docs/screenshots/03-details.png" width="260" alt="Verified file details">
</p>

Marketing shots drawn programmatically with demo data only
([`scripts/generate_screenshots.py`](scripts/generate_screenshots.py)) —
no real photos or real file names, ever. The app icon is generated in
code with the same glass identity
([`scripts/generate_icon.py`](scripts/generate_icon.py)).

## What it does

- Multi-select PhotosPicker (photos / video / Live Photos), file
  importer, and a Share Extension.
- True background upload via a background `URLSession`: start an upload,
  leave the app, lock the screen — it finishes on its own, with Live
  Activity / Dynamic Island, a widget, and completion notifications.
- Chunked, resumable uploads for large files; SHA-256 dedup so the same
  file never travels twice.
- Optional auto-backup of new photos only (off by default, watermark
  based), with a Wi-Fi-only option.
- Full gallery, biometric lock, App Intent ("Upload to RafiDrive").

## Build

Needs a Mac with **Xcode 26+** (iOS 26 SDK for Liquid Glass; deployment
target iOS 17).

```sh
brew install xcodegen
cd rafidrive-ios
xcodegen generate
open RafiDriveUploader.xcodeproj
```

In Xcode, pick your (free) Personal Team under Signing & Capabilities
for all three targets, then run on your iPhone. Free-signing limits
(7-day profile, 10 App IDs / 7 days, no Push) and the full design notes
are documented in the [Arabic README](README.md).

## Layout

```
project.yml                  XcodeGen: 3 targets, entitlements, settings
RafiDriveUploader/           App: UI, settings, App Intents, auto-backup
ShareExtension/              Share from Photos/Files
WidgetExtension/             Widget + Live Activity / Dynamic Island
SharedCore/                  Constants, Keychain, models, queue, hashing
SharedEngine/                Background upload engine, API client
scripts/generate_icon.py     Icon generation (Pillow)
scripts/generate_screenshots.py  Demo-data marketing shots (Pillow)
docs/screenshots/            Generated screenshots (demo data only)
```
