# openScale — agent rules & Apple Health / HealthKit recovery runbook

## Project shape
- Android openScale is the main app; `ios/OkOkScale/` is a small Swift 6 / SwiftUI app built on Linux with xtool 2.0.0-beta.2 + Swift 6.4.3 (`PATH=$HOME/opt/swift-6.4.3/usr/bin:$PATH`).
- `OkOkCore` is pure Foundation (Linux-testable); HealthKit lives only in `Sources/OkOkScale/AppleHealthService.swift` behind `#if canImport(HealthKit)`.
- Recuerdos (`HealthCapture`/`HealthPayload`/`HealthSync`/`HealthOutbox`) is the **application-server** integration — never confuse it with Apple HealthKit.
- Free Apple Personal Team `FW3Q33UC49`; no paid membership. Current installer chain: **iLoader → BariStore (on-device) → LiveContainer / OkOkScale / YouTube**. SideStore paths in older docs are historical.

## Four separate states — never conflate them
1. Portal App ID has HEALTHKIT capability enabled (ds2 capability list).
2. Fresh provisioning profile contains `com.apple.developer.healthkit=true`, `.access=["health-records"]`, `.background-delivery=true` (independent CMS/DER parse).
3. The installer (BariStore) actually selected that profile.
4. The installed host/guest executable signature contains those entitlements (`ideviceinstaller -l -o xml` device-reported metadata; iOS 27 returns `UnknownCommand` for `--archive`, so direct Mach-O/profile extraction is unavailable).

A PASS on 1+2 does **not** prove 3 or 4. Only a real weigh-in visible in Apple Health proves the full chain.

## Post-mortem (2026-12-14 → 2026-12-26)
- **Portal transport:** raw ds2 GET → `403/3050 Please select a team`; Fastlane `services-account` proxy → `403/4100 membership not eligible`; inherited `Accept: text/x-xml-plist` → `406`. Fix: xtool's proven ds2 shape (`https://developerservices2.apple.com/services/`, POST + `X-HTTP-Method-Override: GET`, `teamId` **inside** `urlEncodedQueryParams`, `Accept`/`Content-Type: application/vnd.api+json`, `attributes.teamId` on POST). `HEALTHKIT` capability id verified in xtool/Fastlane/SideSign.
- **Apple sign-in:** BariStore 1.6.9 → `-20970` because SRP password exchange omitted app headers. BariStore `test` branch **1.7.0-alpha.2** adds `APP` headers (`X-Apple-I-Client-Bundle-Id`, `X-Apple-Client-App-Name`) and retries `-29004` MISMATCH anisette identities (up to 40 attempts, ~3 s each — "This can take a few minutes" is normal). Use that client as `BARISTORE_SRC`; keep `gsa.login` 4-arg compatibility.
- **BariStore entitlement behavior:** no HealthKit capability code; signer copies profile entitlements verbatim. App IDs use `original.TEAM`; BariStore appended `.FW3Q33UC49` to xtool's `XTL-FW3Q33UC49.com.juanr.okokscale`, creating a **different** App ID (`XTL-FW3Q33UC49.com.juanr.okokscale.FW3Q33UC49`, portal record `Y2ACV2DJ77`) from xtool's original. Always enable HEALTHKIT on the exact App ID resolved from the installed bundle.
- **SideStore stale-profile loop (historical):** assigned profile was loaded as override with no expiry check; refresh was profile-only (no resign), so stale profiles survived. Recovery: delete stale profile in the installer UI, then reinstall (upgrades preserve data).
- **Guest crash:** requesting `read: types` for delete threw `NSHealthShareUsageDescription must be set…`. Fixed by restoring `read: []` (delete uses `deleteObjects(of:predicate:)` + external-UUID metadata, no read permission) and adding `NSHealthShareUsageDescription` to `Info.plist`. Do not reintroduce read authorization.

