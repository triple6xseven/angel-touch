"""Independent offline structural checks. Fixtures are intentionally non-runnable."""
import hashlib
from pathlib import Path
import plistlib
import stat
import struct
import tempfile
import unittest
import warnings
import zipfile
import zlib

from verify_ipa import verify


APP = "Payload/AngelTouch.app/"
VERSION = "0.3.29"
BUILD = "161"


def executable(platform=2, minimum=0x120000):
    # Minimal Mach-O structure only, not a launch or signing fixture.
    segment = struct.pack("<II16sQQQQIIII", 0x19, 152, b"__TEXT", 0x100000000,
                          4096, 0, 4096, 5, 5, 1, 0)
    section = struct.pack("<16s16sQQ8I", b"__text", b"__TEXT", 0x100000400,
                          64, 1024, 2, 0, 0, 0x80000400, 0, 0, 0)
    target = struct.pack("<6I", 0x32, 24, platform, minimum, 0x1a0000, 0)
    main = struct.pack("<IIQQ", 0x80000028, 24, 1024, 0)
    commands = segment + section + target + main
    header = struct.pack("<8I", 0xfeedfacf, 0x100000c, 0, 2, 3, len(commands), 0x200085, 0)
    return (header + commands).ljust(1024, b"\0") + b"\x55" * 64 + bytes(3008)


def icon(width=120):
    def chunk(name, data):
        return (struct.pack(">I", len(data)) + name + data
                + struct.pack(">I", zlib.crc32(name + data)))

    header = struct.pack(">IIBBBBB", width, width, 8, 6, 0, 0, 0)
    scanlines = (b"\0" + b"\x00\xaa\x88\xff" * width) * width
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(scanlines)) + chunk(b"IEND", b""))


class VerifyIPATests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "fixture.ipa"
        self.info = {
            "CFBundleIdentifier": "io.github.triple6xseven.zxctouch",
            "CFBundleExecutable": "AngelTouch", "CFBundleDisplayName": "Angel Touch",
            "CFBundleShortVersionString": VERSION, "CFBundleVersion": BUILD,
            "MinimumOSVersion": "18.0", "CFBundlePackageType": "APPL",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "CFBundleIcons": {"CFBundlePrimaryIcon": {"CFBundleIconFiles": ["AppIcon60x60"],
                                                      "CFBundleIconName": "AppIcon"}},
        }

    def write(self, *, exe=None, png=None, extra=(), mode=0o755, plist_only=False):
        with warnings.catch_warnings(), zipfile.ZipFile(self.path, "w") as archive:
            warnings.simplefilter("ignore", UserWarning)
            archive.writestr(APP + "Info.plist", plistlib.dumps(self.info, fmt=plistlib.FMT_BINARY))
            if not plist_only:
                info = zipfile.ZipInfo(APP + "AngelTouch")
                info.create_system = 3
                info.external_attr = (stat.S_IFREG | mode) << 16
                archive.writestr(info, executable() if exe is None else exe)
                archive.writestr(APP + "AppIcon60x60@2x.png", icon() if png is None else png)
                archive.writestr(APP + "Localizable.strings", b"crc control")
            for name in extra:
                archive.writestr(name, b"extra")

    def check_rejected(self, **kwargs):
        self.write(**kwargs)
        with self.assertRaises(ValueError):
            verify(self.path, VERSION, BUILD)

    def test_digest_size_and_matching_identity(self):
        self.write()
        before = self.path.read_bytes()
        digest = hashlib.sha256(before).hexdigest()
        result = verify(self.path, VERSION, BUILD, sha256=digest, size=len(before))
        self.assertEqual(result["sha256"], digest)
        self.assertEqual(result["size"], len(before))
        self.assertEqual(self.path.read_bytes(), before)
        for kwargs in ({"sha256": "0" * 64}, {"size": 1}):
            with self.subTest(kwargs=kwargs), self.assertRaises(ValueError):
                verify(self.path, VERSION, BUILD, **kwargs)

    def test_plist_only_and_wrong_identity(self):
        self.check_rejected(plist_only=True)
        for key, bad in [
            ("CFBundleIdentifier", "other"), ("CFBundleDisplayName", "Other"),
            ("CFBundleExecutable", "../AngelTouch"), ("CFBundlePackageType", "FMWK"),
            ("CFBundleShortVersionString", "0.3.30"), ("CFBundleVersion", "160"),
            ("CFBundleVersion", 161), ("MinimumOSVersion", "17.0"), ("MinimumOSVersion", "18.1"),
            ("CFBundleSupportedPlatforms", ["iPhoneSimulator"]), ("CFBundleIcons", {}),
        ]:
            with self.subTest(key=key, bad=bad):
                previous = self.info[key]
                self.info[key] = bad
                self.check_rejected()
                self.info[key] = previous

    def test_wrong_cpu_simulator_missing_entry_or_truncated_macho(self):
        self.check_rejected(exe=b"")
        self.check_rejected(exe=executable()[:1024])
        self.check_rejected(exe=executable(platform=7))
        self.check_rejected(exe=executable(minimum=0x110000))
        self.check_rejected(mode=0o644)
        for offset, value in [(0, 0xcafebabe), (4, 0x1000007), (8, 2), (12, 6), (16, 0),
                              (20, 0xfffffff8), (36, 0), (208, 0), (216, 32)]:
            with self.subTest(offset=offset):
                data = bytearray(executable())
                struct.pack_into("<I", data, offset, value)
                self.check_rejected(exe=data)

    def test_unsafe_duplicate_or_conflicting_entries(self):
        symlink = zipfile.ZipInfo(APP + "link")
        symlink.create_system = 3
        symlink.external_attr = (stat.S_IFLNK | 0o777) << 16
        for extra in [
            [APP + "../other"], [APP + "part//name"], [APP + "."],
            [APP + "Info.plist"], [APP + "info.plist"], [APP + "icon:stream"],
            [APP + "AngelTouch/a"], [APP + "e\u0301", APP + "\xe9"], [symlink],
            ["/etc/passwd"], ["Payload/Other.app/Info.plist"], [APP + "sub.appex/Info.plist"],
            [APP + "nested.app/binary"], [APP + "embedded.mobileprovision"],
            [APP + "other/EMBEDDED.MOBILEPROVISION"],
        ]:
            with self.subTest(extra=extra):
                self.check_rejected(extra=extra)

    def test_raw_unsafe_names_avoid_writer_normalization(self):
        # Windows ZipFile.writestr normalizes backslashes on creation.
        for separator in [b"\\", b"\0"]:
            self.write(extra=[APP + "bad_name"])
            data = self.path.read_bytes().replace(b"bad_name", b"bad" + separator + b"name")
            self.path.write_bytes(data)
            with self.assertRaises(ValueError):
                verify(self.path, VERSION, BUILD)

    def test_png_not_only_name_or_signature(self):
        for data in (b"", b"\x89PNG\r\n\x1a\n", icon(60), icon()[:-1], icon()[:-4] + bytes(4)):
            self.check_rejected(png=data)

    def test_checks_crc_of_unrelated_resource_and_rejects_bad_zip(self):
        self.write()
        self.path.write_bytes(self.path.read_bytes().replace(b"crc control", b"bad control"))
        with self.assertRaises(ValueError):
            verify(self.path, VERSION, BUILD)
        self.path.write_bytes(b"not an archive")
        with self.assertRaises(ValueError):
            verify(self.path, VERSION, BUILD)


if __name__ == "__main__":
    unittest.main()
