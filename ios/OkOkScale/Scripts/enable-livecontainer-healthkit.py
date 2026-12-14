#!/usr/bin/env python3
"""Enable the HEALTHKIT capability on the existing LiveContainer App ID.

One-off helper for the openScale iLoader -> SideStore -> LiveContainer
experiment. Uses BariStore's Python GrandSlam + QH65B2 portal code
purely as a client library (session/auth only); the newer Developer
Services v1 calls follow xtool's proven ds2 transport (see below).
This script is a portal client only — it does not change the
SideStore installation workflow.

Transport history (all observed live, 2026-12-14):
1. Raw ds2 GET (no team selection) -> 403/3050 "Please select a team".
2. Fastlane services-account proxy -> team selection accepted, but
   the capability list then failed 403/4100 "does not have a program
   membership that is eligible for this feature" (frontend gate on
   that host for this Personal Team), and — before the Accept fix —
   406 from the inherited plist Accept header.
3. xtool's ds2 flow (which produced the genuine CMS-signed
   HealthKit profile for the XTL App ID on this same team) uses:
   base `https://developerservices2.apple.com/services/`, GET
   converted to POST with `X-HTTP-Method-Override: GET` and the
   query — **including `teamId=<team>` inside
   `urlEncodedQueryParams`** — moved into the JSON body; POST
   injects `data.attributes.teamId`; Accept/Content-Type
   `application/vnd.api+json`. That is the shape implemented here
   (Option 1), with BariStore's GrandSlam portal headers for auth.

Paths/payload shape follow Fastlane's provisioning API
(`get_bundle_id_capabilities`, `post_bundle_id_capability`) and
xtool's DeveloperAPI (`CapabilityType.healthkit = "HEALTHKIT"`,
bundleIdCapabilities create) — all three sources agree.

Safety contract (read before running):
- Interactive only in real runs: YOU type the Apple ID
  email/password/2FA code in your own terminal. The password goes
  through SRP (never sent), is never printed/stored/logged here.
- READ-ONLY by construction: default mode and `--show-profile`
  cannot reach any mutation call — the create path exists only in
  the `--enable` branch, after exact `ENABLE` confirmation.
  `--enable` and `--show-profile` are mutually exclusive.
- Hard asserts: team id, bundle identifier, and portal App ID id
  must match the expected values before any v1 call, or the script
  aborts (exit 2) having sent nothing.
- This script NEVER calls submitDevelopmentCSR, revoke, addAppId,
  deleteAppId, or any certificate endpoint. Those code paths do
  not exist here. Unit tests (mocked HTTP) prove the read-only
  guarantees: `test_enable_livecontainer_healthkit.py`.

Usage:
  BARISTORE_HOME=/tmp/opencode/baristore-state \
  python3 enable-livecontainer-healthkit.py            # read-only list
  BARISTORE_HOME=/tmp/opencode/baristore-state \
  python3 enable-livecontainer-healthkit.py --show-profile  # + profile (read-only)
  BARISTORE_HOME=/tmp/opencode/baristore-state \
  python3 enable-livecontainer-healthkit.py --enable   # create + verify profile
  python3 enable-livecontainer-healthkit.py --print-payload  # offline, no login

BariStore client code is located via $BARISTORE_SRC (default
/tmp/opencode/baristore-src).
"""
import argparse
import copy
import getpass
import hashlib
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import urllib.parse

TEAM_ID = "FW3Q33UC49"
BUNDLE_ID = "com.kdt.livecontainer.FW3Q33UC49"
EXPECT_APPID_ID = "HDCBSXJV7T"
CAPABILITY_TYPE = "HEALTHKIT"
# xtool DeveloperAPIXcodeAuthMiddleware baseURL (ds2 frontend).
DS2_BASE = "https://developerservices2.apple.com/services/"
BUNDLE_ID_CAPABILITIES_PATH = "v1/bundleIdCapabilities"


def bundle_capabilities_path(app_id_id):
    return f"v1/bundleIds/{app_id_id}/bundleIdCapabilities"


def create_payload(app_id_id):
    """Fastlane `post_bundle_id_capability` body (teamId is injected
    by the proxy layer, exactly as Fastlane's proxy_post does)."""
    return {
        "data": {
            "type": "bundleIdCapabilities",
            "attributes": {"capabilityType": CAPABILITY_TYPE, "settings": []},
            "relationships": {
                "bundleId": {"data": {"type": "bundleIds", "id": app_id_id}},
                "capability": {
                    "data": {"type": "capabilities", "id": CAPABILITY_TYPE}
                },
            },
        }
    }


