#!/usr/bin/env python3
"""Offline mocked tests for enable-livecontainer-healthkit.py.

No network, no devices, no BariStore import: discovery, portal,
HTTP and profile parsing are faked with recording doubles.
Fixtures use the known-good identity (team FW3Q33UC49, LC signed id
com.kdt.livecontainer.FW3Q33UC49, App ID record HDCBSXJV7T) purely as
regression data — success paths also run with different record ids
to prove nothing is hardcoded.
"""
import importlib.util
import io
import json
import plistlib
import tempfile
import unittest
import zipfile
from contextlib import redirect_stdout
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace

SCRIPT = Path(__file__).with_name("enable-livecontainer-healthkit.py")
spec = importlib.util.spec_from_file_location("enable_hk", SCRIPT)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

TEAM = "FW3Q33UC49"
SIGNED = f"com.kdt.livecontainer.{TEAM}"
ALT_ID = "com.kdt.livecontainer"
UDID1 = "00008140-000A5D301E80801C"
UDID2 = "00008110-0011223344556677"
NOW = datetime(2026, 12, 14, 15, 0, tzinfo=timezone.utc)
CREATE_URL = mod.DS2_BASE + mod.BUNDLE_ID_CAPABILITIES_PATH
LIST_URL = mod.DS2_BASE + mod.bundle_capabilities_path("HDCBSXJV7T")


def lc_app(bid=SIGNED, alt=ALT_ID, team=TEAM, healthkit=None, **extra):
    ent = {"application-identifier": f"{TEAM}.{bid}",
           "com.apple.developer.team-identifier": team,
           "get-task-allow": True}
    if healthkit is not None:
        ent["com.apple.developer.healthkit"] = healthkit
    app = {"CFBundleIdentifier": bid, "CFBundleDisplayName": "LiveContainer",
           "CFBundleShortVersionString": "3.8.14", "Entitlements": ent}
    if alt is not None:
        app["ALTBundleIdentifier"] = alt
    app.update(extra)
    return app


def other_app(bid="com.example.other"):
    return {"CFBundleIdentifier": bid, "CFBundleDisplayName": "Other"}


class FakeResponse:
    def __init__(self, status, body_obj=None):
        self.status = status
        self._raw = json.dumps(body_obj or {}).encode()

    @property
    def ok(self):
        return 200 <= self.status < 300

    def read(self):
        return self._raw


def _header(headers, name):
    for k, v in (headers or {}).items():
        if k.lower() == name.lower():
            return v
    return None


PRESENT_BODY = {"data": [
    {"id": "HDCBSXJV7T_HEALTHKIT",
     "attributes": {"capabilityType": "HEALTHKIT", "enabled": True}}]}


class FakeHTTP:
    """Records requests and serves a stateful capability list:
    a successful create POST flips the list to HEALTHKIT-present
    (unless flip_on_post=False, simulating unverifiable creation)."""

    def __init__(self, caps_body=None, caps_status=200, create_status=201,
                 flip_on_post=True):
        self.calls = []
        self.caps_body = caps_body if caps_body is not None else {
            "data": [dict(PRESENT_BODY["data"][0])]}
        self.caps_status = caps_status
        self.create_status = create_status
        self.flip_on_post = flip_on_post

    def post(self, url, headers=None, body=None, **_kw):
        self.calls.append((url, dict(headers or {}), body or b""))
        if url == CREATE_URL:
            if 200 <= self.create_status < 300 and self.flip_on_post:
                self.caps_body = {"data": [dict(PRESENT_BODY["data"][0])]}
            body = ({"data": {"id": "HDCBSXJV7T_HEALTHKIT",
                              "type": "bundleIdCapabilities"}}
                    if 200 <= self.create_status < 300
                    else {"errors": [{"title": "create failed"}]})
            return FakeResponse(self.create_status, body)
        if "/bundleIdCapabilities" in url:
            return FakeResponse(self.caps_status, self.caps_body)
        raise AssertionError(f"unexpected URL: {url}")

    def get(self, *a, **k):
        raise AssertionError("direct GET must not be used (ds2 proxy POST expected)")

    def mutations(self):
        return [(u, h, b) for (u, h, b) in self.calls
                if u == CREATE_URL and _header(h, "X-HTTP-Method-Override") is None]


