"""Generate AltStore Classic metadata from the actual unsigned IPA."""
import argparse
import datetime
import hashlib
import json
import plistlib
from pathlib import Path
import re
import zipfile

BUNDLE = "io.github.triple6xseven.angeltouch"
ROOT = "https://github.com/triple6xseven/angel-touch"


def source(ipa: Path, tag: str, commit: str) -> dict:
    if not re.fullmatch(r"angel-build-[1-9][0-9]*", tag):
        raise ValueError("invalid release tag")
    if not re.fullmatch(r"[a-f0-9]{40}", commit):
        raise ValueError("invalid release SHA")
    with zipfile.ZipFile(ipa) as z:
        matches = [name for name in z.namelist()
                   if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", name)]
        if len(matches) != 1 or any(".appex/" in name for name in z.namelist()):
            raise ValueError("expected exactly one app without extensions")
        info = plistlib.loads(z.read(matches[0]))
    version, build, minimum = (str(info[k]) for k in (
        "CFBundleShortVersionString", "CFBundleVersion", "MinimumOSVersion"))
    if (info["CFBundleIdentifier"] != BUNDLE or info["CFBundleDisplayName"] != "Angel Touch"
            or info.get("CFBundleExecutable") != "AngelTouch"):
        raise ValueError("unexpected application identity")
    if build != tag.removeprefix("angel-build-"):
        raise ValueError("tag and embedded build number differ")
    for value in (version, build, minimum):
        if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)*", value):
            raise ValueError("invalid embedded version")
    privacy = {k: v for k, v in info.items() if k.endswith("UsageDescription") and isinstance(v, str)}
    if "NSPhotoLibraryUsageDescription" not in privacy or "NSSpeechRecognitionUsageDescription" not in privacy:
        raise ValueError("expected declared media permissions")
    with ipa.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    icon = f"https://raw.githubusercontent.com/triple6xseven/angel-touch/{commit}/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
    return {
        "name": "Angel Touch", "identifier": BUNDLE + ".source",
        "subtitle": "Local-first video editor",
        "description": "Development builds signed on the user's own device via AltStore Classic.",
        "website": ROOT,
        "iconURL": icon, "tintColor": "#75EDC9", "apps": [{
            "name": "Angel Touch", "bundleIdentifier": BUNDLE,
            "developerName": "triple6xseven", "subtitle": "Local-first video editing",
            "localizedDescription": "Unsigned development IPA. AltStore Classic signs it with your Apple account.",
            "iconURL": icon, "category": "photo-video", "tintColor": "#75EDC9",
            "versions": [{
                "version": version, "buildVersion": build,
                "date": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                "localizedDescription": f"Verified CI build {commit[:7]}; SHA-256 {digest}.",
                "downloadURL": f"{ROOT}/releases/download/{tag}/Angel-Touch-unsigned.ipa",
                "size": ipa.stat().st_size, "minOSVersion": minimum,
            }],
            # Current unsigned app has no custom entitlements or extensions.
            "appPermissions": {"entitlements": [], "privacy": privacy},
        }], "news": [],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    parser.add_argument("tag")
    parser.add_argument("commit")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.write_text(json.dumps(source(args.ipa, args.tag, args.commit), indent=2) + "\n",
                           encoding="utf-8")


if __name__ == "__main__":
    main()