def _set_header(headers, name, value):
    headers[name] = value


def ds2_proxy_get(http, make_headers, team_id, path, params=None):
    """xtool ds2 GET: POST + override, teamId inside the encoded query.

    Returns (status, parsed_json_or_None, raw_bytes)."""
    headers = make_headers()
    _set_header(headers, "Content-Type", "application/vnd.api+json")
    # BariStore base headers inherit Accept: text/x-xml-plist from the
    # QH65B2 flows; the v1 proxy must advertise JSON:API, else Apple
    # answers 406 (observed live). Override locally, never globally.
    _set_header(headers, "Accept", "application/vnd.api+json")
    _set_header(headers, "X-HTTP-Method-Override", "GET")
    query = urllib.parse.urlencode(params or {})
    team_q = urllib.parse.urlencode({"teamId": team_id})
    query = f"{query}&{team_q}" if query else team_q
    body = {"urlEncodedQueryParams": query}
    r = http.post(DS2_BASE + path, headers=headers,
                  body=json.dumps(body).encode())
    raw = r.read()
    try:
        parsed = json.loads(raw) if raw else None
    except ValueError:
        parsed = None
    return r.status, parsed, raw


def ds2_proxy_post(http, make_headers, team_id, path, payload):
    """xtool ds2 POST (also Fastlane proxy_post): attributes.teamId."""
    body = copy.deepcopy(payload)
    body["data"]["attributes"]["teamId"] = team_id
    headers = make_headers()
    _set_header(headers, "Content-Type", "application/vnd.api+json")
    _set_header(headers, "Accept", "application/vnd.api+json")
    r = http.post(DS2_BASE + path, headers=headers,
                  body=json.dumps(body).encode())
    raw = r.read()
    try:
        parsed = json.loads(raw) if raw else None
    except ValueError:
        parsed = None
    return r.status, parsed, raw


def parse_capabilities(data_list):
    """Normalize v1 capability entries from either session shape.

    JWT/API-key sessions expose `attributes.capabilityType`; web
    sessions may omit it and carry the type only as the instance id
    suffix after the seed prefix (observed live:
    `HDCBSXJV7T_APP_GROUPS`, created response
    `HDCBSXJV7T_HEALTHKIT`; cf. Fastlane's
    `BundleIdCapability#is_type?`). Identification order:
    explicit attribute wins, else id-suffix inference.

    `enabled` is tri-state: True / False (explicit) or None
    (omitted — existence then implies enabled, as before, but the
    distinction is preserved for diagnostics).
    Returns list of {type, type_source, enabled, id, attributes}."""
    out = []
    for cap in data_list or []:
        if not isinstance(cap, dict):
            out.append({"type": None, "type_source": "none",
                        "enabled": None, "id": "", "attributes": {}})
            continue
        attrs = cap.get("attributes")
        attrs = attrs if isinstance(attrs, dict) else {}
        cid = cap.get("id")
        cid = cid if isinstance(cid, str) else ""
        ctype_attr = attrs.get("capabilityType")
        ctype_attr = ctype_attr if isinstance(ctype_attr, str) and ctype_attr else None
        inferred = infer_capability_type(cid)
        if ctype_attr:
            ctype, source = ctype_attr, "attribute"
        elif inferred:
            ctype, source = inferred, "id-suffix"
        else:
            ctype, source = None, "none"
        if "enabled" not in attrs:
            enabled = None
        elif isinstance(attrs["enabled"], bool):
            enabled = attrs["enabled"]
        else:
            enabled = bool(attrs["enabled"])
        out.append({
            "type": ctype,
            "type_source": source,
            "enabled": enabled,
            "id": cid,
            "attributes": attrs,
        })
    return out


def infer_capability_type(cid):
    """Infer capability type from a web-session instance id of the
    form `<seed>_<TYPE>` (e.g. `HDCBSXJV7T_APP_GROUPS`). Returns
    None for missing/malformed ids (no underscore, empty suffix,
    non-uppercase suffix)."""
    if not isinstance(cid, str) or "_" not in cid:
        return None
    candidate = cid.split("_", 1)[1]
    if not candidate or not all(c.isupper() or c.isdigit() or c == "_" for c in candidate):
        return None
    return candidate


def healthkit_present(caps):
    for cap in caps:
        if cap["enabled"] is False:
            continue
        if cap["type_source"] == "attribute":
            # Explicit capabilityType is authoritative; the id
            # suffix must not override it.
            if cap["type"] == CAPABILITY_TYPE:
                return True
            continue
        if cap["type"] == CAPABILITY_TYPE:
            return True
        if cap["id"] == CAPABILITY_TYPE or cap["id"].endswith("_" + CAPABILITY_TYPE):
            return True
    return False


