#!/usr/bin/env python3
"""Opaque scoped backup adapted from the verified M111-2 preinstall procedure.

No preference, chat, account or subscription values are parsed or logged. The
functions take explicit roots for isolated fixtures; the CLI uses fixed roots.
"""
from contextlib import ExitStack
from datetime import datetime, timezone
from pathlib import Path
import fcntl
import ctypes
import hashlib
import json
import os
import pwd
import plistlib
import re
import stat
import subprocess
import sys
import uuid

# Isolated Python deliberately excludes script directories from imports.
sys.path.insert(0, str(Path(__file__).absolute().parent))
from private_root_cardinality import (SCOPED_ROOTS as ROOTS, SCOPED_OPTIONAL as OPTIONAL,
                                      SCOPED_CITATION as CITATION,
                                      directory_descriptor, identity, verified_receipt)

SUPPORT = 'Library/Application Support/com.obsidian-raven.fusion.mac.dev'
WORK = re.compile(r'fusion-update-[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\Z')


def require_owned(info, *, directory=False, private=False):
    kind = stat.S_ISDIR if directory else stat.S_ISREG
    if not kind(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError('expected an owned real directory or regular file')
    if not directory and info.st_nlink != 1:
        raise ValueError('unexpected hard link in preservation scope')
    if private and stat.S_IMODE(info.st_mode) != (0o700 if directory else 0o600):
        raise ValueError('preservation scope must be private')


def stamp(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_uid,
            info.st_gid, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def inventory(path, *, bundle=False):
    """Metadata-only private inventory; hash only the public application payload."""
    result = {}

    def walk(parent, leaf, relative):
        before = os.stat(leaf, dir_fd=parent, follow_symlinks=False)
        row = [stat.S_IFMT(before.st_mode), stat.S_IMODE(before.st_mode), before.st_uid]
        if bundle and stat.S_ISLNK(before.st_mode):
            row.append(os.readlink(leaf, dir_fd=parent))
        else:
            directory = stat.S_ISDIR(before.st_mode)
            require_owned(before, directory=directory)
            fd = os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC |
                         (os.O_DIRECTORY if directory else 0), dir_fd=parent)
            try:
                if stamp(os.fstat(fd)) != stamp(before):
                    raise ValueError('preservation entry changed while opening')
                if directory:
                    for child in sorted(os.listdir(fd)):
                        walk(fd, child, str(Path(relative)/child))
                else:
                    row.extend([before.st_size, before.st_mtime_ns])
                    if bundle:
                        digest = hashlib.sha256()
                        while True:
                            data = os.read(fd, 1024 * 1024)
                            if not data:
                                break
                            digest.update(data)
                        row.append(digest.hexdigest())
                if stamp(os.fstat(fd)) != stamp(before):
                    raise ValueError('preservation entry changed during inventory')
            finally:
                os.close(fd)
        if stamp(os.stat(leaf, dir_fd=parent, follow_symlinks=False)) != stamp(before):
            raise ValueError('preservation entry identity changed')
        result[relative] = row

    with directory_descriptor(path.parent) as parent:
        walk(parent, path.name, '.')
    return result


def copy_private(source, destination):
    """Copy opaque bytes through pinned descriptors, refusing links throughout."""
    def copy(parent, name, target, leaf):
        before = os.stat(name, dir_fd=parent, follow_symlinks=False)
        directory = stat.S_ISDIR(before.st_mode)
        require_owned(before, directory=directory)
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC |
                     (os.O_DIRECTORY if directory else 0), dir_fd=parent)
        try:
            if stamp(os.fstat(fd)) != stamp(before):
                raise ValueError('backup source changed while opening')
            if directory:
                os.mkdir(leaf, mode=0o700, dir_fd=target)
                output = os.open(leaf, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=target)
            else:
                output = os.open(leaf, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                                 mode=0o600, dir_fd=target)
            try:
                if directory:
                    for child in sorted(os.listdir(fd)):
                        copy(fd, child, output, child)
                else:
                    while True:
                        data = os.read(fd, 1024 * 1024)
                        if not data:
                            break
                        view = memoryview(data)
                        while view:
                            written = os.write(output, view)
                            if written <= 0:
                                raise OSError('short backup write')
                            view = view[written:]
                os.fchmod(output, stat.S_IMODE(before.st_mode))
                os.utime(output, ns=(before.st_atime_ns, before.st_mtime_ns))
                os.fsync(output)
            finally:
                os.close(output)
            if (stamp(os.fstat(fd)) != stamp(before) or
                    stamp(os.stat(name, dir_fd=parent, follow_symlinks=False)) != stamp(before)):
                raise ValueError('backup source changed while copying')
        finally:
            os.close(fd)

    expected = inventory(source)
    with directory_descriptor(source.parent) as parent, directory_descriptor(destination.parent) as target:
        copy(parent, source.name, target, destination.name)
        os.fsync(target)
    if inventory(source) != expected or inventory(destination) != expected:
        raise ValueError('opaque backup metadata differs')
    if identity(source.lstat()) == identity(destination.lstat()):
        raise ValueError('backup aliases its source')
    return len(expected)


