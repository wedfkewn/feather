#!/bin/sh
# Run this on a Mac with the Xcode command-line tools and Python 3.
set -eu
cd "$(dirname "$0")/../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
python3 - "$work" <<'PY'
import pathlib, plistlib, stat, sys, zipfile
root = pathlib.Path(sys.argv[1])
info = plistlib.dumps({"CFBundleIdentifier": "example.test.FeatherFixture", "CFBundleVersion": "1"})
for name in ["valid-normal.ipa", "valid-upper.IPA", "valid-wrapped.ipa.zip", "valid-trollstore.tipa"]:
    with zipfile.ZipFile(root / name, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("Payload/Test.app/Info.plist", info)
        archive.writestr("Payload/Test.app/Test", "fixture")
with zipfile.ZipFile(root / "invalid-ordinary.zip", "w") as archive:
    archive.writestr("hello.txt", "not an app")
(root / "invalid-truncated.ipa").write_bytes((root / "valid-normal.ipa").read_bytes()[:-9])
for name, rogue in [("invalid-escape.ipa", "../escape"), ("invalid-backslash.ipa", r"Payload\../escape"), ("invalid-absolute.ipa", "/outside")]:
    with zipfile.ZipFile(root / name, "w") as archive:
        archive.writestr("Payload/Test.app/Info.plist", info)
        archive.writestr(rogue, "bad path")
with zipfile.ZipFile(root / "invalid-symlink.ipa", "w") as archive:
    archive.writestr("Payload/Test.app/Info.plist", info)
    link = zipfile.ZipInfo("Payload/Test.app/linked")
    link.create_system = 3
    link.external_attr = (stat.S_IFLNK | 0o777) << 16
    archive.writestr(link, "/outside")
with zipfile.ZipFile(root / "invalid-collision.ipa", "w") as archive:
    archive.writestr("Payload/Test.app/Info.plist", info)
    archive.writestr("Payload/Test.app/INFO.PLIST", info)
PY
swiftc -module-cache-path "$work/module-cache" -swift-version 5 Feather/Utilities/Handlers/ExternalIPAArchive.swift Tests/ExternalIPA/main.swift -o "$work/preflight"
"$work/preflight" "$work"/*.ipa "$work"/*.IPA "$work"/*.tipa "$work"/*.zip
