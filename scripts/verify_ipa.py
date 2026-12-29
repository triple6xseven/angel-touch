"""Inspect a local Angel Touch development IPA without extracting or running it.

Example: python3 scripts/verify_ipa.py app.ipa --version 0.3.29 --build 161
Optional --size and --sha256 pin known release bytes. This independent structural
check neither verifies signing nor establishes installability or provenance.
"""

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import stat
import struct
import unicodedata
import xml.parsers.expat
import zipfile
import zlib


APP = "Payload/AngelTouch.app/"
INFO = APP + "Info.plist"
EXE = APP + "AngelTouch"
ICON = APP + "AppIcon60x60@2x.png"
MIB = 1024 * 1024


def require(ok, message):
    if not ok:
        raise ValueError(message)


def members(archive):
    """Check all names, including implied parent directories, before reading."""
    entries = archive.infolist()
    require(0 < len(entries) <= 8192, "unexpected ZIP entry count")
    require(sum(item.file_size for item in entries) <= 512 * MIB, "expanded IPA too large")
    seen, files, directories = set(), set(), set()
    for item in entries:
        name = item.orig_filename
        require(name == item.filename and len(name) <= 1024 and "\\" not in name
                and all(ord(c) >= 32 for c in name), "unsafe archive name")
        require(name == "Payload/" or name.startswith(APP), "unexpected payload path")
        normalized = unicodedata.normalize("NFC", name.removesuffix("/")).casefold()
        parts = normalized.split("/")
        require(len(parts) <= 32 and all(p not in ("", ".", "..") and ":" not in p
                and not p.endswith((" ", ".")) for p in parts), "unsafe archive component")
        require(not any(p.endswith((".app", ".appex", ".mobileprovision", ".provisionprofile"))
                        for p in parts[2:]), "unexpected extension, app or provisioning profile")
        require(normalized not in seen, "duplicate archive name")
        seen.add(normalized)
        directories.update("/".join(parts[:i]) for i in range(1, len(parts)))
        directory = item.is_dir()
        (directories if directory else files).add(normalized)
        mode = item.external_attr >> 16
        require(stat.S_IFMT(mode) in (0, stat.S_IFDIR if directory else stat.S_IFREG),
                "link or special file in archive")
        require(not directory or item.file_size == 0, "data in a directory")
        require(not item.flag_bits & 1 and item.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED),
                "encrypted or unsupported entry")
        if name == EXE:
            require(item.create_system == 3 and mode & stat.S_IXUSR, "missing executable permission")
    require(not files.intersection(directories), "conflicting file and directory")
    require({INFO, EXE, ICON} <= {item.filename for item in entries if not item.is_dir()},
            "missing app metadata, executable or icon")
    return entries


class UniqueDictionary(dict):
    def __setitem__(self, key, value):
        require(key not in self, "duplicate property list key")
        super().__setitem__(key, value)


def metadata(data, version, build):
    info = plistlib.loads(data, dict_type=UniqueDictionary)
    expected = {
        "CFBundleIdentifier": "io.github.triple6xseven.zxctouch",
        "CFBundleDisplayName": "Angel Touch",
        "CFBundleExecutable": "AngelTouch",
        "CFBundlePackageType": "APPL",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        "MinimumOSVersion": "18.0",
    }
    require(isinstance(info, dict), "invalid property list")
    for key, value in expected.items():
        require(info.get(key) == value, f"unexpected {key}")
    icons = info.get("CFBundleIcons")
    primary = icons.get("CFBundlePrimaryIcon") if isinstance(icons, dict) else None
    require(isinstance(primary, dict) and primary.get("CFBundleIconName") == "AppIcon"
            and isinstance(primary.get("CFBundleIconFiles"), list)
            and "AppIcon60x60" in primary["CFBundleIconFiles"], "missing primary icon declaration")


