#!/usr/bin/env python3
"""Materialize an exact, patched dependency in a fresh ignored directory.
Never modifies a SwiftPM cache or an existing checkout.
"""
import argparse
import hashlib
from pathlib import Path
import subprocess
import os
import tempfile

root = Path(__file__).resolve().parent
parser = argparse.ArgumentParser()
parser.add_argument('--clone-source', default='https://github.com/migueldeicaza/SwiftTerm')
parser.add_argument('--verify-existing', action='store_true', help='Verify an existing checkout, or prepare a missing one.')
args = parser.parse_args()
revision = '5d14406844143538cd8f8851d2d8a67c1fe443e5'
patch = root / 'Policy/policy.patch'
if hashlib.sha256(patch.read_bytes()).hexdigest() != 'dd33789fe465b22392d00eed12cbeff38c876d1c5ccd532828425f1245c4c024':
    raise SystemExit('Policy patch checksum does not match the reviewed artifact.')
parent = root / '.build-deps'
if parent.is_symlink():
    raise SystemExit('Dependency directory must not be a symbolic link.')
parent.mkdir(exist_ok=True)
destination = parent / 'SwiftTerm'
if destination.is_symlink():
    raise SystemExit('Dependency must not be a symbolic link.')
if destination.exists() and not args.verify_existing:
    raise SystemExit('Dependency already exists; inspect it instead of overwriting it.')
git_environment = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
git_environment['GIT_NO_REPLACE_OBJECTS'] = '1'
def run(*argv):
    subprocess.run(argv, env=git_environment, check=True)
existing = destination.exists()
if not existing:
    # A local donor may itself borrow objects from a disposable SwiftPM cache.
    # Copy those objects now so deleting the donor cannot invalidate this pin.
    run('git', 'clone', '--dissociate', '--no-checkout', '--', args.clone_source, str(destination))
git_directory = destination / '.git'
if not git_directory.is_dir() or git_directory.is_symlink():
    raise SystemExit('Prepared dependency must retain its own regular Git directory.')
alternates = git_directory / 'objects/info/alternates'
if alternates.exists() or alternates.is_symlink():
    raise SystemExit('Prepared dependency must own its Git objects; inspect and replace the borrowed checkout.')
# The consumer is this physical directory. Do not let core.worktree or inherited
# Git redirection make verification inspect another tree or replace pinned objects.
git_command = ['git', '-C', str(destination), '-c', 'core.fsmonitor=false', '--git-dir=' + str(git_directory),
               '--work-tree=' + str(destination)]
if not existing:
    run(*git_command, 'checkout', '--detach', revision)
actual = subprocess.check_output(git_command + ['rev-parse', 'HEAD'], env=git_environment, text=True).strip()
if actual != revision:
    raise SystemExit('Dependency revision does not match the required pin.')
if hashlib.sha256((destination / 'LICENSE').read_bytes()).hexdigest() != '0dc6bdd99b652c675586854efcacd59de21e2679d64fcaa20424aeb951df6856':
    raise SystemExit('Dependency license checksum does not match the reviewed artifact.')
if not existing:
    subprocess.run(git_command + ['apply', '--check', str(patch)], env=git_environment, check=True)
    subprocess.run(git_command + ['apply', str(patch)], env=git_environment, check=True)

# Reconstruct the exact reviewed tree in a temporary index. This checks every
# tracked file and the patch's newly added files without altering the real index
# or discarding local modifications. Reverse-apply alone would miss extra edits.
with tempfile.TemporaryDirectory(prefix='.verify-', dir=parent) as temporary:
    environment = dict(git_environment, GIT_INDEX_FILE=str(Path(temporary) / 'index'))
    def checked(*arguments):
        return subprocess.check_output(git_command + list(arguments), env=environment)
    checked('read-tree', revision)
    checked('apply', '--cached', str(patch))
    checked('diff', '--no-ext-diff', '--no-textconv', '--exit-code')
    # Include ignored files: a local exclude must not hide an extra Swift source
    # from verification. Only package build/cache roots are allowed to be extra.
    extras = checked('ls-files', '--others', '-z').split(b'\0')
    for extra in filter(None, extras):
        if not extra.startswith((b'.build/', b'.swiftpm/')):
            raise SystemExit('Unexpected dependency file: ' + os.fsdecode(extra))
print('Verified exact SwiftTerm pin and reviewed policy:', destination)