class FakePortal:
    def __init__(self, team_ids=None, apps=None):
        self._teams = [SimpleNamespace(id=t) for t in (team_ids or [TEAM])]
        self._apps = apps if apps is not None else [
            SimpleNamespace(id="HDCBSXJV7T", identifier=SIGNED, name="LiveContainer")]
        self.profile_calls = 0

    def teams(self):
        return self._teams

    def app_ids(self, team_id):
        return self._apps

    def profile(self, team_id, app):
        self.profile_calls += 1
        return b"fake-der"


def make_profile(**ent_overrides):
    ent = {
        "application-identifier": f"{TEAM}.{SIGNED}",
        "com.apple.developer.team-identifier": TEAM,
        "get-task-allow": True,
        "com.apple.developer.healthkit": True,
        "com.apple.developer.healthkit.access": ["health-records"],
        "com.apple.developer.healthkit.background-delivery": True,
        "keychain-access-groups": [f"{TEAM}.*"],
    }
    ent.update(ent_overrides)
    return {
        "Name": f"iOS Team Provisioning Profile: {SIGNED}",
        "UUID": "239fb2d3-7c38-4bee-896c-fb538d320ea5",
        "CreationDate": datetime(2026, 12, 14, 15, 11, 39, tzinfo=timezone.utc),
        "ExpirationDate": datetime(2026, 12, 21, 15, 11, 39, tzinfo=timezone.utc),
        "TeamIdentifier": [TEAM],
        "ApplicationIdentifierPrefix": [TEAM],
        "ProvisionedDevices": [UDID1],
        "Entitlements": ent,
        "DeveloperCertificates": [b"der0"],
    }


def cert_infos(serial="29961BB9484A58663144303538414D07"):
    return [{"sha1": "736b5226919eed7b9bd54ae87cb7da084866c12b",
             "serial": serial,
             "not_before": datetime(2026, 12, 14, 12, 45, tzinfo=timezone.utc),
             "not_after": datetime(2027, 12, 14, 12, 45, tzinfo=timezone.utc)}]


def make_args(*argv):
    return mod.build_parser().parse_args(list(argv))


def discover_deps(udids, apps_by_udid=None, ipa=None):
    return {
        "list_devices": lambda: list(udids),
        "list_apps": lambda udid: list((apps_by_udid or {}).get(udid, [])),
        "read_ipa_identity": ipa or (lambda p: (_ for _ in ()).throw(AssertionError("no ipa expected"))),
    }


def run_discover(argv, deps):
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = mod.run_discover(make_args(*argv), deps)
    return rc, buf.getvalue()


def check_deps(udids, apps_by_udid=None, portal=None, http=None,
               profile=None, certs=None, ipa=None):
    deps = discover_deps(udids, apps_by_udid, ipa=ipa)
    deps.update({
        "portal": portal or FakePortal(),
        "http": http or FakeHTTP(),
        "make_headers": lambda: {},
        "parse_profile": lambda der: (profile if profile is not None else make_profile(),
                                      certs if certs is not None else cert_infos()),
        "now_fn": lambda: NOW,
    })
    return deps


def run_check(argv, deps, out_profile=None):
    # Default to a temp output path that does not exist.
    if out_profile is None:
        fd, out_profile = tempfile.mkstemp(suffix=".mobileprovision")
        import os
        os.close(fd)
        os.unlink(out_profile)
    argv = list(argv) + ["--out-profile", out_profile]
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = mod.run_check(make_args(*argv), deps)
    return rc, buf.getvalue(), out_profile


def run_setup(argv, deps, out_profile=None):
    if out_profile is None:
        fd, out_profile = tempfile.mkstemp(suffix=".mobileprovision")
        import os
        os.close(fd)
        os.unlink(out_profile)
    argv = list(argv) + ["--out-profile", out_profile]
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = mod.run_setup(make_args(*argv), deps)
    return rc, buf.getvalue(), out_profile