def macho(data):
    """Check the current thin arm64 device executable and its entry point."""
    require(len(data) >= 32, "truncated Mach-O")
    magic, cpu, subtype, kind, count, size, _, _ = struct.unpack_from("<8I", data)
    require((magic, cpu, subtype, kind) == (0xfeedfacf, 0x100000c, 0, 2),
            "expected thin arm64 MH_EXECUTE")
    end = 32 + size
    require(0 < count <= 4096 and end <= len(data), "invalid Mach-O command table")
    start = 32
    target, entry, code = None, None, None
    for _ in range(count):
        require(start + 8 <= end, "truncated load command")
        cmd, length = struct.unpack_from("<II", data, start)
        require(length >= 8 and length % 8 == 0 and start + length <= end,
                "invalid load command length")
        if cmd == 0x32:  # LC_BUILD_VERSION
            require(target is None and length >= 24, "invalid build target")
            platform, minimum, sdk, tools = struct.unpack_from("<4I", data, start + 8)
            require(length == 24 + 8 * tools and platform == 2 and minimum == 0x120000
                    and sdk >= minimum, "expected iOS 18.0 device deployment")
            target = minimum
        elif cmd == 0x80000028:  # LC_MAIN
            require(entry is None and length == 24, "invalid main entry")
            entry, = struct.unpack_from("<Q", data, start + 8)
        elif cmd == 0x19:  # LC_SEGMENT_64
            require(length >= 72, "truncated segment")
            name, address, _, offset, size, _, prot, sections, _ = struct.unpack_from(
                "<16sQQQQIIII", data, start + 8)
            require(length == 72 + 80 * sections and offset + size <= len(data),
                    "segment outside executable")
            if name.rstrip(b"\0") == b"__TEXT":
                require(prot & 4 and offset == 0, "invalid executable segment")
                for i in range(sections):
                    section, parent, addr, nbytes, filepos = struct.unpack_from(
                        "<16s16sQQI", data, start + 72 + 80 * i)
                    if section.rstrip(b"\0") == b"__text":
                        require(code is None and parent == name and addr == address + filepos
                                and end <= filepos and filepos + nbytes <= size, "invalid code section")
                        code = (filepos, filepos + nbytes)
        start += length
    require(start == end and target and entry and code and entry % 4 == 0
            and code[0] <= entry <= code[1] - 4 and any(data[entry:entry + 4]),
            "missing or invalid iOS executable entry point")


def png(data):
    """Validate the 120x120 primary icon including optimized Xcode CgBI PNG."""
    require(data.startswith(b"\x89PNG\r\n\x1a\n"), "invalid PNG")
    apple, stride, compressed = False, None, bytearray()
    position = 8
    while position + 12 <= len(data):
        size, kind = struct.unpack_from(">I4s", data, position)
        end = position + 8 + size
        require(end + 4 <= len(data), "truncated icon chunk")
        checksum, = struct.unpack_from(">I", data, end)
        require(checksum == zlib.crc32(data[position + 4:end]), "invalid PNG checksum")
        payload = data[position + 8:end]
        if kind == b"CgBI":
            require(position == 8 and size == 4, "invalid optimized PNG")
            apple = True
        elif kind == b"IHDR":
            require(stride is None and size == 13, "invalid PNG header")
            width, height, depth, color, compression, filtering, interlace = struct.unpack(">IIBBBBB", payload)
            require((width, height, depth, compression, filtering, interlace) == (120, 120, 8, 0, 0, 0)
                    and color in (2, 6), "unexpected primary icon format")
            stride = 1 + width * (4 if color == 6 else 3)
        elif kind == b"IDAT":
            require(stride, "missing PNG header")
            compressed.extend(payload)
        elif kind == b"IEND":
            require(size == 0 and end + 4 == len(data) and stride and compressed, "invalid icon ending")
            decoder = zlib.decompressobj(-15 if apple else 15)
            raw = decoder.decompress(compressed, 120 * stride + 1)
            require(decoder.eof and not decoder.unused_data and len(raw) == 120 * stride
                    and all(f < 5 for f in raw[::stride]), "invalid icon pixel data")
            return
        position = end + 4
    raise ValueError("incomplete PNG")


def verify(ipa: Path, version: str, build: str, *, sha256=None, size=None) -> dict:
    require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", version)
            and re.fullmatch(r"[1-9][0-9]*", build), "invalid version or build argument")
    try:
        with ipa.open("rb") as stream:
            actual = stream.seek(0, 2)
            require(0 < actual <= 256 * MIB and (size is None or size == actual), "unexpected IPA size")
            stream.seek(0)
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
            require(sha256 is None or sha256.lower() == digest, "SHA-256 mismatch")
            stream.seek(0)
            with zipfile.ZipFile(stream) as archive:
                for item in members(archive):
                    name = item.filename
                    if name in (INFO, ICON, EXE):
                        limit = {INFO: MIB, ICON: 2 * MIB, EXE: 128 * MIB}[name]
                        require(0 < item.file_size <= limit, "unexpected app component size")
                        data = archive.read(item)  # ZipExtFile checks CRC at EOF.
                        if name == INFO:
                            metadata(data, version, build)
                        elif name == ICON:
                            png(data)
                        else:
                            macho(data)
                        del data
                    else:
                        with archive.open(item) as resource:
                            while resource.read(128 * 1024):
                                pass
    except (zipfile.BadZipFile, plistlib.InvalidFileException, xml.parsers.expat.ExpatError,
            zlib.error, EOFError, struct.error, NotImplementedError, RecursionError, OverflowError) as error:
        raise ValueError("invalid or corrupt IPA contents") from error
    return {"version": version, "build": build, "size": actual, "sha256": digest,
            "architecture": "arm64", "minimumOS": "18.0", "checks": "structure and CRC only"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--sha256")
    parser.add_argument("--size", type=int)
    args = parser.parse_args()
    try:
        result = verify(args.ipa, args.version, args.build, sha256=args.sha256, size=args.size)
    except (ValueError, OSError) as exc:
        parser.exit(1, f"IPA verification failed: {exc}\n")
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
