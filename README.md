# AiKiN Vision

iPhone companion app for Akin's Meta Ray-Ban Display glasses, built on Meta's
Wearables Device Access Toolkit (DAT SDK 1.1.0). It streams the glasses camera
to Akin's private vision bridge on his 4090 (vision.smarternotharder.ai) so
AiKiN (his Muse) can see what he sees, and renders AiKiN's replies as text in
the glasses lens.

Frames stay on Akin's own network and tunnel. The bridge key is never in this
repo or the app binary: it is pasted once into the app's Bridge settings and
stored on the phone only.

## How it works

1. Glasses camera -> DAT stream (low res, HEVC) -> iPhone app decodes frames
   and POSTs a JPEG to the bridge every ~1.5 seconds.
2. The app polls the bridge feed every ~1.2 seconds and sends new text to the
   lens with the DAT Display API (and shows it on the phone screen).
3. Activation: tap Start vision session in the app (double-press capture
   button toggling is a later step once the basics prove out).

## Build

GitHub Actions builds an unsigned IPA on every push to main
(.github/workflows/build.yml, macos-15 + Xcode 16). Download the
AiKiNVision-unsigned artifact from the Actions run.

## Install on the iPhone (sideload, free Apple ID)

The IPA is unsigned, so it is signed with a free personal Apple ID at install
time. Free signing lasts 7 days, then re-install (or move to TestFlight once
the paid Apple Developer enrollment is done).

Option A, AltStore or SideStore (easiest refresh):
1. Install AltServer (altstore.io) on the 4090 or a Mac, or SideStore on the
   iPhone (sidestore.io) following their guides.
2. Download AiKiNVision-unsigned.ipa from the Actions artifact.
3. Open it with AltStore/SideStore, sign in with the Apple ID, install.
4. On the iPhone: Settings > General > VPN & Device Management > trust the
   developer profile. Enable Developer Mode if iOS asks (Settings > Privacy &
   Security > Developer Mode, restart).

Option B, Sideloadly (Windows):
1. Install Sideloadly (sideloadly.io) and iTunes from Apple (not Microsoft
   Store) on the 4090.
2. Connect the iPhone by USB, drag the IPA in, sign in with the Apple ID,
   Start.
3. Trust the profile on the iPhone as above.

## First run setup

1. Glasses: firmware V128 or newer (Meta AI app > glasses settings > update),
   Developer Mode ON (Meta AI app > glasses > Developer Mode; it is already on
   for Akin's pair).
2. Meta developer registration: create an account at
   developers.meta.com / the Wearables Developer Center and register an app to
   get a MetaAppID and ClientToken. With Developer Mode on, the app runs
   without them for personal testing; they are required for release channels.
   To embed them later, set META_APP_ID and CLIENT_TOKEN build settings in
   Xcode (they map to the MWDAT keys in Info.plist).
3. Open AiKiN Vision, paste the bridge key into Bridge settings (bridge
   address defaults to https://vision.smarternotharder.ai).
4. Tap Connect glasses and finish the handoff in the Meta AI app, grant camera
   permission when asked.
5. Put the glasses on, tap Start vision session. The lens should show
   "AiKiN connected, sir." and the phone preview shows what the glasses see.

## Repo layout

- AiKiNVision/ Swift sources (app entry, GlassesManager, BridgeClient,
  VideoFrameDecoder, ContentView), Info.plist, entitlements.
- AiKiNVision.xcodeproj Xcode project (SPM: meta-wearables-dat-ios 1.1.0,
  products MWDATCore, MWDATCamera, MWDATDisplay).
- .github/workflows/build.yml unsigned IPA build.

Build status: cloud build retry after macOS runner capacity cancellations (2026-12-08).

<!-- build trigger 2026-12-08 -->

Build retry 2 after runner capacity cancellation (2026-12-08).

Build retry 3 after runner capacity cancellation (2026-12-08).

Final clean build retry (2026-12-08).
