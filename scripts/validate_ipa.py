"""Check actual arm64 IPA dyld paths without requiring Xcode or executing it."""
import argparse
import json
import plistlib
import struct
import zipfile

EXPECTED = '@rpath/StylePortCore.framework/StylePortCore'

def commands(data):
    if data[:4] != b'\xcf\xfa\xed\xfe':
        raise ValueError('Expected little-endian thin Mach-O 64 device executable')
    count, size = struct.unpack_from('<II', data, 16)
    end = 32 + size
    if end > len(data) or count > size // 8:
        raise ValueError('Invalid Mach-O load command bounds')
    cursor = 32
    result = []
    for _ in range(count):
        cmd, length = struct.unpack_from('<II', data, cursor)
        if length < 8 or cursor + length > end:
            raise ValueError('Invalid Mach-O load command size')
        if cmd in (0xc, 0xd, 0x80000018, 0x8000001c, 0x8000001f, 0x20, 0x80000023):
            offset = struct.unpack_from('<I', data, cursor + 8)[0]
            if offset >= length:
                raise ValueError('Invalid dyld string offset')
            value = data[cursor + offset:cursor + length].split(b'\0', 1)[0].decode('utf-8')
            result.append((cmd, value))
        cursor += length
    if cursor != end:
        raise ValueError('Incorrect Mach-O command total')
    return result

def validate(path):
    with zipfile.ZipFile(path) as archive:
        infos = [n for n in archive.namelist() if n.startswith('Payload/') and n.count('/') == 2 and n.endswith('.app/Info.plist')]
        if len(infos) != 1:
            raise ValueError('Expected one application Info.plist')
        root = infos[0].rsplit('/', 1)[0] + '/'
        info = plistlib.loads(archive.read(infos[0]))
        app = commands(archive.read(root + info['CFBundleExecutable']))
        core = commands(archive.read(root + 'Frameworks/StylePortCore.framework/StylePortCore'))
        loads = [s for c, s in app if c in (0xc, 0x80000018, 0x8000001f)]
        ids = [s for c, s in core if c == 0xd]
        rpaths = [s for c, s in app if c == 0x8000001c]
        if EXPECTED not in loads or ids != [EXPECTED]:
            raise ValueError(f'Framework install-name mismatch: app={loads}, framework={ids}')
        if '@executable_path/Frameworks' not in rpaths:
            raise ValueError('Missing application Frameworks runpath')
        return {'build': info['CFBundleVersion'], 'framework_id': ids[0], 'runpaths': rpaths,
                'limitation': 'Static package check; does not establish signing or on-device success'}

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ipa')
    print(json.dumps(validate(parser.parse_args().ipa), indent=2))
