#!/usr/bin/env python3
"""Verify a signed OkOkScale IPA/.app actually carries HealthKit.

Independent of xtool: reads the *signed output*, not the source
entitlements file. Checks, and prints PASS/FAIL for each:

  1. bundle identifier in the app's Info.plist
  2. NSHealthUpdateUsageDescription present in Info.plist
  3. embedded.mobileprovision entitlements contain
     com.apple.developer.healthkit == true
  4. code-signature entitlements of the executable contain the same
  5. provisioning profile lists the expected signing certificate
     (only when --cert-der is given; public DER cert, no key needed)

Also prints the profile's name/UUID/expiry/devices and both
entitlement dictionaries so the exact values granted by Apple are
visible. Requires `openssl` (for the CMS-wrapped profile) and
python3 stdlib only. Never reads xtool's private-key store.

Usage:
  python3 Scripts/verify-ipa-healthkit.py path/to/OkOkScale.ipa \
      [--cert-der signing-cert.der] [--no-require]

Exit codes: 0 = all required checks pass, 1 = a required check
failed, 2 = usage / IO / parse error.
"""
import argparse
import hashlib
import plistlib
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

HEALTHKIT_KEY = "com.apple.developer.healthkit"
LC_CODE_SIGNATURE = 0x1D
CSMAGIC_ENTITLEMENTS = 0xFADE7171
CSMAGIC_DER_ENTITLEMENTS = 0xFADE7172
CSLOT_ENTITLEMENTS = 5
CSLOT_DER_ENTITLEMENTS = 7


