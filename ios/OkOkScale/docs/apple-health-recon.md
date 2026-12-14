# Apple Health / HealthKit prototype — Milestone 0 reconnaissance

Date: 2026-12-14. Scope: `ios/OkOkScale` only. This report was written
before any implementation changes. No credentials, private keys, or
full device identifiers are recorded here.

## Repository state at recon time

- Branch `master` at `dd55de8d` ("feat(ios): move profile, Recuerdos
  sync and debug into a Settings tab"), tracking `origin/master`.
- Working tree clean except one pre-existing untracked file at the
  repo root, `xtool-x86_64.appimage` (67 MB). It is preserved
  untouched and is not part of this work.
- Toolchain actually installed: xtool **2.0.0-beta.2**
  (`~/opt/xtool-2.0.0-beta.2.AppImage`; not on `PATH`) and Swift
  **6.4.3** (`~/opt/swift-6.4.3/usr/bin/swift`). Host: CachyOS Linux.
  Nothing was upgraded.
- Baseline Linux test suite: `swift test` → **176 tests pass, 1 skipped**
  (the env-gated Recuerdos E2E test), 0 failures.

## Current Apple signing state (read-only inspection)

Verified with `xtool auth status` and `xtool ds … list` (reads only;
no certificate, App ID, device, or profile was created, changed, or
revoked during recon):

- Team: **FW3Q33UC49**, "Juan Ramirez Arana", enrolled in the
  **Xcode Free Provisioning Program (iOS)** — the free Personal Team.
- Development certificates listed by the portal (2):
  - `WW6R35H734` — "Apple Development", serial
    `571934E9E173E5DB4B663333C1F85469`, expires 2027-12-12.
  - `FKCZYY5UQV` — "iOS Development" (legacy CSR style), expires
    2027-12-13. Same person identifier in the subject.
- xtool's local signing identity for this team
  (`~/.config/xtool/data/FW3Q33UC49`, a binary plist with
  `certificate` + `privateKey`) is **WW6R35H734**: DER certificate
  serial matches the portal entry, and the private key's public key
  matches the certificate's (SHA-256 of SubjectPublicKeyInfo compared
  locally). The key material is a PEM RSA 2048-bit private key
  (1679 bytes).
- **PKCS#12 exportability verified mechanically**: the cert+key were
  combined into a throwaway `.p12` in `/tmp` with OpenSSL, re-parsed,
  and confirmed to contain the WW6R35H734 certificate; the temporary
  key and `.p12` were shredded immediately afterwards. Conclusion:
  xtool's identity *can* be exported as a standard `.p12` for import
  into BariStore/SideStore. No private material was copied into the
  repository at any point.
- App IDs on the team include ours,
  `XTL-FW3Q33UC49.com.juanr.okokscale` (`6BJGXNJY3W`), plus pre-existing
  SideStore (`com.SideStore.SideStore.FW3Q33UC49` + AltWidget),
  LiveContainer, and YouTube identifiers. SideStore has therefore
  already been used with this team; none of those identities are to
  be disturbed by this experiment.
- Current development profile for our App ID (`VK27DRUVN6`, UUID
  `4853ec1f-…`): 7-day TTL (expires 2026-12-20), authorizes certificate
  WW6R35H734 and the one registered iPhone (16 Pro Max, ENABLED).
  Entitlements: `application-identifier`, `com.apple.developer.team-
  identifier`, `get-task-allow`, `keychain-access-groups`. **No
  HealthKit entitlement** (expected: not yet requested).
- The last built IPA (`xtool/OkOkScale.ipa`, 2026-12-13) embeds that
  profile; its `CFBundleIdentifier` is
  `XTL-FW3Q33UC49.com.juanr.okokscale` (xtool prefixes the team seed;
  `xtool.yml` declares `com.juanr.okokscale`).
- **Certificate safety rule for this experiment:** a free team has a
  very small development-certificate allocation. xtool already holds
  WW6R35H734 locally, so signed builds must reuse it (no CSR, no
  revocation). **If any tool prompts to revoke a certificate, stop:
  identify the exact certificate first.** BariStore's code likewise
  never revokes automatically (see below).

## xtool's HealthKit implementation (upstream source inspected)

- `HealthKitEntitlement` has identifier `com.apple.developer.healthkit`
  and maps to the portal `.healthkit` capability with **`isFree: true`**
  (`DeveloperServicesCapability.swift`). xtool will therefore try to
  enable the capability and keep the entitlement on free teams.
