#!/usr/bin/env python3
"""Discover LiveContainer on a connected iPhone and verify its
Apple Developer Portal provisioning profile (HealthKit).

One-command idempotent setup: the bare command discovers the
installed LiveContainer (no hardcoded bundle/App ID record
constants), resolves the exact Portal App ID, lists capabilities
(ds2 proxy GET, xtool shape), creates HEALTHKIT **only if absent**
(single POST, then re-listed for verification — never issued when
already enabled), downloads a fresh team profile and validates it
check by check. `--check`/`--dry-run` are strictly read-only and
`--discover` needs no Apple login; no certificate/App-ID endpoints
exist in this file. Authentication reuses BariStore's GrandSlam
client library for the portal session only (interactive, SRP —
password never sent, stored, or logged).

Four states are reported separately and never conflated:
  1. Portal capability enabled?      (ds2 capability list)
  2. Downloaded profile entitlements? (independent CMS/DER parse)
  3. SideStore profile selection?     (UNKNOWN from this host —
     assigned-profile state lives on-device; see recon doc)
  4. Installed executable signature?  (device-reported metadata
     entitlements when a device is used; NOT a direct Mach-O parse)

CLI:
  (none)                   automatic setup: discover + create HEALTHKIT
                           if missing + verify profile (normal use)
  --discover               device/IPA discovery only (no Apple login)
  --check                  discover + portal resolve + verify profile (read-only)
  --dry-run                discover + capability list; report whether
                           creation would be necessary (no writes)
  --udid UDID              select device explicitly
  --ipa PATH               fallback identity from an IPA's Info.plist
  --bundle-id ID           fallback signed bundle identifier
  --team TEAMID            Apple Developer team (default FW3Q33UC49)
  --out-profile PATH       where to save the fetched profile
                           (default: unique timestamped /tmp file)
  --overwrite              permit replacing an existing --out-profile file
  --expect-appid-id ID     optional assertion on the resolved record id
  --signing-serial SERIAL  optional repeated assertion: profile must
                           authorize this certificate serial

Exit codes: 0 = all required checks pass, 1 = a required check
failed/unknown, 2 = discovery/usage/identity abort.

BariStore client code is located via $BARISTORE_SRC (default
/tmp/opencode/baristore-src); device discovery uses the locally
installed `idevice_id` / `ideviceinstaller` (XML plist output).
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
import zipfile
from datetime import datetime, timezone

CANONICAL_ALT_ID = "com.kdt.livecontainer"
DEFAULT_TEAM = "FW3Q33UC49"
CAPABILITY_TYPE = "HEALTHKIT"
DS2_BASE = "https://developerservices2.apple.com/services/"
BUNDLE_ID_CAPABILITIES_PATH = "v1/bundleIdCapabilities"
DEFAULT_OUT_PROFILE_PREFIX = "/tmp/opencode/livecontainer-healthkit-"


class DiscoveryError(Exception):
    pass


# ---------------------------------------------------------------------
# Device discovery (read-only; ideviceinstaller XML via plistlib)
# ---------------------------------------------------------------------

def _run(cmd):
    r = subprocess.run(cmd, capture_output=True)
    if r.returncode != 0:
        raise DiscoveryError(
            f"{' '.join(cmd)} failed (exit {r.returncode}): "
            f"{r.stderr.decode('utf-8', 'replace').strip()[:300]}")
    return r.stdout


def list_device_udids(runner=_run):
    out = runner(["idevice_id", "-l"])
    return [line.strip() for line in out.decode("utf-8", "replace").splitlines()
            if line.strip()]


def select_udid(udids, explicit=None):
    if explicit:
        if explicit not in udids:
            raise DiscoveryError(
                f"requested UDID {explicit} is not connected (connected: {udids or 'none'})")
        return explicit
    if not udids:
        raise DiscoveryError(
            "no iOS device connected (idevice_id -l returned none); "
            "connect the iPhone or use --ipa/--bundle-id fallback")
    if len(udids) > 1:
        raise DiscoveryError(
            f"multiple devices connected ({udids}); pass --udid to select one")
    return udids[0]


def list_installed_apps(udid, runner=_run):
    out = runner(["ideviceinstaller", "-u", udid, "-l", "-o", "xml"])
    try:
        parsed = plistlib.loads(out)
    except Exception as e:
        raise DiscoveryError(f"could not parse ideviceinstaller XML output: {e}")
    if isinstance(parsed, dict):
        return list(parsed.values())
    if isinstance(parsed, list):
        return [a for a in parsed if isinstance(a, dict)]
    raise DiscoveryError(f"unexpected ideviceinstaller output type: {type(parsed).__name__}")


def metadata_team(app):
    """Best-effort team id from device metadata entitlements."""
    ent = app.get("Entitlements")
    if isinstance(ent, dict):
        team = ent.get("com.apple.developer.team-identifier")
        if isinstance(team, str) and team:
            return team
        appid = ent.get("application-identifier")
        if isinstance(appid, str) and "." in appid:
            return appid.split(".", 1)[0]
    return None


TARGETS = {
    "livecontainer": {
        "label": "LiveContainer",
        "alt_id": "com.kdt.livecontainer",
    },
    "okokscale": {
        "label": "OkOkScale",
        "alt_id": None,
        # Canonical xtool bundle id, possibly with an xtool team prefix
        # and/or a BariStore / SideStore-appended team suffix.
        "bases": ("com.juanr.okokscale", "XTL-FW3Q33UC49.com.juanr.okokscale"),
    },
}


def target_bundle_ids(target, team_id):
    """Known signed/base bundle id shapes for a target (identity
    hints, NOT App ID record ids)."""
    spec = TARGETS[target]
    bases = [spec["alt_id"]] if spec["alt_id"] else list(spec.get("bases", ()))
    out = set()
    for base in bases:
        if not base:
            continue
        out.add(base)
        out.add(f"{base}.{team_id}")
    return out


def find_app(apps, team_id, target="livecontainer"):
    """Classify target-app candidates by strong→weak identity signals.

    Returns dict: {status: one|none|ambiguous, app, tier, evidence[],
    inconsistencies[], signed_ids[]}. Team-mismatched apps (metadata
    team present and != team_id) are excluded and recorded."""
    spec = TARGETS[target]
    label = spec["label"]
    signed_expected = normalize_signed(spec["alt_id"], team_id) if spec["alt_id"] else None
    known = target_bundle_ids(target, team_id)
    tiers = {"strong": [], "medium": [], "weak": []}
    inconsistencies = []
    for app in apps:
        if not isinstance(app, dict):
            continue
        bid = app.get("CFBundleIdentifier") or ""
        alt = app.get("ALTBundleIdentifier") or ""
        mteam = metadata_team(app)
        if spec["alt_id"] and alt and alt != spec["alt_id"]:
            inconsistencies.append(
                f"{bid}: ALTBundleIdentifier={alt} != {spec['alt_id']} (excluded)")
            continue
        matched_base = bid in known
        matched_alt = bool(spec["alt_id"]) and alt == spec["alt_id"]
        if not (matched_base or matched_alt):
            continue
        if mteam is not None and mteam != team_id:
            inconsistencies.append(
                f"{bid}: metadata team {mteam} != selected team {team_id} (excluded)")
            continue
        # Strong: IDEnterprise/ALT identity + expected signed id (LC),
        # or exact team-suffixed known base (BariStore installs).
        is_strong = ((matched_alt and bid == signed_expected)
                     or (matched_base and bid.endswith(f".{team_id}")))
        if is_strong:
            tiers["strong"].append(app)
        elif matched_base or matched_alt:
            tiers["medium"].append(app)
    for tier in ("strong", "medium", "weak"):
        found = tiers[tier]
        if len(found) == 1:
            return {"status": "one", "app": found[0], "tier": tier,
                    "evidence": _evidence(found[0], team_id),
                    "inconsistencies": inconsistencies,
                    "signed_ids": [found[0].get("CFBundleIdentifier")]}
        if len(found) > 1:
            return {"status": "ambiguous", "app": None, "tier": tier,
                    "evidence": [],
                    "inconsistencies": inconsistencies + [
                        f"{len(found)} {label} candidates at tier '{tier}'"],
                    "signed_ids": [a.get("CFBundleIdentifier") for a in found]}
    return {"status": "none", "app": None, "tier": None, "evidence": [],
            "inconsistencies": inconsistencies, "signed_ids": []}


def find_livecontainer(apps, team_id):
    """Backwards-compatible alias for the LiveContainer target."""
    return find_app(apps, team_id, "livecontainer")


def _evidence(app, team_id):
    ev = []
    if app.get("ALTBundleIdentifier"):
        ev.append(f"ALTBundleIdentifier={app['ALTBundleIdentifier']}")
    if app.get("CFBundleIdentifier"):
        ev.append(f"CFBundleIdentifier={app['CFBundleIdentifier']}")
    mteam = metadata_team(app)
    if mteam:
        ev.append(f"metadata team={mteam}")
    names = app.get("CFBundleDisplayName") or app.get("CFBundleName")
    if names:
        ev.append(f"name={names}")
    ver = app.get("CFBundleShortVersionString") or app.get("CFBundleVersion")
    if ver:
        ev.append(f"version={ver}")
    return ev


def normalize_signed(bundle_id, team_id):
    """Mirror the signer convention: append `.{team}` unless the
    identifier already ends with it."""
    if not bundle_id:
        return None
    suffix = f".{team_id}"
    return bundle_id if bundle_id.endswith(suffix) else f"{bundle_id}{suffix}"


def resolve_identity(sources, team_id):
    """sources: {source_name: raw_bundle_id}. Returns the single
    normalized signed bundle id, or raises DiscoveryError."""
    resolved = {}
    for name, raw in sources.items():
        if raw:
            resolved[name] = normalize_signed(raw, team_id)
    distinct = set(resolved.values())
    if not resolved:
        raise DiscoveryError(
            "no LiveContainer identity source (device: none found, "
            "no --ipa, no --bundle-id)")
    if len(distinct) > 1:
        detail = ", ".join(f"{k}={v}" for k, v in sorted(resolved.items()))
        raise DiscoveryError(f"conflicting identity sources: {detail}")
    return next(iter(distinct)), resolved


def ipa_identity(path):
    """Read bundle identity from an IPA's Payload/*.app/Info.plist."""
    if not os.path.isfile(path):
        raise DiscoveryError(f"IPA not found: {path}")
    try:
        with zipfile.ZipFile(path) as z:
            candidates = [n for n in z.namelist()
                          if n.startswith("Payload/")
                          and n.count("/") == 2 and n.endswith(".app/Info.plist")]
            if len(candidates) != 1:
                raise DiscoveryError(
                    f"expected exactly one Payload/*.app/Info.plist in {path}, "
                    f"found {len(candidates)}")
            info = plistlib.loads(z.read(candidates[0]))
    except DiscoveryError:
        raise
    except Exception as e:
        raise DiscoveryError(f"could not read IPA Info.plist from {path}: {e}")
    bid = info.get("CFBundleIdentifier")
    if not bid:
        raise DiscoveryError(f"no CFBundleIdentifier in {path} Info.plist")
    return {"bundle_id": bid,
            "alt_bundle_id": info.get("ALTBundleIdentifier"),
            "display_name": info.get("CFBundleDisplayName") or info.get("CFBundleName")}


