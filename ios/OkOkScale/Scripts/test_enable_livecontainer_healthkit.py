#!/usr/bin/env python3
"""Mocked-HTTP tests for enable-livecontainer-healthkit.py.

No network, no credentials, no BariStore import: the script's
`run()` orchestration is driven with fake portal/HTTP objects that
record every request. These tests prove the read-only guarantees
that were violated by the pre-fix control flow (where
`--show-profile` could fall through to the ENABLE prompt):

1. --show-profile with HEALTHKIT absent never sends a create POST.
2. Default mode with HEALTHKIT absent never sends a create POST.
3. --enable without the exact `ENABLE` confirmation never POSTs.
4. --enable with confirmation sends exactly one create request,
   through the xtool ds2 shape (developerservices2 base, teamId
   inside urlEncodedQueryParams for GET, attributes.teamId POST).
5. Team ID is present in both proxy GET body and POST attributes.
6. App ID / team mismatches abort before any v1 call.
Plus: mutually exclusive modes, web-session capability shape
parsing, and GET-failure short-circuit (no mutation attempt).
"""
import importlib.util
import io
import json
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from types import SimpleNamespace

SCRIPT = Path(__file__).with_name("enable-livecontainer-healthkit.py")
spec = importlib.util.spec_from_file_location("enable_hk", SCRIPT)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

TEAM = mod.TEAM_ID
APPID = mod.EXPECT_APPID_ID
CREATE_URL = mod.DS2_BASE + mod.BUNDLE_ID_CAPABILITIES_PATH
LIST_URL = mod.DS2_BASE + mod.bundle_capabilities_path(APPID)


class FakeResponse:
    def __init__(self, status, body_obj=None, raw=None):
        self.status = status
        self._raw = raw if raw is not None else json.dumps(body_obj or {}).encode()

    @property
    def ok(self):
        return 200 <= self.status < 300

    def read(self):
        return self._raw


class FakeHTTP:
    """Records every request; routes capability list/create."""

    def __init__(self, caps_body, caps_status=200, create_status=201):
        self.calls = []  # (url, headers_copy, body_bytes)
        self.caps_body = caps_body
        self.caps_status = caps_status
        self.create_status = create_status

    def post(self, url, headers=None, body=None, **_kw):
        self.calls.append((url, dict(headers or {}), body or b""))
        if url == LIST_URL:
            return FakeResponse(self.caps_status, self.caps_body)
        if url == CREATE_URL:
            return FakeResponse(self.create_status,
                                {"data": {"id": "newcap1", "type": "bundleIdCapabilities"}})
        raise AssertionError(f"unexpected URL: {url}")

    # Any non-POST transport use is a test failure by construction:
    # the fixed script must only ever POST (proxy) on this transport.
    def get(self, *a, **k):
        raise AssertionError("direct GET must not be used (403 team selection)")

    def creates(self):
        """Capability-create requests: POST to the create path
        WITHOUT the GET method-override header."""
        out = []
        for url, headers, body in self.calls:
            if url == CREATE_URL and _header(headers, "X-HTTP-Method-Override") is None:
                out.append((url, headers, body))
        return out

    def proxy_gets(self):
        return [(u, h, b) for (u, h, b) in self.calls
                if _header(h, "X-HTTP-Method-Override") == "GET"]


def _header(headers, name):
    for k, v in headers.items():
        if k.lower() == name.lower():
            return v
    return None


class FakePortal:
    def __init__(self, team_ids=None, app_id=None, identifier=None):
        self._teams = [SimpleNamespace(id=t) for t in
                       (team_ids if team_ids is not None else [TEAM])]
        self._app = SimpleNamespace(
            id=app_id or APPID,
            identifier=identifier or mod.BUNDLE_ID,
            name="LiveContainer")
        self.profile_calls = 0

    def teams(self):
        return self._teams

    def app_ids(self, team_id):
        return [self._app]

    def certificate_list(self, team_id):
        return []

    def profile(self, team_id, app):
        self.profile_calls += 1
        return b"unused-der"


def make_args(*argv):
    return mod.build_parser().parse_args(list(argv))