def run(*args, timeout=120):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            timeout=timeout, check=False)
    if result.returncode:
        raise ValueError(f'{Path(args[0]).name} failed ({result.returncode})')
    return result.stdout


def ensure_stopped(installed):
    commands = run('/bin/ps', '-axo', 'comm=').decode().splitlines()
    if str(installed/'Contents/MacOS/FusionMac') in commands:
        raise ValueError('Fusion is still running')


def preservation_scope(home):
    support = home/SUPPORT
    with directory_descriptor(support) as directory:
        require_owned(os.fstat(directory), directory=True, private=True)
        citations = sorted(support/name for name in os.listdir(directory) if CITATION.fullmatch(name))
    roots = {name: support/name for name in ROOTS}
    roots.update((path.name, path) for path in citations)
    absent = [name for name in OPTIONAL if not os.path.lexists(roots[name])]
    lock_paths = [support/'.profile.lock', support/'presentation/.workspace-presentation.lock']
    active = []
    for name, names in [('chats', ('.chat-session.lock', '.chats.lock')),
                        ('chats-v2', ('.session.lock', '.lock'))]:
        if name not in absent:
            with directory_descriptor(roots[name]) as fd:
                require_owned(os.fstat(fd), directory=True, private=True)
            active.append(name)
            lock_paths.extend(roots[name]/leaf for leaf in names)
    if not active:
        raise ValueError('no active chat root exists')
    for root in citations:
        with directory_descriptor(root) as fd:
            require_owned(os.fstat(fd), directory=True, private=True)
        lock_paths.append(root/'.writer.lock')
    return roots, sorted(absent), lock_paths


def acquire_locks(paths, held):
    descriptors = []
    for path in paths:
        with directory_descriptor(path.parent) as parent:
            fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=parent)
            try:
                require_owned(os.fstat(fd), private=True)
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                if stamp(os.fstat(fd)) != stamp(os.stat(path.name, dir_fd=parent, follow_symlinks=False)):
                    raise ValueError('profile lock changed during acquisition')
                # Keep inherited locks away from Bash's own low descriptors.
                inherited = fcntl.fcntl(fd, fcntl.F_DUPFD, 20)
                if inherited >= 200:
                    os.close(inherited)
                    raise ValueError('too many profile locks')
                held.callback(os.close, inherited)
                descriptors.append(inherited)
            finally:
                os.close(fd)
    return descriptors


def create_backup(home, installed, build, roots, absent, lock_count):
    backups = home/'Fusion-Recovery-Backups.noindex'
    with directory_descriptor(home) as home_directory:
        require_owned(os.fstat(home_directory), directory=True)
        try:
            os.mkdir(backups.name, mode=0o700, dir_fd=home_directory)
            os.fsync(home_directory)
        except FileExistsError:
            pass
    with directory_descriptor(backups) as directory:
        require_owned(os.fstat(directory), directory=True, private=True)
        name = f'scoped-preinstall-{build}-' + datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
        os.mkdir(name, mode=0o700, dir_fd=directory)
        os.fsync(directory)
    backup = backups/name
    preferences = backup/'preferences'
    preferences.mkdir(mode=0o700)
    copy_private(home/'Library/Preferences/com.obsidian-raven.fusion.mac.app.plist',
                 preferences/'production-preferences.plist')
    os.chmod(preferences/'production-preferences.plist', 0o600)
    expected_app = inventory(installed, bundle=True)
    run('/usr/bin/ditto', installed, backup/'Fusion.app')
    if inventory(installed, bundle=True) != expected_app or inventory(backup/'Fusion.app', bundle=True) != expected_app:
        raise ValueError('application backup differs')
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', backup/'Fusion.app')
    active = roots.get('chats-v2')
    active_identity = identity(active.lstat()) if active is not None and 'chats-v2' not in absent else None
    count = 0
    for name, path in roots.items():
        if name not in absent:
            destination = backup/name
            if destination.parent != backup:
                destination.parent.mkdir(mode=0o700, exist_ok=True)
            count += copy_private(path, destination)
    if any(os.path.lexists(roots[name]) for name in absent):
        raise ValueError('an absent private root appeared')
    if active_identity is not None and identity(active.lstat()) != active_identity:
        raise ValueError('active chat root changed')
    receipt = dict(status='verified', backup=str(backup), privateRootCount=len(roots)-len(absent),
                   privateEntryCount=count, privateRootsAbsent=absent,
                   privateValidation='scoped opaque copies and metadata inventory', locksHeld=lock_count,
                   excludedProtectedRoots=['subscriptions', 'account metadata'],
                   separateGuardBaseline='earlier full paired backup when present',
                   opaquePreferenceBackup=True, preferenceValuesParsed=False)
    if active_identity is not None:
        receipt['chatV2SourceInode'] = active_identity[1]
    with (backup/'VERIFIED.json').open('x') as output:
        json.dump(receipt, output, sort_keys=True, indent=2)
        output.write('\n')
        output.flush()
        os.fsync(output.fileno())
    verified_receipt(backup, 'scoped opaque copies and metadata inventory')
    return backup