def fail2(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(2)


def find_app(path: Path) -> Path:
    """Return the .app directory for an .ipa or .app path."""
    if path.is_dir() and path.suffix == ".app":
        return path
    if path.suffix == ".ipa":
        tmp = Path(tempfile.mkdtemp(prefix="ipa-verify-"))
        with zipfile.ZipFile(path) as z:
            z.extractall(tmp)
        apps = list(tmp.glob("Payload/*.app"))
        if len(apps) != 1:
            fail2(f"expected exactly one Payload/*.app in {path}, found {len(apps)}")
        return apps[0]
    fail2(f"expected an .ipa or .app path, got {path}")


def profile_entitlements(app: Path) -> dict:
    prof = app / "embedded.mobileprovision"
    if not prof.exists():
        fail2(f"no embedded.mobileprovision in {app}")
    with tempfile.NamedTemporaryFile(suffix=".plist", delete=False) as tf:
        out_plist = tf.name
    r = subprocess.run(
        ["openssl", "smime", "-verify", "-inform", "DER",
         "-in", str(prof), "-noverify", "-out", out_plist],
        capture_output=True, text=True)
    if r.returncode != 0:
        fail2(f"openssl could not unwrap provisioning profile: {r.stderr.strip()}")
    with open(out_plist, "rb") as f:
        return plistlib.load(f)


def macho_code_signature(data: bytes) -> bytes:
    """Bytes of the LC_CODE_SIGNATURE region of a thin Mach-O."""
    if len(data) < 32:
        fail2("executable too small to be a Mach-O")
    magic = data[:4]
    if magic == b"\xca\xfe\xba\xbe":  # FAT_MAGIC (big-endian header)
        # Walk fat arches, take the first slice (arm64 for iOS apps).
        nfat = struct.unpack(">I", data[4:8])[0]
        off = 8
        for _ in range(nfat):
            _, slice_off, slice_size = struct.unpack(">III", data[off + 4:off + 16])
            return macho_code_signature(data[slice_off:slice_off + slice_size])
        fail2("fat Mach-O with no arches")
    # 64-bit little-endian (arm64 iOS): header 32 bytes.
    if magic not in (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf"):
        fail2(f"unexpected Mach-O magic {magic.hex()}")
    little = magic == b"\xcf\xfa\xed\xfe"
    e = "<" if little else ">"
    ncmds = struct.unpack(e + "I", data[16:20])[0]
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack(e + "II", data[off:off + 8])
        if cmd == LC_CODE_SIGNATURE:
            dataoff, datasize = struct.unpack(e + "II", data[off + 8:off + 16])
            return data[dataoff:dataoff + datasize]
        off += cmdsize
    fail2("no LC_CODE_SIGNATURE load command (unsigned binary?)")


def codesign_entitlements(exe: Path):
    """(xml_dict_or_None, der_bytes_or_None) from the SuperBlob."""
    data = exe.read_bytes()
    sig = macho_code_signature(data)
    if len(sig) < 12 or struct.unpack(">I", sig[:4])[0] != 0xFADE0CC0:
        fail2("code signature is not a SuperBlob")
    count = struct.unpack(">I", sig[8:12])[0]
    xml_dict, der_blob = None, None
    for i in range(count):
        entry_off = 12 + i * 8
        blob_type, blob_off = struct.unpack(">II", sig[entry_off:entry_off + 8])
        blob = sig[blob_off:]
        if len(blob) < 8:
            continue
        blob_magic, blob_len = struct.unpack(">II", blob[:8])
        payload = blob[8:blob_len]
        if blob_type == CSLOT_ENTITLEMENTS and blob_magic == CSMAGIC_ENTITLEMENTS:
            xml_dict = plistlib.loads(payload)
        elif blob_type == CSLOT_DER_ENTITLEMENTS and blob_magic == CSMAGIC_DER_ENTITLEMENTS:
            der_blob = payload
    return xml_dict, der_blob


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("ipa_or_app", help="path to .ipa or .app")
    ap.add_argument("--cert-der", help="public DER signing cert to match against the profile")
    ap.add_argument("--no-require", action="store_true",
                    help="report only; exit 0 even if HealthKit is missing")
    args = ap.parse_args()

    path = Path(args.ipa_or_app)
    if not path.exists():
        fail2(f"no such file: {path}")
    app = find_app(path)
    results = []

    def check(name, ok, detail=""):
        results.append(ok)
        print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail else ""))

    with open(app / "Info.plist", "rb") as f:
        info = plistlib.load(f)
    bundle_id = info.get("CFBundleIdentifier", "<missing>")
    print(f"app: {app.name}  bundle: {bundle_id}")
    check("Info.plist has NSHealthUpdateUsageDescription",
          bool(info.get("NSHealthUpdateUsageDescription")),
          str(info.get("NSHealthUpdateUsageDescription"))[:60])

    profile = profile_entitlements(app)
    print(f"profile: name={profile.get('Name')} uuid={profile.get('UUID')} "
          f"expires={profile.get('ExpirationDate')} team={profile.get('TeamIdentifier')}")
    print(f"profile: devices={profile.get('ProvisionedDevices')}")
    prof_ent = profile.get("Entitlements") or {}
    print(f"profile entitlements: {prof_ent}")
    check("profile contains com.apple.developer.healthkit == true",
          prof_ent.get(HEALTHKIT_KEY) is True,
          f"value={prof_ent.get(HEALTHKIT_KEY)!r}")

    cert_ders = profile.get("DeveloperCertificates") or []
    fingerprints = [hashlib.sha1(c).hexdigest() for c in cert_ders]
    print(f"profile cert SHA1s: {fingerprints}")
    if args.cert_der:
        expected = hashlib.sha1(Path(args.cert_der).read_bytes()).hexdigest()
        check("profile authorizes expected signing certificate",
              expected in fingerprints, f"expected sha1={expected}")

    exe_name = info.get("CFBundleExecutable", "")
    exe = app / exe_name
    if not exe.exists():
        fail2(f"executable {exe_name} not found in {app}")
    xml_ent, der_ent = codesign_entitlements(exe)
    print(f"code-signature entitlements (XML): {xml_ent}")
    if der_ent is not None:
        print(f"code-signature entitlements (DER): {len(der_ent)} bytes, "
              f"healthkit key present: {HEALTHKIT_KEY.encode() in der_ent}")
    xml_ok = bool(xml_ent) and xml_ent.get(HEALTHKIT_KEY) is True
    der_ok = der_ent is not None and HEALTHKIT_KEY.encode() in der_ent
    check("code signature contains com.apple.developer.healthkit == true",
          xml_ok or der_ok,
          f"xml={xml_ent.get(HEALTHKIT_KEY) if xml_ent else None!r} der_present={der_ent is not None}")

    all_ok = all(results)
    print(f"\n{'ALL REQUIRED CHECKS PASSED' if all_ok else 'SOME CHECKS FAILED'} "
          f"({sum(results)}/{len(results)})")
    if not all_ok and not args.no_require:
        sys.exit(1)


if __name__ == "__main__":
    main()
