#!/usr/bin/env python3
"""Local source-save rebuild/install/relaunch service. No downloads or MCP resets."""
import argparse
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import zipfile
import zlib

ROOT = Path(__file__).resolve().parent.parent
KEY = hashlib.sha256(str(ROOT).encode()).hexdigest()[:12]
LABEL = 'com.contextos.dev-auto-update.' + KEY
HOME_STATE = Path.home() / 'Library/Application Support/ContextOS/DevAutoUpdate' / KEY
PLIST = Path.home() / 'Library/LaunchAgents' / (LABEL + '.plist')
INPUT_DIRS = ('Sources', 'NativeWidgets', 'scripts', 'ThirdPartyLicenses')
INPUT_FILES = ('Package.swift', 'Package.resolved', 'AppIcon.icns', 'THIRD_PARTY_NOTICES.md',
               'docs/PRIVACY.md', 'docs/INSTALL.md')
IGNORED = {'.build', 'dist', '.git', '.contextos', '__pycache__', 'DerivedData',
           'xcuserdata', '.DS_Store'}
# Output the watcher never needs to wake for; a stray event only costs one rescan.
WATCH_IGNORED = IGNORED | {'.build-portable', '.swiftpm', '.audit', 'graphify-out', '.swift-cache'}
SAFETY_SCAN = 30.0  # seconds between scans when the watcher is silent, in case an event was lost
IDLE_WAIT = 1.0     # longest sleep, so a stop request is noticed within a second
OWNED_BACKUP = re.compile(r'ContextOS\.previous-[0-9TZ]+-[a-f0-9]{8}\.app')
CHECK_TIMEOUT = 180  # seconds (the hook smoke builds two 3,000-file indexes) for each pre-install check of the built CLI/MCP
NOTIFY_TITLE = 'ContextOS 개발 업데이트'
INSTALL_STAGE = '설치·재실행 실패'
QUIT_STAGE = '앱 종료 실패'
LATE_QUIT = 120     # seconds to keep watching an app that did not quit within the helper's limit
BRANCHES_VARIABLE = 'CONTEXTOS_DEV_UPDATE_BRANCHES'
STOP = False


class CheckoutChanged(Exception):
    """The checkout no longer holds the source this update started from."""


