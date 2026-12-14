# LiveContainer + iLoader HealthKit validation — reconnaissance

Date: 2026-12-14. Builds on `apple-health-recon.md` (xtool path,
commit `7d830b98`/`d549d44c`). Actual intended deployment:
**iLoader installs LiveContainer+SideStore; OkOkScale runs as a
guest inside LiveContainer.** Read-only inspection only — no
certificate, App ID, or profile was created, changed, or revoked
while producing this report. No passwords, tokens, or private keys
are recorded here.

## Repository state

- `master` at `d549d44c`, clean except the pre-existing untracked
  `xtool-x86_64.appimage` (preserved).
- Previous milestone results stand: free team `FW3Q33UC49`, xtool
  certificate `WW6R35H734` reused without revocation, HealthKit
  granted on OkOkScale's `XTL-FW3Q33UC49.com.juanr.okokscale` App ID
  (verified in profile + code signature).

## iLoader (installed)

- Installed: **iloader-bin 2.4.5-1** (`/usr/bin/iloader`, Tauri GUI;
  it has no CLI `--version`/`--help` — invoking it launches the GUI).
  2.4.5 (2026-12-13) is the latest upstream release; today’s install
  therefore used current code.
- Upstream `nab138/iloader` uses the `nab138/isideload` Rust library
  (0.6.4 in the cloned source). Machine name for CSR: `"iloader"`.
  Max-certs behaviour: `MaxCertsBehavior::Prompt` (account.rs) — on
  the portal 7460 limit it asks the user which certificates to
  revoke and revokes nothing by itself. Private key persists via
  desktop keyring (fallback: filesystem storage) under
  `{sha256(apple-email)}/key` (PKCS#8 DER), reused across installs;
  `find_matching` reuses a portal cert only when machine name and
  public key both match, otherwise it submits a new CSR.

## Signing identity today (portal + iLoader log correlation)

The portal now lists **three** development certificates:

| ID | Type | Serial | Expires | Origin |
|---|---|---|---|---|
| `FKCZYY5UQV` | iOS Development | `3202B2EB…A13CA3C` | 2027-12-13 | pre-existing (Dec 13) |
| `WW6R35H734` | Apple Development | `571934E9…C1F85469` | 2027-12-12 | xtool (previous milestone) |
| `PJG2K86BF2` | iOS Development | `29961BB9…38414D07` | 2027-12-14 | **created today by iLoader** |

Today’s iLoader log (`~/.local/share/me.nabdev.iloader/logs/
iloader.2026-12-14.log`, times UTC) shows: 12:55:46 “Requesting new
certificate” → 12:55:48 “Successfully obtained certificate” →
“Registered app IDs” → “Injecting certificate for SideStore” →
“Acquired provisioning profile” → install 10%…100%. That CSR is
PJG2K86BF2 (created ~13:45 local). **WW6R35H734 is intact** — iLoader
did not reuse it (different type/machine identity) and did not
revoke anything. iLoader’s key is therefore **not** xtool’s key; the
two identities coexist. For this architecture that is acceptable:
LiveContainer must be signed by iLoader’s identity (PJG2K86BF2 +
its keyring-stored key), and xtool’s WW6R35H734 must simply be left
alone. Fresh `find_matching` runs will find PJG2K86BF2 by machine
name `iloader` + public-key match and reuse it — no new CSR expected
on the next install, and any 7460 prompt must be answered “revoke
nothing” and investigated first.

Injected SideStore identity (isideload `application.rs`): the
bundled SideStore framework receives `ALTCertificate.p12`
(password = portal `machine_id`, per `cert_identity.rs::as_p12`)
and `ALTCertificateID` = certificate serial hex in its Info.plist.
Secret material was not extracted or printed during recon.

## Installed applications (device, USB via libimobiledevice)

- `com.kdt.livecontainer.FW3Q33UC49` — "LiveContainer" **3.8.15**
  (`LCVersionInfo: Release (main/5e25b29)`), path
  `/private/var/containers/Bundle/Application/92D9AA7A-…/LiveContainer.app`.
- `com.SideStore.SideStore.FW3Q33UC49` — standalone **SideStore**
  also present (version `0700`); distinct from the SideStore
  framework embedded in LiveContainer.
- No home-screen OkOkScale (expected: it runs as a LiveContainer
  guest; bundle id inside LC is its own).

### Actual installed LiveContainer signature entitlements

From the device app-metadata dump in today’s iLoader log
(installation_proxy record for the installed app — this is the
*installed binary’s* entitlement set, not a source declaration):

```
application-identifier: FW3Q33UC49.com.kdt.livecontainer.FW3Q33UC49
com.apple.developer.team-identifier: FW3Q33UC49
get-task-allow: true
com.apple.security.application-groups:
  [group.com.SideStore.SideStore.FW3Q33UC49]
keychain-access-groups:
  [FW3Q33UC49.com.kdt.livecontainer.shared, .shared.1 … .shared.127]
SignerIdentity: iPhone Developer: <apple-id> (7TCTZJYQ7L)
```

**No `com.apple.developer.healthkit`** (and no increased-memory key
in the dumped main-app entitlements). Conclusion: as installed
today, LiveContainer cannot use HealthKit regardless of what
upstream `entitlements.xml` declares. The capability must be
enabled on the App ID and the host re-signed with the fresh profile.

## App IDs (portal)

| ID | Identifier | Notes |
|---|---|---|
| `HDCBSXJV7T` | `com.kdt.livecontainer.FW3Q33UC49` | **The LiveContainer host App ID** (iLoader convention `original.TEAM_ID`) |
| `M245B88YW2` / `77G5R2CGFT` | `com.SideStore.SideStore.FW3Q33UC49` (+`.AltWidget`) | Standalone SideStore |
| `6BJGXNJY3W` | `XTL-FW3Q33UC49.com.juanr.okokscale` | xtool OkOkScale (not for the host) |

There is **no LiveProcess App ID**: the current install used
isideload’s *ReuseMain* mode (main profile also signs extensions;
also iLoader’s default since 2.4.0). `xtool ds profiles list` shows
only the XTL profile; isideload downloads “team provisioning
profiles” per install (`downloadTeamProvisioningProfile`, fresh
every run, no cache — `sideloader.rs`), which are the authoritative
artifact to inspect in Milestone 2.

## isideload signing flow (source-verified, v0.6.4)

1. Rewrite bundle ids: `original.bundle.identifier + "." + TEAM_ID`
   (main and extensions, preserving suffixes).
2. Register App IDs: list first, **add only missing identifiers**
   (`register_app_ids`) — existing `HDCBSXJV7T` is reused as-is.
3. Ensure App Group feature (`APG3427HIY`) + group assignment;
   optionally Increased Memory Limit via ds2 JSON:API
   `PATCH /v1/bundleIds/{id}` with capability
   `INCREASED_MEMORY_LIMIT`.
4. Download fresh profile(s); entitlements = **profile entitlements
   verbatim** (`sign.rs`). LiveContainer special case only rewrites
   `keychain-access-groups` (128 shared groups) on main +
   LiveProcess. Nothing strips or adds HealthKit: **if the profile
   carries it, the signed binary gets it.**
5. Inject SideStore `.p12` (above), sign with the iLoader
   certificate, install over the existing app (data preserved).

Corollary: enabling HEALTHKIT on `HDCBSXJV7T` needs **no iLoader
code change** — the next iLoader install downloads the renewed
profile and signs it in. Under ReuseMain, LiveProcess receives the
main profile, so one capability covers both processes.

## HealthKit capability: verified identifiers/payload (no guessing)

From xtool’s generated DeveloperAPI types (`Types.swift:6746`):
`CapabilityType.healthkit = "HEALTHKIT"`. From xtool
`DeveloperServicesAddAppOperation.swift:85-158` and the generated
client paths:

- List: `GET /v1/bundleIds/{appIdId}/bundleIdCapabilities`
- Create: `POST /v1/bundleIdCapabilities` with JSON:API body
  `{data:{type:"bundleIdCapabilities",
   attributes:{capabilityType:"HEALTHKIT", settings:[]},
   relationships:{bundleId:{data:{type:"bundleIds",id:{appIdId}}},
                  capability:{data:{type:"capabilities",id:"HEALTHKIT"}}}}}`

(xtool only sends the `capability` relationship on the non-public
ds2 API — the same API isideload/BariStore use for Increased Memory
Limit.) This is the exact enablement proven on the OkOkScale App ID
in the previous milestone. BariStore’s Python portal implements the
same GrandSlam auth + ds2 calls and is the basis for the Milestone 2
helper script (read-only capability listing by default; create only
with an explicit flag; asserts App ID id+identifier before any
write; never calls CSR/revoke/addAppId endpoints).

## LiveContainer runtime mechanics (source-verified)

- Upstream `entitlements.xml` **and** `LiveProcess/LiveProcess.entitlements`
  declare `com.apple.developer.healthkit` (+`.access`,
  `.background-delivery`) — declarations only; §“Actual installed”
  above shows the profile did not authorize them.
- Host `Info.plist` carries generic guest strings:
  `NSHealthUpdateUsageDescription` /
  `NSHealthShareUsageDescription` /
  `NSHealthClinicalHealthRecordsShareUsageDescription` =
  "The guest app is requesting for this permission."
- `LiveProcess` is an app-extension plugin whose
  `LiveProcessMain` dlopens guest payloads and runs them in the
  LiveProcess process; guests can also run in the host process
  (JIT-less mode). Either way the executing process is
  LiveContainer/LiveProcess: **HealthKit authorization and sample
  source identity will be the LiveContainer bundle**
  (`com.kdt.livecontainer.FW3Q33UC49`), the prompt text comes from
  the host Info.plist, and all guests share the host’s HealthKit
  permission state (no per-guest isolation). OkOkScale’s own
  `NSHealthUpdateUsageDescription` is therefore not the string iOS
  presents in this architecture — the host’s generic string is.
- Embedded SideStore (`SideStoreSupport`, refresh intent →
  `refreshAllApps`) manages **guest** apps inside LiveContainer.
  Source structure indicates it cannot refresh its own host
  container app; host refresh remains an iLoader install-over
  operation (to be demonstrated in Milestone 5, not assumed).

## Plan / safety gates

1. **M2:** user-run helper (interactive password/2FA in their own
   terminal; SRP so the password is never sent; anisette via the
   same public server list iLoader/SideStore use; session kept in
   memory, state sandboxed under `$BARISTORE_HOME` in /tmp).
   Read-only first: list capabilities on `HDCBSXJV7T`. Then, only on
   explicit flag: POST the verified HEALTHKIT create, download a
   fresh profile, print its entitlements. Abort conditions are
   hard-coded (identifier/id mismatch, HEALTHKIT already present).
2. **M3:** export a LiveContainer backup from LC itself first
   (backup URL scheme / Files export — user action on device);
   then iLoader install-over of the combined IPA (same bundle id,
   same PJG2K86BF2 identity, fresh profile). Verify the newly
   installed entitlements via a fresh device metadata dump +
   profile inspection before any guest test. Never uninstall;
   never accept a certificate-revocation selection in iLoader.
3. **M4:** install OkOkScale IPA as LC guest (via embedded
   SideStore/LC), enable Apple Health in the guest, real weigh-in,
   verify in Health app (single sample, correct value/date, source
   = LiveContainer), Recuerdos still syncing.
4. **M5:** guest refresh via embedded SideStore; host refresh via
   iLoader install-over; after each, repeat a real weigh-in.
   Seven-day durability is only claimed after the post-refresh
   write succeeds.

## Correction — actual installation chain (supersedes M3/M5 iLoader-for-LC assumptions above)

Owner correction, verified against today's iLoader log and device
metadata: **iLoader installs SideStore only; SideStore (standalone)
installs LiveContainer; LiveContainer runs OkOkScale as guest.**
Consequences:

- Today's 12:55 UTC iLoader install was `SideStore.app`
  (`PackagePath: "PublicStaging/SideStore.app"`, InstallComplete) —
  not LiveContainer. The LiveContainer block in the log is a
  post-install app enumeration. Earlier wording implying iLoader
  installed/signed LiveContainer today is withdrawn.
- **SideStore's embedded identity is PJG2K86BF2, evidenced**:
  the standalone SideStore device-metadata contains
  `ALTCertificateID: "29961BB9484A58663144303538414D07"` (= PJG2
  serial), injected by isideload with the matching `.p12`
  (password = portal machine id). This does **not** by itself prove
  PJG2 signed the currently installed LiveContainer (LC may predate
  today's SideStore reinstall, and SideStore's cert can be replaced
  by `.p12` import). LC's actual signer is whatever serial appears
  in its provisioning profile's `DeveloperCertificates` — fetched
  read-only in M2 (`--show-profile` script mode). Candidates:
  PJG2K86BF2 (current SideStore identity), FKCZYY5UQV (Dec 13
  identity), WW6R35H734 (xtool; only if imported into SideStore).
  WW6R35H734 remains untouched either way.
- **LiveProcess/profile:** still no separate LiveProcess App ID in
  the portal → SideStore signed extensions with the main profile.
  The fetched LC profile is authoritative for both entitlements
  and cert serial; signature-side healthkit absence was already
  confirmed from device metadata (§ above).
- **SideStore can never enable HEALTHKIT itself** (SideSign source,
  cloned): `Feature.init?(entitlement:)` has no healthKit case
  (returns nil → skipped in `updateFeatures`), and `.healthKit`
  sits in `paidEntitlements`, not `freeEntitlements`. External
  capability enablement (M2) therefore remains necessary.
- **But SideStore re-sign WILL preserve it once enabled**:
  SideSign `CodeSignerAPI.prepare` signs with
  `profile.entitlements ∩ original-app.entitlements` (dropping
  profile keys the original app lacks, except
  application-identifier/team/get-task-allow). LiveContainer's
  upstream binary entitlements contain the healthkit trio, so a
  healthkit-bearing fresh profile survives a SideStore refresh of
  LC. SideStore’s pipeline fetches profiles fresh on every
  install/refresh (`FetchProvisioningProfilesOperation` step).
- **Host refresh = standalone SideStore refreshing LiveContainer**
  (re-sign + fresh profile, install-over, data preserved).
  **Guest refresh = embedded SideStore (in LC) refreshing
  OkOkScale.** iLoader is not used to reinstall LC. Backup before
  any LC reinstall: export from LC itself first (its backup scheme
  to Files), per M3.
- **xtool-as-portal-client investigated**: xtool ships an `XKit`
  library product with a public token login manager and the
  generated ds2 client (28k lines). Reusing it from a bespoke
  SwiftPM client is possible in principle but disproportionate and
  fragile (main-branch vs installed beta.2 skew, CLI-internal
  anisette/auth plumbing). Verdict: keep the BariStore-Python
  client strictly as the portal API client (per owner instruction
  it does not alter the SideStore workflow); xtool remains the
  builder for OkOkScale itself.
- M2 script gained a read-only `--show-profile` mode (capabilities
  + portal cert serials + fresh profile entitlements/cert SHA-1s)
  so LC’s actual signer and profile-side healthkit absence are
  established before any write.