def run_dry(argv, deps):
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = mod.run_dry_run(make_args(*argv), deps)
    return rc, buf.getvalue()


class DiscoveryTests(unittest.TestCase):
    def test_one_device_one_livecontainer(self):
        rc, out = run_discover(
            ["--discover"], discover_deps([UDID1], {UDID1: [other_app(), lc_app()]}))
        self.assertEqual(rc, 0)
        self.assertIn(SIGNED, out)
        self.assertIn("tier=strong", out)

    def test_multiple_devices_explicit_udid(self):
        deps = discover_deps([UDID1, UDID2], {UDID2: [lc_app()]})
        rc, out = run_discover(["--discover", "--udid", UDID2], deps)
        self.assertEqual(rc, 0)
        self.assertIn(UDID2, out)

    def test_multiple_devices_no_udid_is_ambiguous(self):
        rc, out = run_discover(["--discover"],
                               discover_deps([UDID1, UDID2], {UDID1: [lc_app()]}))
        self.assertEqual(rc, 2)
        self.assertIn("multiple devices", out)

    def test_no_device_no_fallback(self):
        rc, out = run_discover(["--discover"], discover_deps([]))
        self.assertEqual(rc, 2)
        self.assertIn("no iOS device", out)

    def test_no_livecontainer_candidate(self):
        rc, out = run_discover(["--discover"],
                               discover_deps([UDID1], {UDID1: [other_app()]}))
        self.assertEqual(rc, 2)
        self.assertIn("no LiveContainer found", out)

    def test_multiple_livecontainer_candidates_ambiguous(self):
        apps = [lc_app(), lc_app(bid=SIGNED)]
        rc, out = run_discover(["--discover"], discover_deps([UDID1], {UDID1: apps}))
        self.assertEqual(rc, 2)
        self.assertIn("ambiguous", out)

    def test_alt_missing_falls_back_to_signed_id_tier(self):
        # BariStore-signed LC has no ALTBundleIdentifier; signed id
        # with team suffix is still a strong identity signal.
        found = mod.find_livecontainer([lc_app(alt=None)], TEAM)
        self.assertEqual(found["status"], "one")
        self.assertEqual(found["tier"], "strong")

    def test_alt_mismatch_is_excluded(self):
        found = mod.find_livecontainer([lc_app(alt="com.example.fake")], TEAM)
        self.assertEqual(found["status"], "none")
        self.assertTrue(any("ALTBundleIdentifier" in s for s in found["inconsistencies"]))

    def test_okokscale_discovery_baristore_id(self):
        ok = {"CFBundleIdentifier": f"XTL-{TEAM}.com.juanr.okokscale.{TEAM}",
              "CFBundleDisplayName": "OkOkScale",
              "Entitlements": {"application-identifier":
                               f"{TEAM}.XTL-{TEAM}.com.juanr.okokscale.{TEAM}",
                               "com.apple.developer.team-identifier": TEAM}}
        found = mod.find_app([other_app(), lc_app(), ok], TEAM, "okokscale")
        self.assertEqual(found["status"], "one")
        self.assertEqual(found["tier"], "strong")
        self.assertEqual(found["signed_ids"], [ok["CFBundleIdentifier"]])
        # LiveContainer must not be picked up as OkOkScale.
        self.assertEqual(mod.find_app([lc_app()], TEAM, "okokscale")["status"], "none")

    def test_team_mismatch_excluded(self):
        found = mod.find_livecontainer([lc_app(team="OTHERTEAM1")], TEAM)
        self.assertEqual(found["status"], "none")
        self.assertTrue(any("OTHERTEAM1" in s for s in found["inconsistencies"]))

    def test_bundle_id_fallback_without_device(self):
        rc, out = run_discover(["--discover", "--bundle-id", SIGNED], discover_deps([]))
        self.assertEqual(rc, 0)
        self.assertIn(SIGNED, out)

    def test_conflicting_sources_abort(self):
        rc, out = run_discover(
            ["--discover", "--bundle-id", "com.other.app"],
            discover_deps([UDID1], {UDID1: [lc_app()]}))
        self.assertEqual(rc, 2)
        self.assertIn("conflicting", out)

    def test_ipa_fallback_identity(self):
        with tempfile.TemporaryDirectory() as td:
            ipa = Path(td) / "LiveContainer+SideStore.ipa"
            info = {"CFBundleIdentifier": ALT_ID, "CFBundleDisplayName": "LiveContainer"}
            with zipfile.ZipFile(ipa, "w") as z:
                z.writestr("Payload/LiveContainer.app/Info.plist",
                           plistlib.dumps(info))
            ident = mod.ipa_identity(str(ipa))
            self.assertEqual(ident["bundle_id"], ALT_ID)
            rc, out = run_discover(["--discover", "--ipa", str(ipa)],
                                   discover_deps([], ipa=mod.ipa_identity))
            self.assertEqual(rc, 0)
            self.assertIn(SIGNED, out)  # normalized: unsigned + .TEAM