# ---------------------------------------------------------------------
# ds2 capability list (xtool shape; read-only proxy GET)
# ---------------------------------------------------------------------

def bundle_capabilities_path(app_id_id):
    return f"v1/bundleIds/{app_id_id}/bundleIdCapabilities"


def _set_header(headers, name, value):
    headers[name] = value


def ds2_proxy_get(http, make_headers, team_id, path, params=None):
    """xtool ds2 GET: POST + override, teamId inside encoded query.

    BariStore base headers seed plist Content-Type/Accept; both are
    overridden to JSON:API locally (else Apple answers 406).
    Returns (status, parsed_json_or_None, raw_bytes)."""
    headers = make_headers()
    _set_header(headers, "Content-Type", "application/vnd.api+json")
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


def create_payload(app_id_id):
    """Fastlane `post_bundle_id_capability` body (teamId is injected
    by the proxy layer, exactly as Fastlane's proxy_post does).
    Only ever sent by the automatic setup flow when HEALTHKIT is
    confirmed absent — never by --check/--dry-run/--discover."""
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


def ds2_proxy_post(http, make_headers, team_id, path, payload):
    """xtool ds2 POST (also Fastlane proxy_post): attributes.teamId.
    Returns (status, parsed_json_or_None, raw_bytes)."""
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