def run_with(caps_body, argv, confirm="ENABLE", caps_status=200,
             team_ids=None, app_id=None, profile_ent=None):
    http = FakeHTTP(caps_body, caps_status=caps_status)
    portal = FakePortal(team_ids=team_ids, app_id=app_id)
    inspector_calls = []

    def inspector(portal_, team_id, app, out_path, out):
        inspector_calls.append(True)
        return profile_ent if profile_ent is not None else {
            "com.apple.developer.healthkit": True}

    confirm_calls = []

    def confirm_fn():
        confirm_calls.append(True)
        return confirm

    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = mod.run(make_args(*argv), http, portal,
                     make_headers=lambda: {}, confirm_fn=confirm_fn,
                     out=print, profile_inspector=inspector)
    return rc, http, portal, inspector_calls, confirm_calls, buf.getvalue()


ABSENT = {"data": []}
PRESENT_JWT = {"data": [{"id": "cap1", "attributes": {
    "capabilityType": "HEALTHKIT", "enabled": True}}]}
PRESENT_WEB = {"data": [{"id": "FW3Q33UC49_HEALTHKIT", "attributes": {
    "ownerType": "BUNDLE"}}]}


class ReadOnlyGuarantees(unittest.TestCase):
    def test_show_profile_absent_never_creates(self):
        # Regression test for the pre-fix fall-through bug.
        rc, http, _p, inspected, _c, _o = run_with(
            ABSENT, ["--show-profile"],
            profile_ent={"com.apple.developer.healthkit": False})
        self.assertEqual(http.creates(), [])
        self.assertEqual(len(inspected), 1)  # profile was inspected (read-only)
        self.assertEqual(rc, 0)  # report-only mode

    def test_default_absent_never_creates(self):
        rc, http, _p, inspected, _c, _o = run_with(ABSENT, [])
        self.assertEqual(http.creates(), [])
        self.assertEqual(inspected, [])  # no profile download in default mode
        self.assertEqual(rc, 0)

    def test_enable_without_exact_confirmation_never_creates(self):
        for bad in ("enable", "yes", "", "ENABLE "):
            rc, http, _p, _i, confirm_calls, _o = run_with(
                ABSENT, ["--enable"], confirm=bad)
            self.assertEqual(http.creates(), [], f"confirm={bad!r} must not POST")
            self.assertEqual(rc, 2)
            self.assertEqual(len(confirm_calls), 1)

    def test_enable_confirmed_exactly_one_create(self):
        rc, http, _p, inspected, _c, _o = run_with(ABSENT, ["--enable"])
        creates = http.creates()
        self.assertEqual(len(creates), 1)
        url, headers, body = creates[0]
        self.assertEqual(url, CREATE_URL)
        self.assertEqual(_header(headers, "Content-Type"), "application/vnd.api+json")
        self.assertEqual(_header(headers, "Accept"), "application/vnd.api+json")
        self.assertIsNone(_header(headers, "X-Requested-With"))  # ds2 shape: not sent
        self.assertIsNone(_header(headers, "X-HTTP-Method-Override"))
        payload = json.loads(body)
        attrs = payload["data"]["attributes"]
        self.assertEqual(attrs["capabilityType"], "HEALTHKIT")
        self.assertEqual(attrs["settings"], [])
        self.assertEqual(attrs["teamId"], TEAM)
        rel = payload["data"]["relationships"]
        self.assertEqual(rel["bundleId"]["data"]["id"], APPID)
        self.assertEqual(rel["capability"]["data"]["id"], "HEALTHKIT")
        self.assertEqual(len(inspected), 1)
        self.assertEqual(rc, 0)

    def test_team_id_present_in_proxy_requests(self):
        _rc, http, _p, _i, _c, _o = run_with(ABSENT, ["--enable"])
        gets = http.proxy_gets()
        self.assertEqual(len(gets), 1)
        url, headers, body = gets[0]
        self.assertEqual(url, LIST_URL)
        self.assertEqual(_header(headers, "X-HTTP-Method-Override"), "GET")
        self.assertEqual(_header(headers, "Accept"), "application/vnd.api+json")
        parsed = json.loads(body)
        # xtool ds2 shape: teamId inside the encoded query, no sibling key.
        self.assertNotIn("teamId", parsed)
        import urllib.parse as _up
        self.assertEqual(_up.parse_qs(parsed["urlEncodedQueryParams"]),
                         {"teamId": [TEAM]})

    def test_appid_mismatch_aborts_before_any_v1_call(self):
        rc, http, _p, _i, _c, _o = run_with(
            ABSENT, ["--enable"], app_id="WRONGID000")
        self.assertEqual(rc, 2)
        self.assertEqual(http.calls, [])

    def test_team_mismatch_aborts_before_any_v1_call(self):
        rc, http, _p, _i, _c, _o = run_with(
            ABSENT, ["--enable"], team_ids=["OTHERTEAM1"])
        self.assertEqual(rc, 2)
        self.assertEqual(http.calls, [])

    def test_enable_and_show_profile_are_mutually_exclusive(self):
        with self.assertRaises(SystemExit):
            mod.build_parser().parse_args(["--enable", "--show-profile"])

    def test_web_session_shape_counts_as_present(self):
        rc, http, _p, inspected, confirm_calls, _o = run_with(
            PRESENT_WEB, ["--enable"])
        self.assertEqual(http.creates(), [])
        self.assertEqual(confirm_calls, [])  # never prompted: already enabled
        self.assertEqual(len(inspected), 1)
        self.assertEqual(rc, 0)

    def test_jwt_shape_counts_as_present(self):
        rc, http, _p, _i, _c, _o = run_with(PRESENT_JWT, [])
        self.assertEqual(http.creates(), [])
        self.assertEqual(rc, 0)

    def test_get_failure_never_mutates(self):
        # Even in --enable mode with confirmation ready, a failed
        # capability list must short-circuit before any create.
        rc, http, _p, _i, confirm_calls, _o = run_with(
            ABSENT, ["--enable"], caps_status=403)
        self.assertEqual(rc, 1)
        self.assertEqual(http.creates(), [])
        self.assertEqual(confirm_calls, [])

    def test_proxy_helpers_override_plist_accept_and_content_type(self):
        # Regression: BariStore base headers seed Accept/Content-Type
        # as text/x-xml-plist; the v1 proxy must override BOTH to
        # JSON:API or Apple answers 406 (observed live).
        plist_headers = lambda: {  # noqa: E731 - fresh copy per call
            "Content-Type": "text/x-xml-plist",
            "Accept": "text/x-xml-plist",
        }
        http = FakeHTTP(ABSENT)
        status, _p, _r = mod.ds2_proxy_get(
            http, plist_headers, TEAM, mod.bundle_capabilities_path(APPID))
        self.assertEqual(status, 200)
        _u, headers, _b = http.calls[-1]
        self.assertEqual(_header(headers, "Content-Type"), "application/vnd.api+json")
        self.assertEqual(_header(headers, "Accept"), "application/vnd.api+json")
        self.assertEqual(_header(headers, "X-HTTP-Method-Override"), "GET")
        self.assertIsNone(_header(headers, "X-Requested-With"))  # ds2 shape
        # ds2 base + teamId inside encoded query (xtool shape).
        self.assertEqual(http.calls[-1][0], LIST_URL)
        import urllib.parse as _up2
        self.assertEqual(
            _up2.parse_qs(json.loads(http.calls[-1][2])["urlEncodedQueryParams"]),
            {"teamId": [TEAM]})

        http2 = FakeHTTP(ABSENT)
        status2, _p2, _r2 = mod.ds2_proxy_post(
            http2, plist_headers, TEAM, mod.BUNDLE_ID_CAPABILITIES_PATH,
            mod.create_payload(APPID))
        self.assertEqual(status2, 201)
        _u2, headers2, body2 = http2.calls[-1]
        self.assertEqual(_header(headers2, "Content-Type"), "application/vnd.api+json")
        self.assertEqual(_header(headers2, "Accept"), "application/vnd.api+json")
        self.assertIsNone(_header(headers2, "X-Requested-With"))  # ds2 shape
        self.assertEqual(http2.calls[-1][0], CREATE_URL)
        self.assertIsNone(_header(headers2, "X-HTTP-Method-Override"))
        self.assertEqual(json.loads(body2)["data"]["attributes"]["teamId"], TEAM)

    def test_run_flow_sends_jsonapi_accept(self):
        # End-to-end through run(): even with plist-seeded base
        # headers, every recorded request advertises JSON:API.
        http = FakeHTTP(ABSENT)

        def plist_headers():
            return {"Content-Type": "text/x-xml-plist",
                    "Accept": "text/x-xml-plist"}

        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = mod.run(make_args("--show-profile"), http, FakePortal(),
                         make_headers=plist_headers,
                         confirm_fn=lambda: "ENABLE",
                         out=print,
                         profile_inspector=lambda *a, **k: {
                             "com.apple.developer.healthkit": False})
        self.assertEqual(rc, 0)
        self.assertTrue(http.calls)
        for _u, headers, _b in http.calls:
            self.assertEqual(_header(headers, "Accept"), "application/vnd.api+json")
            self.assertEqual(_header(headers, "Content-Type"), "application/vnd.api+json")
        self.assertEqual(http.creates(), [])

    def test_print_payload_offline(self):
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = mod.main(["--print-payload"])
        out = buf.getvalue()
        self.assertEqual(rc, 0)
        self.assertIn(mod.DS2_BASE, out)
        self.assertIn(f'"urlEncodedQueryParams": "teamId={TEAM}"', out)
        self.assertIn(f'"teamId": "{TEAM}"', out)
        self.assertIn("HEALTHKIT", out)