class PortalResolutionTests(unittest.TestCase):
    def _deps(self, portal, http=None):
        return check_deps([UDID1], {UDID1: [lc_app()]}, portal=portal, http=http)

    def test_exact_match_dynamic_record_id(self):
        portal = FakePortal(apps=[SimpleNamespace(
            id="NEWRECORD1", identifier=SIGNED, name="LiveContainer")])
        rc, out, _p = run_check(["--check"], self._deps(portal))
        self.assertEqual(rc, 0)
        self.assertIn("NEWRECORD1", out)  # resolved dynamically, not HDCBSXJV7T

    def test_no_portal_match_aborts(self):
        portal = FakePortal(apps=[SimpleNamespace(
            id="X1", identifier="com.other.app", name="Other")])
        rc, _o, _p = run_check(["--check"], self._deps(portal))
        self.assertEqual(rc, 2)

    def test_multiple_portal_matches_abort(self):
        dup = SimpleNamespace(id="DUP1", identifier=SIGNED, name="LiveContainer")
        portal = FakePortal(apps=[dup, SimpleNamespace(
            id="DUP2", identifier=SIGNED, name="LiveContainer")])
        rc, _o, _p = run_check(["--check"], self._deps(portal))
        self.assertEqual(rc, 2)

    def test_expect_appid_id_assertion(self):
        portal = FakePortal()  # HDCBSXJV7T
        rc, _o, _p = run_check(["--check", "--expect-appid-id", "HDCBSXJV7T"], self._deps(portal))
        self.assertEqual(rc, 0)
        rc2, _o2, _p2 = run_check(["--check", "--expect-appid-id", "WRONGID"], self._deps(FakePortal()))
        self.assertEqual(rc2, 2)

    def test_selected_team_not_visible_aborts(self):
        portal = FakePortal(team_ids=["OTHERTEAM1"])
        rc, _o, _p = run_check(["--check"], self._deps(portal))
        self.assertEqual(rc, 2)