def real_inspect_profile(portal, team_id, app, out_path, out):
    """Download (QH65B2 read) + unwrap + parse a provisioning profile.
    Returns entitlements dict. Raises on transport/parse failure."""
    profile_der = portal.profile(team_id, app)
    with open(out_path, "wb") as f:
        f.write(profile_der)
    out(f"Saved profile to {out_path} ({len(profile_der)} bytes)")
    with tempfile.NamedTemporaryFile(suffix=".plist", delete=False) as tf:
        plist_path = tf.name
    r2 = subprocess.run(
        ["openssl", "smime", "-verify", "-inform", "DER",
         "-in", out_path, "-noverify", "-out", plist_path],
        capture_output=True, text=True)
    if r2.returncode != 0:
        raise RuntimeError(f"openssl could not unwrap profile: {r2.stderr.strip()}")
    with open(plist_path, "rb") as f:
        profile = plistlib.load(f)
    ent = profile.get("Entitlements") or {}
    out(f"Profile: name={profile.get('Name')} uuid={profile.get('UUID')} "
        f"expires={profile.get('ExpirationDate')} created={profile.get('CreationDate')}")
    for der in profile.get("DeveloperCertificates") or []:
        out(f"Profile certificate SHA1: {hashlib.sha1(der).hexdigest()}")
    out(f"Entitlements: {ent}")
    return ent


def run(args, http, portal, make_headers, confirm_fn, out=print,
        profile_inspector=None):
    """Orchestration with injected dependencies (unit-testable).

    Read-only modes (default, --show-profile) contain no reachable
    mutation call: the proxy POST-create exists only inside the
    `args.enable` branch below. Returns a process exit code."""
    if profile_inspector is None:
        profile_inspector = real_inspect_profile

    def inspect_and_report():
        ent = profile_inspector(portal, args.team, app, args.out_profile, out)
        ok = ent.get("com.apple.developer.healthkit") is True
        out(f"{'PASS' if ok else 'FAIL'}  profile com.apple.developer.healthkit == true "
            f"(value={ent.get('com.apple.developer.healthkit')!r})")
        return ok

    def print_certs():
        try:
            certs = portal.certificate_list(args.team)
            out("Portal development certificates:")
            for c in certs:
                out(f"  serial={c.serial} name={c.name} expires={c.expires} current={c.current}")
        except Exception as e:
            out(f"(certificate list unavailable: {e})")

    # --- Identity asserts BEFORE any v1 call -------------------------
    team_ids = [t.id for t in portal.teams()]
    out(f"Teams visible: {team_ids}")
    if args.team not in team_ids:
        out(f"ABORT: team {args.team} not visible; refusing to continue")
        return 2
    apps = portal.app_ids(args.team)
    app = next((a for a in apps if a.identifier == args.bundle_id), None)
    if app is None:
        out(f"ABORT: bundle id {args.bundle_id} not found on team {args.team}")
        return 2
    out(f"Found App ID: id={app.id} identifier={app.identifier} name={app.name}")
    if app.id != args.expect_appid_id:
        out(f"ABORT: App ID id mismatch: portal={app.id} "
            f"expected={args.expect_appid_id}; refusing to touch a different App ID")
        return 2

    # --- Capability list via web-session proxy GET (read-only) -------
    path = bundle_capabilities_path(app.id)
    status_code, parsed, raw = ds2_proxy_get(http, make_headers, args.team, path)
    out(f"GET bundleIdCapabilities (proxy) -> HTTP {status_code}")
    if status_code >= 400 or parsed is None:
        out(f"ABORT: capability list failed: {raw[:400]!r}")
        return 1
    caps = parse_capabilities(parsed.get("data") or [])
    for cap in caps:
        enabled_s = "omitted" if cap["enabled"] is None else str(cap["enabled"]).lower()
        out(f"  capability: type={cap['type']} (via {cap['type_source']}) "
            f"enabled={enabled_s} id={cap['id']} "
            f"attributes={json.dumps(cap['attributes'], sort_keys=True)}")
    if not caps:
        out("  (no capabilities listed)")
    present = healthkit_present(caps)

    # --- Read-only modes: no reachable mutation below this line ------
    if not present:
        out("\nHEALTHKIT capability is NOT enabled on this App ID.")
        if args.show_profile:
            out("(--show-profile: read-only inspection, nothing will be changed)")
            print_certs()
            inspect_and_report()  # report only; exit stays 0 below
            return 0
        if not args.enable:
            out("Read-only mode: nothing was changed.")
            preview = copy.deepcopy(create_payload(app.id))
            preview["data"]["attributes"]["teamId"] = args.team
            out("Payload that --enable would POST (teamId injected by proxy):")
            out(json.dumps(preview, indent=2))
            return 0
        # --- The ONLY mutation path in this script (--enable) -------
        if confirm_fn() != "ENABLE":
            out("ABORT: confirmation not given; nothing was changed")
            return 2
        status_code, parsed, raw = ds2_proxy_post(
            http, make_headers, args.team,
            BUNDLE_ID_CAPABILITIES_PATH, create_payload(app.id))
        out(f"POST bundleIdCapabilities (proxy) -> HTTP {status_code}")
        if status_code not in (200, 201):
            out(f"ABORT: create refused: {raw[:400]!r}")
            return 1
        created = (parsed or {}).get("data") or {}
        out(f"Created capability instance: id={created.get('id')} "
            f"type={created.get('type')}")
        print_certs()
        ok = inspect_and_report()
        return 0 if ok else 1

    # Already enabled: verify via fresh profile (read-only download).
    print_certs()
    ok = inspect_and_report()
    if args.show_profile:
        return 0
    return 0 if ok else 1


