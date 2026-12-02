# kiosk-shell

A minimal full-screen web kiosk app for iPad (iOS 12 and later).

- Shows one web page full screen; no status bar; the screen never sleeps.
- Self-repair: rebuilds the web view if iOS ends its content process, asks the page every minute
  whether it is healthy (`window.catalogShown === true`) and restarts it after three failed checks,
  reloads when the network returns.
- Offline start: a copy of the page is bundled at build time and shown when the live page cannot be
  reached, with the live address as its origin so the page can use data it saved earlier.

## Build

GitHub Actions builds an unsigned app on a cloud Mac (`.github/workflows/build.yml`, XcodeGen +
`xcodebuild`, deployment target iOS 12.0). The page address comes from the repository secret
`KIOSK_URL`; the page copy and icon (`<KIOSK_URL>/app-icon.png`, 1024 px) are fetched during the build.
The finished app is encrypted to the certificate in `cert/recipient.pem`, so the build artifact can only
be opened by whoever holds the matching private key.

Unlock: `openssl cms -decrypt -binary -inform DER -in kiosk.ipa.cms -inkey <private key> -out Kiosk.ipa`

Install with a sideloading tool and a free Apple ID (signatures last 7 days and need refreshing).