class ProfileValidationTests(unittest.TestCase):
    def _validate(self, profile=None, certs=None, udid=UDID1, expect_serials=()):
        ctx = {"team_id": TEAM, "signed_bundle_id": SIGNED, "udid": udid,
               "now": NOW, "expect_serials": set(expect_serials)}
        return mod.validate_profile(profile or make_profile(),
                                    certs if certs is not None else cert_infos(), ctx)

    def _status(self, checks, name):
        return {n: s for n, s, _d in checks}[name]

    def test_valid_profile_all_pass(self):
        checks = self._validate()
        for _n, status, _d in checks:
            self.assertEqual(status, "PASS", _n)
        self.assertTrue(mod.profile_overall_ok(checks, udid_selected=True))

    def test_expired_profile_fails(self):
        p = make_profile()
        p["ExpirationDate"] = datetime(2026, 12, 13, tzinfo=timezone.utc)
        checks = self._validate(profile=p)
        self.assertEqual(self._status(checks, "not_expired"), "FAIL")
        self.assertFalse(mod.profile_overall_ok(checks, udid_selected=True))

    def test_missing_healthkit_entitlements_fail_individually(self):
        for key, check in [
            ("com.apple.developer.healthkit", "healthkit_true"),
            ("com.apple.developer.healthkit.access", "healthkit_access"),
            ("com.apple.developer.healthkit.background-delivery", "healthkit_background_delivery"),
        ]:
            ent = {k: v for k, v in make_profile()["Entitlements"].items() if k != key}
            p = make_profile()
            p["Entitlements"] = ent
            checks = self._validate(profile=p)
            self.assertEqual(self._status(checks, check), "FAIL", key)

    def test_missing_signing_certificate_fails(self):
        checks = self._validate(certs=[])
        self.assertEqual(self._status(checks, "signing_certificate"), "FAIL")

    def test_expected_serial_mismatch_fails(self):
        checks = self._validate(expect_serials=("571934E9E173E5DB4B663333C1F85469",))
        # PJG2 fixture cert present, WW6R serial expected but absent-from-fixture:
        # WW6R is not in fixture cert_infos, so this must FAIL.
        self.assertEqual(self._status(checks, "signing_certificate"), "FAIL")

    def test_device_not_provisioned_fails(self):
        checks = self._validate(udid=UDID2)
        self.assertEqual(self._status(checks, "device_authorized"), "FAIL")

    def test_fallback_mode_device_unknown_but_not_required(self):
        checks = self._validate(udid=None)
        self.assertEqual(self._status(checks, "device_authorized"), "UNKNOWN")
        self.assertTrue(mod.profile_overall_ok(checks, udid_selected=False))


class CheckFlowTests(unittest.TestCase):
    def test_overwrite_refused_without_flag(self):
        http = FakeHTTP()
        portal = FakePortal()
        deps = check_deps([UDID1], {UDID1: [lc_app()]}, portal=portal, http=http)
        with tempfile.TemporaryDirectory() as td:
            existing = str(Path(td) / "existing.mobileprovision")
            Path(existing).write_bytes(b"keep-me")
            rc, _o, _p = run_check(["--check"], deps, out_profile=existing)
            self.assertEqual(rc, 2)
            self.assertEqual(Path(existing).read_bytes(), b"keep-me")
            self.assertEqual(portal.profile_calls, 0)  # refused before download
            self.assertEqual(http.mutations(), [])

    def test_overwrite_flag_replaces(self):
        portal = FakePortal()
        deps = check_deps([UDID1], {UDID1: [lc_app()]}, portal=portal)
        with tempfile.TemporaryDirectory() as td:
            existing = str(Path(td) / "existing.mobileprovision")
            Path(existing).write_bytes(b"old")
            rc, _o, _p = run_check(["--check", "--overwrite"], deps, out_profile=existing)
            self.assertEqual(rc, 0)
            self.assertEqual(Path(existing).read_bytes(), b"fake-der")

    def test_read_only_never_mutates(self):
        http = FakeHTTP()
        deps = check_deps([UDID1], {UDID1: [lc_app(healthkit=True)]}, http=http)
        rc, out, _p = run_check(["--check"], deps)
        self.assertEqual(rc, 0)
        self.assertEqual(http.mutations(), [])
        for url, headers, _b in http.calls:
            self.assertIn("/bundleIds/", url)
            self.assertEqual(_header(headers, "X-HTTP-Method-Override"), "GET")
        # Four layers are reported distinctly; layer 3 stays UNKNOWN.
        for marker in ["1. Portal HEALTHKIT capability",
                       "2. Downloaded profile entitlements",
                       "3. Installer (BariStore/SideStore) selected this profile: UNKNOWN",
                       "4. Installed executable signature"]:
            self.assertIn(marker, out)

    def test_capability_absent_layers_and_exit(self):
        http = FakeHTTP(caps_body={"data": [
            {"id": "HDCBSXJV7T_APP_GROUPS", "attributes": {"enabled": True}}]})
        deps = check_deps([UDID1], {UDID1: [lc_app()]}, http=http)
        rc, out, _p = run_check(["--check"], deps)
        self.assertEqual(rc, 1)  # layer 1 NOT ENABLED -> overall FAIL
        self.assertIn("Portal HEALTHKIT capability: NOT ENABLED", out)
        self.assertEqual(http.mutations(), [])