def compare_resources(left, right):
    # Hash regular public resources; links are never valid updater resources.
    for root in (left, right):
        inventory(root)
    if inventory(left, bundle=True) != inventory(right, bundle=True):
        raise ValueError('pinned updater resources changed')


def trash_work(work, home, temp_root=None):
    if temp_root is None:
        temp_root = Path(run('/usr/bin/getconf', 'DARWIN_USER_TEMP_DIR').decode().strip()).resolve()
    if work.parent != temp_root or not WORK.fullmatch(work.name):
        raise ValueError('refusing to trash an unrecognized updater staging path')
    trash = home/'.Trash'
    with directory_descriptor(work.parent) as parent, directory_descriptor(trash) as destination:
        info = os.stat(work.name, dir_fd=parent, follow_symlinks=False)
        require_owned(info, directory=True, private=True)
        require_owned(os.fstat(destination), directory=True)
        target = work.name + '-' + uuid.uuid4().hex
        # Fresh random Trash leaf; never replace an existing path.
        rename = ctypes.CDLL(None, use_errno=True).renameatx_np
        rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
        rename.restype = ctypes.c_int
        if rename(parent, os.fsencode(work.name), destination, os.fsencode(target), 0x00000004):
            raise OSError(ctypes.get_errno(), 'could not move updater staging to Trash')
        os.fsync(destination)
        os.fsync(parent)


def apply(work, version, build):
    home = Path(pwd.getpwuid(os.getuid()).pw_dir)
    installed = Path('/Applications/Fusion.app')
    script = work/'Updater/script/update_candidate.sh'
    if not re.fullmatch(r'[1-9][0-9]{0,8}', build) or not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version):
        raise ValueError('invalid release identity')
    with directory_descriptor(work) as fd:
        require_owned(os.fstat(fd), directory=True, private=True)
    compare_resources(installed/'Contents/Resources/Updater', work/'Updater')
    # Keep operational diagnostics in the existing profile log directory.
    with directory_descriptor(home/SUPPORT/'logs') as logs:
        require_owned(os.fstat(logs), directory=True)
        log = os.open('update-' + datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ') + '-' + uuid.uuid4().hex + '.log',
                      os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=logs)
    os.dup2(log, 1)
    os.dup2(log, 2)
    os.close(log)
    ensure_stopped(installed)
    roots, absent, lock_paths = preservation_scope(home)
    with ExitStack() as held:
        descriptors = acquire_locks(lock_paths, held)
        ensure_stopped(installed)
        backup = create_backup(home, installed, build, roots, absent, len(descriptors))
        ensure_stopped(installed)
        print('Verified opaque paired backup: ' + str(backup), flush=True)
        for fd in descriptors:
            os.set_inheritable(fd, True)
        # Exec transfers the lock lifetime to the shell transaction. It closes
        # these exact descriptors only after verification and retention complete.
        command = ('set -euo pipefail; umask 077; source "$1"; '
                   'source "${1%/script/update_candidate.sh}/script/packaging_common.sh"; '
                   'source "${1%/script/update_candidate.sh}/script/install_candidate.sh"; '
                   'updater_publish_locked "$2" "$3" "$4" "$5" "$6"')
        os.execve('/bin/bash', ['/bin/bash', '-c', command, 'fusion-update', str(script), str(work), version,
                              build, str(backup), ' '.join(map(str, descriptors))],
                  dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', HOME=str(home), PYTHONDONTWRITEBYTECODE='1'))


def main():
    args = sys.argv[1:]
    if len(args) == 2 and args[0] == '--mount-active':
        try:
            volumes = plistlib.loads(run('/usr/bin/hdiutil', 'info', '-plist'))
            mounted = any(entity.get('mount-point') == args[1]
                          for image in volumes['images'] for entity in image.get('system-entities', []))
        except (OSError, ValueError, KeyError, subprocess.SubprocessError):
            sys.exit(2)
        sys.exit(0 if mounted else 1)
    elif len(args) == 3 and args[0] == '--compare-resources':
        compare_resources(Path(args[1]), Path(args[2]))
    elif len(args) == 2 and args[0] == '--trash-work':
        trash_work(Path(args[1]), Path(pwd.getpwuid(os.getuid()).pw_dir))
    elif len(args) == 4 and args[0] == '--apply':
        apply(Path(args[1]), args[2], args[3])
    else:
        raise ValueError('invalid paired updater invocation')


if __name__ == '__main__':
    os.umask(0o077)
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        # Error messages contain operations only, never private file contents.
        print(f'Automatic update stopped: {error}. Retained backup requires inspection.', file=sys.stderr)
        if len(sys.argv) == 5 and sys.argv[1] == '--apply':
            # ExitStack released all profile locks before this failure handler.
            try:
                ensure_stopped(Path('/Applications/Fusion.app'))
                run('/usr/bin/open', '/Applications/Fusion.app')
                trash_work(Path(sys.argv[2]), Path(pwd.getpwuid(os.getuid()).pw_dir))
            except (OSError, ValueError, subprocess.SubprocessError):
                print('Open Fusion manually; updater staging was retained.', file=sys.stderr)
        sys.exit(1)