def infer_capability_type(cid):
    """Infer capability type from a web-session instance id of the
    form `<seed>_<TYPE>` (e.g. `HDCBSXJV7T_APP_GROUPS`)."""
    if not isinstance(cid, str) or "_" not in cid:
        return None
    candidate = cid.split("_", 1)[1]
    if not candidate or not all(c.isupper() or c.isdigit() or c == "_" for c in candidate):
        return None
    return candidate


def parse_capabilities(data_list):
    """Normalize v1 capability entries from either session shape.
    `enabled` is tri-state: True/False explicit, None omitted."""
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
        out.append({"type": ctype, "type_source": source,
                    "enabled": enabled, "id": cid, "attributes": attrs})
    return out


def healthkit_present(caps):
    for cap in caps:
        if cap["enabled"] is False:
            continue
        if cap["type_source"] == "attribute":
            if cap["type"] == CAPABILITY_TYPE:
                return True
            continue
        if cap["type"] == CAPABILITY_TYPE:
            return True
        if cap["id"] == CAPABILITY_TYPE or cap["id"].endswith("_" + CAPABILITY_TYPE):
            return True
    return False


# ---------------------------------------------------------------------
# Profile parsing + validation (renewal-safe, check-by-check)
# ---------------------------------------------------------------------

def parse_profile_der(der_bytes, runner=None):
    """Unwrap CMS + parse plist + inspect certificates via OpenSSL.

    Returns (profile_dict, cert_infos) where cert_infos entries are
    {sha1, serial (normalized uppercase hex), not_before, not_after}
    with datetimes tz-aware UTC or None. Raises RuntimeError on
    CMS/parse failure."""
    runner = runner or (lambda cmd: subprocess.run(cmd, capture_output=True, text=True))
    with tempfile.TemporaryDirectory(prefix="lc-profile-") as td:
        der_path = os.path.join(td, "profile.mobileprovision")
        plist_path = os.path.join(td, "profile.plist")
        with open(der_path, "wb") as f:
            f.write(der_bytes)
        r = runner(["openssl", "smime", "-verify", "-inform", "DER",
                    "-in", der_path, "-noverify", "-out", plist_path])
        if getattr(r, "returncode", 1) != 0:
            raise RuntimeError(f"openssl could not unwrap profile: {getattr(r, 'stderr', '')}")
        with open(plist_path, "rb") as f:
            profile = plistlib.load(f)
        cert_infos = []
        for i, der in enumerate(profile.get("DeveloperCertificates") or []):
            cpath = os.path.join(td, f"cert{i}.der")
            with open(cpath, "wb") as f:
                f.write(der)
            info = {"sha1": hashlib.sha1(der).hexdigest(),
                    "serial": None, "not_before": None, "not_after": None}
            rs = runner(["openssl", "x509", "-inform", "DER", "-in", cpath,
                         "-noout", "-serial", "-dates"])
            text = getattr(rs, "stdout", "") or ""
            for line in text.splitlines():
                if line.startswith("serial="):
                    raw = line.split("=", 1)[1].strip()
                    norm = "".join(c for c in raw if c in "0123456789abcdefABCDEF").upper()
                    info["serial"] = norm.lstrip("0") or "0"
                elif line.startswith("notBefore="):
                    info["not_before"] = _parse_openssl_date(line.split("=", 1)[1].strip())
                elif line.startswith("notAfter="):
                    info["not_after"] = _parse_openssl_date(line.split("=", 1)[1].strip())
            cert_infos.append(info)
    return profile, cert_infos


