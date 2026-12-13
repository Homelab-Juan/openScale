# OkOkScale for iOS (xtool)

A personal, minimal iOS companion for OKOK-compatible Bluetooth scales —
built with [xtool](https://github.com/xtool-org/xtool) 2.0-beta on Linux, for
sideloading. It exists to skip the vendor "OKOK International" app for one
specific household scale, by reusing the OKOK driver already proven in
openScale (Android).

OKOK scales are **broadcast-only**: they never accept a Bluetooth connection.
They advertise manufacturer-data frames while you weigh yourself, and the app
parses weight (and impedance, on some variants) straight out of the air.
No pairing, no account, no cloud.

Status: hardware-verified against a real OKOK C0 scale (company ids `0x02C0` /
`0x31C0`, stable frames, full composition) on iPhone via sideloaded IPA.

## What is ported

| Android (openScale) | iOS (here) |
|---|---|
| `core/bluetooth/scales/OkOkHandler.kt` (V20/V11/VF0/C0 variants) | `Sources/OkOkCore/OkOkParser.swift` |
| `core/bluetooth/libs/OkOkV2Lib.kt` (composition formulas) | `Sources/OkOkCore/OkOkV2Lib.swift` |
| `Blessed`/Android BLE scan of `ScanResult` | `Sources/OkOkScale/BleScanner.swift` (CoreBluetooth, duplicates allowed) |
| Room DB, Compose UI, settings, charts… | **Not ported.** JSON file + minimal SwiftUI instead. |

Supported broadcast variants (selected by manufacturer company id):

- `0x20CA` — OKOK V20: weight + impedance, XOR checksum, stable/final flag
- `0x11CA` — OKOK V11: weight only, XOR checksum, units in body-properties byte
- `0xF0FF` — OKOK VF0: weight only, minimal frame
- low byte `0xC0` (any high byte) — OKOK C0: rebranded scales (OMIYA, BENBO, …),
  weight + impedance + stable bit, own MAC embedded in-payload; body
  composition via the `OkOkV2Lib` formulas given age/sex/height

## Build & test

Prerequisites on this Linux machine (versions matter — this combination is
the one verified to build):

- **xtool 2.0.0-beta.2** with the Darwin SDK installed (`xtool sdk status`;
  beta.2 rebuilds the SDK to iPhoneOS 27.3 on first run). Beta.1 fails:
  it invokes `swift package dump-pif --experimental-build-dylibs-as-frameworks`,
  a flag that only exists (with working native PIF generation) in Swift 6.4.
- **Swift 6.4.3** (Ubuntu 24.04 tarball from swift.org, unpacked under `~/opt/`).
  On CachyOS/Arch the Ubuntu binaries need `libncurses.so.6` and
  `libxml2.so.2`, which Arch no longer ships under those sonames
  (`libncursesw.so.6`, `libxml2.so.16`). Symlink them system-wide — Swift 6.4's
  build service strips `LD_LIBRARY_PATH`, so an env-var workaround does not
  survive into link steps:

  ```sh
  sudo ln -sf /usr/lib/libncursesw.so.6 /usr/lib/libncurses.so.6
  sudo ln -sf /usr/lib/libxml2.so.16     /usr/lib/libxml2.so.2
  sudo ldconfig
  export PATH="$HOME/opt/swift-6.4.3/usr/bin:$PATH"
  ```

- Bluetooth purpose strings: xtool merges the plist named by `infoPath:` in
  `xtool.yml` into the generated `Info.plist`. (An `infoPlist:` dict in
  `xtool.yml` is silently ignored.) Without the strings the app is terminated
  by iOS the moment it touches Bluetooth.

Unit tests (parser + composition math, pure Swift, no hardware):

```sh
swift test   # 166 tests (1 env-gated E2E skip without the harness):
             # Kotlin test vectors incl. a real BENBO capture, synthetic
             # V20/V11/VF0 frames, OkOkV2Lib cross-checks,
             # MeasurementHistoryStore migration/corruption/atomicity tests,
             # finalization-latch/capture/payload (GV mirror) tests,
             # device-slot/pairing/Keychain-protocol tests, and the M10.8
             # paired-identity/outbox/sender/reconciliation suites.
             # Scripts/health-sync-e2e.sh runs the real-server E2E test.
```

App sources are wrapped in `#if canImport(SwiftUI)` so the package also
builds/tests on the Linux host; cross-compiling to iOS via xtool enables them.

Build a signed .ipa for sideloading (AltStore/SideStore, or a paid
developer account):

```sh
xtool dev build --sign --ipa
```

On a free/personal team the first signing may prompt to revoke the existing
iOS Development certificate before issuing a new one (`Continue? (yes/no)`),
and the resulting IPA expires after 7 days like any free-team sideload.

## First run on the real scale

1. Install, grant Bluetooth permission.
2. **Start scanning**, step on the scale, watch the live weight settle.
3. Open the **Debug** section: confirm the company id matches a variant above
   and the parsed weight is sane while the final frame locks in.
4. If nothing parses, the debug rows still show the raw company id + payload
   hex of `0x..C0`-style frames — that's the capture needed to teach the
   parser a new variant.

Set age/sex/height in the Profile card (Settings tab) before weighing in if your scale
broadcasts impedance (V20/C0) and you want body-fat/water/muscle estimates;
without a profile the app still shows weight (+ impedance).

## App icon

`.xcassets`/`actool` is unsupported on Linux in xtool 2.0-beta (xtool
issue #502), so the icon ships as loose PNGs: `AppIcon.png` (1024×1024
master, declared via `iconPath:` in `xtool.yml`) plus the sized renditions
in `Resources/`, copied to the bundle root via the `resources:` list and
declared through `CFBundleIcons` in `Info.plist`. The artwork is composited
from openScale's upstream `fastlane/.../icon.png` (same GPL project).

## Recuerdos capture, pairing & sync (M10.7 + M10.8)

New weigh-ins are finalized exactly once per scan session and frozen
with immutable capture metadata (profile snapshot with
configured-vs-fabricated status, opaque device slot, frame-reported
source unit, millisecond UTC/local/timezone/offset timestamps). A
pure builder turns each capture into the contract payload
Recuerdos expects (11 presence-explicit values with provenance
stamps); legacy history records carry no capture and stay
`unknown_legacy` forever. The Recuerdos card (Settings tab) lets you save the
server URL and pair by pasting a one-time token from Recuerdos
Settings — the paired identity bundle (device credential + stable
opaque owner scope) is stored as one atomic item in iOS Keychain
only. Credential-only items from M10.7 are treated as unverified for
sync and require one re-pair.

Since M10.8, every finalized weigh-in captured while paired is
durably queued in a dedicated local outbox (`health-outbox.json`,
verify-before-commit writes beside the history) under its captured
owner scope **before** any network attempt, then uploaded
single-flight in creation order with byte-identical retries,
persisted backoff/`Retry-After`, and strict acknowledgement checks
(a lost response replays safely against server idempotency).
A `401` pauses sync until re-pairing; re-pairing to a different
account parks the old queue as owner-scope mismatch instead of
sending it. Captures made while unpaired stay local-only, and
legacy history is never uploaded. Delivery is foreground +
reachability driven (no background guarantee — crashing or
force-quitting can delay, never lose, a queued weigh-in). History
rows show honest per-measurement sync states; synced rows are
preserved locally because device credentials cannot delete server
events. `Scripts/health-sync-e2e.sh` proves the full loop against
a real Recuerdos server with response-loss injection.

## Known limitations / TODO

- Foreground scanning only (fine for "open app, step on scale").
- Measurements persist as a versioned JSON envelope (`{"schemaVersion":1,"measurements":[…]}`) in Application Support via `MeasurementHistoryStore` (OkOkCore): legacy bare-array files migrate atomically with a preserved backup, writes are verify-before-commit with a rolling backup, and a corrupt/unsupported history file is left untouched and surfaced for deliberate recovery (restore from backup, or quarantine + start empty) instead of silently becoming an empty history. No charts yet.
- GPLv3, same as openScale (this code is derived from it).
