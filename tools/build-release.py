#!/usr/bin/env python3
"""Builds a release: python tools/build-release.py <version>

Makes dist/RoomEQ-<version>.zip (the plugin, for the Lyrion repository) and repo.xml in the repo root
(GitHub Pages: https://nas963.github.io/lyrion-roomeq-plugin/repo.xml). Commit the repo.xml of exactly the zip
that is published: every build changes its SHA-1.
"""
import hashlib
import pathlib
import re
import sys
import time
import zipfile
from xml.sax.saxutils import escape

ROOT = pathlib.Path(__file__).resolve().parent.parent
PLUGIN = ROOT / 'src' / 'RoomEQ'
NAME = 'RoomEQ'
GITHUB = 'https://github.com/nas963/lyrion-roomeq-plugin'
# Build time, not a fixed date: LMS refreshes its strings cache only when strings.txt becomes newer.
BUILD_TIME = time.localtime()[:6]
TEXT_SUFFIXES = {'', '.pm', '.txt', '.html', '.js', '.xml', '.css', '.md'}


def lf_bytes(path):
    data = path.read_bytes()
    if path.suffix in TEXT_SUFFIXES and b'\r' in data:
        raise SystemExit(f'CRLF in file: {path}')
    return data


def add(out, name, data, executable=False):
    info = zipfile.ZipInfo(name, date_time=BUILD_TIME)
    info.compress_type = zipfile.ZIP_DEFLATED
    info.external_attr = (0o755 if executable else 0o644) << 16
    out.writestr(info, data)


def strings(key):
    out, cur = {}, None
    for line in (PLUGIN / 'strings.txt').read_text(encoding='utf-8').splitlines():
        if line and not line[0].isspace():
            cur = line.strip()
        elif cur == key and line.strip():
            parts = line.strip().split(None, 1)
            if len(parts) == 2:
                out[parts[0]] = parts[1].strip()
    return out


def main():
    if len(sys.argv) != 2 or not re.fullmatch(r'\d+\.\d+\.\d+', sys.argv[1]):
        raise SystemExit(__doc__)
    version = sys.argv[1]
    dist = ROOT / 'dist'
    dist.mkdir(exist_ok=True)
    target = dist / f'{NAME}-{version}.zip'
    found = set()
    with zipfile.ZipFile(target, 'w', zipfile.ZIP_DEFLATED) as out:
        for path in sorted(PLUGIN.rglob('*')):
            if path.is_dir():
                continue
            data = lf_bytes(path)
            if path.parent == PLUGIN and path.name == 'install.xml':
                data, n = re.subn(rb'<version>[^<]*</version>', b'<version>' + version.encode() + b'</version>', data)
                found.add(n == 1 and 'xml')
            if path.parent == PLUGIN and path.name == 'Plugin.pm':
                data, n = re.subn(rb"our \$VERSION = '[^']*';", b"our $VERSION = '" + version.encode() + b"';", data)
                found.add(n == 1 and 'pm')
            add(out, f'{NAME}/{path.relative_to(PLUGIN).as_posix()}', data, executable=(path.parent.name == 'Bin'))
        add(out, f'{NAME}/LICENSE', lf_bytes(ROOT / 'LICENSE'))
    if not {'xml', 'pm'} <= found:
        raise SystemExit('version not set in install.xml and Plugin.pm')
    sha1 = hashlib.sha1(target.read_bytes()).hexdigest()
    title, desc = strings('PLUGIN_ROOMEQ'), strings('PLUGIN_ROOMEQ_DESC')
    lines = [
        '<?xml version="1.0" encoding="utf-8"?>',
        '<extensions>',
        '  <details>',
        f'    <title lang="EN">{escape(title.get("EN", NAME))}</title>',
        '  </details>',
        '  <plugins>',
        f'    <plugin name="{NAME}" version="{version}" target="unix" minTarget="9.0" maxTarget="*">',
    ]
    lines += [f'      <title lang="{l}">{escape(t)}</title>' for l, t in title.items()]
    lines += [f'      <desc lang="{l}">{escape(t)}</desc>' for l, t in desc.items()]
    lines += [
        '      <creator>nas963</creator>',
        '      <category>tools</category>',
        f'      <link>{GITHUB}</link>',
        f'      <url>{GITHUB}/releases/download/v{version}/{target.name}</url>',
        f'      <sha>{sha1}</sha>',
        '    </plugin>',
        '  </plugins>',
        '</extensions>',
        '',
    ]
    (ROOT / 'repo.xml').write_bytes('\n'.join(lines).encode('utf-8'))
    print(f'{target}  sha1 {sha1}')


if __name__ == '__main__':
    main()
