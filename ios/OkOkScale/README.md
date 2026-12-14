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
swift test   # 188 tests (1 env-gated E2E skip without the harness):
             # Kotlin test vectors incl. a real BENBO capture, synthetic
             # V20/V11/VF0 frames, OkOkV2Lib cross-checks,
             # MeasurementHistoryStore migration/corruption/atomicity tests,
             # finalization-latch/capture/payload (GV mirror) tests,
             # Apple Health mapping/ledger tests, device-slot/pairing/
             # Keychain-protocol tests, and the M10.8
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
rows show honest per-measurement sync states. Synced rows can be
deleted on this device (and from Apple Health) by explicit owner
choice — the Recuerdos server copy is left orphaned, since device
credentials cannot delete server events; delete it in Recuerdos
itself if wanted. `Scripts/health-sync-e2e.sh` proves the full loop against
a real Recuerdos server with response-loss injection.

## Apple Health (HealthKit) export — experimental, free-team

Separate from the Recuerdos server sync above (that section is the
application-server integration; this is Apple's on-device HealthKit).
Opt-in in **Settings → Apple Health**: turning the toggle on requests
write authorization for the mapped types plus read of those same
types — read is used only to find this app's own samples (matched by
the measurement UUID stored as external-UUID metadata) when a
weigh-in is deleted; no health data is ever displayed or used for
export decisions. Each weigh-in is exported only after
`MeasurementFinalizer` has committed it to local history, with its
original capture timestamp, and failures retry on the next
launch/foreground without ever affecting the saved weigh-in or
Recuerdos sync. There is **no backfill**: history from before
enabling is never exported. **Deleting a weigh-in in History also
deletes its Apple Health samples** (attempted first; if removal
cannot be verified, deletion is refused and the row is kept so you
can fix Health access and retry). Weigh-ins already synced to
Recuerdos can also be deleted this way (owner choice): the local
row and Apple Health samples go, and the Recuerdos server copy is
left orphaned — delete it in Recuerdos itself if you want it gone
there too (device credentials cannot delete server events).

Supported metrics (standard `HKQuantityTypeIdentifier`s only):

| Metric | HealthKit type | Value written |
|---|---|---|
| Weight | `bodyMass` | kilograms |
| Body fat | `bodyFatPercentage` | fraction for `HKUnit.percent()` — 21.5% is written as `0.215` |
| Lean body mass | `leanBodyMass` | kilograms |

Bone mass is **not** exported: HealthKit has no standard quantity
type for it, and none is invented. Duplicate protection is layered:
a persisted export ledger filters retries locally, and every sample
carries `HKMetadataKeySyncIdentifier` + an equal sync version (plus
the measurement UUID as `HKMetadataKeyExternalUUID`) so HealthKit
itself will not duplicate a retry. Permissions: the
`NSHealthUpdateUsageDescription` string in `Info.plist` plus the
share-only prompt. If access is denied or revoked, the Settings card
says so and points at Health app → profile → Apps → OkOkScale.

Signing: `App.entitlements` declares `com.apple.developer.healthkit`,
wired via `entitlementsPath:` in `xtool.yml`. Build and verify the
*signed output* (not just xtool's exit code):

```sh
xtool dev build --sign --ipa
python3 Scripts/verify-ipa-healthkit.py xtool/OkOkScale.ipa
# -> checks the embedded profile AND the code-signature entitlements
#    (XML + DER), the usage description, and (with --cert-der) that
#    the profile authorizes the expected signing certificate.
```

Verified 2026-12-14 on the free Personal Team: **Apple granted the
entitlement.** The new profile (UUID `bd13e6e9-…`, expires 2026-12-21)
contains `com.apple.developer.healthkit: true` (Apple also stamps
`background-delivery` and `health-records` access keys at profile
level; the binary itself carries only `com.apple.developer.healthkit`
because xtool's free-team filter drops the background-delivery key —
known xtool issue #484, unused here since there is no background
delivery). The code signature carries the same entitlement, the
profile authorizes the existing xtool certificate (both portal
certificate serials were verified unchanged across the build — no
revocation, no new CSR), and the bundle id is
`XTL-FW3Q33UC49.com.juanr.okokscale`. Full recon + evidence in
[`docs/apple-health-recon.md`](docs/apple-health-recon.md).

Install: `xtool install xtool/OkOkScale.ipa` with the iPhone connected
(USB or network), or sideload the IPA as usual. On-device validation
still pending (the phone was not connected during the build session):
enable Apple Health in Settings, grant write access, weigh in, and
confirm the sample in the Health app — correct weight and date, no
duplicates across repeated final frames, Recuerdos sync unaffected.

### BariStore / SideStore 7-day refresh (source-verified, device-pending)

Recon findings (see the recon doc for detail): BariStore has no
HealthKit-specific code — it copies entitlements verbatim from
Apple's profile, reuses existing App IDs, and "Refresh all" is
**profile-only** (misagent installs fresh profiles, nothing is
re-signed) when the app was signed with the certificate BariStore
holds. It never revokes a certificate automatically, and it can
import (adopt) an existing `.p12` certificate+key. SideStore ≥0.6.2
likewise supports `.p12` import/export. The continuity requirement
is therefore: **import xtool's certificate first**, so refreshes are
profile-only and the xtool-signed code-signature entitlements (with
HealthKit) survive; fresh profiles keep HealthKit as long as the
App ID retains the capability xtool enabled.

Planned manual procedure — **not yet device-validated**:

1. Export xtool's identity as a `.p12` from
   `~/.config/xtool/data/<TEAMID>` (certificate + PEM key as stored
   by xtool) with OpenSSL, on this machine only; never commit it.
   Verify the `.p12` certificate serial matches the portal's
   `xtool ds certificates list` entry before transferring it.
2. In BariStore (Options → Apple ID → Certificates → Import) or
   SideStore (Settings → import certificate), import the `.p12`
   *before* signing in/creating any identity there. **Decline any
   prompt to revoke or replace a certificate** — stop and check
   serials instead.
3. Install/refresh OkOkScale under its existing App ID
   (`XTL-<TEAM>.com.juanr.okokscale`); never let a tool mint a
   replacement App ID for it in this test.
4. Run an immediate manual refresh (don't wait 7 days), then confirm
   the refreshed profile still lists `com.apple.developer.healthkit`
   and weigh in again: a new sample in the Health app after refresh
   is the acceptance test. Until that passes, recurring-refresh
   compatibility must be treated as unproven.

Free-team limits to keep in mind: profile expires after 7 days
(refresh above), 3 sideloaded apps at a time, 10 new App IDs per
7 days. Certificate slots are the scarce resource — xtool, BariStore
and SideStore must share the one imported identity above.

## Known limitations / TODO

- Foreground scanning only (fine for "open app, step on scale").
- Measurements persist as a versioned JSON envelope (`{"schemaVersion":1,"measurements":[…]}`) in Application Support via `MeasurementHistoryStore` (OkOkCore): legacy bare-array files migrate atomically with a preserved backup, writes are verify-before-commit with a rolling backup, and a corrupt/unsupported history file is left untouched and surfaced for deliberate recovery (restore from backup, or quarantine + start empty) instead of silently becoming an empty history. No charts yet.
- GPLv3, same as openScale (this code is derived from it).