def _parse_openssl_date(text):
    # e.g. "Dec 14 12:45:46 2026 GMT"
    try:
        dt = datetime.strptime(" ".join(text.split()), "%b %d %H:%M:%S %Y %Z")
        return dt.replace(tzinfo=timezone.utc)
    except Exception:
        return None


def _as_utc(dt):
    if not isinstance(dt, datetime):
        return None
    return dt if dt.tzinfo is not None else dt.replace(tzinfo=timezone.utc)


def validate_profile(profile, cert_infos, ctx):
    """Pure validation. ctx: {team_id, signed_bundle_id, udid|None,
    now (datetime), expect_serials: set[str] normalized}.
    Returns list of (name, status, detail); status PASS/FAIL/UNKNOWN.
    Required checks are all except device_authorized when udid is None."""
    now = ctx["now"]
    ent = profile.get("Entitlements") if isinstance(profile.get("Entitlements"), dict) else {}
    checks = []

    def add(name, status, detail):
        checks.append((name, status, detail))

    teams = profile.get("TeamIdentifier")
    if isinstance(teams, list) and teams:
        add("team_match", "PASS" if ctx["team_id"] in teams else "FAIL",
            f"TeamIdentifier={teams}")
    else:
        add("team_match", "UNKNOWN", f"TeamIdentifier missing ({teams!r})")

    expected_appid = f"{ctx['team_id']}.{ctx['signed_bundle_id']}"
    actual_appid = ent.get("application-identifier")
    if actual_appid is None:
        add("application_identifier", "UNKNOWN", "entitlement missing")
    else:
        add("application_identifier",
            "PASS" if actual_appid == expected_appid else "FAIL",
            f"{actual_appid} (expected {expected_appid})")

    created = _as_utc(profile.get("CreationDate"))
    expires = _as_utc(profile.get("ExpirationDate"))
    if expires is None:
        add("not_expired", "UNKNOWN", "ExpirationDate missing/unparseable")
    else:
        add("not_expired", "PASS" if expires > now else "FAIL",
            f"expires={expires.isoformat()} now={now.isoformat()}")
    if created is not None and expires is not None:
        add("dates_sane", "PASS" if created <= expires else "FAIL",
            f"created={created.isoformat()} expires={expires.isoformat()}")
    else:
        add("dates_sane", "UNKNOWN", "creation/expiration date missing")

    hk = ent.get("com.apple.developer.healthkit")
    add("healthkit_true", "PASS" if hk is True else "FAIL", f"value={hk!r}")
    access = ent.get("com.apple.developer.healthkit.access")
    add("healthkit_access",
        "PASS" if isinstance(access, list) and "health-records" in access else "FAIL",
        f"value={access!r}")
    bg = ent.get("com.apple.developer.healthkit.background-delivery")
    add("healthkit_background_delivery", "PASS" if bg is True else "FAIL", f"value={bg!r}")

    udid = ctx.get("udid")
    if udid is None:
        add("device_authorized", "UNKNOWN", "no device selected (fallback mode)")
    else:
        devices = profile.get("ProvisionedDevices")
        if not isinstance(devices, list):
            add("device_authorized", "UNKNOWN", "ProvisionedDevices missing")
        elif udid in devices or "*" in devices:
            add("device_authorized", "PASS", f"device {udid} provisioned ({len(devices)} device(s))")
        else:
            add("device_authorized", "FAIL", f"device {udid} not in ProvisionedDevices")

    infos = cert_infos or []
    if not infos:
        add("signing_certificate", "FAIL", "no DeveloperCertificates in profile")
    else:
        valid_now = [c for c in infos
                     if c.get("not_before") is not None and c.get("not_after") is not None
                     and c["not_before"] <= now <= c["not_after"]]
        serials = {(c.get("serial") or "").upper() for c in infos}
        expect = {s.upper().lstrip("0") or "0" for s in (ctx.get("expect_serials") or set())}
        expect_norm = {(s.upper().lstrip("0") or "0") for s in serials}
        if expect and not (expect & expect_norm):
            add("signing_certificate", "FAIL",
                f"expected serial(s) {sorted(expect)} not in profile {sorted(serials)}")
        elif not valid_now and all(c.get("not_before") is not None for c in infos):
            add("signing_certificate", "FAIL", "no certificate currently valid")
        elif not valid_now:
            add("signing_certificate", "UNKNOWN", "certificate dates unavailable")
        else:
            add("signing_certificate", "PASS",
                f"{len(valid_now)} currently-valid cert(s); serials={sorted(serials)}")
    return checks