## Repeatable recovery procedure (if HealthKit breaks again)
1. Inspect installed facts (read-only): `ideviceinstaller -l -o xml`; check `CFBundleIdentifier`, `Entitlements`, `ALTBundleIdentifier`, `SignerIdentity`, `NSHealthUpdateUsageDescription`.
2. Discovery (no login): `python3 ios/OkOkScale/Scripts/enable-livecontainer-healthkit.py --discover --target okokscale` (or `livecontainer`); `--ipa PATH` / `--bundle-id ID` when device unavailable.
3. Ensure a current BariStore client (the helper defaults to `/tmp/opencode/baristore-src`, which is ephemeral — recreate it on a fresh machine):
   `git clone --depth 1 --branch test https://github.com/barismd/BariStore /tmp/opencode/baristore-test`
   (1.7.0-alpha.2 / `c0c0dcd` is the verified sign-in fix; main 1.6.9 fails `-20970`). Then read-only portal/profile check:
   `BARISTORE_SRC=/tmp/opencode/baristore-test python3 ios/OkOkScale/Scripts/enable-livecontainer-healthkit.py --check --target okokscale`. Use `--dry-run` to see if capability creation is needed.
4. Idempotent setup (bare command = automatic): same invocation **without** `--check`/`--dry-run` — discovers, resolves exact Portal App ID, POSTs HEALTHKIT only if absent, re-lists to verify, downloads a fresh timestamped profile (`--out-profile`, `--overwrite` required to replace), validates all checks. **Division of labour:** the agent runs discovery/checks/builds/verification and diagnoses errors; the owner must type Apple ID password/2FA at the prompt and perform on-iPhone BariStore UI actions (delete stale profile, reinstall/upgrade IPA) — never ask the agent to handle credentials or device UI. If a new Apple error code or portal API shape appears, stop and investigate from source before mutating anything.
5. If installer signed with a stale profile: delete the assigned/cached profile in BariStore on device, then reinstall/upgrade the IPA (data preserved) so the fresh HEALTHKIT profile is embedded.
6. Verify step 4 of the matrix with a fresh `ideviceinstaller -l -o xml` dump, then test an actual weigh-in in Apple Health (check sample date, weight, no duplicates on repeated final frames, Recuerdos unaffected).

## Build & test commands
- `export PATH="$HOME/opt/swift-6.4.3/usr/bin:$PATH"`
- `swift test` (in `ios/OkOkScale/`); `ios/OkOkScale/Scripts/health-sync-e2e.sh` for the Recuerdos E2E suite.
- Helper tests: `python3 -m unittest discover -s ios/OkOkScale/Scripts -p 'test_enable_livecontainer_healthkit.py'`.
- Darwin SDK may be absent on rebuilt hosts: `~/opt/xtool-2.0.0-beta.2.AppImage sdk install /path/to/Xcode_27.3.xip`.
- For BariStore, an **unsigned** IPA is sufficient (BariStore re-signs from its profile): `xtool dev build --ipa`; align `Info.plist` `CFBundleIdentifier` with the installed bundle id before installing so BariStore reuses the existing App ID/data. `xtool dev build --sign --ipa` additionally requires working xtool anisette and must run with stdin closed so any certificate-revocation prompt aborts.
- `python3 ios/OkOkScale/Scripts/verify-ipa-healthkit.py <ipa>` checks an xtool-signed IPA's profile + code signature.

## Safety constraints
- Never create, revoke, import, or overwrite development certificates; never accept a revocation prompt without identifying the exact certificate and affected installs.
- Never create/delete replacement App IDs or change unrelated capabilities/teams; only HEALTHKIT on the exact resolved LiveContainer/OkOkScale App ID.
- Never edit SideStore/BariStore internal databases or profile assignments from the host; use their UI.
- Keep secrets/passwords/2FA codes/tokens/.p12/.mobileprovision private material out of Git and rules files; `[REDACTED]` placeholders only.
- Preserve pre-existing untracked files (e.g. `xtool-x86_64.appimage`) and unrelated worktree changes; no destructive Git operations or force-push.

Detailed evidence history: `ios/OkOkScale/docs/apple-health-recon.md` and `ios/OkOkScale/docs/livecontainer-healthkit-recon.md`.