def unapproved_branch(root=None):
    """The checked-out branch when it must not be built, else None.

    The service builds, signs and installs whatever the checkout holds, and
    runs its `scripts/`. A pull request or an unfamiliar branch checked out
    here (`gh pr checkout`) would run as the user and be signed with the
    developer certificate, so only `main` (or CONTEXTOS_DEV_UPDATE_BRANCHES,
    comma separated) is built; every other state is skipped and logged.
    A folder that is not a Git checkout is not judged.
    """
    root = ROOT if root is None else root
    allowed = {name.strip() for name in os.environ.get(BRANCHES_VARIABLE, 'main').split(',') if name.strip()}
    try:
        result = subprocess.run(['/usr/bin/git', '-C', str(root), '-c', 'core.fsmonitor=false',
                                 'symbolic-ref', '--short', '-q', 'HEAD'],
                                capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode == 128:
        return None
    branch = result.stdout.strip()
    if result.returncode != 0 or not branch:
        return '(detached HEAD)'
    return None if branch in allowed else branch


def log(message):
    print(datetime.datetime.now().astimezone().isoformat(timespec='seconds'), message, flush=True)


def snapshot(root=ROOT):
    """Only build inputs; generated products must never trigger another build.

    The loop runs it when the file watcher reports a change (or twice a second
    when no watcher is available), so it reads each directory once and each
    file's metadata once instead of resolving a path object several times per file.
    """
    root = os.fspath(root)
    result = {}

    def add(path, relative):
        try:
            info = os.lstat(path)
        except (FileNotFoundError, NotADirectoryError):
            return  # Editors may atomically replace a file during a scan.
        if stat.S_ISREG(info.st_mode):  # never a link, directory or special file
            result[relative] = (info.st_mtime_ns, info.st_size, info.st_ino, info.st_mode)

    for name in INPUT_FILES:
        add(os.path.join(root, name), name)
    pending = list(INPUT_DIRS)
    while pending:
        relative = pending.pop()
        try:
            entries = list(os.scandir(os.path.join(root, relative)))
        except OSError:
            continue  # missing or unreadable: os.walk skipped these too
        for entry in entries:
            if entry.name in IGNORED or entry.is_symlink():
                continue
            child = relative + '/' + entry.name
            if entry.is_dir(follow_symlinks=False):
                pending.append(child)
            elif not entry.name.endswith(('.pyc', '.swp', '~')):
                add(entry.path, child)
    return result


def digest(files, root=ROOT):
    value = hashlib.sha256()
    for name in sorted(files):
        value.update(name.encode() + b'\0')
        value.update(str(files[name][-1]).encode() + b'\0')
        value.update(hashlib.sha256((root / name).read_bytes()).digest())
    return value.hexdigest()


def read_state(folder):
    """The saved state; ValueError when the file is damaged."""
    try:
        state = json.loads((folder / 'state.json').read_text())
    except FileNotFoundError:
        return {}
    if not isinstance(state, dict):
        raise ValueError('state.json does not hold an object')
    return state


def load_state(folder, announce=True):
    """Start over from an empty state when the file is damaged, keeping it for inspection.

    Exiting instead would make launchd restart the service forever.
    """
    try:
        return read_state(folder)
    except ValueError as error:
        damaged = folder / 'state.damaged.json'
        (folder / 'state.json').replace(damaged)
        log('Could not read state.json; kept it as ' + damaged.name + ' and started over. ' + str(error))
        if announce:
            notify('상태 파일이 손상되어 새로 시작합니다 · 원본: ' + damaged.name)
        return {}


def write_state(folder, state):
    temporary = folder / 'state.tmp'
    temporary.write_text(json.dumps(state, indent=2) + '\n')
    temporary.replace(folder / 'state.json')


def info(app):
    with (app / 'Contents/Info.plist').open('rb') as stream:
        data = plistlib.load(stream)
    if data.get('CFBundleIdentifier') != 'com.contextos.app':
        raise ValueError('Target is not the installed ContextOS app: ' + str(app))
    return data


def stop_group(process):
    # macOS answers EPERM instead of ESRCH for a group whose members are all
    # exiting (zombies); there is nothing left to signal then either.
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):
        pass
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        pass
    # A shell can exit before its compiler descendants. Reap the
    # entire isolated build group, including any surviving children.
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    process.wait()


def command(args, output=None, cancellable=True, timeout=None, env=None, guard=None):
    """Run one step. `guard` is called about once a second; when it raises, the step is stopped."""
    deadline = None if timeout is None else time.monotonic() + timeout
    guard_at = time.monotonic() + 1
    with subprocess.Popen([str(a) for a in args], cwd=ROOT, stdout=output,
                          stderr=subprocess.STDOUT if output else None,
                          start_new_session=True, env=env) as process:
        while process.poll() is None:
            if STOP and cancellable:
                stop_group(process)
                raise InterruptedError('Service stopped before installation')
            if deadline is not None and time.monotonic() >= deadline:
                stop_group(process)
                raise subprocess.TimeoutExpired([str(a) for a in args], timeout)
            if guard is not None and time.monotonic() >= guard_at:
                try:
                    guard()
                except BaseException:
                    stop_group(process)
                    raise
                guard_at = time.monotonic() + 1
            time.sleep(0.2)
        if process.returncode:
            raise subprocess.CalledProcessError(process.returncode, args)


def require_approved_branch():
    branch = unapproved_branch()
    if branch is not None:
        raise CheckoutChanged('this checkout moved to ' + branch)


def require_same_source(files):
    """Called before each step: every step runs code from the checkout, and a
    branch opened during the build must not run just because the build began on main."""
    require_approved_branch()
    if snapshot() != files:
        raise CheckoutChanged('sources changed')