def profile_overall_ok(checks, udid_selected):
    required = [c for c in checks
                if not (c[0] == "device_authorized" and not udid_selected)]
    return all(status == "PASS" for _n, status, _d in required)


# ---------------------------------------------------------------------
# Orchestration (dependency-injected; mocked in tests)
# ---------------------------------------------------------------------

def _discover_identity(args, deps, out):
    """Returns (signed_id, sources, device_app_or_None, udid_or_None,
    evidence_lines). Raises DiscoveryError on ambiguity/conflict."""
    sources = {}
    device_app = None
    udid_used = None
    evidence = []
    if args.bundle_id:
        sources["--bundle-id"] = args.bundle_id
    if args.ipa:
        ident = deps["read_ipa_identity"](args.ipa)
        sources["--ipa"] = ident["bundle_id"]
        evidence.append(f"IPA {args.ipa}: bundle={ident.get('bundle_id')} "
                        f"alt={ident.get('alt_bundle_id')} name={ident.get('display_name')}")
    # Device: consult when connected (comparison) even with fallbacks,
    # unless no device is present at all (fallback-only run).
    try:
        udids = deps["list_devices"]()
    except DiscoveryError:
        udids = []
    if udids or args.udid:
        udid_used = select_udid(udids, args.udid)
        apps = deps["list_apps"](udid_used)
        found = find_app(apps, args.team, args.target)
        label = TARGETS[args.target]["label"]
        evidence.extend(f"inconsistency: {line}" for line in found["inconsistencies"])
        if found["status"] == "ambiguous":
            raise DiscoveryError(
                f"ambiguous {label} candidates at tier '{found['tier']}': "
                f"{found['signed_ids']}")
        if found["status"] == "one":
            device_app = found["app"]
            evidence.append(f"device {udid_used} tier={found['tier']}: "
                            + ", ".join(found["evidence"]))
            sources["device"] = device_app.get("CFBundleIdentifier")
        elif sources:
            evidence.append(f"device {udid_used}: no {label} candidate "
                            "(continuing with fallback identity)")
        else:
            raise DiscoveryError(
                f"no {label} found on device {udid_used} "
                f"(team {args.team}); connect/install it or use --ipa/--bundle-id")
    elif not sources:
        raise DiscoveryError(
            "no iOS device connected and no --ipa/--bundle-id fallback provided")
    signed_id, resolved = resolve_identity(sources, args.team)
    evidence.append(f"resolved signed bundle id: {signed_id} (sources: {resolved})")
    return signed_id, resolved, device_app, udid_used, evidence