class CapabilityParsing(unittest.TestCase):
    """Identification from real API shapes (live captures:
    list entry `HDCBSXJV7T_APP_GROUPS` type=None;
    create response id `HDCBSXJV7T_HEALTHKIT`)."""

    def test_healthkit_via_capability_type(self):
        caps = mod.parse_capabilities(PRESENT_JWT["data"])
        self.assertEqual(caps[0]["type"], "HEALTHKIT")
        self.assertEqual(caps[0]["type_source"], "attribute")
        self.assertIs(caps[0]["enabled"], True)
        self.assertTrue(mod.healthkit_present(caps))

    def test_healthkit_via_resource_id_suffix(self):
        caps = mod.parse_capabilities(
            [{"id": "HDCBSXJV7T_HEALTHKIT", "attributes": {"ownerType": "BUNDLE"}}])
        self.assertEqual(caps[0]["type"], "HEALTHKIT")
        self.assertEqual(caps[0]["type_source"], "id-suffix")
        self.assertIsNone(caps[0]["enabled"])  # omitted, not explicit
        self.assertTrue(mod.healthkit_present(caps))

    def test_app_groups_via_resource_id_suffix(self):
        # Exact shape from the successful live list response.
        caps = mod.parse_capabilities(
            [{"id": "HDCBSXJV7T_APP_GROUPS", "attributes": {"ownerType": "BUNDLE"}}])
        self.assertEqual(caps[0]["type"], "APP_GROUPS")
        self.assertEqual(caps[0]["type_source"], "id-suffix")
        self.assertFalse(mod.healthkit_present(caps))

    def test_attribute_wins_over_id_suffix(self):
        caps = mod.parse_capabilities([{
            "id": "HDCBSXJV7T_HEALTHKIT",
            "attributes": {"capabilityType": "GAME_CENTER"}}])
        self.assertEqual(caps[0]["type"], "GAME_CENTER")
        self.assertEqual(caps[0]["type_source"], "attribute")
        self.assertFalse(mod.healthkit_present(caps))

    def test_missing_or_malformed_identifiers(self):
        malformed = [{}, {"id": None}, {"id": ""}, {"id": "NOUNDERSCORE"},
                     {"id": "x_"}, {"id": 123, "attributes": "bogus"},
                     "not-a-dict", None]
        caps = mod.parse_capabilities(malformed)  # must not raise
        self.assertEqual(len(caps), len(malformed))
        for cap in caps:
            self.assertIsNone(cap["type"])
            self.assertEqual(cap["attributes"], {})
        self.assertFalse(mod.healthkit_present(caps))

    def test_enabled_omitted_vs_explicit_false(self):
        omitted = mod.parse_capabilities(
            [{"id": "HDCBSXJV7T_HEALTHKIT", "attributes": {}}])
        self.assertIsNone(omitted[0]["enabled"])  # omitted (None)
        self.assertTrue(mod.healthkit_present(omitted))  # existence implies enabled

        explicit_false = mod.parse_capabilities([{
            "id": "HDCBSXJV7T_HEALTHKIT",
            "attributes": {"capabilityType": "HEALTHKIT", "enabled": False}}])
        self.assertIs(explicit_false[0]["enabled"], False)
        self.assertFalse(mod.healthkit_present(explicit_false))

    def test_diagnostics_print_full_fields(self):
        _rc, http, _p, _i, _c, out = run_with(
            PRESENT_WEB, ["--show-profile"],
            profile_ent={"com.apple.developer.healthkit": True})
        self.assertIn("via id-suffix", out)
        self.assertIn("enabled=omitted", out)
        self.assertIn("FW3Q33UC49_HEALTHKIT", out)
        self.assertIn("ownerType", out)  # raw attributes are printed
        self.assertEqual(http.creates(), [])  # still strictly read-only


if __name__ == "__main__":
    unittest.main()
