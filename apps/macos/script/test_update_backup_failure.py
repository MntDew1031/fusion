#!/usr/bin/env python3
"""Exercise production apply's backup failure in a compiled scratch source copy.

This is instrumented source evidence, not a shipped-binary installation test.
Only home/install roots and an external-command allowlist differ. No app launch,
signing, mount, network, or SwiftPM build occurs. All output stays in the supplied scratch directory.
"""
import difflib
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import uuid


def main():
    os.umask(0o077)
    root = Path(sys.argv[1])
    temporary = Path(tempfile.gettempdir()).resolve(strict=True)
    if not root.is_absolute() or root.parent != temporary or os.path.lexists(root):
        raise SystemExit('Pass a fresh absolute directory directly inside the system temporary directory')
    root.mkdir(mode=0o700)
    home = root / 'home'
    app = root / 'Applications/Fusion.app'
    resources = app / 'Contents/Resources/Updater'
    work = root / ('fusion-update-' + str(uuid.uuid4()))
    profile = home / 'Library/Application Support/com.obsidian-raven.fusion.mac.dev'
    for directory in (resources, work / 'Updater', profile / 'logs', profile / 'presentation',
                      profile / 'chats-v2', profile / 'local-worker/tasks', home / 'Library/Preferences',
                      home / 'Fusion-Recovery-Backups.noindex'):
        directory.mkdir(parents=True, mode=0o700)
    for leaf in ('.profile.lock', 'presentation/.workspace-presentation.lock',
                 'chats-v2/.session.lock', 'chats-v2/.lock', 'device-profile.json'):
        (profile / leaf).write_bytes(b'synthetic preserved bytes\n')
    marker = root / 'PUBLISHER-RAN'
    publisher = '#!/bin/bash\ntouch ' + shlex.quote(str(marker)) + '\n'
    for directory in (resources, work / 'Updater'):
        (directory / 'script').mkdir()
        (directory / 'script/update_candidate.sh').write_text(publisher)
    shutil.copy2(resources / 'script/update_candidate.sh', work / 'Updater/script/update_candidate.sh')
    (app / 'sentinel').write_bytes(b'installed synthetic bundle must not change\n')
    original_path = Path(__file__).parent / 'update_helper/PairedUpdateBackup.swift'
    original = original_path.read_text()
    source = original
    old = '''        guard let user = getpwuid(getuid()), let path = user.pointee.pw_dir else { throw PairedFailure("could not locate current user's home") }
        return String(cString: path)'''
    assert source.count(old) == 1
    source = source.replace(old, '        return ' + json.dumps(str(home), ensure_ascii=False))
    assert source.count('"/Applications/Fusion.app"') == 10
    source = source.replace('"/Applications/Fusion.app"', json.dumps(str(app), ensure_ascii=False))
    signature = '    private static func command(_ arguments: [String], timeout: TimeInterval = 120) throws -> Data {\n'
    assert source.count(signature) == 1
    source = source.replace(signature, signature +
        '        guard arguments == ["/bin/ps", "-axo", "comm="] else { throw PairedFailure("scratch command blocked: \\(arguments[0])") }\n')
    (root / 'PairedUpdateBackup.swift').write_text(source)
    (root / 'source-instrumentation.diff').write_text(''.join(difflib.unified_diff(
        original.splitlines(True), source.splitlines(True), fromfile=str(original_path), tofile='scratch/PairedUpdateBackup.swift')))
    (root / 'main.swift').write_text('import Darwin\nimport Foundation\nexit(try PairedUpdateBackup.run(Array(CommandLine.arguments.dropFirst())))\n')
    (root / 'module-cache').mkdir()
    (root / 'tmp').mkdir()
    helper = root / 'update-helper'
    compile_command = ['/usr/bin/xcrun', 'swiftc', '-swift-version', '5', '-module-cache-path',
                       str(root / 'module-cache'), str(root / 'PairedUpdateBackup.swift'), str(root / 'main.swift'), '-o', str(helper)]
    environment = {**os.environ, 'TMPDIR': str(root / 'tmp')}
    compiled = subprocess.run(compile_command, env=environment, capture_output=True, text=True)
    (root / 'compile.log').write_text(compiled.stdout + compiled.stderr)
    compiled.check_returncode()
    before = {str(p.relative_to(app)): hashlib.sha256(p.read_bytes()).hexdigest() for p in app.rglob('*') if p.is_file()}
    identity = (app.stat().st_dev, app.stat().st_ino)
    preserved = {str(p.relative_to(profile)): p.read_bytes() for p in profile.rglob('*') if p.is_file()}
    results = []
    for build, kind in ((900001, 'missing-preferences'), (900002, 'directory-preferences'),
                        (900003, 'delayed-preferences'), (900004, 'defaults-written-preferences'),
                        (900005, 'different-attempt')):
        preference = home / 'Library/Preferences/com.obsidian-raven.fusion.mac.app.plist'
        key = 'fusion.native.updates.restartTarget'
        attempt = str(uuid.uuid4())
        target = {'version': '99.0.0', 'build': build, 'attempt': attempt}
        pending = kind in ('missing-preferences', 'directory-preferences', 'different-attempt')
        if kind == 'directory-preferences':
            preference.mkdir()
        elif kind == 'delayed-preferences':
            preference.rename(preference.with_name('retained-invalid-directory'))
        elif kind == 'defaults-written-preferences':
            preference.unlink()
        elif kind == 'different-attempt':
            preference.write_bytes(plistlib.dumps({key: {**target, 'attempt': str(uuid.uuid4())}}))
        existing_logs = set((profile / 'logs').iterdir())
        command = [str(helper), '--apply', str(work), '99.0.0', str(build), attempt]
        started = time.monotonic()
        with subprocess.Popen(command, env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as process:
            try:
                if not pending:
                    time.sleep(0.75)
                    assert process.poll() is None
                    assert not list((home / 'Fusion-Recovery-Backups.noindex').glob('scoped-preinstall-' + str(build) + '-*'))
                    if kind == 'delayed-preferences':
                        update = preference.with_suffix('.pending')
                        update.write_bytes(plistlib.dumps({key: target, 'syntheticSetting': 'first'}))
                        update.replace(preference)
                        time.sleep(0.20)
                        update.write_bytes(plistlib.dumps({key: target, 'syntheticSetting': 'settled'}))
                        update.replace(preference)
                    else:
                        # An absolute defaults domain points only at this synthetic plist.
                        # Do not set the production bundle's ordinary preference domain.
                        subprocess.run(['/usr/bin/defaults', 'write', str(preference.with_suffix('')),
                                        key, '-dict', 'attempt', attempt, 'version', '99.0.0',
                                        'build', str(build)], env=environment, check=True,
                                       timeout=10, capture_output=True)
                stdout, stderr = process.communicate(timeout=20)
            finally:
                if process.poll() is None:
                    process.kill()
        (root / (kind + '.log')).write_text(stdout + stderr)
        assert process.returncode == 1, stderr
        assert (profile / ('update-result-' + attempt + '.txt')).read_text() == ('preferencesPending\n' if pending else 'profile\n')
        backups = list((home / 'Fusion-Recovery-Backups.noindex').glob('scoped-preinstall-' + str(build) + '-*'))
        new_logs = set((profile / 'logs').iterdir()) - existing_logs
        assert len(new_logs) == 1
        diagnostic = next(iter(new_logs)).read_text()
        if pending:
            assert not backups
            assert (profile / 'update-preferences-retry.txt').read_text() == attempt + '\n'
            assert 'Restart preferences did not settle on disk. Try again.' in diagnostic
            assert 'scratch command blocked: /usr/bin/ditto' not in diagnostic
            assert 4.8 <= time.monotonic() - started < 8
        else:
            assert len(backups) == 1 and (backups[0] / 'preferences').is_dir()
            assert not (backups[0] / 'VERIFIED.json').exists()
            assert 'scratch command blocked: /usr/bin/ditto' in diagnostic
            assert (backups[0] / 'preferences/production-preferences.plist').read_bytes() == preference.read_bytes()
            snapshot = plistlib.loads((backups[0] / 'preferences/production-preferences.plist').read_bytes())
            assert {**snapshot[key], 'build': int(snapshot[key]['build'])} == target
            if kind == 'delayed-preferences':
                assert snapshot['syntheticSetting'] == 'settled'
        assert not marker.exists()
        assert identity == (app.stat().st_dev, app.stat().st_ino)
        assert before == {str(p.relative_to(app)): hashlib.sha256(p.read_bytes()).hexdigest() for p in app.rglob('*') if p.is_file()}
        assert all((profile / name).read_bytes() == data for name, data in preserved.items())
        results.append(dict(case=kind, command=command, exit=process.returncode,
                            incompleteBackup=str(backups[0]) if backups else None,
                            result='preferencesPending' if pending else 'profile', publisherRan=False,
                            installedBundleUnchanged=True, profileBytesUnchanged=True))
    receipt = dict(classification='instrumented production apply; no installed app acceptance',
                   source=str(original_path), sourceSHA256=hashlib.sha256(original.encode()).hexdigest(),
                   instrumentedSHA256=hashlib.sha256(source.encode()).hexdigest(), compileCommand=compile_command, cases=results)
    (root / 'results.json').write_text(json.dumps(receipt, indent=2) + '\n')
    print('PASS: 3 restart-preferences refusals and 2 copy-boundary controls; no publication; unchanged synthetic bundle/profile')
    print(root / 'results.json')


if __name__ == '__main__':
    main()
