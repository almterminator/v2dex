#!/usr/bin/env python3
"""Build an in-place Android update by replacing only the Fox Go libraries.

The base APK must be the verified installed V2Dex Fox 1.1.7 artifact. The
replacement AAR must preserve mobile.Mobile's JNI API. Run zipalign and
apksigner with the existing app key after this staging step.
"""

import argparse
import hashlib
import json
from pathlib import Path
import struct
import zipfile


VERSION_OLD = "1.1.7"
VERSION_NEW = "1.1.8"
CODE_OLD = 18
CODE_NEW = 19
NATIVE = {
    "lib/arm64-v8a/libgojni.so": "jni/arm64-v8a/libgojni.so",
    "lib/armeabi-v7a/libgojni.so": "jni/armeabi-v7a/libgojni.so",
}


def update_manifest(original: bytes) -> bytes:
    data = bytearray(original)
    assert struct.unpack_from("<H", data)[0] == 3, "Expected binary Android XML"
    strings, positions = [], []
    offset = 8
    root = None
    while offset < len(data):
        kind, header, size = struct.unpack_from("<HHI", data, offset)
        assert size >= header and offset + size <= len(data)
        if kind == 1:
            count, _, flags, start, _ = struct.unpack_from("<IIIII", data, offset + 8)
            utf8 = bool(flags & 0x100)

            def length(pos, unit):
                if unit == 1:
                    value = data[pos]
                    return (((value & 127) << 8) | data[pos + 1], pos + 2) if value & 128 else (value, pos + 1)
                value = struct.unpack_from("<H", data, pos)[0]
                return (((value & 32767) << 16) | struct.unpack_from("<H", data, pos + 2)[0], pos + 4) if value & 32768 else (value, pos + 2)

            for index in range(count):
                pos = offset + start + struct.unpack_from("<I", data, offset + header + 4 * index)[0]
                length_chars, pos = length(pos, 1 if utf8 else 2)
                length_bytes, pos = length(pos, 1) if utf8 else (length_chars * 2, pos)
                encoding = "utf-8" if utf8 else "utf-16le"
                strings.append(bytes(data[pos:pos + length_bytes]).decode(encoding))
                positions.append((pos, length_bytes, encoding))
        elif kind == 0x102 and strings[struct.unpack_from("<I", data, offset + 20)[0]] == "manifest":
            attribute_start, attribute_size, count = struct.unpack_from("<HHH", data, offset + 24)
            root = {}
            for index in range(count):
                pos = offset + 16 + attribute_start + index * attribute_size
                name = strings[struct.unpack_from("<I", data, pos + 4)[0]]
                root[name] = (pos, data[pos + 15], struct.unpack_from("<I", data, pos + 16)[0])
        offset += size
    assert root and strings[root["package"][2]] == "com.v2dex"
    pos, kind, value = root["versionCode"]
    assert kind == 0x10 and value == CODE_OLD
    struct.pack_into("<I", data, pos + 16, CODE_NEW)
    name_pos, kind, value = root["versionName"]
    assert kind == 3 and strings[value] == VERSION_OLD
    indices = {value, struct.unpack_from("<I", data, name_pos + 8)[0]} - {0xffffffff}
    for index in indices:
        assert strings[index] == VERSION_OLD
        start, size, encoding = positions[index]
        replacement = VERSION_NEW.encode(encoding)
        assert len(replacement) == size
        data[start:start + size] = replacement
    return bytes(data)


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--core-aar", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--audit", type=Path, required=True)
    args = parser.parse_args()
    changes = {}
    with zipfile.ZipFile(args.base) as base, zipfile.ZipFile(args.core_aar) as core, zipfile.ZipFile(args.output, "w") as output:
        assert all(name in base.namelist() for name in NATIVE)
        assert all(name in core.namelist() for name in NATIVE.values())
        for entry in base.infolist():
            name = entry.filename
            upper = name.upper()
            if upper.startswith("META-INF/") and (upper.endswith((".RSA", ".DSA", ".EC", ".SF")) or upper == "META-INF/MANIFEST.MF"):
                continue
            old = base.read(name)
            if name == "AndroidManifest.xml":
                new = update_manifest(old)
            elif name in NATIVE:
                new = core.read(NATIVE[name])
            else:
                new = old
            output.writestr(entry, new)
            if new != old:
                changes[name] = {"oldSha256": digest(old), "newSha256": digest(new)}
    assert set(changes) == {"AndroidManifest.xml", *NATIVE}
    with zipfile.ZipFile(args.base) as base, zipfile.ZipFile(args.output) as output:
        for name in output.namelist():
            if name not in changes:
                assert base.read(name) == output.read(name), name
    audit = {
        "baseSha256": digest(args.base.read_bytes()),
        "coreAarSha256": digest(args.core_aar.read_bytes()),
        "versionName": VERSION_NEW,
        "versionCode": CODE_NEW,
        "changedPayloadEntries": changes,
        "allOtherPayloadsVerifiedUnchanged": True,
    }
    args.audit.write_text(json.dumps(audit, indent=2) + "\n")
    print(json.dumps(audit, indent=2))


if __name__ == "__main__":
    main()