def preinstall_checks(candidate, step, progress):
    """Run the CI contract and hook checks on the binaries about to be installed.

    Both scripts get a throwaway HOME (CFFIXED_USER_HOME too), so the bundled
    CLI/MCP never read or write the user's agent settings or ContextOS data.
    Their own fixtures live in temporary folders they remove. The full
    `swift test` suite stays in CI: it takes minutes, too slow for every save.
    """
    resources = candidate / 'Contents/Resources'
    cli, mcp = resources / 'contextos', resources / 'contextos-mcp'
    checks = (('계약 검사 실패', ['verify_contract.py', '--cli', cli, '--mcp', mcp]),
              ('훅 검사 실패', ['smoke_hook.py', '--cli', cli]))
    with tempfile.TemporaryDirectory(prefix='contextos-dev-check-home-') as home:
        env = {key: value for key, value in os.environ.items()
               if key not in ('CLAUDE_CONFIG_DIR', 'CONTEXTOS_MODEL')}
        env.update(HOME=home, CFFIXED_USER_HOME=home)
        for stage, (script, *args) in checks:
            progress['stage'] = stage
            started = time.monotonic()
            step([sys.executable, ROOT / 'scripts' / script, *args], timeout=CHECK_TIMEOUT, env=env)
            log('Pre-install check ' + script + ' passed in %.1fs.' % (time.monotonic() - started))


def notify(message):
    """Show a macOS notification; never let a notification problem stop the service."""
    try:
        subprocess.run(['/usr/bin/osascript', '-e', 'on run argv',
                        '-e', 'display notification (item 1 of argv) with title (item 2 of argv)',
                        '-e', 'end run', message, NOTIFY_TITLE],
                       capture_output=True, timeout=10)
    except (OSError, subprocess.SubprocessError) as error:
        log('Could not show a notification: ' + str(error))


def report_failure(folder, state, fingerprint, error):
    """Notify once per source state and failing step; a repeat stays in the log only."""
    reason = getattr(error, 'update_stage', None) or '업데이트 실패'
    if isinstance(error, subprocess.TimeoutExpired):
        reason += '(시간 초과)'
    key = str(fingerprint) + '|' + reason
    if state.get('notified_failure') == key:
        return
    state['notified_failure'] = key
    write_state(folder, state)
    kept = '이전 앱으로 복구 시도' if reason == INSTALL_STAGE else '기존 앱 유지'
    notify('실패: ' + reason + ' · ' + kept + ' · build.log·watcher.log 확인')


def signing_identity(app, directory):
    """Reuse the installed certificate, never create credentials or choose a new team."""
    prefix = directory / 'installed-cert-'
    subprocess.run(['/usr/bin/codesign', '-d', '--extract-certificates=' + str(prefix),
                    str(app)], check=True, capture_output=True)
    certificate = Path(str(prefix) + '0')
    if not certificate.is_file():
        raise ValueError('Installed app has no reusable signing certificate')
    sha = hashlib.sha1(certificate.read_bytes()).hexdigest().upper()
    identities = subprocess.run(['/usr/bin/security', 'find-identity', '-v', '-p',
                                 'codesigning'], check=True, capture_output=True, text=True)
    if sha not in identities.stdout:
        raise ValueError('Installed signing identity is unavailable in the local keychain')
    return sha


def build_number(app, state):
    values = [info(app).get('CFBundleVersion', ''), state.get('build', '')]
    numeric = [int(v) for v in values if str(v).isdigit()]
    return str(max(numeric) + 1) if numeric else datetime.datetime.now().strftime('%Y%m%d%H%M%S')


def control(folder, action, app):
    result = subprocess.run([str(folder / 'app-control'), action, str(app)], timeout=25)
    if action == 'check' and result.returncode in (0, 1):
        return result.returncode == 0
    result.check_returncode()