def run_discover(args, deps, out=print):
    try:
        signed_id, _src, device_app, udid_used, evidence = _discover_identity(args, deps, out)
    except DiscoveryError as e:
        out(f"ABORT: {e}")
        return 2
    out("Discovery report:")
    out(f"  device: {udid_used or '(none - fallback mode)'}")
    for line in evidence:
        out(f"  {line}")
    out(f"  signed bundle id: {signed_id}")
    if device_app is not None:
        ent = device_app.get("Entitlements") or {}
        out(f"  device-reported signature entitlements healthkit: "
            f"{ent.get('com.apple.developer.healthkit')!r} "
            f"(metadata only, not a direct Mach-O inspection)")
        if device_app.get("SignerIdentity"):
            out(f"  SignerIdentity (device-reported): {device_app['SignerIdentity']}")
    return 0


def _resolve_out_path(args, deps):
    if args.out_profile:
        return args.out_profile
    stamp = deps["now_fn"]().strftime("%Y%m%dT%H%M%SZ")
    return f"{DEFAULT_OUT_PROFILE_PREFIX}{stamp}.mobileprovision"


def _do_discovery(args, deps, out):
    """Returns (signed_id, device_app, udid) or None after ABORT print."""
    try:
        signed_id, _src, device_app, udid_used, evidence = _discover_identity(args, deps, out)
    except DiscoveryError as e:
        out(f"ABORT: {e}")
        return None
    out("Discovery report:")
    out(f"  device: {udid_used or '(none - fallback mode)'}")
    for line in evidence:
        out(f"  {line}")
    out(f"  signed bundle id: {signed_id}")
    return signed_id, device_app, udid_used


def _resolve_portal(args, deps, signed_id, out):
    """Exact Portal App ID resolution. Returns app or None (ABORT printed)."""
    portal = deps["portal"]
    team_ids = [t.id for t in portal.teams()]
    out(f"Teams visible: {team_ids}")
    if args.team not in team_ids:
        out(f"ABORT: selected team {args.team} not visible; refusing to select another team")
        return None
    matches = [a for a in portal.app_ids(args.team) if a.identifier == signed_id]
    if len(matches) != 1:
        out(f"ABORT: expected exactly one Portal App ID for {signed_id}, found {len(matches)}")
        return None
    app = matches[0]
    out(f"Resolved Portal App ID: id={app.id} identifier={app.identifier} name={app.name}")
    if args.expect_appid_id and app.id != args.expect_appid_id:
        out(f"ABORT: resolved id {app.id} != expected {args.expect_appid_id}")
        return None
    return app


def _guard_out_path(args, deps, out):
    out_path = _resolve_out_path(args, deps)
    if os.path.exists(out_path) and not args.overwrite:
        out(f"ABORT: output profile exists: {out_path} (pass --overwrite to replace)")
        return None
    return out_path


def _list_capabilities(args, deps, app, out):
    """Layer 1: ds2 capability list (read-only). Returns
    ENABLED / NOT ENABLED / UNKNOWN."""
    path = bundle_capabilities_path(app.id)
    status_code, parsed, raw = ds2_proxy_get(deps["http"], deps["make_headers"], args.team, path)
    out(f"GET bundleIdCapabilities (ds2 proxy) -> HTTP {status_code}")
    if status_code >= 400 or parsed is None:
        out(f"  capability list unavailable: {raw[:300]!r}")
        return "UNKNOWN"
    caps = parse_capabilities(parsed.get("data") or [])
    for cap in caps:
        enabled_s = "omitted" if cap["enabled"] is None else str(cap["enabled"]).lower()
        out(f"  capability: type={cap['type']} (via {cap['type_source']}) "
            f"enabled={enabled_s} id={cap['id']} "
            f"attributes={json.dumps(cap['attributes'], sort_keys=True)}")
    if not caps:
        out("  (no capabilities listed)")
    return "ENABLED" if healthkit_present(caps) else "NOT ENABLED"


