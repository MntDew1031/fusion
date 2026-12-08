#!/usr/bin/env python3
"""Check the source and packaged system-appearance icon contract."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import struct
import subprocess

root = Path(__file__).resolve().parents[1]


def check(bundle=None):
    info = plistlib.loads((root/'Support/Info.plist' if bundle is None else bundle/'Contents/Info.plist').read_bytes())
    assert info.get('CFBundleIconName') == 'Fusion', 'Missing Galaxy system appearance icon name'
    assert info.get('CFBundleIconFile') == 'Fusion.icns', 'Missing compatibility fallback'
    document = json.loads((root/'Support/Fusion.icon/icon.json').read_text())
    assert document, 'Empty Icon Composer document'
    fills = document['fill-specializations']
    assert fills[0]['value']['solid'] == 'srgb:1.00000,1.00000,1.00000,1.00000'
    assert next(v for v in fills if v.get('appearance') == 'dark')['value']['solid'] == 'srgb:0.04314,0.04314,0.05098,1.00000'
    group = document['groups'][0]
    assert group['specular'] is False and group['translucency']['enabled'] is False
    assert group['shadow']['opacity'] == 0 and group['layers'][0]['glass'] is False
    assert (root/'Support/Fusion.icon/Assets/Galaxy.svg').read_bytes() == (root/'Sources/FusionMac/Resources/galaxy-mark.svg').read_bytes()
    resources = root/'Sources/FusionMac/Resources' if bundle is None else bundle/'Contents/Resources'
    for mark in ('Galaxy', 'Drops'):
        for appearance in ('Light', 'Dark'):
            data = (resources/f'Fusion{mark}{appearance}.png').read_bytes()
            assert data[:8] == b'\x89PNG\r\n\x1a\n'
            assert struct.unpack('>II', data[16:24]) == (1024, 1024), 'Unexpected rendition size'
    fallback = root/'Support/Fusion.icns' if bundle is None else resources/'Fusion.icns'
    assert fallback.read_bytes()[:4] == b'icns'
    if bundle is not None:
        catalog = resources/'Assets.car'
        assert catalog.is_file() and not catalog.is_symlink() and catalog.stat().st_size > 0
        renditions = json.loads(subprocess.check_output(['xcrun', 'assetutil', '--info', str(catalog)]))
        stacks = {row.get('Appearance'): row for row in renditions if row.get('AssetType') == 'IconImageStack' and row.get('Name') == 'Fusion'}
        for appearance, expected in [('NSAppearanceNameAqua', [1,1,1,1]), ('NSAppearanceNameDarkAqua', [11/255,11/255,13/255,1])]:
            stack = stacks[appearance]
            background = stack['Layers'][0]
            assert background['AssetType'] == 'Color', 'Background must remain the exact solid tile'
            # Icon Composer quantizes metadata to three decimals; compare the requested 8-bit channels.
            assert [round(v*255) for v in background['Color components']] == [round(v*255) for v in expected], 'Tile color changed'
            assert all(not layer.get('LayerTranslucency', 0) and not layer.get('LayerGathersSpecularByElement', False) for layer in stack['Layers']), 'Material effect changes the supplied artwork'
        for name in ['Fusion.icns', 'FusionGalaxyLight.png', 'FusionGalaxyDark.png', 'FusionDropsLight.png', 'FusionDropsDark.png']:
            source = root/'Support/Fusion.icns' if name.endswith('.icns') else root/'Sources/FusionMac/Resources'/name
            assert hashlib.sha256((resources/name).read_bytes()).digest() == hashlib.sha256(source.read_bytes()).digest(), 'Packaged icon differs from the generated source' 
        subprocess.run(['codesign', '--verify', '--deep', '--strict', str(bundle)], check=True)
    print('PASS: Galaxy system appearance icon, exact fallback name and both selectable marks')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--bundle', type=Path)
    check(parser.parse_args().bundle)