def quits_late(folder, app):
    """True once an app that missed the quit limit is gone.

    The quit request stays queued in a busy app, so it can still exit after the
    helper gave up; nobody would open it again.
    """
    log('ContextOS did not quit in time; watching for %d more seconds.' % LATE_QUIT)
    deadline = time.monotonic() + LATE_QUIT
    while True:
        try:
            if not control(folder, 'check', app):
                return True
        except (OSError, subprocess.SubprocessError):
            pass  # unknown: ask again
        if STOP or time.monotonic() >= deadline:
            return False
        time.sleep(2)


def launch(folder, app):
    subprocess.run(['/usr/bin/open', '-g', '-a', str(app)], check=True, timeout=15)
    for _ in range(20):
        if control(folder, 'check', app):
            time.sleep(1)
            if control(folder, 'check', app):
                return
        time.sleep(0.25)
    raise RuntimeError('Updated app did not stay running')


def restart_widgets(app):
    """Stop the widget extension still running from the replaced bundle.

    WidgetKit keeps an extension process alive across app updates (one ran
    from 7 to 17 December through four installs), drawing with the old code.
    Only that app's own extension is matched. The app reloads the widget
    timelines when it starts after an update, which starts the new extension.
    """
    binary = Path(app) / 'Contents/PlugIns/ContextOSWidgets.appex/Contents/MacOS/ContextOSWidgets'
    try:
        subprocess.run(['/usr/bin/pkill', '-f', '^' + re.escape(str(binary)) + '( |$)'],
                       capture_output=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        log('Could not restart the widget extension; it updates after the next login.')


def previous_bundle(report):
    for line in report.splitlines():
        if line.startswith('Previous bundle kept at '):
            return Path(line.removeprefix('Previous bundle kept at '))
    return None


def install(candidate, app, output, installer):
    result = subprocess.run([sys.executable, str(installer),
                             str(candidate), '--to', str(app)], cwd=ROOT,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    output.write(result.stdout)
    output.flush()
    result.check_returncode()
    return previous_bundle(result.stdout)


def restore(backup, app, output, installer, report):
    """Put the previous app back; returns where the failed new one was kept."""
    try:
        with report.open('w') as captured:
            command([sys.executable, installer, backup, '--restore', '--to', app], captured, cancellable=False)
    finally:
        output.write(report.read_text())
    return previous_bundle(report.read_text())


def recover(app, folder, state, backup, output, installer, report):
    """Bring the previous app back after a failed install or launch.

    Both bundles this leaves beside the app are recorded, so they are archived
    and pruned like any other backup.
    """
    leftovers = [backup] if backup else []
    try:
        if backup:
            try:
                control(folder, 'quit', app)
            except (OSError, subprocess.SubprocessError):
                if not quits_late(folder, app):
                    raise
            failed = restore(backup, app, output, installer, report)
            leftovers += [failed] if failed else []
        launch(folder, app)
    finally:
        if leftovers:
            state['backups'] = state.get('backups', []) + [str(path) for path in leftovers]
            write_state(folder, state)
    try:
        archive_recorded_backups(app, folder, state)
    except (OSError, ValueError) as error:
        log('Could not archive the bundles of a failed update: ' + str(error))


def owned_backup(path, app):
    """A previous bundle this service's installer left next to the installed app."""
    return (path.parent == app.parent and OWNED_BACKUP.fullmatch(path.name) is not None
            and path.is_dir() and not path.is_symlink())


def archive_backup(bundle, folder):
    """Keep a replaced app as a zip instead of a second ContextOS.

    A bundle with the same identifier beside the installed one is registered by
    Launch Services and Spotlight as another copy of the app. The zip is checked
    before the bundle is removed.
    """
    bundle = Path(bundle)
    target = folder / 'previous' / (bundle.stem + '.zip')
    target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    partial = target.with_suffix('.partial')
    partial.unlink(missing_ok=True)
    try:
        subprocess.run(['/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent',
                        str(bundle), str(partial)], check=True, capture_output=True)
        try:
            with zipfile.ZipFile(partial) as archive:
                damaged = archive.testzip() is not None
                names = archive.namelist()
        except (zipfile.BadZipFile, zlib.error, EOFError) as error:
            raise ValueError('Backup archive is damaged: ' + partial.name) from error
        if damaged:
            raise ValueError('Backup archive is damaged: ' + partial.name)
        if not any(name.endswith('.app/Contents/Info.plist') for name in names):
            raise ValueError('Backup archive has no app bundle: ' + partial.name)
        partial.replace(target)
    except BaseException:
        partial.unlink(missing_ok=True)
        raise
    shutil.rmtree(bundle)
    return target


def keep_backup(bundle, app, folder):
    """Archive an owned backup; on any problem keep the bundle and say so."""
    path = Path(bundle)
    if not owned_backup(path, app):
        return path
    try:
        info(path)
        return archive_backup(path, folder)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        log('Kept ' + path.name + ' as a bundle; could not archive it: ' + str(error))
        return path


def prune_backup(name, app, folder):
    """Delete a backup this service recorded; anything else is left alone."""
    old = Path(name)
    try:
        if old.suffix == '.zip' and old.parent == folder / 'previous':
            old.unlink(missing_ok=True)
        elif owned_backup(old, app):
            info(old)
            shutil.rmtree(old)
    except (OSError, ValueError):
        log('Could not prune a previous development bundle: ' + str(old))


def archive_recorded_backups(app, folder, state):
    """Move backups from before this change into zips and forget ones that are gone."""
    recorded = state.get('backups', [])
    kept = [str(keep_backup(name, app, folder)) for name in recorded
            if Path(name).exists()]
    if kept != recorded:
        state['backups'] = kept
        write_state(folder, state)
    return state


class Watcher:
    """Wakes the loop when build inputs may have changed.

    A small helper sleeps inside FSEvents and prints a line per change. When it
    is missing or stops, the loop scans twice a second as it always did, and the
    helper is restarted every 30 seconds.
    """

    def __init__(self, helper, root=ROOT):
        self.helper, self.root = helper, root
        self.process = None
        self.retry_at = 0.0
        self.polling = False

    def _start(self):
        self.retry_at = time.monotonic() + 30
        try:
            self.process = subprocess.Popen(
                [str(self.helper), 'watch', str(self.root), *sorted(WATCH_IGNORED)],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            os.set_blocking(self.process.stdout.fileno(), False)
        except OSError:
            self.process = None

    def wait(self, seconds):
        """True when a scan is due: something changed, or watching is unavailable."""
        if self.process is None or self.process.poll() is not None:
            if self.process is not None:
                self.process.stdout.close()
                self.process = None
            if time.monotonic() >= self.retry_at:
                self._start()
            if self.process is None or self.process.poll() is not None:
                if not self.polling:
                    self.polling = True
                    log('File watcher unavailable; scanning twice a second until it restarts.')
                time.sleep(0.5)
                return True
        if self.polling:
            self.polling = False
            log('File watcher running.')
        ready, _, _ = select.select([self.process.stdout], [], [], seconds)
        if not ready:
            return False
        try:
            os.read(self.process.stdout.fileno(), 65536)
        except BlockingIOError:
            return False
        return True

    def close(self):
        process, self.process = self.process, None
        if process is None:
            return
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        process.stdout.close()


def build_watcher(folder):
    """Compile the FSEvents helper next to the other service state. None: poll instead."""
    target, partial = folder / 'app-watch', folder / 'app-watch.new'
    try:
        subprocess.run(['/usr/bin/xcrun', 'swiftc', str(ROOT / 'scripts/dev_app_control.swift'),
                        '-o', str(partial)], check=True, capture_output=True, timeout=300)
        partial.replace(target)  # a running helper keeps its old file
    except (OSError, subprocess.SubprocessError) as error:
        log('Could not build the file watcher; scanning twice a second instead. ' + str(error))
        return None
    return target


def update(app, folder, state, files, fingerprint):
    """Run one update; a failure carries `update_stage`, the step it stopped at, for the notification."""
    progress = {'stage': '업데이트 준비 실패'}
    try:
        return prepare_and_install(app, folder, state, files, fingerprint, progress)
    except CheckoutChanged as change:
        log('Stopped before installing (' + str(change) + '); looking at the latest source again.')
        return False
    except Exception as error:
        error.update_stage = progress['stage']
        raise


def prepare_and_install(app, folder, state, files, fingerprint, progress):
    """Prepare everything while the old app runs; quit only after verification."""
    (ROOT / 'dist').mkdir(exist_ok=True)  # build output: it may be deleted while the service runs
    with tempfile.TemporaryDirectory(prefix='dev-update-', dir=ROOT / 'dist') as temporary:
        work = Path(temporary)
        # Installing and restoring happen after the last source check, so they use
        # copies taken now; the first step below checks what was copied.
        installer = work / 'installer/install_app.py'
        installer.parent.mkdir()
        for name in ('install_app.py', 'verify_bundle.py'):
            shutil.copyfile(ROOT / 'scripts' / name, installer.with_name(name))
        installed = info(app)
        if installed.get('ContextOSAppGroup') != 'Y56BH9PULD.com.contextos.usage':
            raise ValueError('This development updater requires the existing signed widget installation')
        progress['stage'] = '서명 인증서 확인 실패'
        identity = signing_identity(app, work)
        number = build_number(app, state)
        with (folder / 'build.log').open('w', buffering=1) as output:
            def step(args, **options):
                require_same_source(files)
                command(args, output, guard=require_approved_branch, **options)

            log('Building source changes (installed app stays running).')
            progress['stage'] = '빌드 실패'
            step(['/usr/bin/xcrun', 'swiftc', ROOT / 'scripts/dev_app_control.swift',
                  '-o', folder / 'app-control'])
            step(['/usr/bin/xcrun', 'swift', 'build', '-c', 'release'])
            require_same_source(files)  # this reads Package.swift too
            binary_dir = subprocess.run(['/usr/bin/xcrun', 'swift', 'build', '-c', 'release',
                                          '--show-bin-path'], cwd=ROOT, check=True,
                                         capture_output=True, text=True).stdout.strip()
            progress['stage'] = '패키징·서명 실패'
            step(['/bin/bash', ROOT / 'scripts/sign_production_widgets.sh', identity,
                  work / 'package', binary_dir, number])
            candidate = work / 'package/ContextOS.app'
            progress['stage'] = '번들 검증 실패'
            step([sys.executable, ROOT / 'scripts/verify_bundle.py', candidate])
            # The bundled, signed binaries are exactly what will be installed.
            preinstall_checks(candidate, step, progress)
            if STOP:
                raise InterruptedError('Service stopped before installation')
            require_same_source(files)
            progress['stage'] = QUIT_STAGE
            # Normal application termination flushes the app's activity accounting.
            try:
                control(folder, 'quit', app)
            except (OSError, subprocess.SubprocessError):
                if quits_late(folder, app):
                    launch(folder, app)
                    log('ContextOS quit late; opened the installed app again.')
                raise
            progress['stage'] = INSTALL_STAGE
            backup = None
            try:
                backup = install(candidate, app, output, installer)
                # Before the launch: the new app asks WidgetKit for fresh timelines
                # as it starts, and that request must reach the new extension.
                restart_widgets(app)
                launch(folder, app)
            except Exception:
                recover(app, folder, state, backup, output, installer, work / 'restore.log')
                raise
        state.update(fingerprint=fingerprint, build=number, target=str(app),
                     updated_at=datetime.datetime.now().astimezone().isoformat(timespec='seconds'),
                     error=None)
        backups = state.get('backups', [])
        if backup:
            # The new app is running, so the replaced one leaves the Applications folder.
            backups.append(str(keep_backup(backup, app, folder)))
        # Preserve the pre-automation baseline and the latest previous build.
        # Only prune backups recorded as created by this service after successful launch.
        retained = backups[:1] + backups[-1:] if len(backups) > 1 else backups
        state['backups'] = list(dict.fromkeys(retained))
        write_state(folder, state)
        for name in backups[1:-1]:
            if name not in state['backups']:
                prune_backup(name, app, folder)
        log('Installed and relaunched ContextOS build ' + number + '. Eligible MCP sessions will load the update before their next request.')
        return True


def run(app, folder, once=False, debounce=2.0, watcher=None):
    # STOP is not reset here: a stop request can arrive while main() compiles the watcher.
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (folder / 'watcher.lock').open('w') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError('The development updater is already running for this checkout')
        state = load_state(folder, announce=not once)
        try:
            archive_recorded_backups(app, folder, state)
        except (OSError, ValueError) as error:
            log('Could not archive earlier backups: ' + str(error))
        previous = None
        fingerprint = None
        changed_at = time.monotonic()
        attempted = None
        refused = None       # (source, branch) already logged as not built
        logged_error = None
        scan_due, scanned_at = True, 0.0
        log('Watching ' + str(ROOT) + ' → ' + str(app))
        while not STOP:
            building = False
            try:
                # With a watcher the loop sleeps until it reports a change; the
                # periodic scan only covers a lost event or a replaced app.
                if watcher is None or scan_due or time.monotonic() - scanned_at >= SAFETY_SCAN:
                    scan_due, scanned_at = False, time.monotonic()
                    current = snapshot()
                    if current != previous:
                        previous, changed_at = current, time.monotonic()
                        attempted = None
                        fingerprint = None
                    if once or time.monotonic() - changed_at >= debounce:
                        if fingerprint is None:
                            fingerprint = digest(current)
                        installed_build = info(app).get('CFBundleVersion')
                        needs_update = (fingerprint != state.get('fingerprint')
                                        or state.get('target') != str(app)
                                        or installed_build != state.get('build'))
                        if needs_update and fingerprint != attempted:
                            # A refusal is not an attempt: the same files are built once
                            # the checkout is back on main (switch, rebase --continue).
                            branch = unapproved_branch()
                            if branch is not None:
                                if refused != (fingerprint, branch):
                                    refused = (fingerprint, branch)
                                    log('Not building: this checkout is on ' + branch + ', not main. '
                                        'Only main is built, signed and installed (' + BRANCHES_VARIABLE + ' overrides).')
                                if once:
                                    raise RuntimeError('This checkout is on ' + branch + ', not main')
                            else:
                                attempted, refused, building = fingerprint, None, True
                                scan_due = True  # the build took a while; look again afterwards
                                deployed = update(app, folder, state, current, fingerprint)
                                if not deployed:
                                    attempted = None  # the checkout moved during the build; judge it again
                                if deployed and state.get('notified_failure'):
                                    state['notified_failure'] = None
                                    write_state(folder, state)
                                    if not once:
                                        notify('다시 정상: 빌드 ' + str(state.get('build')) + ' 설치됨')
                                if once and not deployed:
                                    raise RuntimeError('Sources changed during the build; retry once or use run')
                        elif not needs_update and state.get('error') is not None:
                            # Reverting a failed edit can restore the already installed
                            # source without a rebuild. Its old error is no longer active.
                            state['error'] = None
                            state['notified_failure'] = None
                            write_state(folder, state)
                            log('Sources match the installed build; cleared the previous update error.')
                        if once:
                            return
                logged_error = None
            except InterruptedError:
                if once:
                    raise  # A cancelled one-shot did not complete an installation.
                return
            except Exception as error:
                scan_due = True
                # Every failed build is logged; an error that returns on each scan only once.
                if building or logged_error != str(error):
                    logged_error = str(error)
                    log('Update failed; see build.log. ' + str(error))
                if state.get('error') != str(error):
                    state['error'] = str(error)
                    write_state(folder, state)
                if once:
                    raise  # a one-shot run reports to its terminal, not a notification
                report_failure(folder, state, fingerprint, error)
                # Retry on the next edit, avoiding an endless build/failure loop.
            if watcher is None:
                time.sleep(0.5)
            else:
                # A save is waiting for its quiet period: keep ticking until it passes.
                waiting = time.monotonic() - changed_at < debounce
                scan_due = watcher.wait(0.25 if waiting else IDLE_WAIT) or waiting or scan_due
        if once:
            raise InterruptedError('Service stopped before installation')


def unload(domain):
    job = domain + '/' + LABEL
    if subprocess.run(['/bin/launchctl', 'print', job], capture_output=True).returncode:
        return
    result = subprocess.run(['/bin/launchctl', 'bootout', job], capture_output=True)
    if result.returncode:
        raise RuntimeError('Could not stop the existing updater; its login registration was kept')
    deadline = time.monotonic() + 185
    while subprocess.run(['/bin/launchctl', 'print', job], capture_output=True).returncode == 0:
        if time.monotonic() >= deadline:
            raise RuntimeError('Updater is still stopping; its login registration was kept')
        time.sleep(0.25)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['enable', 'disable', 'status', 'run', 'once'])
    parser.add_argument('--to', type=Path, default=Path('/Applications/ContextOS.app'))
    args = parser.parse_args()
    folder = HOME_STATE
    domain = 'gui/' + str(os.getuid())
    if args.action == 'disable':
        unload(domain)
        PLIST.unlink(missing_ok=True)
        print('Automatic source updates disabled. Installed app and backups kept.')
        return
    if args.action == 'status':
        result = subprocess.run(['/bin/launchctl', 'print', domain + '/' + LABEL], capture_output=True, text=True)
        try:
            state = read_state(folder)
        except ValueError as error:
            state = dict(error='state.json 손상: ' + str(error))
        print(json.dumps(dict(enabled=PLIST.exists(), loaded=result.returncode == 0,
                              checkout=str(ROOT), log=str(folder / 'watcher.log'),
                              build_log=str(folder / 'build.log'), **state), indent=2))
        return
    app = args.to.expanduser().absolute()
    if app.name != 'ContextOS.app' or app.is_symlink() or app.resolve() != app:
        raise ValueError('Choose the existing, absolute non-symlink ContextOS.app installation')
    info(app)
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    if args.action == 'enable':
        PLIST.parent.mkdir(parents=True, exist_ok=True)
        environment = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin'}
        # launchd does not pass this shell's variables on; without it only main is built.
        if os.environ.get(BRANCHES_VARIABLE):
            environment[BRANCHES_VARIABLE] = os.environ[BRANCHES_VARIABLE]
        data = dict(Label=LABEL, ProgramArguments=[sys.executable, '-u', str(Path(__file__).resolve()),
                                                  'run', '--to', str(app)], WorkingDirectory=str(ROOT),
                    RunAtLoad=True, KeepAlive=True, ThrottleInterval=10, ExitTimeOut=180,
                    StandardOutPath=str(folder / 'watcher.log'), StandardErrorPath=str(folder / 'watcher.log'),
                    EnvironmentVariables=environment)
        unload(domain)
        PLIST.write_bytes(plistlib.dumps(data))
        subprocess.run(['/bin/launchctl', 'bootstrap', domain, str(PLIST)], check=True)
        print('Automatic source updates enabled at login. Logs: ' + str(folder))
        return
    signal.signal(signal.SIGTERM, lambda *_: request_stop())
    signal.signal(signal.SIGINT, lambda *_: request_stop())
    watcher = None
    if args.action == 'run':
        helper = build_watcher(folder)
        watcher = Watcher(helper) if helper else None
    try:
        run(app, folder, once=args.action == 'once', watcher=watcher)
    finally:
        if watcher:
            watcher.close()


def request_stop():
    global STOP
    STOP = True


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error))