ABSENT_BODY = {"data": [
    {"id": "HDCBSXJV7T_APP_GROUPS", "attributes": {"enabled": True}}]}


class SetupFlowTests(unittest.TestCase):
    def _deps(self, http, portal=None):
        return check_deps([UDID1], {UDID1: [lc_app()]},
                          portal=portal or FakePortal(), http=http)

    def test_setup_already_enabled_skips_post(self):
        http = FakeHTTP()  # HEALTHKIT present by default
        portal = FakePortal()
        rc, out, _p = run_setup([], self._deps(http, portal))
        self.assertEqual(rc, 0)
        self.assertEqual(http.mutations(), [])
        self.assertIn("skipping creation", out)
        self.assertEqual(portal.profile_calls, 1)

    def test_setup_missing_creates_once_and_verifies(self):
        http = FakeHTTP(caps_body={"data": []})
        portal = FakePortal()
        rc, out, _p = run_setup([], self._deps(http, portal))
        self.assertEqual(rc, 0)
        creates = http.mutations()
        self.assertEqual(len(creates), 1)
        url, headers, body = creates[0]
        self.assertEqual(url, CREATE_URL)
        payload = json.loads(body)
        self.assertEqual(payload["data"]["attributes"]["capabilityType"], "HEALTHKIT")
        self.assertEqual(payload["data"]["attributes"]["teamId"], TEAM)
        self.assertEqual(payload["data"]["relationships"]["bundleId"]["data"]["id"],
                         "HDCBSXJV7T")
        self.assertIn("confirmed enabled by verification GET", out)
        self.assertEqual(portal.profile_calls, 1)

    def test_setup_post_failure_no_false_success(self):
        http = FakeHTTP(caps_body={"data": []}, create_status=500, flip_on_post=False)
        portal = FakePortal()
        rc, _o, _p = run_setup([], self._deps(http, portal))
        self.assertEqual(rc, 1)
        self.assertEqual(len(http.mutations()), 1)  # attempted once
        self.assertEqual(portal.profile_calls, 0)  # never proceeded to profile

    def test_setup_unverified_creation_fails(self):
        http = FakeHTTP(caps_body={"data": []}, create_status=201, flip_on_post=False)
        portal = FakePortal()
        rc, _o, _p = run_setup([], self._deps(http, portal))
        self.assertEqual(rc, 1)
        self.assertEqual(portal.profile_calls, 0)

    def test_setup_duplicate_appid_aborts_without_mutation(self):
        dup = SimpleNamespace(id="DUP1", identifier=SIGNED, name="LiveContainer")
        portal = FakePortal(apps=[dup, SimpleNamespace(
            id="DUP2", identifier=SIGNED, name="LiveContainer")])
        http = FakeHTTP(caps_body={"data": []})
        rc, _o, _p = run_setup([], self._deps(http, portal))
        self.assertEqual(rc, 2)
        self.assertEqual(http.calls, [])

    def test_setup_wrong_team_aborts_without_mutation(self):
        portal = FakePortal(team_ids=["OTHERTEAM1"])
        http = FakeHTTP(caps_body={"data": []})
        rc, _o, _p = run_setup([], self._deps(http, portal))
        self.assertEqual(rc, 2)
        self.assertEqual(http.calls, [])

    def test_setup_discovery_conflict_aborts_without_mutation(self):
        http = FakeHTTP(caps_body={"data": []})
        deps = self._deps(http)
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = mod.run_setup(
                make_args("--bundle-id", "com.other.app",
                          "--out-profile", "/tmp/opencode/dry-setup-test.mobileprovision"),
                deps)
        self.assertEqual(rc, 2)
        self.assertEqual(http.calls, [])

    def test_dry_run_absent_never_mutates(self):
        http = FakeHTTP(caps_body={"data": []})
        portal = FakePortal()
        rc, out = run_dry(["--dry-run"], self._deps(http, portal))
        self.assertEqual(rc, 0)
        self.assertEqual(http.mutations(), [])
        self.assertEqual(portal.profile_calls, 0)
        self.assertIn("would create", out)

    def test_dry_run_present_no_mutation(self):
        http = FakeHTTP()
        portal = FakePortal()
        rc, out = run_dry(["--dry-run"], self._deps(http, portal))
        self.assertEqual(rc, 0)
        self.assertEqual(http.mutations(), [])
        self.assertEqual(portal.profile_calls, 0)
        self.assertIn("already enabled", out)

    def test_default_command_is_setup_mode(self):
        args = mod.build_parser().parse_args([])
        self.assertFalse(args.discover)
        self.assertFalse(args.check)
        self.assertFalse(args.dry_run)

    def test_main_default_routes_to_setup_check_routes_to_check(self):
        import sys
        import types as _types
        from unittest import mock

        calls = []
        real_setup, real_check = mod.run_setup, mod.run_check

        def fake_setup(args, deps, out=print):
            calls.append("setup")
            return 0

        def fake_check(args, deps, out=print):
            calls.append("check")
            return 0

        # Fake BariStore modules (login + Portal), restored afterwards.
        saved = {k: sys.modules.get(k) for k in
                 ["baristore", "baristore.apple", "baristore.apple.gsa",
                  "baristore.apple.portal", "baristore.store"]}
        pkg = _types.ModuleType("baristore")
        pkg.__path__ = []
        apple_pkg = _types.ModuleType("baristore.apple")
        apple_pkg.__path__ = []
        gsa_fake = _types.ModuleType("baristore.apple.gsa")
        http_fake = FakeHTTP()
        portal_fake = FakePortal()
        gsa_fake.login = lambda *a, **k: (SimpleNamespace(http=http_fake),
                                          SimpleNamespace())
        portal_fake_mod = _types.ModuleType("baristore.apple.portal")
        portal_fake_mod.Portal = lambda gs, account: portal_fake
        portal_fake._headers = lambda: {}
        store_fake = _types.ModuleType("baristore.store")
        store_fake.client = lambda: None
        apple_pkg.gsa = gsa_fake
        apple_pkg.portal = portal_fake_mod
        pkg.apple = apple_pkg
        sys.modules.update({"baristore": pkg, "baristore.apple": apple_pkg,
                            "baristore.apple.gsa": gsa_fake,
                            "baristore.apple.portal": portal_fake_mod,
                            "baristore.store": store_fake})
        try:
            with mock.patch.object(mod, "run_setup", fake_setup), \
                    mock.patch.object(mod, "run_check", fake_check), \
                    mock.patch("builtins.input", return_value="user@example.com"), \
                    mock.patch.object(mod.getpass, "getpass", return_value="pw"):
                self.assertEqual(mod.main([]), 0)
                self.assertEqual(calls, ["setup"])  # bare command = automatic setup
                calls.clear()
                with redirect_stdout(io.StringIO()):
                    self.assertEqual(mod.main(["--check"]), 0)
                self.assertEqual(calls, ["check"])
        finally:
            for k, v in saved.items():
                if v is None:
                    sys.modules.pop(k, None)
                else:
                    sys.modules[k] = v
            mod.run_setup, mod.run_check = real_setup, real_check


class AuthCompatibilityTests(unittest.TestCase):
    def test_new_four_arg_login(self):
        seen = []

        def login4(email, password, ask, status):
            seen.append(4)
            return "gs", "account"

        gsa = SimpleNamespace(login=login4)
        self.assertEqual(mod.call_gsa_login(gsa, "u@e.com", "pw", None, None, "client"),
                         ("gs", "account"))
        self.assertEqual(seen, [4])

    def test_legacy_five_arg_login(self):
        seen = []

        def login5(email, password, ask, status, client):
            seen.append(client)
            return "gs", "account"

        gsa = SimpleNamespace(login=login5)
        self.assertEqual(mod.call_gsa_login(gsa, "u@e.com", "pw", None, None, "client"),
                         ("gs", "account"))
        self.assertEqual(seen, ["client"])


if __name__ == "__main__":
    unittest.main()