- `isFree: true` is xtool's own assertion, **not proof** Apple grants
  it. Success must be verified in the signed IPA's embedded profile
  and code-signature entitlements.
- Known upstream issue #484 (Linux, free team, xtool at a nearby
  commit): the profile Apple returns *does* allow
  `com.apple.developer.healthkit`, and keeping the entitlement works;
  xtool's free-team filter drops the separate
  `com.apple.developer.healthkit.background-delivery` key from the
  binary (a bug, with a described workaround). This prototype does
  not use background delivery, so the bug is out of scope — but it is
  independent, first-hand evidence that Apple grants the base
  HealthKit entitlement to a free team. Still to be verified directly
  in our signed output.

## Measurement lifecycle (integration point)

From `AppModel.swift` / `MeasurementFinalizer.swift` / `OkOkCore`:

- `MeasurementFinalizer` owns exactly-once finalization per scan
  session: first in-range final frame mints the measurement UUID,
  freezes capture metadata, and calls the injected commit closure.
- The commit closure (`AppModel.persistFinalized`) saves to
  `MeasurementHistoryStore` **before** publishing; only on success
  does `finalize` return `.finalized(measurement)` and the scanner
  stop. Repeated final frames return `.alreadyFinalized`.
- **Integration point:** in `AppModel.handle(reading:generation:)`,
  next to the existing `enqueueFinalized(measurement)` call (which
  queues the Recuerdos outbox entry). Exporting from the
  `.finalized` result guarantees: committed to local history first,
  exactly once per session, never for live/intermediate frames.
- `OkOkMeasurement` carries `id: UUID`, `date` (the single captured
  instant), `weightKg: Float`, and optional `composition` with
  `bodyFatPercent` (**percent points**, 5–45 clamped in
  `OkOkV2Lib.getBodyFat`), `lbmKg`, and `boneKg`.
- The `HealthCapture`/`HealthPayload`/`HealthSync`/`HealthOutbox`
  files are the **Recuerdos application-server** integration. They
  are unrelated to Apple HealthKit and will not be modified.

## HealthKit types and units (verified against the installed SDK headers)

- `bodyMass` — mass units. Write `weightKg` with kilogram/gram unit.
- `bodyFatPercentage` — percent units. `HKUnit.percentUnit` is
  documented in `HKUnit.h` as `// % (0.0 - 1.0)`, i.e. a **fraction**:
  21.5% must be written as `0.215`, not `21.5`.
- `leanBodyMass` — mass units. Write `lbmKg`.
- **Bone mass has no standard `HKQuantityTypeIdentifier`** (the body
  measurements group is height, bodyMass, bodyMassIndex,
  leanBodyMass, bodyFatPercentage, waistCircumference). No identifier
  will be invented; bone mass is excluded and documented as such.
- Duplicate protection (SDK `HKMetadata.h`): saving a sample with
  `HKMetadataKeySyncIdentifier` + `HKMetadataKeySyncVersion` replaces
  an existing sample with the same sync identifier only when the new
  version is *greater*; an equal-version retry therefore does not
  create a second sample. Combined with `HKMetadataKeyExternalUUID`
  (= measurement UUID string, for traceability) and a local export
  ledger, retries are safe without requesting read permission.
- Authorization: `HKHealthStore.isHealthDataAvailable()`, then
  explicit `requestAuthorization(toShare:read:)` with **share-only**
  types and `read: []`. Write failures (denied, unavailable) must be
  surfaced in the UI and must never affect the already-committed
  local weigh-in or the Recuerdos outbox path (separate fire-and-forget
  task after finalization).

## BariStore / SideStore refresh continuity (source inspected)

BariStore (`barismd/BariStore`, cloned read-only for recon):

- Runs on-device in a-Shell (Python). It contains **no HealthKit-
  specific code**: it enables no HEALTHKIT capability and removes
  none. Its only capability writes are App Groups and Increased
  Memory Limit (`apple/portal.py`).
- Signing entitlements are copied **verbatim from Apple's issued
  profile** (`install.py`: profile `Entitlements` dict → code
  signature). So a re-signed app keeps HealthKit iff the fresh
  profile still lists it, which depends on the App ID retaining the
  HEALTHKIT capability (enabled by xtool in Milestone 2).
