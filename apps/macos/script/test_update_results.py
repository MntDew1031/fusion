#!/usr/bin/env python3
"""Disposable helper result/cleanup fixtures; never invokes production --apply.

Compile update_helper/*.swift with -D FUSION_UPDATER_FIXTURES and pass that
binary here. All fixtures are retained under /private/tmp for inspection.
"""
import os
import re
import shlex
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
import uuid

SUPPORT = 'Library/Application Support/com.obsidian-raven.fusion.mac.dev'
CODES = ('permission', 'location', 'quarantine', 'signature', 'staged',
         'running', 'profile', 'replacement', 'relaunch', 'unknown')
SCRIPT_ROOT = Path(__file__).resolve().parent


class UpdateResults(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix='m113-fixture-result-', dir='/private/tmp'))
        self.root.chmod(0o700)
        (self.root/'OWNED-M113-FIXTURE').write_bytes(b'owned synthetic fixture\n')
        for child in ('home', 'Applications', 'Updater'):
            (self.root/child).mkdir(mode=0o700)
        self.profile = self.root/'home'/SUPPORT
        self.profile.mkdir(parents=True, mode=0o700)
        self.attempt = str(uuid.uuid4())
        self.result = self.profile/f'update-result-{self.attempt}.txt'

    def native(self, *args):
        return subprocess.run([HELPER, *map(str, args)], capture_output=True, text=True)

    def write(self, reason='replacement', attempt=None):
        return self.native('--fixture-write-result', self.root, attempt or self.attempt, reason)

    def test_closed_vocabulary_and_private_regular_result(self):
        for reason in CODES:
            attempt = str(uuid.uuid4())
            self.write(reason, attempt).check_returncode()
            output = self.profile/f'update-result-{attempt}.txt'
            info = output.lstat()
            self.assertTrue(stat.S_ISREG(info.st_mode))
            self.assertEqual(stat.S_IMODE(info.st_mode), 0o600)
            self.assertEqual(info.st_uid, os.getuid())
            self.assertEqual(info.st_nlink, 1)
            self.assertEqual(output.read_bytes(), (reason + '\n').encode('ascii'))

    def test_invalid_identity_or_reason_creates_nothing(self):
        for attempt in (self.attempt.upper(), '../escaped', self.attempt + '\n', ''):
            self.assertNotEqual(self.native('--fixture-write-result', self.root, attempt, 'unknown').returncode, 0)
        for reason in ('SECRET fixture data', '../escaped', 'replacement\nprofile', '', 'success'):
            self.assertNotEqual(self.write(reason).returncode, 0)
        self.assertEqual(list(self.profile.iterdir()), [])

    def test_existing_result_is_not_overwritten(self):
        self.write('signature').check_returncode()
        self.assertNotEqual(self.write('relaunch').returncode, 0)
        self.assertEqual(self.result.read_bytes(), b'signature\n')

    def test_symlink_hardlink_and_directory_results_refused(self):
        sentinel = self.root/'sentinel'
        sentinel.write_bytes(b'unchanged fixture bytes')
        for kind in ('symlink', 'hardlink', 'directory'):
            attempt = str(uuid.uuid4())
            output = self.profile/f'update-result-{attempt}.txt'
            if kind == 'symlink':
                output.symlink_to(sentinel)
            elif kind == 'hardlink':
                os.link(sentinel, output)
            else:
                output.mkdir()
            self.assertNotEqual(self.write(attempt=attempt).returncode, 0)
            self.assertEqual(sentinel.read_bytes(), b'unchanged fixture bytes')

    def test_nonprivate_or_missing_profile_refused(self):
        self.profile.chmod(0o755)
        self.assertNotEqual(self.write().returncode, 0)
        self.assertFalse(self.result.exists())
        self.profile.rename(self.profile.with_name('retained-profile'))
        self.assertNotEqual(self.write().returncode, 0)
        self.assertFalse(self.profile.exists())

    def test_symlink_profile_and_ancestor_refused(self):
        original = self.profile.with_name('retained-profile')
        self.profile.rename(original)
        self.profile.symlink_to(original, target_is_directory=True)
        self.assertNotEqual(self.write().returncode, 0)
        self.assertEqual(list(original.iterdir()), [])
        # A distinct fixture exercises a symbolic ancestor with a real leaf.
        self.profile.rename(self.profile.with_name('retained-link'))
        original.rename(self.profile)
        library = self.root/'home/Library'
        retained = self.root/'home/retained-library'
        library.rename(retained)
        library.symlink_to(retained, target_is_directory=True)
        self.assertNotEqual(self.write().returncode, 0)
        self.assertFalse(self.result.exists())

    def shell(self, operation, reason='replacement', running=False, recovery=True, permission=0):
        # All I/O is on synthetic fixture paths. Native invocation is explicitly
        # restricted to the fixture writer; never call production helper modes.
        script = r'''
set -euo pipefail
source "$1/packaging_common.sh"
source "$1/install_candidate.sh"
source "$1/update_candidate.sh"
helper="$2"; fixture="$3"; updater_attempt="$4"; reason="$5"
running="$6"; recovery="$7"; permission="$8"; operation="$9"
updater_failure_reason=unknown
updater_prerequisites() { :; }
updater_native() {
  if [[ "$1" == --write-result ]]; then
    "$helper" --fixture-write-result "$fixture" "$2" "$3"
  elif [[ "$1" == --check-install-permission ]]; then
    return "$permission"
  else
    printf 'UNEXPECTED NATIVE MODE\n' >&2; exit 88
  fi
}
updater_result_native() { updater_native "$@"; }
installer_require_stopped() { [[ "$running" == false ]] || packaging_fail 'fixture running'; }
installer_release_lock() { printf 'release\n' >> "$fixture/events"; }
updater_recover_bundle_tools() { [[ "$recovery" == true ]]; }
updater_rollback() { printf 'rollback\n' >> "$fixture/events"; }
updater_relaunch() {
  [[ -f "$fixture/home/Library/Application Support/com.obsidian-raven.fusion.mac.dev/update-result-$updater_attempt.txt" ]] || exit 89
  printf 'relaunch\n' >> "$fixture/events"
}
updater_trash_work() { printf 'trash\n' >> "$fixture/events"; }
trap 'updater_apply_cleanup "$?"' EXIT
if [[ "$operation" == phase ]]; then
  updater_with_reason "$reason" packaging_fail 'synthetic failure; never included in result'
elif [[ "$operation" == failed-return ]]; then
  updater_with_reason "$reason" false || packaging_fail 'synthetic return'
elif [[ "$operation" == unknown-bundle ]]; then
  installer_previous_identity='1:2'
  updater_failure_reason="$reason"
  packaging_fail 'synthetic identity mismatch'
elif [[ "$operation" == handoff ]]; then
  FUSION_INSTALL_PATH="$fixture/Applications/Fusion.app"
  mkdir -p "$FUSION_INSTALL_PATH"
  updater_publish_locked "$fixture/work" 9.0.0 482 "$fixture/backup" '' '0:0' "$updater_attempt"
elif [[ "$operation" == early-handoff ]]; then
  updater_failure_reason=replacement
  trap 'updater_handoff_failure "$?"' EXIT
  source "$fixture/missing-source"
elif [[ "$operation" == success ]]; then
  trap - EXIT
  updater_with_reason "$reason" true
  [[ "$updater_failure_reason" == unknown ]]
else
  exit 90
fi
'''
        return subprocess.run(['/bin/bash', '-c', script, 'fixture', str(SCRIPT_ROOT), HELPER,
                               str(self.root), self.attempt, reason, str(running).lower(),
                               str(recovery).lower(), str(permission), operation],
                              capture_output=True, text=True)

    def test_shell_phase_record_precedes_relaunch(self):
        for reason in CODES:
            self.attempt = str(uuid.uuid4())
            result = self.shell('phase', reason)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertEqual((self.profile/f'update-result-{self.attempt}.txt').read_bytes(), (reason+'\n').encode())
        self.assertEqual((self.root/'events').read_text().count('relaunch\n'), len(CODES))

    def test_shell_return_failure_keeps_reason(self):
        self.assertEqual(self.shell('failed-return', 'profile').returncode, 1)
        self.assertEqual(self.result.read_bytes(), b'profile\n')

    def test_shell_success_restores_phase_and_writes_no_result(self):
        self.shell('success', 'signature').check_returncode()
        self.assertFalse(self.result.exists())

    def test_running_failure_records_without_relaunch(self):
        self.assertEqual(self.shell('phase', 'running', running=True).returncode, 1)
        self.assertEqual(self.result.read_bytes(), b'running\n')
        self.assertNotIn('relaunch', (self.root/'events').read_text())

    def test_unidentified_bundle_records_without_relaunch(self):
        self.assertEqual(self.shell('unknown-bundle', recovery=False).returncode, 1)
        self.assertEqual(self.result.read_bytes(), b'replacement\n')
        self.assertFalse((self.root/'events').exists())

    def test_changed_handoff_records_without_relaunch(self):
        self.assertEqual(self.shell('handoff').returncode, 1)
        self.assertEqual(self.result.read_bytes(), b'replacement\n')
        self.assertFalse((self.root/'events').exists())

    def test_late_permission_denial_is_structured(self):
        self.assertEqual(self.shell('phase', permission=77).returncode, 1)
        self.assertEqual(self.result.read_bytes(), b'permission\n')

    def test_late_running_guard_is_structured(self):
        self.assertEqual(self.shell('phase', running=True).returncode, 1)
        self.assertEqual(self.result.read_bytes(), b'running\n')
        self.assertNotIn('relaunch', (self.root/'events').read_text())

    def test_other_permission_probe_error_stays_replacement(self):
        self.assertEqual(self.shell('phase', permission=1).returncode, 1)
        self.assertEqual(self.result.read_bytes(), b'replacement\n')

    def test_initial_source_failure_records_before_exit(self):
        self.assertEqual(self.shell('early-handoff').returncode, 1)
        self.assertEqual(self.result.read_bytes(), b'replacement\n')
        self.assertFalse((self.root/'events').exists())

    def test_native_publisher_source_failure_records_before_exit(self):
        source = (SCRIPT_ROOT/'update_helper/PairedUpdateBackup.swift').read_text()
        command = re.search(r'let command = #"(.*?)"#', source).group(1)
        wrapper = self.root/'Updater/update-helper'
        wrapper.write_text('#!/bin/bash\nset -euo pipefail\n'
                           '[[ "$1" == --write-result ]]\n'
                           f'exec {shlex.quote(HELPER)} --fixture-write-result {shlex.quote(str(self.root))} "$2" "$3"\n')
        wrapper.chmod(0o700)
        # No script/ directory exists, so the real handoff command must report
        # a source failure using its early trap, before publisher setup occurs.
        result = subprocess.run(['/bin/bash', '-c', command, 'fixture',
                                 str(self.root/'work'), '9.0.0', '482',
                                 str(self.root/'backup'), '', '1:2', self.attempt],
                                cwd=self.root/'Updater', capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.result.read_bytes(), b'replacement\n')

    def test_acl_delete_add_subdirectory_and_delete_child_denials(self):
        app = self.root/'Applications/Fusion.app'
        app.mkdir(mode=0o700)
        self.native('--fixture-check-install-permission', self.root).check_returncode()
        for path, acl in ((app, 'everyone deny delete'),
                          (app.parent, 'everyone deny add_subdirectory'),
                          (app.parent, 'everyone deny delete_child')):
            subprocess.run(['/bin/chmod', '+a', acl, str(path)], check=True)
            try:
                result = self.native('--fixture-check-install-permission', self.root)
                self.assertEqual(result.returncode, 77, result.stderr)
            finally:
                subprocess.run(['/bin/chmod', '-a', acl, str(path)], check=True)
        self.native('--fixture-check-install-permission', self.root).check_returncode()


if __name__ == '__main__':
    if len(sys.argv) < 2:
        raise SystemExit('usage: test_update_results.py /absolute/path/to/fixture-helper [-v]')
    HELPER = str(Path(sys.argv.pop(1)).resolve(strict=True))
    unittest.main()
