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

## Host refresh corrected — embedded SideStore DOES refresh LiveContainer

The M5 assertion above ("embedded SideStore cannot refresh its own
host") is **withdrawn**. Official docs
(livecontainer.github.io/docs/installation/lc_sidestore) state the
built-in SideStore refreshes LiveContainer itself and other apps,
Method 3 documents installing LC+SideStore from a standalone
SideStore as an in-place upgrade ("Keep All Extensions (Use Main
Profile)", data preserved; standalone SideStore then removable),
and the setup flow is: log in inside built-in SideStore → Refresh
All → LC Settings → "Import Certificate from SideStore" (button
flips to "Remove Certificate"; JIT-Less diagnose verifies). The
implementation (LiveContainer `SideStoreSupport/`, cloned) matches:

- `RefreshHandler` (in the LC host process) launches the built-in
  SideStore **inside the LiveProcess appex** via `NSExtensionItem`
  (`"builtinSideStore"`, security bookmark to
  `LC_HOME/Documents/SideStore`, anonymous XPC listener for
  progress), then calls the real SideStore
  `RefreshAllAppsIntent` (mangled type resolved at runtime,
  `SideStoreClient.swift`). Widget/shortcut refreshes take the
  same path; LC's own auto-refresh shortcut replaces standalone
  SideStore's.
- Identity spoofing (`SideStoreHooks.m`): embedded SideStore is
  hooked to report bundle id `com.kdt.livecontainer`
  (`appbundleIdentifier`/`storeAppBundleIdentifier`),
  `activeBundle` = the LC bundle, app group =
  `LCSharedUtils.appGroupID`, and its source URL is replaced with
  LC's `apps_ss_lc.json`. The embedded store therefore tracks and
  refreshes the host bundle id as one of its apps: fetch fresh
  profile (its own portal login), re-sign the host bundle with the
  imported certificate, install over the host via device services
  reached from LiveProcess. Install-over same bundle id preserves
  the app container/data (no uninstall involved).
- Certificate for embedded signing comes from the import step
  (standalone SideStore's certificate, via LC Settings; fallback:
  export `.p12` from built-in SideStore settings and import it in
  LC Settings — docs troubleshooting). It is *not* sufficient that
  standalone SideStore holds a cert; LC must have imported it.

**Safest refresh path for this chain** (iLoader → standalone
SideStore → LC + embedded SideStore → OkOkScale guest): guest
apps refresh from embedded SideStore; the LC host refreshes from
embedded SideStore ("Refresh All" inside built-in SideStore, or
LC's auto-refresh shortcut); standalone SideStore is only the
bootstrap/migration signer and a fallback; iLoader is never used
for LC. Mechanism is source+docs verified; the M5 acceptance test
(post-refresh weigh-in) is still required before claiming
durability.

## Release-IPA entitlement verification (Mach-O ground truth)

Downloaded `LiveContainer+SideStore.ipa` assets (nightly
`3.8.15` — the installed version string is a nightly build; no
stable `3.8.15` tag exists — and stable `3.8.0`) and parsed the
embedded code-signature entitlement blobs (XML + DER) directly:

| Executable | healthkit | healthkit.access | healthkit.background-delivery |
|---|---|---|---|
| nightly main `LiveContainer` | `true` | `["health-records"]` | `true` |
| nightly `LiveProcess.appex` | `true` | `["health-records"]` | `true` |
| stable 3.8.0 main + LiveProcess | identical | identical | identical |

Release binaries carry a placeholder team (`AAAAA11111`) and an
**empty CMS blob** (no signer certificate) — entitlements are
real, signer is dummy. SideSign simulation with the pinned
commit `752d1ef6…` filter (`profile ∩ original-app`, pinned code
verified identical to main) and a proposed HEALTHKIT-enabled
profile (modeled on the verified xtool free-team profile, mapped
to LC identifiers) yields, for **both** executables: healthkit
`t​rue`, access `["health-records"]`, background-delivery `true`
(SideStore pipeline preserves it — unlike xtool's free filter),
128 rewritten keychain groups
(`FW3Q33UC49.com.kdt.livecontainer.shared[.N]`), plus
application-identifier/team/get-task-allow. **No fallback needed**:
the originals contain the keys, so the profile alone suffices
once the capability is enabled. (Had they been absent, SideSign
would drop them and an entitlement-injecting signer such as
Impactor — whose LC docs note it "automatically adds … HealthKit
related entitlements" — would be the alternative; not required
here.)

## Signer identification status

Profile `DeveloperCertificates` authorizes certificates; it does
not by itself prove which signed the installed binary. Attempted
definitive extraction: `ideviceinstaller --archive
com.kdt.livecontainer.FW3Q33UC49 -o app_only` (non-destructive
copy) — first attempt hit a momentary disconnect ("No device
found"); second attempt with the phone reconnected failed
"UnknownCommand" in both `app_only` and full modes
(`lookup_archives` returns -42): iOS 27's installation_proxy no
longer offers archive here, so the installed binary's CMS signer
serial cannot be extracted with stock libimobiledevice tooling.
Corroboration chain instead: (1) SideStore device metadata
`ALTCertificateID` =
PJG2K86BF2 serial (its active signing identity); (2) fetched LC
profile's certificate list (M2 `--show-profile` output);
(3) user-visible serial in SideStore → Settings/Certificates and
LC Settings after import. All three must agree before M3; if the
profile lists multiple certs, (1)+(3) disambiguate. Sufficient
operational evidence; byte-level CMS extraction would need a
tunnel-capable tool not present on this host.

## Portal helper script audit (`--show-profile`, read-only)

`/tmp/opencode/enable-livecontainer-healthkit.py` audited line by
line (BariStore client code in `/tmp/opencode/baristore-src`):

**Destinations/requests** (fresh-login path):
1. `GET https://servers.sidestore.io/servers.json` (live anisette
   server list; failure tolerated).
2. `POST https://{anisette-server}/v3/get_headers` (+ provisioning
   when needed) — servers: the iLoader/SideStore public list
   (e.g. ani3.stikstore.app, ani.iloader.app, ani.jkcoxson.com).
   Sends only a random device identifier + ADI blob; the server
   never sees the Apple ID email or password.
3. `GET https://gsa.apple.com/grandslam/GsService2/lookup`
   (URL bag), then SRP `init`/`complete` POSTs to the bag's
   gsService URL: password → SHA-256 → PBKDF2(salt) → SRP proof;
   only public values + proof leave the machine.
4. Only if 2FA is demanded: `GET https://gsa.apple.com/auth`
   (ways), code-send (`trustedDeviceSecondaryAuth` bag URL or
   `PUT /auth/verify/phone`), code-submit (`validateCode` bag URL
   or `POST /auth/verify/phone/securitycode`). The code is entered
   via stdin prompt, held in memory, never logged.
5. `POST` gsService `apptokens` (Xcode token exchange, in memory).
6. Portal (QH65B2 plist API, anisette portal headers):
   `listTeams`, `listAppIds`, `listAllDevelopmentCerts`,
   `downloadTeamProvisioningProfile` — all reads, except the last
   mints/renews an ephemeral LIMITED profile server-side per call
   (does not alter the installed app or any identity).
7. `GET /v1/bundleIds/{id}/bundleIdCapabilities` (ds2 JSON).

**Secrets handling:** password via `getpass`, deleted after login;
no `print`/`log()` of password, code, SRP secrets, or tokens
(audited — log lines carry statuses/counts/hostnames only). Fresh
login does **not** call `account.save()` (that exists only in
BariStore's own app/restore flows): session tokens stay in memory
and die with the process. (`account.plist` at gsa.py:240 is
unreachable from this script.)

**Written under `$BARISTORE_HOME`** (run it pointed at /tmp as
instructed; `write_private` = 0600, atomic):
- `anisette-server` — server/claim/client_info/user-agent (no secrets)
- `anisette-{host}-{kindhash}.plist` — random keychain identifier
  + ADI provisioning blob (anisette device identity, not account
  credentials)
- `baristore.log` — timestamped status lines (no credentials/codes)

**Mutations in `--show-profile`: none** to certificates, App IDs,
groups, or devices (no CSR/revoke/add/delete endpoints exist in
the script). `--enable` remains unused pending your review; it
would add exactly one POST (capability create) after a typed
`ENABLE` confirmation, using the xtool-verified payload.

Recommendation: run with `BARISTORE_HOME=/tmp/opencode/baristore-state`
as documented, and delete that directory after Milestone 2
completes (it holds anisette identity blobs; harmless but useless
afterwards). Never copy it into the repository.

## Failure + correction (2026-12-14 `--show-profile` run)

First live run outcome: SRP login + 2FA succeeded, team
`FW3Q33UC49` found, App ID `HDCBSXJV7T` /
`com.kdt.livecontainer.FW3Q33UC49` matched — then the direct ds2
`GET /services/v1/bundleIds/{id}/bundleIdCapabilities` returned
**HTTP 403, resultCode 3050 "Please select a team."** Root cause:
the script mixed BariStore's QH65B2 API (teamId in plist body —
worked) with a raw v1 call carrying no team selection. **No portal
mutation occurred**: the run stopped at the failing list call,
before any create prompt or POST.

Two further defects found in review of the same script:
1. `--show-profile` with HEALTHKIT absent fell through to the
   ENABLE confirmation + create POST (missing `return` after the
   report-only branch) — read-only mode was not actually read-only.
2. The v1 transport itself was wrong for GrandSlam web-session
   auth (above).

### Correction (Fastlane-verified proxy mechanism)

Canonical script now lives at
`ios/OkOkScale/Scripts/enable-livecontainer-healthkit.py` (the
`/tmp` copy is synced from it). v1 calls now follow Fastlane
spaceship `Provisioning::Client` exactly:

- Host: `https://developer.apple.com/services-account/`
- GET list: POST to `v1/bundleIds/{id}/bundleIdCapabilities` with
  JSON body `{"urlEncodedQueryParams": "", "teamId": "FW3Q33UC49"}`,
  headers `Content-Type: application/vnd.api+json`,
  `X-HTTP-Method-Override: GET`, `X-Requested-With: XMLHttpRequest`.
- POST create: POST to `v1/bundleIdCapabilities` with the JSON:API
  payload (`capabilityType: "HEALTHKIT"`, `settings: []`, bundleId +
  capability relationships — fastlane/xtool shape, three sources
  agree on `"HEALTHKIT"`) mutated by the proxy layer to add
  `data.attributes.teamId`.

Auth headers remain BariStore Portal's GrandSlam web-session set
(GS token + anisette), proven by the QH65B2 calls in the same run.
Response parsing handles both session shapes (JWT
`attributes.capabilityType`; web-session type-as-id-suffix, per
Fastlane's `BundleIdCapability#is_type?`).

### Read-only guarantees (structural + tested)

`run()` is dependency-injected; the create call exists only inside
the `--enable` branch, after exact-`ENABLE` confirmation.
`--enable`/`--show-profile` are mutually exclusive (argparse).
Default and `--show-profile` modes cannot reach it. Mocked tests
(`Scripts/test_enable_livecontainer_healthkit.py`, 12 tests, no
network): show-profile/default with HEALTHKIT absent send zero
creates; wrong confirmation sends zero; confirmed `--enable`
sends exactly one create with teamId in attributes and correct
proxy headers; teamId present in GET proxy body; App ID/team
mismatches abort with zero v1 calls; GET failure short-circuits
before any prompt/mutation; web-session capability shape counts
as present. All pass. The fixed script was **not** run against
the live API in this milestone; no credentials were entered by
the agent and `/tmp/opencode/baristore-state` was left intact.

### 406 follow-up (second live `--show-profile` attempt)

With the proxy transport in place, team selection passed but the
capability list returned **HTTP 406 with an empty body**. Diagnosis
(owner-reported, confirmed against BariStore source):
`portal._headers()` starts from `gs.base_headers(False)`, which
seeds `Accept: text/x-xml-plist` (and `Content-Type:
text/x-xml-plist`) for QH65B2. The proxy helpers overrode
Content-Type but inherited the plist `Accept`, so the JSON:API
proxy request still advertised an XML-plist response preference —
406 Not Acceptable. Fix (local to the two v1 proxy helpers only;
QH65B2/global headers untouched): explicitly set
`Accept: application/vnd.api+json` alongside Content-Type in both
`ds2_proxy_get()` and `ds2_proxy_post()`. Mocked tests now assert
both helpers send JSON:API Content-Type *and* Accept (seeded with
plist defaults to prove the override), keep the teamId /
method-override / payload assertions, and re-prove the read-only
guarantees (14 tests total, all passing; no live run, no portal
mutation in this milestone). Neither attempt reached any mutation
endpoint: attempt 1 stopped at the 403 list failure, attempt 2 at
the 406 list failure.

### 4100 discrepancy investigation (third attempt: membership error)

Third live `--show-profile` attempt (proxy transport + Accept fix
in place): SRP/2FA OK, team/App ID asserts OK, then the proxy GET
returned **HTTP 403, resultCode 4100: "The selected team does not
have a program membership that is eligible for this feature."**
This appears to contradict the Dec 14 xtool result, so the
original artifact was re-verified from raw bytes (read-only):

**Raw profile re-parse** (`ios/OkOkScale/xtool/OkOkScale.ipa` →
`embedded.mobileprovision`, `openssl smime` unwrap + plist parse;
independent of xtool listings and of the code signature):

| Field | HealthKit build (2026-12-14) | Baseline build (2026-12-13) |
|---|---|---|
| Profile UUID | `bd13e6e9-eb29-4980-ad54-677470db45b9` | `4853ec1f-3f60-4219-b2cb-bc37cc9f0aa1` |
| Created / Expires | 2026-12-14 12:22:16Z / 2026-12-21 | 2026-12-13 16:51:30Z / 2026-12-20 |
| TeamIdentifier / AppIdPrefix | `FW3Q33UC49` / `FW3Q33UC49` | identical |
| application-identifier | `FW3Q33UC49.XTL-FW3Q33UC49.com.juanr.okokscale` | identical |
| healthkit / background-delivery / access | `true` / `true` / `["health-records"]` | all absent |
| DeveloperCertificate SHA-1 | `057ff426…b0364` (= WW6R35H734) | identical |
| CMS signer chain | Apple iPhone OS Provisioning Profile Signing → Apple iPhone Certification Authority → Apple Root CA | same |

**Verdict: the earlier conclusion was genuine.** The profile is
Apple-CMS-signed, coherent (team, App ID `6BJGXNJY3W`, dates, cert,
device all match the build), and the baseline contrast isolates
the Dec 14 capability enable as the only delta. No mismatched
profile, stale artifact, or parsing error: Apple *did* stamp the
HealthKit trio for the XTL App ID under this free team. (LC's own
profile has still never been fetched — each attempt aborted at the
capability list before the profile step — and LC signature-side
absence stands from device metadata.)

**Explanation of the 4100:** xtool's proven Dec 14 flow does *not*
use the services-account frontend. Its ds2 middleware
(`DeveloperAPIXcodeAuthMiddleware`) targets
`https://developerservices2.apple.com/services`, converts GET to
POST+override with `teamId` **inside** `urlEncodedQueryParams`,
injects `data.attributes.teamId` on POST, sends JSON:API
Accept/Content-Type, `X-Apple-App-Info: com.apple.gs.xcode.auth`
and anisette dict headers. Our script (following Fastlane) used
the `developer.apple.com/services-account` frontend with teamId
as a body sibling. The 4100 membership gate is therefore most
consistently a **frontend/transport difference**, not account
ineligibility: a CMS-signed profile from Apple itself refutes
blanket ineligibility for this team/App-ID-channel. No per-App-ID
approval mechanism for HEALTHKIT was found in any inspected
implementation (xtool/fastlane/isideload/BariStore/SideSign) —
capability creation is direct, with no approval step. Secondary
observation (not proof of cause): the installed LC also lacks
`kernel.increased-memory-limit` despite signers requesting it,
so ds2 feature stamping on this membership is empirically
inconsistent across paths and must be verified step by step.

**Legitimate options (no action taken this milestone):**
1. *Preferred:* retarget the script's v1 transport to the xtool
   ds2 shape (developerservices2 base; teamId inside the encoded
   query for GET; attributes.teamId for POST), re-prove read-only
   listing with a user-run `--show-profile`, and only then
   `--enable`. This mirrors the byte-level flow that produced
   the genuine profile above.
2. BariStore-style ds2 `PATCH /v1/bundleIds/{id}` capability
   injection (proven shape for Increased Memory Limit) —
   broader blast radius; not preferred for a first enable.
3. Fallback probe to distinguish frontend-gating from a policy
   change: read-only re-download of the XTL App ID profile
   (`6BJGXNJY3W`) via QH65B2 — if it still carries the trio,
   the grant persists and option 1 is the path; if not, Apple
   changed terms after 2026-12-14 and HealthKit-on-free-team
   must be re-evaluated. If option 1's read-only list also
   returns 4100 on ds2, conclude membership gating on this
   channel and leave LC as-is (no bypasses attempted).

No portal writes, no credential use by the agent, and no script
changes were made during this investigation; `/tmp/opencode/
baristore-state` remains intact for the next user-run probe.

### Option 1 implemented (script retargeted to xtool ds2 shape)

Per owner approval, the script's v1 transport now mirrors the
proven Dec 14 flow byte-for-byte in structure: base
`https://developerservices2.apple.com/services/`; GET → POST with
`X-HTTP-Method-Override: GET`, body
`{"urlEncodedQueryParams": "teamId=FW3Q33UC49"}` (teamId *inside*
the encoded query, no sibling key, no `X-Requested-With`);
POST create unchanged payload with `data.attributes.teamId`
injected. Accept/Content-Type JSON:API overrides and all
read-only guarantees retained. Mocked tests updated to the ds2
shape (base URL, encoded-query teamId parsing, header absence of
`X-Requested-With`, print-payload output): **14/14 pass**. The
fixed script has **not** been run live yet — next step is a
user-run read-only `--show-profile` probe (list + profile), then
`--enable` only if the list succeeds. `/tmp` copy synced from the
repo canonical script; findings from that probe should be
appended here before any write.

### Post-refresh probe (diagnostics run, 2026-12-14) — capability survived

The improved diagnostics probe (read-only) returned the full
capability list: `APP_GROUPS` **and**
`HEALTHKIT (via id-suffix) enabled=true id=HDCBSXJV7T_HEALTHKIT`,
with entitlements descriptors for healthkit/access/background-
delivery. The freshly downloaded profile (UUID
`5ab5f0a3-1314-40f1-8c82-ee7ccabd5400`, independently re-parsed,
identical contents) again carries the full trio — **PASS**. Two
conclusions follow:

1. **The legacy-strip hypothesis is refuted.** HEALTHKIT is still
   enabled on `HDCBSXJV7T` *after* the SideStore refresh, so
   SideStore's legacy `updateAppID` did not remove it (whether
   because no update was needed, or Apple merges rather than
   replaces — indistinguishable here, and now moot).
2. **The installed signature lacking HealthKit must therefore be
   explained at resign/fetch time, not capability time.** Source
   trace of the shipped pipelines (`OperationStepDefinition`):
   the *refresh* pipeline is
   `[updateAppCertificate, verifyCertificate,
   fetchProvisioningProfiles, cacheResignedMetadata, refreshApp]`
   — **no resign step**; `RefreshAppOperation` only installs
   profile data. A profile-only refresh can never add entitlements
   to an already-signed binary. The full *install* pipeline does
   resign, but `updateAppCertificate` first loads any
   **assigned profile** (`ProfileManager.getAssignedProfile`) into
   `overrideProvisioningProfile`, and
   `FetchProvisioningProfilesOperation` then returns that override
   *instead of downloading fresh* — and `InstallAppOperation`
   re-assigns the override afterwards (self-perpetuating). A stale
   pre-enable assigned profile for LC would thus survive every
   reinstall. (Whether LC currently has such an assignment is
   on-device state not readable from this host; the version
   change 3.8.15→3.8.14 in the post-refresh dump indicates a
   source reinstall did occur at some point.)

**Next steps (owner actions, in order):** (a) in standalone
SideStore, inspect LC's assigned/current provisioning profile
(name/UUID/expiry) and any custom-profile assignment for LC —
clear the assignment / delete the stale profile if present;
(b) reinstall LiveContainer from the SideStore source (install
pipeline; data preserved as an upgrade, per LC migration docs —
back up first); (c) re-verify the installed signature
entitlements from a fresh device dump (expect the trio), then
proceed to the guest weigh-in test. No further portal writes are
needed for HealthKit: the capability is enabled and stays enabled
across SideStore operations.

## Dynamic discovery tool + SideStore stale-profile lifecycle

`Scripts/enable-livecontainer-healthkit.py` was rebuilt as a
read-only discovery/verification tool (capability-creation path
removed entirely — no create/cert/App-ID endpoints exist in the
file): `--discover` (device/IPA identity, no Apple login) and
`--check` (default: discovery → exact Portal App ID resolution by
signed bundle id, no hardcoded record id → capability list →
fresh profile download → per-check validation). Identity sources
(device metadata tiers: ALTBundleIdentifier + signed id = strong,
signed id = medium, unsigned id = weak; `--ipa` Info.plist;
`--bundle-id`) are compared and conflicts abort. Profile output
refuses to overwrite without `--overwrite`. Every run reports the
four layers separately (capability / profile / SideStore selection
= UNKNOWN from host / installed signature = device-reported
metadata), and overall PASS requires every required check PASS.
28 mocked tests cover discovery ambiguity, fallbacks, conflicts,
dynamic resolution, expired/missing-entitlement/cert profiles,
overwrite refusal, and mutation-freedom. Live device discovery
was not re-run for this change (phone disconnected during the
milestone; offline fallback + mocked paths verified).

**Stale assigned-profile lifecycle (SideStore source-traced):**
assignments (`assignedAppProvisioningProfiles` → profile files)
are created when the user picks a custom profile (customization
picker) and are then *self-perpetuated*: every install re-assigns
the override (`InstallAppOperation`), and both pipelines load it
via `UpdateAppCertificateOperation` before fetching, with
`FetchProvisioningProfilesOperation` returning the override
*instead of downloading fresh*. `getAssignedProfile` performs
**no expiry check** (`isProfileReadyToSign` is only used to label
the picker UI), so an expired assigned profile is reused
indefinitely — profile-only refreshes reinstall its data, full
installs re-sign with it. Fresh-fetch installs without an
assignment do **not** create one, and choosing "Default
(Automatic Team Profile)" in the picker does not clear a stored
assignment (the certificate operation reloads it). Reliable
manual recovery (no database edits): **delete the stale profile**
in SideStore → Settings → Advanced → Provisioning Profiles
(`deleteProfile` also clears assignments pointing to it), back up
LC data, reinstall LC from the SideStore source, then verify with
`--check` + a device metadata dump. After that one-time clear,
ordinary refreshes/installs always fetch fresh profiles, so a
future missed renewal does not reintroduce the stale loop —
unless a custom profile is assigned again. This helper cannot
inspect or clear the on-device assignment (no host access to
SideStore's database); layer 3 therefore always reports UNKNOWN
here and must be confirmed in the SideStore UI.

## One-command idempotent setup (bare command)

The helper's default (no-flag) mode is now the automatic setup
workflow: discover → resolve exact Portal App ID → ds2 capability
list → create HEALTHKIT **only if absent** (single POST via the
proven payload, then a verification GET; already-enabled skips
creation entirely) → fresh profile download to a unique
timestamped `/tmp/opencode/livecontainer-healthkit-<UTC>.mobileprovision`
(overwrite protection retained) → per-check validation and the
four-layer verdict. `--check` remains explicitly read-only,
`--dry-run` lists capabilities and reports whether creation would
be necessary (no profile fetch, no writes), and `--discover`
stays unauthenticated. 39 mocked tests cover already-enabled
skip, missing→create-once→verify, POST failure, unverified
creation, duplicate/wrong-team/discovery-conflict aborts with
zero mutations, dry-run purity, and bare-command routing to
setup. Capability/profile success still does not imply SideStore
selected the profile or that the installed binary was re-signed
with it — layers 3/4 remain as reported by the tool.

### Live `--check` result (2026-12-14 16:25, user-run)

Strong-tier discovery on the connected iPhone
(`com.kdt.livecontainer.FW3Q33UC49`, v3.8.14), Portal App ID
resolved dynamically (`HDCBSXJV7T`), capability list HTTP 200
with HEALTHKIT enabled (id-suffix, full attributes), fresh
profile `c4d5e329-c5e4-415a-b9c7-83f28f80344f` (saved as
`livecontainer-healthkit-20261214T162537Z.mobileprovision`)
validated check-by-check — **all PASS** (team, application-
identifier, expiry 2026-12-21, healthkit trio, device
authorized, three currently-valid certs incl. PJG2 serial
`29961BB9…41D07`). Independently re-parsed from the saved DER
on this host: identical contents. **Layer 4 flipped to PRESENT**
(device-reported metadata entitlements now contain the HealthKit
keys) — versus ABSENT in the post-refresh audit — i.e. the
installed LC was re-signed with a HealthKit-bearing profile in
between (consistent with the clear-assignment + reinstall
recovery). Which exact profile UUID is embedded remains UNKNOWN
(bundle extraction still unavailable on iOS 27); entitlement
equivalence is established, UUID identity is not. LiveProcess's
own signature remains uninspected (inference only). Final
acceptance is now empirical: OkOkScale guest → enable Apple
Health → real weigh-in → sample in Health app (expected source:
LiveContainer) → trash-delete removes it → Recuerdos unaffected.

*Corroboration (same day, agent-run fresh dump):* with the phone
reconnected, a new `ideviceinstaller -l -o xml` dump independently
shows the installed LC (3.8.14, `main/f7965ef`, new bundle path
after the recovery reinstall) with `com.apple.developer.healthkit
= true`, `.access = ["health-records"]`, and
`.background-delivery = true` in its device-reported signature
entitlements, plus the host `NSHealthUpdateUsageDescription`.
Layer 4 PRESENT is therefore no longer solely user-run evidence.
LiveProcess direct inspection remains unavailable (inference
only); the guest weigh-in below is the deciding test.

## BariStore deployment switch (2026-12-26)

Installation chain is now **iLoader → BariStore (on-device) →
apps**, no SideStore. Current installed apps (device XML dump,
`ideviceinstaller`, read-only):

| Bundle ID | Version | HealthKit in device-reported signature |
|---|---|---|
| `com.kdt.livecontainer.FW3Q33UC49` | 3.8.16 (`main/8db9124`) | **PRESENT** (`healthkit=true`, `access=["health-records"]`, `background-delivery=true`) |
| `XTL-FW3Q33UC49.com.juanr.okokscale.FW3Q33UC49` | 1.0.0 | **ABSENT** (increased-memory present) |
| `com.google.ios.youtube.FW3Q33UC49` | 21.47.6 | ABSENT |
| `com.google.ios.youtube` (App Store) | 21.51.1 | Apple-signed, untouched |

BariStore source (`barismd/BariStore` **1.6.9**, `2fd0900`, cloned
read-only): still **no HealthKit capability code** — only
`INCREASED_MEMORY_LIMIT` via ds2 PATCH. Its signer copies profile
entitlements verbatim (`install.py` / `sign/codesign.py`), reuses
existing App IDs by exact identifier, and creates a new App ID with
`original.TEAM` when needed. Note the installed OkOkScale bundle
`XTL-FW3Q33UC49.com.juanr.okokscale.FW3Q33UC49`: BariStore took
the xtool-named IPA and appended `.FW3Q33UC49`, so the exact
Portal App ID for the BariStore install is
`XTL-FW3Q33UC49.com.juanr.okokscale.FW3Q33UC49` — **distinct**
from xtool's `XTL-FW3Q33UC49.com.juanr.okokscale` (which already
has HEALTHKIT). Hence enabling HEALTHKIT on the BariStore-created
App ID is required for the installed OkOkScale; LiveContainer's
App ID (`com.kdt.livecontainer.FW3Q33UC49`) already has it.

The helper was generalized with `--target {livecontainer,okokscale}`
(default livecontainer) using dynamic identity tiers from device
metadata (no hardcoded App ID record ids), keeping all ambiguity,
conflict, team and overwrite guards. 40 mocked tests pass; live
`--discover` confirmed both targets on the connected iPhone. Next
user-run step: `enable-livecontainer-healthkit.py --target okokscale`
to idempotently enable HEALTHKIT on OkOkScale's exact App ID and
verify a fresh profile; then reinstall/refresh OkOkScale in
BariStore so the fresh profile's entitlements reach the installed
executable. BariStore refresh is profile-only when signed with its
retained cert; a full install re-signs from the cached IPA —
confirm the installed signature via `ideviceinstaller -l -o xml`
afterwards. Note: `~/Documents/.baristore` on this Linux host is
only the helper's anisette state; BariStore's actual on-device
database/profile assignments live in its a-Shell container and
are not accessible from here (no host-side control of BariStore's
profile selection).

### BariStore `test` branch (1.7.0-alpha.2, `c0c0dcd`) sign-in fix

A live `--target okokscale` run against 1.6.9 failed in SRP with
`-20970 Your account information was entered incorrectly` before
any portal call. Upstream `test` branch fixes exactly this: since
2026-12-25 Apple answers password exchanges that name no app with
`-20970` (issues 118/121; SideInstaller 2.7.1). 1.7.0-alpha.2 adds
`APP = {"X-Apple-I-Client-Bundle-Id":
"io.github.barismd.baristore", "X-Apple-Client-App-Name":
"BariStore"}` to the SRP `init` and `complete` POSTs, reclassifies
`-20970` as `UnknownAccount` (not `WrongPassword`), and retries
`-29004` MISMATCH identities up to 20 times/server. `gsa.login`
stays 4-arg and `Portal(gs, account)` unchanged, so our helper is
compatible as-is via `BARISTORE_SRC` (checked out at
`/tmp/opencode/baristore-test`; `--discover` smoke-tested). No
credentials were entered during this inspection and no portal
mutation occurred.

### OkOkScale HEALTHKIT enablement (2026-12-26, user-run)

With `BARISTORE_SRC=/tmp/opencode/baristore-test` (1.7.0-alpha.2),
sign-in succeeded after ~6 identity attempts + 2FA. Dynamic
discovery resolved the installed OkOkScale
`XTL-FW3Q33UC49.com.juanr.okokscale.FW3Q33UC49` (BariStore
installed) and the exact Portal App ID record **Y2ACV2DJ77**
(dynamically — not hardcoded). Capability list showed only
`INCREASED_MEMORY_LIMIT`; automatic setup issued exactly one POST
creating `Y2ACV2DJ77_HEALTHKIT` (HTTP 201), re-listed to confirm
HEALTHKIT enabled, then downloaded and validated a fresh profile
`c677520f-c99b-47f1-90cb-042bdd55b38d` (independently re-parsed
from DER: healthkit trio + increased-memory-limit + team/app-id,
expires 2027-01-02, all three team certs incl. PJG2). **Layers 1
and 2 PASS for OkOkScale**; layer 4 still ABSENT on the current
installed executable — the crash-fixed unsigned IPA
(`/tmp/opencode/OkOkScale-for-BariStore.ipa`, built via
`xtool dev build --ipa` with Info.plist bundle id aligned to the
installed one) now needs installing in BariStore so its signer
embeds the fresh HealthKit profile. LiveContainer's App ID
(`HDCBSXJV7T`) remains HealthKit-enabled and installed signature
PRESENT.

### ds2 probe result (user-run `--show-profile`, 2026-12-14)

Success on transport: capability list returned **HTTP 200** via
the xtool ds2 shape. Only capability present:
`HDCBSXJV7T_APP_GROUPS` (web-session id-suffix shape, parsed
correctly). **HEALTHKIT absent** — confirmed at capability level.
The read-only profile download then succeeded and was
independently re-parsed from the saved DER (SHA-256
`745e6da1…b91`, CMS signer chain Apple Provisioning Profile
Signing): profile `1a487e71-e72f-43cb-9640-e71c0827b1b5`, created
2026-12-14 15:09:35, Team `FW3Q33UC49`, App ID name
"LiveContainer", entitlements = app-groups (SideStore + AltStore
groups with team suffixes), application-identifier, keychain
`FW3Q33UC49.*`, get-task-allow, team — **no HealthKit keys**
(profile-side absence now proven by fetch, matching the earlier
signature-side device dump). The profile authorizes **all three**
team certificates (SHA-1 `b798bcc1…`, `736b5226…`, and `057ff426…`
= WW6R35H734): free-team profiles list every team cert, so the
profile alone cannot identify LC's signer — corroboration remains
SideStore `ALTCertificateID` (PJG2K86BF2) + serial visible in
SideStore's certificate UI. Portal cert inventory from the same
run: WW6R35H734 "Apple Development…", FKCZYY5UQV machine name
"BariStore", PJG2K86BF2 machine name "iloader" — three coexisting
identities, none revoked. **Gate passed:** transport proven,
absence proven, asserts intact. Next: user-run `--enable`
(single POST create + fresh-profile verification in-script).