def _fetch_and_validate(args, deps, app, signed_id, udid_used, out_path, out):
    """Layer 2: download fresh profile + independent validation.
    Returns True iff CMS ok and every required check PASS."""
    portal = deps["portal"]
    out("\nDownloading provisioning profile (QH65B2 team profile)...")
    try:
        der_bytes = portal.profile(args.team, app)
    except Exception as e:
        out(f"FAIL  profile download: {e}")
        return False
    with open(out_path, "wb") as f:
        f.write(der_bytes)
    out(f"Saved profile to {out_path} ({len(der_bytes)} bytes, "
        f"sha256={hashlib.sha256(der_bytes).hexdigest()})")
    try:
        profile, cert_infos = deps["parse_profile"](der_bytes)
        cms_ok = True
    except Exception as e:
        out(f"FAIL  cms_unwrap: {e}")
        profile, cert_infos, cms_ok = {}, [], False
    if cms_ok:
        ctx = {"team_id": args.team, "signed_bundle_id": signed_id,
               "udid": udid_used, "now": deps["now_fn"](),
               "expect_serials": set(args.signing_serial or [])}
        checks = validate_profile(profile, cert_infos, ctx)
        out(f"Profile: name={profile.get('Name')} uuid={profile.get('UUID')} "
            f"created={profile.get('CreationDate')} expires={profile.get('ExpirationDate')}")
        for ci in cert_infos:
            out(f"  cert sha1={ci.get('sha1')} serial={ci.get('serial')}")
    else:
        checks = [("cms_unwrap", "FAIL", "profile CMS could not be unwrapped/parsed")]
    out("\nProfile checks:")
    for name, status, detail in checks:
        out(f"  {status:7s} {name}: {detail}")
    return cms_ok and profile_overall_ok(checks, udid_used is not None)


def _print_layers(layer1, layer2_ok, device_app, out):
    ent_device = (device_app or {}).get("Entitlements") or {}
    if device_app is None:
        layer4 = "UNKNOWN (no device metadata)"
    elif ent_device.get("com.apple.developer.healthkit") is True:
        layer4 = "PRESENT (device-reported metadata entitlements)"
    else:
        layer4 = "ABSENT (device-reported metadata entitlements)"
    out("\nLayered verdict:")
    out(f"  1. Portal HEALTHKIT capability: {layer1}")
    out(f"  2. Downloaded profile entitlements: {'OK' if layer2_ok else 'NOT OK'}")
    out("  3. Installer (BariStore/SideStore) selected this profile: UNKNOWN "
        "(on-device state; check the installer's profile/assigned-profile UI "
        "— see recon doc)")
    out(f"  4. Installed executable signature: {layer4}")
    return layer1 == "ENABLED" and layer2_ok


def run_check(args, deps, out=print):
    """deps: list_devices, list_apps, read_ipa_identity, portal, http,
    make_headers, parse_profile (der_bytes -> (profile, cert_infos)),
    now_fn. portal/http are only touched after discovery succeeds."""
    disc = _do_discovery(args, deps, out)
    if disc is None:
        return 2
    signed_id, device_app, udid_used = disc
    app = _resolve_portal(args, deps, signed_id, out)
    if app is None:
        return 2
    out_path = _guard_out_path(args, deps, out)
    if out_path is None:
        return 2

    # Layer 1: portal capability state (read-only list).
    layer1 = _list_capabilities(args, deps, app, out)

    # Layer 2: freshly downloaded profile, independently parsed.
    layer2_ok = _fetch_and_validate(args, deps, app, signed_id, udid_used, out_path, out)

    if _print_layers(layer1, layer2_ok, device_app, out):
        out("\nOVERALL: PASS (portal capability enabled + profile verified)")
        return 0
    out("\nOVERALL: FAIL (a required layer is not satisfied)")
    return 1


def run_setup(args, deps, out=print):
    """Automatic idempotent HEALTHKIT setup (the bare command).

    Creates the capability only when the ds2 list proves it absent,
    then re-lists to verify before downloading/validating a fresh
    profile. Never creates when already enabled; never touches any
    other App ID/capability/team."""
    disc = _do_discovery(args, deps, out)
    if disc is None:
        return 2
    signed_id, device_app, udid_used = disc
    app = _resolve_portal(args, deps, signed_id, out)
    if app is None:
        return 2
    out_path = _guard_out_path(args, deps, out)
    if out_path is None:
        return 2

    layer1 = _list_capabilities(args, deps, app, out)
    if layer1 == "UNKNOWN":
        out("ABORT: capability list failed; refusing to create blind")
        return 1
    if layer1 == "ENABLED":
        out("HEALTHKIT already enabled - skipping creation (idempotent).")
    else:
        out("HEALTHKIT absent - creating it (authorized automatic setup)...")
        status_code, parsed, raw = ds2_proxy_post(
            deps["http"], deps["make_headers"], args.team,
            BUNDLE_ID_CAPABILITIES_PATH, create_payload(app.id))
        out(f"POST bundleIdCapabilities (ds2 proxy) -> HTTP {status_code}")
        if status_code not in (200, 201):
            out(f"  create refused: {raw[:400]!r} (re-checking by GET anyway)")
        else:
            created = (parsed or {}).get("data") or {}
            out(f"  created capability instance: id={created.get('id')} "
                f"type={created.get('type')}")
        layer1 = _list_capabilities(args, deps, app, out)
        if layer1 != "ENABLED":
            out("FAIL  post-creation verification GET does not show HEALTHKIT enabled")
            _print_layers(layer1, False, device_app, out)
            return 1
        out("HEALTHKIT confirmed enabled by verification GET.")

    layer2_ok = _fetch_and_validate(args, deps, app, signed_id, udid_used, out_path, out)
    if _print_layers(layer1, layer2_ok, device_app, out):
        out("\nOVERALL: PASS (portal capability enabled + profile verified)")
        return 0
    out("\nOVERALL: FAIL (a required layer is not satisfied)")
    return 1


