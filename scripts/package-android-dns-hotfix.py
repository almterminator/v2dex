#!/usr/bin/env python3
"""Overlay a source-built Hermes bundle while preserving the installed native APK.

The supported base is com.v2dex 1.0.6 (code 7). The output must subsequently be
zipaligned and signed with the original certificate. No native code, resources
or permissions are changed. Fail rather than resize binary XML string pools.
"""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import zipfile


def manifest_version(original, version_name, version_code):
    data = bytearray(original)
    assert struct.unpack_from('<H', data)[0] == 3, 'Expected binary Android XML'
    strings, positions = [], []
    offset = 8
    root = None
    while offset < len(data):
        kind, header, size = struct.unpack_from('<HHI', data, offset)
        assert size >= header and offset + size <= len(data)
        if kind == 1:
            count, _, flags, start, _ = struct.unpack_from('<IIIII', data, offset + 8)
            utf8 = bool(flags & 0x100)
            def length(pos, unit):
                if unit == 1:
                    value = data[pos]
                    return (((value & 127) << 8) | data[pos+1], pos+2) if value & 128 else (value, pos+1)
                value = struct.unpack_from('<H', data, pos)[0]
                return (((value & 32767) << 16) | struct.unpack_from('<H', data, pos+2)[0], pos+4) if value & 32768 else (value, pos+2)
            for index in range(count):
                pos = offset + start + struct.unpack_from('<I', data, offset + header + 4*index)[0]
                length_chars, pos = length(pos, 1 if utf8 else 2)
                if utf8:
                    length_bytes, pos = length(pos, 1)
                else:
                    length_bytes = length_chars * 2
                encoding = 'utf-8' if utf8 else 'utf-16le'
                strings.append(bytes(data[pos:pos+length_bytes]).decode(encoding))
                positions.append((pos, length_bytes, encoding))
        elif kind == 0x102 and strings[struct.unpack_from('<I', data, offset+20)[0]] == 'manifest':
            attribute_start, attribute_size, count = struct.unpack_from('<HHH', data, offset+24)
            root = {}
            for index in range(count):
                pos = offset + 16 + attribute_start + index*attribute_size
                name = strings[struct.unpack_from('<I', data, pos+4)[0]]
                root[name] = (pos, data[pos+15], struct.unpack_from('<I', data, pos+16)[0])
        offset += size
    assert root and strings[root['package'][2]] == 'com.v2dex'
    pos, kind, value = root['versionCode']
    assert kind == 0x10 and value == 7, 'Unexpected base versionCode'
    assert version_code > 7
    struct.pack_into('<I', data, pos+16, version_code)
    name_pos, kind, value = root['versionName']
    assert kind == 3 and strings[value] == '1.0.6', 'Unexpected base versionName'
    indices = {value, struct.unpack_from('<I', data, name_pos+8)[0]} - {0xffffffff}
    for index in indices:
        assert strings[index] == '1.0.6'
        start, size, encoding = positions[index]
        replacement = version_name.encode(encoding)
        assert len(replacement) == size
        data[start:start+size] = replacement
    return bytes(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--base', required=True, type=Path)
    parser.add_argument('--bundle', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--audit', required=True, type=Path)
    parser.add_argument('--version-name', default='1.0.7')
    parser.add_argument('--version-code', default=8, type=int)
    args = parser.parse_args()
    bundle = args.bundle.read_bytes()
    assert struct.unpack_from('<I', bundle, 8)[0] == 96, 'Hermes version mismatch'
    changed, removed, retained = [], [], 0
    with zipfile.ZipFile(args.base) as base, zipfile.ZipFile(args.output, 'w') as output:
        for entry in base.infolist():
            upper = entry.filename.upper()
            if upper.startswith('META-INF/') and (upper.endswith(('.RSA', '.DSA', '.EC', '.SF')) or upper == 'META-INF/MANIFEST.MF'):
                removed.append(entry.filename)
                continue
            payload = base.read(entry.filename)
            if entry.filename == 'AndroidManifest.xml':
                payload = manifest_version(payload, args.version_name, args.version_code)
                changed.append(entry.filename)
            elif entry.filename == 'assets/index.android.bundle':
                payload = bundle
                changed.append(entry.filename)
            else:
                retained += 1
            output.writestr(entry, payload)
    assert sorted(changed) == ['AndroidManifest.xml', 'assets/index.android.bundle']
    with zipfile.ZipFile(args.base) as base, zipfile.ZipFile(args.output) as output:
        assert all(base.read(name) == output.read(name) for name in output.namelist() if name not in changed)
    audit = {'baseSha256': hashlib.sha256(args.base.read_bytes()).hexdigest(),
             'sourceBundleSha256': hashlib.sha256(bundle).hexdigest(),
             'changedPayloadEntries': changed, 'removedOldSignatureEntries': removed,
             'unchangedEntriesVerified': retained, 'versionName': args.version_name, 'versionCode': args.version_code,
             'nativeClassesLibrariesAndResourcesUnchanged': True,
             'packaging': 'source-built Hermes bundle over verified installed native APK'}
    args.audit.write_text(json.dumps(audit, indent=2) + '\n')
    print(json.dumps(audit))


if __name__ == '__main__':
    main()