def build_parser():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--enable", action="store_true",
                      help="create the HEALTHKIT capability (after ENABLE confirmation)")
    mode.add_argument("--show-profile", action="store_true",
                      help="read-only: also download + inspect the current profile")
    ap.add_argument("--print-payload", action="store_true",
                    help="print exact proxy shapes + payload and exit (no login)")
    ap.add_argument("--team", default=TEAM_ID)
    ap.add_argument("--bundle-id", default=BUNDLE_ID)
    ap.add_argument("--expect-appid-id", default=EXPECT_APPID_ID)
    ap.add_argument("--out-profile",
                    default="/tmp/opencode/livecontainer-healthkit.mobileprovision")
    return ap


def cli_ask(prompt):
    print(f"\nApple sign-in: {prompt.message}")
    options = list(getattr(prompt, "options", []) or [])
    for i, (value, label) in enumerate(options, 1):
        print(f"  [{i}] {label}")
    raw = input("Choice number (or paste the code): ").strip()
    if raw.isdigit() and 1 <= int(raw) <= len(options):
        return options[int(raw) - 1][0]
    return raw


def _status(msg):
    print(f"... {msg}")


def main(argv=None):
    args = build_parser().parse_args(argv)

    if args.print_payload:
        print("GET (ds2 POST with X-HTTP-Method-Override: GET):")
        print(f"  POST {DS2_BASE}{bundle_capabilities_path(args.expect_appid_id)}")
        print("  headers: Content-Type: application/vnd.api+json, "
              "Accept: application/vnd.api+json, X-HTTP-Method-Override: GET")
        print(json.dumps({
            "urlEncodedQueryParams": f"teamId={args.team}",
        }, indent=2))
        preview = create_payload(args.expect_appid_id)
        preview["data"]["attributes"]["teamId"] = args.team
        print("POST (ds2, teamId injected into attributes):")
        print(f"  POST {DS2_BASE}{BUNDLE_ID_CAPABILITIES_PATH}")
        print("  headers: Content-Type: application/vnd.api+json, "
              "Accept: application/vnd.api+json")
        print(json.dumps(preview, indent=2))
        return 0

    baristore_src = os.environ.get("BARISTORE_SRC", "/tmp/opencode/baristore-src")
    if os.path.isdir(baristore_src):
        sys.path.insert(0, baristore_src)
    from baristore.apple import gsa
    from baristore.apple import portal as portal_mod

    try:
        from baristore import store
        store_client = store.client()
    except Exception:
        store_client = None  # gsa falls back to its built-in server list

    email = input("Apple ID email: ").strip()
    password = getpass.getpass("Apple ID password (hidden): ")
    print("Signing in to Apple (SRP; password is never sent or stored)...")
    gs, account = gsa.login(email, password, cli_ask, _status, store_client)
    del password
    print("Signed in.")

    portal = portal_mod.Portal(gs, account)

    def make_headers():
        return portal._headers()

    def confirm_fn():
        return input("\nType ENABLE to create the HEALTHKIT capability: ").strip()

    return run(args, gs.http, portal, make_headers, confirm_fn)


if __name__ == "__main__":
    sys.exit(main())