- App IDs are **reused when they exist** (`add_app_id` only for
  missing identifiers; free-team 10-ID quota logic may ask before
  reusing an *unused* App ID — ours is in use on the device).
- Refresh (`refresh_profiles`): if the installed app was signed with
  the certificate BariStore currently holds, refresh is
  **profile-only** — Apple re-issues the profile per App ID,
  misagent installs it, nothing is re-signed or re-sent. The binary's
  code-signature entitlements (set by xtool) are untouched.
  Otherwise the app is re-signed and reinstalled from the kept IPA
  (data preserved).
- Certificates: BariStore generates its own key on-device and submits
  a CSR only if no portal-listed certificate matches its key; on the
  free-team full error (7460) it **asks the user and revokes nothing**.
  `adopt()` imports an external cert+key (e.g. from a `.p12` via
  `open_p12`, PBES2 and legacy_supported) iff the portal lists that
  exact certificate DER — "both devices sign with one certificate
  and neither has to revoke the other's."
- **Continuity path:** export xtool's WW6R35H734 as `.p12` (verified
  possible above), import/adopt it in BariStore *before* letting
  BariStore create its own identity, keep the same App ID, then
  profile-only refresh. The fresh profile must still be inspected
  for `com.apple.developer.healthkit` before claiming success.

SideStore (≥0.6.2): merged `.p12` import/export (PR #1008) with the
AltStore-family convention (`.p12` password = portal machine
identifier/serial). Without an imported certificate SideStore
requests/revokes its own — so the same import-first rule applies.
SideStore App IDs already exist on this team (see above).

**Not proven by recon:** that Apple's portal actually grants the
HealthKit capability to this free team (Milestone 2 verification in
the signed IPA), that a BariStore profile-only refresh keeps it, and
that HealthKit still writes after refresh (Milestones 3–4, need the
physical iPhone).

## Device availability at recon time

The registered iPhone 16 Pro Max is **not currently connected**
(`idevice_id` returns no devices; `xtool devices` waits). Signed-build
verification (Milestone 2) does not need the device — the device is
already registered and the existing profile covers it — but on-device
HealthKit writes and BariStore/SideStore refresh tests (Milestones
3–4) are blocked until the phone is connected. Manual steps for those
are recorded in the project README.

## Decision

Proceed with Milestones 1–2 (pure mapping + tests, HealthKit write
service, Settings UI, entitlement + signed build + independent
profile/code-signature verification). Milestones 3–4 device steps
follow once the iPhone is connected; no certificate revocation will
be accepted at any point.

## Results addendum (2026-12-14, after implementation)

- `swift test` (Linux): **187 pass, 1 skipped** (11 new Apple Health
  mapping/ledger tests). Recuerdos harness
  `Scripts/health-sync-e2e.sh` against a real local server: **PASS**
  (event delivered exactly once under response loss).
- `xtool dev build --sign --ipa` (stdin closed, so any revocation
  prompt would abort): completed; **both portal certificate serials
  unchanged** afterwards — xtool reused WW6R35H734, no CSR, no revoke.
- **Apple granted the free-team HealthKit entitlement.** New profile
  `64HMUFD5UR` (UUID `bd13e6e9-eb29-4980-ad54-677470db45b9`, expires
  2026-12-21) entitlements:
  `com.apple.developer.healthkit=true`,
  `com.apple.developer.healthkit.background-delivery=true`,
  `com.apple.developer.healthkit.access=["health-records"]`, plus the
  usual application-identifier/team/get-task-allow/keychain keys.
  Certificate SHA-1 `057ff426…b0364` (= WW6R35H734); device included.
- Code-signature entitlements of the signed executable contain
  `com.apple.developer.healthkit=true` in both XML and DER blobs
  (the DER blob also proves the binary links HealthKit). The
  background-delivery-companion key is dropped by xtool's free-team
  filter (issue #484) and is not used.
- `Scripts/verify-ipa-healthkit.py` (committed): baseline pre-change
  IPA fails all checks (exit 1); new IPA passes 4/4 including the
  `--cert-der` signing-certificate match.
- **Still pending (manual, phone + scale required):** on-device
  authorization + real weigh-in appearing in Apple Health (Milestone
  3), and BariStore/SideStore `.p12`-import + profile-only refresh
  with a post-refresh HealthKit write (Milestone 4). Exact steps are
  in the README's Apple Health section. Recurring-refresh
  compatibility is **not** claimed until that post-refresh write
  succeeds.