def run_dry_run(args, deps, out=print):
    """Discovery + capability list only: reports whether creation
    would be necessary. No profile fetch, no POST, no writes."""
    disc = _do_discovery(args, deps, out)
    if disc is None:
        return 2
    signed_id, _device_app, _udid = disc
    app = _resolve_portal(args, deps, signed_id, out)
    if app is None:
        return 2
    layer1 = _list_capabilities(args, deps, app, out)
    if layer1 == "UNKNOWN":
        out("DRY RUN: capability state UNKNOWN (list failed); nothing was changed")
        return 1
    if layer1 == "ENABLED":
        out("DRY RUN: HEALTHKIT already enabled - no creation would be performed.")
    else:
        out("DRY RUN: HEALTHKIT absent - setup would create it. Nothing was changed.")
    return 0


# ---------------------------------------------------------------------
# CLI + real wiring (BariStore auth; device via idevice tooling)
# ---------------------------------------------------------------------

def build_parser():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--discover", action="store_true",
                      help="device/IPA discovery only (no Apple login)")
    mode.add_argument("--check", action="store_true",
                      help="explicitly read-only: discover + resolve + verify profile (never creates)")
    mode.add_argument("--dry-run", action="store_true",
                      help="discover + capability list only; show whether creation would be necessary")
    ap.add_argument("--target", choices=sorted(TARGETS), default="livecontainer",
                    help="app to discover and enable/check (default livecontainer)")
    ap.add_argument("--udid", help="explicit iOS device UDID")
    ap.add_argument("--ipa", help="fallback: IPA path for bundle identity")
    ap.add_argument("--bundle-id", help="fallback: known signed bundle identifier")
    ap.add_argument("--team", default=DEFAULT_TEAM,
                    help=f"Apple Developer team id (default {DEFAULT_TEAM})")
    ap.add_argument("--out-profile", default=None,
                    help="where to save the fetched profile "
                         "(default: unique timestamped file under /tmp/opencode/)")
    ap.add_argument("--overwrite", action="store_true",
                    help="permit replacing an existing --out-profile file")
    ap.add_argument("--expect-appid-id",
                    help="optional assertion: resolved Portal App ID record id must equal this")
    ap.add_argument("--signing-serial", action="append", default=[],
                    help="optional assertion (repeatable): profile must authorize this cert serial")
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


def call_gsa_login(gsa, email, password, ask, status, store_client):
    """Compatibility wrapper: BariStore 1.6.9's gsa.login takes 4
    args (no store_client); older versions accepted 5."""
    import inspect
    if len(inspect.signature(gsa.login).parameters) >= 5:
        return gsa.login(email, password, ask, status, store_client)
    return gsa.login(email, password, ask, status)


def main(argv=None):
    args = build_parser().parse_args(argv)
    device_deps = {
        "list_devices": list_device_udids,
        "list_apps": list_installed_apps,
        "read_ipa_identity": ipa_identity,
    }
    if args.discover:
        return run_discover(args, device_deps)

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
    gs, account = call_gsa_login(gsa, email, password, cli_ask, _status, store_client)
    del password
    print("Signed in.")

    portal = portal_mod.Portal(gs, account)
    deps = dict(device_deps)
    deps.update({
        "portal": portal,
        "http": gs.http,
        "make_headers": portal._headers,
        "parse_profile": parse_profile_der,
        "now_fn": lambda: datetime.now(timezone.utc),
    })
    if args.dry_run:
        return run_dry_run(args, deps)
    if args.check:
        return run_check(args, deps)
    return run_setup(args, deps)  # bare command: automatic idempotent setup


if __name__ == "__main__":
    sys.exit(main())
