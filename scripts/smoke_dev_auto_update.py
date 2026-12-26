#!/usr/bin/env python3
"""Development-updater regression checks; all app bundles and commands are fixtures."""
import importlib.util
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import stat
import tempfile
import time
import unittest
import zipfile
from unittest import mock


SPEC = importlib.util.spec_from_file_location('dev_auto_update', Path(__file__).with_name('dev_auto_update.py'))
updater = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(updater)


class DevAutoUpdateTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='contextos-dev-update-test-')
        self.root = Path(self.temporary.name)
        self.folder = self.root / 'state'
        self.folder.mkdir()
        (self.root / 'dist').mkdir()
        self.app = self.bundle('Applications/ContextOS.app')
        for name in ('install_app.py', 'verify_bundle.py'):
            self.write('scripts/' + name)
        updater.STOP = False
        self.log = mock.patch.object(updater, 'log')
        self.log.start()
        # Fixture folders are not Git checkouts; the branch rule has its own tests.
        self.branch = mock.patch.object(updater, 'unapproved_branch', return_value=None)
        self.branch.start()

    def tearDown(self):
        self.branch.stop()
        self.log.stop()
        updater.STOP = False
        self.temporary.cleanup()

    def write(self, name, contents='fixture'):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents)
        return path

    def bundle(self, name):
        path = self.root / name
        (path / 'Contents').mkdir(parents=True)
        (path / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'com.contextos.app', 'CFBundleVersion': '10',
            'ContextOSAppGroup': 'Y56BH9PULD.com.contextos.usage'}))
        return path

    def prepare_update(self, files=None):
        """Keep fixture filesystem operations real, substitute every external executable."""
        stack = __import__('contextlib').ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(mock.patch.object(updater, 'ROOT', self.root))
        stack.enter_context(mock.patch.object(updater, 'signing_identity', return_value='A' * 40))
        commands = stack.enter_context(mock.patch.object(updater, 'command'))
        process = subprocess.CompletedProcess([], 0, stdout=str(self.root / 'binaries') + '\n')
        stack.enter_context(mock.patch.object(updater.subprocess, 'run', return_value=process))
        stack.enter_context(mock.patch.object(updater, 'snapshot', return_value=files or {'latest': (1,)}))
        controls = stack.enter_context(mock.patch.object(updater, 'control'))
        installs = stack.enter_context(mock.patch.object(updater, 'install'))
        launches = stack.enter_context(mock.patch.object(updater, 'launch'))
        # Archiving runs real ditto; the tests of update() order and retention keep bundles in place.
        stack.enter_context(mock.patch.object(updater, 'keep_backup', side_effect=lambda bundle, *_: Path(bundle)))
        return commands, controls, installs, launches

    def test_snapshot_excludes_products_and_private_indexes(self):
        expected = {'Sources/App/Main.swift', 'NativeWidgets/Widget.swift',
                    'NativeWidgets/ContextOSWidgets.xcodeproj/project.pbxproj',
                    'scripts/package_app.sh', 'scripts/install_app.py', 'scripts/verify_bundle.py',
                    'Package.swift', 'docs/INSTALL.md'}
        for name in expected:
            self.write(name)
        for name in ['.build/release/app', 'dist/ContextOS.app/app', '.git/HEAD',
                     '.contextos/index.db', 'Sources/.build/generated.swift',
                     'NativeWidgets/DerivedData/generated.swift', 'scripts/__pycache__/x.pyc',
                     'Sources/.contextos/index.db', 'Sources/Main.swift.swp', 'Sources/Main.swift~']:
            self.write(name)
        outside = self.write('unwatched/private.txt')
        (self.root / 'Sources/linked.swift').symlink_to(outside)
        (self.root / 'Sources/linked-directory').symlink_to(outside.parent, target_is_directory=True)
        self.assertEqual(set(updater.snapshot(self.root)), expected)

    def test_atomic_save_deletion_and_content_fingerprint(self):
        path = self.write('Sources/App.swift', 'let value = 1')
        first = updater.snapshot(self.root)
        initial_hash = updater.digest(first, self.root)
        os.utime(path, ns=(path.stat().st_atime_ns, path.stat().st_mtime_ns + 1_000_000))
        touched = updater.snapshot(self.root)
        self.assertNotEqual(first, touched)
        self.assertEqual(initial_hash, updater.digest(touched, self.root))
        replacement = self.write('unwatched/new.swift', 'let value = 2')
        replacement.replace(path)
        replaced = updater.snapshot(self.root)
        self.assertNotEqual(touched, replaced)
        self.assertNotEqual(initial_hash, updater.digest(replaced, self.root))
        path.unlink()
        self.assertNotIn('Sources/App.swift', updater.snapshot(self.root))

    def test_rapid_saves_coalesce_to_last_quiet_snapshot(self):
        clock = [0.0]
        saves = [{'a': (1,)}, {'b': (2,)}, {'c': (3,)}]
        captures = []

        def scan():
            return saves[min(int(clock[0] / 0.5), 2)]

        def installed(*args):
            captures.append(args[3])
            updater.STOP = True
            return True

        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', side_effect=scan), \
                mock.patch.object(updater, 'digest', side_effect=lambda files: str(files)), \
                mock.patch.object(updater, 'update', side_effect=installed), \
                mock.patch.object(updater.time, 'monotonic', side_effect=lambda: clock[0]), \
                mock.patch.object(updater.time, 'sleep', side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)):
            updater.run(self.app, self.folder, debounce=1.0)
        self.assertEqual(captures, [saves[-1]])
        self.assertGreaterEqual(clock[0], 2.0)

    def test_only_main_is_built(self):
        self.branch.stop()
        self.addCleanup(self.branch.start)
        def git(*args):
            subprocess.run(['/usr/bin/git', '-C', str(self.root), *args], check=True, capture_output=True)
        self.assertIsNone(updater.unapproved_branch(self.root))  # not a Git checkout: not judged
        git('init', '-q', '-b', 'main')
        git('-c', 'user.name=t', '-c', 'user.email=t@example.invalid', 'commit', '-q', '--allow-empty', '-m', 'init')
        self.assertIsNone(updater.unapproved_branch(self.root))
        git('checkout', '-q', '-b', 'pr-123')
        self.assertEqual(updater.unapproved_branch(self.root), 'pr-123')
        with mock.patch.dict(os.environ, {'CONTEXTOS_DEV_UPDATE_BRANCHES': 'main, pr-123'}):
            self.assertIsNone(updater.unapproved_branch(self.root))
        git('checkout', '-q', '--detach')
        self.assertEqual(updater.unapproved_branch(self.root), '(detached HEAD)')

    def test_other_branch_is_never_built(self):
        updater.write_state(self.folder, {'fingerprint': 'old', 'build': '10', 'target': str(self.app)})
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', return_value={'a': (1,)}), \
                mock.patch.object(updater, 'digest', return_value='new'), \
                mock.patch.object(updater, 'unapproved_branch', return_value='pr-123'), \
                mock.patch.object(updater, 'update') as update:
            with self.assertRaises(RuntimeError):
                updater.run(self.app, self.folder, once=True)
        update.assert_not_called()

    def test_matching_deployed_fingerprint_does_not_rebuild_on_start(self):
        updater.write_state(self.folder, {'fingerprint': 'same', 'build': '10', 'target': str(self.app)})
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', return_value={}), \
                mock.patch.object(updater, 'digest', return_value='same'), \
                mock.patch.object(updater, 'update') as update:
            updater.run(self.app, self.folder, once=True)
        update.assert_not_called()

    def test_reverting_failed_edit_clears_error_without_reinstalling(self):
        updater.write_state(self.folder, {'fingerprint': 'deployed', 'build': '10',
                                         'target': str(self.app), 'error': 'Earlier build failed'})
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', return_value={'reverted': (1,)}), \
                mock.patch.object(updater, 'digest', return_value='deployed'), \
                mock.patch.object(updater, 'update') as update:
            updater.run(self.app, self.folder, once=True)
        update.assert_not_called()
        state = updater.read_state(self.folder)
        self.assertIsNone(state['error'])
        self.assertEqual(state['fingerprint'], 'deployed')
        self.assertEqual(state['build'], '10')

    def test_unchanged_idle_loop_hashes_source_only_once(self):
        updater.write_state(self.folder, {'fingerprint': 'same', 'build': '10', 'target': str(self.app)})
        ticks = [0]

        def advance(_seconds):
            ticks[0] += 1
            if ticks[0] == 6:
                updater.STOP = True

        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', return_value={'unchanged': (1,)}), \
                mock.patch.object(updater, 'digest', return_value='same') as digest, \
                mock.patch.object(updater, 'update') as update, \
                mock.patch.object(updater.time, 'sleep', side_effect=advance):
            updater.run(self.app, self.folder, debounce=0)
        self.assertEqual(ticks[0], 6)
        digest.assert_called_once()
        update.assert_not_called()

    def test_one_shot_changed_candidate_reports_failure(self):
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', return_value={'saved': (1,)}), \
                mock.patch.object(updater, 'digest', return_value='next'), \
                mock.patch.object(updater, 'update', return_value=False) as update:
            with self.assertRaisesRegex(RuntimeError, 'Sources changed during the build'):
                updater.run(self.app, self.folder, once=True)
        update.assert_called_once()
        self.assertIn('Sources changed during the build', updater.read_state(self.folder)['error'])

    def test_cancelled_one_shot_reports_failure(self):
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', return_value={'saved': (1,)}), \
                mock.patch.object(updater, 'digest', return_value='next'), \
                mock.patch.object(updater, 'update', side_effect=InterruptedError('Service stopped before installation')):
            with self.assertRaisesRegex(InterruptedError, 'stopped before installation'):
                updater.run(self.app, self.folder, once=True)

    def test_failed_unload_keeps_login_registration(self):
        plist = self.write('LaunchAgents/fixture.plist', 'keep this registration')
        responses = [subprocess.CompletedProcess([], 0),
                     subprocess.CompletedProcess([], 5),
                     subprocess.CompletedProcess([], 0)]
        with mock.patch.object(updater, 'PLIST', plist), \
                mock.patch.object(updater, 'HOME_STATE', self.folder), \
                mock.patch.object(updater.sys, 'argv', ['dev_auto_update.py', 'disable']), \
                mock.patch.object(updater.subprocess, 'run', side_effect=responses) as run:
            with self.assertRaisesRegex(RuntimeError, 'login registration was kept'):
                updater.main()
        self.assertEqual(plist.read_text(), 'keep this registration')
        self.assertEqual(run.call_args_list[1].args[0][1], 'bootout')

    def test_disable_waits_for_asynchronous_unload(self):
        plist = self.write('LaunchAgents/fixture.plist', 'registration')
        responses = [subprocess.CompletedProcess([], code) for code in (0, 0, 0, 113)]
        with mock.patch.object(updater, 'PLIST', plist), \
                mock.patch.object(updater, 'HOME_STATE', self.folder), \
                mock.patch.object(updater.sys, 'argv', ['dev_auto_update.py', 'disable']), \
                mock.patch.object(updater.subprocess, 'run', side_effect=responses), \
                mock.patch.object(updater.time, 'sleep'), mock.patch('builtins.print'):
            updater.main()
        self.assertFalse(plist.exists())

    def test_build_failure_never_quits_or_replaces_installed_app(self):
        before = (self.app / 'Contents/Info.plist').read_bytes()
        commands, controls, installs, launches = self.prepare_update()
        commands.side_effect = [None, subprocess.CalledProcessError(1, ['swift', 'build'])]
        with self.assertRaises(subprocess.CalledProcessError):
            updater.update(self.app, self.folder, {}, {'latest': (1,)}, 'next')
        controls.assert_not_called()
        installs.assert_not_called()
        launches.assert_not_called()
        self.assertEqual((self.app / 'Contents/Info.plist').read_bytes(), before)

    def test_save_during_build_discards_candidate_before_app_quit(self):
        _, controls, installs, launches = self.prepare_update(files={'newer': (2,)})
        self.assertFalse(updater.update(self.app, self.folder, {}, {'older': (1,)}, 'old'))
        controls.assert_not_called()
        installs.assert_not_called()
        launches.assert_not_called()

    def check_calls(self, commands):
        return [call for call in commands.call_args_list
                if any(str(arg).endswith(('verify_contract.py', 'smoke_hook.py')) for arg in call.args[0])]

    def test_checks_run_on_the_bundled_binaries_in_a_throwaway_home(self):
        commands, controls, installs, launches = self.prepare_update()
        homes = []
        commands.side_effect = lambda args, *rest, **kwargs: homes.append(
            (kwargs.get('env') or {}).get('HOME') and Path(kwargs['env']['HOME']).is_dir())
        self.assertTrue(updater.update(self.app, self.folder, {}, {'latest': (1,)}, 'new'))
        checks = self.check_calls(commands)
        self.assertEqual([Path(str(call.args[0][1])).name for call in checks],
                         ['verify_contract.py', 'smoke_hook.py'])
        resources = [str(arg) for call in checks for arg in call.args[0]
                     if str(arg).endswith(('/contextos', '/contextos-mcp'))]
        self.assertEqual(len(resources), 3)
        self.assertTrue(all('/package/ContextOS.app/Contents/Resources/' in path for path in resources))
        for call in checks:
            env = call.kwargs['env']
            self.assertEqual(call.kwargs['timeout'], updater.CHECK_TIMEOUT)
            self.assertEqual(env['HOME'], env['CFFIXED_USER_HOME'])
            self.assertNotEqual(env['HOME'], os.environ.get('HOME'))
            self.assertFalse(Path(env['HOME']).exists(), 'the throwaway home is removed afterwards')
        self.assertIn(True, homes)  # it existed while the checks ran
        installs.assert_called_once()

    def test_failed_check_never_quits_or_replaces_installed_app(self):
        for script, stage in (('verify_contract.py', '계약 검사 실패'), ('smoke_hook.py', '훅 검사 실패')):
            with self.subTest(script=script):
                before = (self.app / 'Contents/Info.plist').read_bytes()
                commands, controls, installs, launches = self.prepare_update()

                def fail(args, *rest, script=script, **kwargs):
                    if str(args[1]).endswith(script):
                        raise subprocess.CalledProcessError(1, args)
                commands.side_effect = fail
                with self.assertRaises(subprocess.CalledProcessError) as raised:
                    updater.update(self.app, self.folder, {}, {'latest': (1,)}, 'next')
                self.assertEqual(raised.exception.update_stage, stage)
                controls.assert_not_called()
                installs.assert_not_called()
                launches.assert_not_called()
                self.assertEqual((self.app / 'Contents/Info.plist').read_bytes(), before)

    def test_slow_check_is_stopped_at_its_time_limit(self):
        started = __import__('time').monotonic()
        with mock.patch.object(updater, 'ROOT', self.root):
            with self.assertRaises(subprocess.TimeoutExpired):
                updater.command(['/bin/sh', '-c', 'sleep 30 & sleep 30'], timeout=0.5)
        self.assertLess(__import__('time').monotonic() - started, 10)

    def test_notification_goes_through_osascript_arguments_not_script_text(self):
        with mock.patch.object(updater.subprocess, 'run') as run:
            updater.notify('실패: "훅" 검사')
        args = run.call_args.args[0]
        self.assertEqual(args[0], '/usr/bin/osascript')
        self.assertEqual(args[-2:], ['실패: "훅" 검사', updater.NOTIFY_TITLE])
        self.assertNotIn('훅', ' '.join(args[:-2]))
        with mock.patch.object(updater.subprocess, 'run', side_effect=OSError('no osascript')):
            updater.notify('ignored')  # never raises

    def failing_service(self, error, fingerprint='broken'):
        """One pass of the service loop whose build fails with `error`; returns notify calls."""
        def fail(*args):
            updater.STOP = True
            raise error
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', return_value={'a': (1,)}), \
                mock.patch.object(updater, 'digest', return_value=fingerprint), \
                mock.patch.object(updater, 'update', side_effect=fail), \
                mock.patch.object(updater.time, 'sleep'), \
                mock.patch.object(updater, 'notify') as notify:
            updater.run(self.app, self.folder, debounce=0)
        updater.STOP = False
        return [call.args[0] for call in notify.call_args_list]

    def staged(self, stage):
        error = subprocess.CalledProcessError(1, ['smoke_hook.py', '/tmp/dev-update-%s' % os.urandom(4).hex()])
        error.update_stage = stage
        return error

    def test_failure_notifies_once_per_source_and_step(self):
        updater.write_state(self.folder, {'fingerprint': 'old', 'build': '10', 'target': str(self.app)})
        first = self.failing_service(self.staged('훅 검사 실패'))
        self.assertEqual(len(first), 1)
        self.assertIn('훅 검사 실패', first[0])
        self.assertIn('기존 앱 유지', first[0])
        # A restarted service retries the same source and fails the same way: no second alert.
        self.assertEqual(self.failing_service(self.staged('훅 검사 실패')), [])
        # The same source failing at another step, or a new source, is news.
        self.assertEqual(len(self.failing_service(self.staged('계약 검사 실패'))), 1)
        self.assertEqual(len(self.failing_service(self.staged('계약 검사 실패'), 'edited')), 1)
        self.assertEqual(updater.read_state(self.folder)['notified_failure'], 'edited|계약 검사 실패')

    def test_success_after_a_notified_failure_says_so_once(self):
        updater.write_state(self.folder, {'fingerprint': 'old', 'build': '10', 'target': str(self.app),
                                         'error': 'x', 'notified_failure': 'broken|훅 검사 실패'})

        def installed(app, folder, state, files, fingerprint):
            state.update(fingerprint=fingerprint, build='11', error=None)
            updater.write_state(folder, state)
            updater.STOP = True
            return True
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', return_value={'a': (1,)}), \
                mock.patch.object(updater, 'digest', return_value='fixed'), \
                mock.patch.object(updater, 'update', side_effect=installed), \
                mock.patch.object(updater.time, 'sleep'), \
                mock.patch.object(updater, 'notify') as notify:
            updater.run(self.app, self.folder, debounce=0)
        self.assertEqual([call.args[0] for call in notify.call_args_list], ['다시 정상: 빌드 11 설치됨'])
        self.assertIsNone(updater.read_state(self.folder)['notified_failure'])

    def test_one_shot_failure_is_not_a_notification(self):
        error = self.staged('빌드 실패')
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', return_value={'a': (1,)}), \
                mock.patch.object(updater, 'digest', return_value='broken'), \
                mock.patch.object(updater, 'update', side_effect=error), \
                mock.patch.object(updater, 'notify') as notify:
            with self.assertRaises(subprocess.CalledProcessError):
                updater.run(self.app, self.folder, once=True)
        notify.assert_not_called()

    def test_widget_restart_matches_only_this_apps_extension(self):
        app = Path('/Applications/ContextOS.app')
        with mock.patch.object(updater.subprocess, 'run') as run:
            updater.restart_widgets(app)
        args = run.call_args.args[0]
        self.assertEqual(args[:2], ['/usr/bin/pkill', '-f'])
        pattern = re.compile(args[2])
        binary = str(app / 'Contents/PlugIns/ContextOSWidgets.appex/Contents/MacOS/ContextOSWidgets')
        self.assertTrue(pattern.search(binary + ' -BSServiceDomains {}'))
        self.assertTrue(pattern.search(binary))
        self.assertFalse(pattern.search('/Applications/Other.app' + binary[len(str(app)):]))
        self.assertFalse(pattern.search('/bin/sh -c ' + binary))
        self.assertFalse(pattern.search(binary + 'Helper'))
        with mock.patch.object(updater.subprocess, 'run', side_effect=OSError('no pkill')):
            updater.restart_widgets(app)   # never raises

    def test_success_retains_baseline_and_latest_owned_backup_only(self):
        baseline = self.bundle('Applications/ContextOS.previous-20260101T000000Z-00000001.app')
        middle = self.bundle('Applications/ContextOS.previous-20260101T000001Z-00000002.app')
        latest = self.bundle('Applications/ContextOS.previous-20260101T000002Z-00000003.app')
        unowned = self.bundle('Applications/ContextOS.previous-20260101T000003Z-00000004.app')
        commands, controls, installs, launches = self.prepare_update()
        installs.return_value = latest
        state = {'backups': [str(baseline), str(middle)]}
        events = []
        commands.side_effect = lambda *args, **kwargs: events.append('prepare')
        controls.side_effect = lambda *args: events.append('quit')
        installs.side_effect = lambda *args: events.append('install') or latest
        launches.side_effect = lambda *args: events.append('launch')
        with mock.patch.object(updater, 'restart_widgets', side_effect=lambda *args: events.append('widgets')):
            self.assertTrue(updater.update(self.app, self.folder, state, {'latest': (1,)}, 'new'))
        # The extension stops before the app starts, so the app's reload reaches the new one.
        self.assertEqual(events[-4:], ['quit', 'install', 'widgets', 'launch'])
        self.assertTrue(baseline.exists())
        self.assertTrue(latest.exists())
        self.assertTrue(unowned.exists())
        self.assertFalse(middle.exists())
        stored = updater.read_state(self.folder)
        self.assertEqual(stored['backups'], [str(baseline), str(latest)])
        self.assertEqual(stored['fingerprint'], 'new')
        self.assertEqual(stored['build'], '11')

    def test_failed_new_launch_restores_backup_and_reopens_app(self):
        backup = self.bundle('Applications/ContextOS.previous-20260101T000000Z-00000001.app')
        commands, controls, installs, launches = self.prepare_update()
        installs.return_value = backup
        launches.side_effect = [RuntimeError('fixture new app failed'), None]
        state = {'fingerprint': 'previous'}
        with self.assertRaisesRegex(RuntimeError, 'fixture new app failed'):
            updater.update(self.app, self.folder, state, {'latest': (1,)}, 'next')
        self.assertEqual(launches.call_count, 2)
        restores = [call for call in commands.call_args_list if '--restore' in call.args[0]]
        self.assertEqual(len(restores), 1)
        self.assertIn(backup, restores[0].args[0])
        self.assertEqual(state['fingerprint'], 'previous')
        # Only the leftover bundle is recorded, never the failed build as installed.
        self.assertEqual(updater.read_state(self.folder), {'fingerprint': 'previous', 'backups': [str(backup)]})

    def owned(self, stamp='20260101T000000Z', suffix='00000001'):
        bundle = self.bundle('Applications/ContextOS.previous-%s-%s.app' % (stamp, suffix))
        executable = bundle / 'Contents/MacOS/ContextOSApp'
        executable.parent.mkdir(parents=True)
        executable.write_text('#!/bin/sh\n')
        executable.chmod(0o755)
        return bundle

    def test_replaced_app_becomes_a_checked_zip_not_a_second_app(self):
        bundle = self.owned()
        original = (bundle / 'Contents/Info.plist').read_bytes()
        kept = updater.keep_backup(bundle, self.app, self.folder)
        self.assertEqual(kept, self.folder / 'previous' / (bundle.stem + '.zip'))
        self.assertFalse(bundle.exists(), 'a bundle beside the installed app is a second ContextOS')
        with zipfile.ZipFile(kept) as archive:
            self.assertIn(bundle.name + '/Contents/Info.plist', archive.namelist())
        restored = self.root / 'restored'
        subprocess.run(['/usr/bin/ditto', '-x', '-k', str(kept), str(restored)], check=True)
        self.assertEqual((restored / bundle.name / 'Contents/Info.plist').read_bytes(), original)
        mode = (restored / bundle.name / 'Contents/MacOS/ContextOSApp').stat().st_mode
        self.assertTrue(mode & stat.S_IXUSR, 'the restored app must stay executable')

    def test_archive_failure_keeps_the_bundle(self):
        bundle = self.owned()
        with mock.patch.object(updater, 'archive_backup',
                               side_effect=subprocess.CalledProcessError(1, ['ditto'])):
            self.assertEqual(updater.keep_backup(bundle, self.app, self.folder), bundle)
        self.assertTrue(bundle.exists())

    def test_damaged_archive_never_removes_the_bundle(self):
        bundle = self.owned()
        with mock.patch.object(updater.subprocess, 'run',
                               return_value=subprocess.CompletedProcess([], 0)):
            self.assertEqual(updater.keep_backup(bundle, self.app, self.folder), bundle)
        self.assertTrue(bundle.exists())
        self.assertEqual(list((self.folder / 'previous').glob('*')), [])

    def test_only_owned_backup_names_are_archived(self):
        manual = self.bundle('Applications/ContextOS.previous-by-hand.app')
        elsewhere = self.bundle('Elsewhere/ContextOS.previous-20260101T000000Z-00000001.app')
        link = self.root / 'Applications/ContextOS.previous-20260101T000001Z-00000002.app'
        link.symlink_to(self.owned('20260101T000002Z', '00000003'))
        for path in (manual, elsewhere, link):
            self.assertEqual(updater.keep_backup(path, self.app, self.folder), path)
            self.assertTrue(path.exists())

    def test_start_archives_earlier_backups_and_forgets_missing_ones(self):
        gone = self.root / 'Applications/ContextOS.previous-20260101T000000Z-00000001.app'
        latest = self.owned('20260101T000002Z', '00000003')
        state = {'backups': [str(gone), str(latest)], 'build': '10'}
        updater.archive_recorded_backups(self.app, self.folder, state)
        archive = self.folder / 'previous' / (latest.stem + '.zip')
        self.assertEqual(state['backups'], [str(archive)])
        self.assertEqual(updater.read_state(self.folder)['backups'], [str(archive)])
        self.assertTrue(archive.exists())
        self.assertFalse(latest.exists())

    def test_prune_removes_recorded_archives_and_nothing_else(self):
        recorded = self.write('state/previous/ContextOS.previous-20260101T000000Z-00000001.zip')
        foreign = self.write('Documents/ContextOS.previous-20260101T000000Z-00000002.zip')
        with mock.patch.object(updater, 'log'):
            updater.prune_backup(recorded, self.app, self.folder)
            updater.prune_backup(foreign, self.app, self.folder)
        self.assertFalse(recorded.exists())
        self.assertTrue(foreign.exists())

    def fake_helper(self, body):
        helper = self.write('helper.sh', '#!/bin/sh\n' + body)
        helper.chmod(0o755)
        return helper

    def test_watcher_wakes_on_a_change_and_sleeps_when_nothing_happens(self):
        helper = self.fake_helper('echo ready\nsleep 0.5\necho changed\nsleep 30\n')
        watcher = updater.Watcher(helper, self.root)
        self.addCleanup(watcher.close)
        self.assertTrue(watcher.wait(5))      # "ready"
        self.assertTrue(watcher.wait(5))      # "changed"
        self.assertFalse(watcher.wait(0.3))   # silent: no scan is due

    def test_watcher_without_a_helper_falls_back_to_scanning(self):
        watcher = updater.Watcher(self.root / 'missing-helper', self.root)
        with mock.patch.object(updater.time, 'sleep') as sleep:
            self.assertTrue(watcher.wait(5))
            self.assertTrue(watcher.wait(5))
        self.assertEqual([call.args[0] for call in sleep.call_args_list], [0.5, 0.5])

    def test_watcher_restarts_a_helper_that_died(self):
        helper = self.fake_helper('echo ready\nexit 0\n')
        watcher = updater.Watcher(helper, self.root)
        self.addCleanup(watcher.close)
        self.assertTrue(watcher.wait(5))
        watcher.process.wait()
        watcher.retry_at = 0
        self.assertTrue(watcher.wait(5))      # restarted: its "ready" line
        self.assertFalse(watcher.polling)

    class Scripted:
        """A watcher that answers from a list, then asks the loop to stop."""
        def __init__(self, answers):
            self.answers, self.waits = list(answers), []

        def wait(self, seconds):
            self.waits.append(seconds)
            if not self.answers:
                updater.STOP = True
                return False
            return self.answers.pop(0)

    def test_idle_loop_with_a_watcher_scans_only_after_a_change(self):
        updater.write_state(self.folder, {'fingerprint': 'same', 'build': '10', 'target': str(self.app)})
        watcher = self.Scripted([False, False, False, True])
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', return_value={'unchanged': (1,)}) as scan, \
                mock.patch.object(updater, 'digest', return_value='same'), \
                mock.patch.object(updater, 'update') as update:
            updater.run(self.app, self.folder, debounce=0, watcher=watcher)
        self.assertEqual(scan.call_count, 2)  # at start, and once for the reported change
        self.assertEqual(watcher.waits, [updater.IDLE_WAIT] * 5)
        update.assert_not_called()

    def test_reported_change_builds_the_latest_saved_source(self):
        updater.write_state(self.folder, {'fingerprint': 'old', 'build': '10', 'target': str(self.app)})
        saves = iter([{'a': (1,)}, {'a': (2,)}])
        watcher = self.Scripted([True])
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', side_effect=lambda: next(saves)), \
                mock.patch.object(updater, 'digest', side_effect=lambda files: str(files)), \
                mock.patch.object(updater, 'update', return_value=True) as update:
            updater.run(self.app, self.folder, debounce=0, watcher=watcher)
        self.assertEqual([call.args[4] for call in update.call_args_list],
                         [str({'a': (1,)}), str({'a': (2,)})])

    def test_a_save_inside_the_quiet_period_keeps_the_loop_ticking(self):
        watcher = self.Scripted([])
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', return_value={'a': (1,)}), \
                mock.patch.object(updater, 'digest', return_value='x'), \
                mock.patch.object(updater, 'update', return_value=True):
            updater.run(self.app, self.folder, debounce=60, watcher=watcher)
        self.assertEqual(watcher.waits, [0.25])

    def service(self, snapshot=None, ticks=4, **patches):
        """Run the polling loop for a few ticks; every external effect is a patch."""
        count = [0]

        def advance(_seconds):
            count[0] += 1
            if count[0] >= ticks:
                updater.STOP = True
        patches.setdefault('notify', mock.DEFAULT)
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'snapshot', side_effect=snapshot or (lambda: {'a': (1,)})), \
                mock.patch.object(updater, 'digest', side_effect=str), \
                mock.patch.object(updater.time, 'sleep', side_effect=advance), \
                mock.patch.multiple(updater, **patches) as made:
            updater.run(self.app, self.folder, debounce=0)
        updater.STOP = False
        return made

    def test_returning_to_main_builds_the_same_files(self):
        updater.write_state(self.folder, {'fingerprint': 'old', 'build': '10', 'target': str(self.app)})
        branches = iter(['feat', 'feat', None])

        def installed(app, folder, state, files, fingerprint):
            state.update(fingerprint=fingerprint)
            return True
        update = mock.Mock(side_effect=installed)
        with mock.patch.object(updater, 'log') as log:
            self.service(ticks=6, update=update, unapproved_branch=lambda: next(branches))
        update.assert_called_once()
        refusals = [call for call in log.call_args_list if 'Not building' in call.args[0]]
        self.assertEqual(len(refusals), 1, 'an unchanged refusal is logged once')

    def test_a_branch_opened_during_the_build_never_runs(self):
        for moment in ('swift', 'sign_production_widgets.sh', 'verify_bundle.py', 'verify_contract.py', 'smoke_hook.py'):
            with self.subTest(switched_during=moment):
                commands, controls, installs, _ = self.prepare_update()
                ran, branch = [], [None]

                def step(args, *rest, moment=moment, **kwargs):
                    ran.append([str(arg) for arg in args])
                    if any(arg.endswith(moment) for arg in ran[-1]) and 'swiftc' not in ran[-1]:
                        branch[0] = 'pr-123'
                commands.side_effect = step
                with mock.patch.object(updater, 'unapproved_branch', side_effect=lambda: branch[0]):
                    self.assertFalse(updater.update(self.app, self.folder, {}, {'latest': (1,)}, 'new'))
                self.assertTrue(any(arg.endswith(moment) for arg in ran[-1]), 'nothing runs after the switch')
                controls.assert_not_called()
                installs.assert_not_called()

    def test_a_running_step_stops_when_the_branch_changes(self):
        started = time.monotonic()
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'unapproved_branch', return_value='pr-123'):
            with self.assertRaises(updater.CheckoutChanged):
                updater.command(['/bin/sleep', '30'], guard=updater.require_approved_branch)
        self.assertLess(time.monotonic() - started, 10)

    def test_a_checkout_that_moved_during_the_build_is_judged_again(self):
        update = mock.Mock(side_effect=[False, True])
        self.service(update=update)
        self.assertEqual(update.call_count, 2)

    def test_installer_is_the_copy_taken_with_the_checked_source(self):
        _, controls, installs, _ = self.prepare_update()
        original = (self.root / 'scripts/install_app.py').read_text()
        controls.side_effect = lambda *args: self.write('scripts/install_app.py', 'another branch')
        used = []
        installs.side_effect = lambda candidate, app, output, installer: used.append(
            (installer.read_text(), installer.with_name('verify_bundle.py').is_file()))
        self.assertTrue(updater.update(self.app, self.folder, {}, {'latest': (1,)}, 'new'))
        self.assertEqual(used, [(original, True)])

    def test_deleting_dist_while_running_does_not_stop_updates(self):
        _, _, installs, _ = self.prepare_update()
        installs.return_value = None
        shutil.rmtree(self.root / 'dist')
        self.assertTrue(updater.update(self.app, self.folder, {}, {'latest': (1,)}, 'new'))

    def test_an_app_that_quits_late_is_opened_again(self):
        _, controls, installs, launches = self.prepare_update()
        answers = iter([True, True, False])

        def control(folder, action, app):
            if action == 'quit':
                raise subprocess.CalledProcessError(2, ['app-control'])
            return next(answers)
        controls.side_effect = control
        with mock.patch.object(updater.time, 'sleep'):
            with self.assertRaises(subprocess.CalledProcessError) as raised:
                updater.update(self.app, self.folder, {}, {'latest': (1,)}, 'new')
        launches.assert_called_once()
        installs.assert_not_called()
        with mock.patch.object(updater, 'notify') as notify:
            updater.report_failure(self.folder, {}, 'new', raised.exception)
        self.assertIn('앱 종료 실패 · 기존 앱 유지', notify.call_args.args[0])

    def test_an_app_that_never_quits_is_left_running(self):
        _, controls, installs, launches = self.prepare_update()

        def control(folder, action, app):
            if action == 'quit':
                raise subprocess.CalledProcessError(2, ['app-control'])
            return True
        controls.side_effect = control
        with mock.patch.object(updater, 'LATE_QUIT', 0):
            with self.assertRaises(subprocess.CalledProcessError):
                updater.update(self.app, self.folder, {}, {'latest': (1,)}, 'new')
        launches.assert_not_called()
        installs.assert_not_called()

    def test_bundles_of_a_failed_launch_are_archived_and_later_pruned(self):
        real_keep = updater.keep_backup
        backup, failed = self.owned(), self.owned('20260101T000001Z', '00000002')
        commands, _, installs, launches = self.prepare_update()

        def step(args, output=None, *rest, **kwargs):
            if '--restore' in args:
                output.write('Installed\nPrevious bundle kept at ' + str(failed) + '\n')
        commands.side_effect = step
        installs.return_value = backup
        launches.side_effect = [RuntimeError('fixture new app failed'), None]

        def archive(bundle, folder):
            target = self.write('state/previous/' + Path(bundle).stem + '.zip')
            shutil.rmtree(bundle)
            return target
        state = {'backups': []}
        with mock.patch.object(updater, 'keep_backup', real_keep), \
                mock.patch.object(updater, 'archive_backup', side_effect=archive):
            with self.assertRaisesRegex(RuntimeError, 'fixture new app failed'):
                updater.update(self.app, self.folder, state, {'latest': (1,)}, 'next')
            archives = [self.folder / 'previous' / (path.stem + '.zip') for path in (backup, failed)]
            self.assertEqual(updater.read_state(self.folder)['backups'], [str(path) for path in archives])
            self.assertEqual(list((self.root / 'Applications').glob('ContextOS.previous-*')), [])
            latest = self.owned('20260101T000002Z', '00000003')
            installs.return_value, launches.side_effect = latest, None
            self.assertTrue(updater.update(self.app, self.folder, state, {'latest': (1,)}, 'fixed'))
        self.assertTrue(archives[0].exists())
        self.assertFalse(archives[1].exists(), 'the failed build is pruned after the next success')

    def test_stop_request_during_watcher_compilation_is_kept(self):
        handlers = {number: signal.getsignal(number) for number in (signal.SIGTERM, signal.SIGINT)}
        self.addCleanup(lambda: [signal.signal(number, handler) for number, handler in handlers.items()])

        def compile_watcher(_folder):
            os.kill(os.getpid(), signal.SIGTERM)
        app = Path(os.path.realpath(self.app))
        with mock.patch.object(updater, 'ROOT', self.root), \
                mock.patch.object(updater, 'HOME_STATE', self.folder), \
                mock.patch.object(updater.sys, 'argv', ['dev_auto_update.py', 'run', '--to', str(app)]), \
                mock.patch.object(updater, 'build_watcher', side_effect=compile_watcher), \
                mock.patch.object(updater, 'snapshot', return_value={'a': (1,)}), \
                mock.patch.object(updater, 'update') as update:
            updater.main()
            update.assert_not_called()
            with self.assertRaises(InterruptedError):
                updater.run(app, self.folder, once=True)

    def test_every_failed_build_is_logged_but_a_standing_error_only_once(self):
        saves = iter([{'a': (n,)} for n in range(4)])
        latest = [None]

        def scan():
            latest[0] = next(saves, latest[0])
            return latest[0]
        with mock.patch.object(updater, 'log') as log:
            self.service(scan, ticks=6, update=mock.Mock(side_effect=self.staged('빌드 실패')))
            self.service(ticks=2, update=mock.Mock(side_effect=RuntimeError('same')))
            self.service(ticks=2, update=mock.Mock(side_effect=RuntimeError('same')))
            failed = [call for call in log.call_args_list if 'Update failed' in call.args[0]]
            self.assertEqual(len(failed), 6)
            log.reset_mock()
            self.service(ticks=5, info=mock.Mock(side_effect=OSError('app is missing')))
            failed = [call for call in log.call_args_list if 'Update failed' in call.args[0]]
            self.assertEqual(len(failed), 1)

    def test_damaged_state_starts_over_instead_of_crashing(self):
        for contents in ('', '{"build": "1', '[]'):
            with self.subTest(contents=contents):
                (self.folder / 'state.json').write_text(contents)
                made = self.service(ticks=1, update=mock.Mock(return_value=True))
                self.assertIn('상태 파일이 손상되어', made['notify'].call_args_list[0].args[0])
                self.assertEqual((self.folder / 'state.damaged.json').read_text(), contents)

    def test_status_reports_a_damaged_state_without_moving_it(self):
        (self.folder / 'state.json').write_text('{')
        with mock.patch.object(updater, 'HOME_STATE', self.folder), \
                mock.patch.object(updater, 'PLIST', self.root / 'missing.plist'), \
                mock.patch.object(updater.sys, 'argv', ['dev_auto_update.py', 'status']), \
                mock.patch.object(updater.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)), \
                mock.patch('builtins.print') as shown:
            updater.main()
        self.assertIn('state.json', __import__('json').loads(shown.call_args.args[0])['error'])
        self.assertTrue((self.folder / 'state.json').exists())

    def test_unreadable_archives_keep_the_bundle(self):
        good = self.root / 'good.zip'
        with zipfile.ZipFile(good, 'w', zipfile.ZIP_DEFLATED) as archive:
            archive.writestr('ContextOS.app/Contents/Info.plist', 'x' * 5000)
        data = good.read_bytes()
        broken = bytearray(data)
        name_end = 30 + len('ContextOS.app/Contents/Info.plist')
        broken[name_end:name_end + 8] = b'\xff' * 8  # not a deflate stream
        for contents in (b'garbage', data[:len(data) // 2], bytes(broken)):
            with self.subTest(size=len(contents)):
                bundle = self.owned(suffix='%08x' % (len(contents) + contents[-1]))

                def ditto(args, contents=contents, **kwargs):
                    Path(args[-1]).write_bytes(contents)
                    return subprocess.CompletedProcess(args, 0)
                with mock.patch.object(updater.subprocess, 'run', side_effect=ditto):
                    self.assertEqual(updater.keep_backup(bundle, self.app, self.folder), bundle)
                self.assertTrue(bundle.exists())
                self.assertEqual(list((self.folder / 'previous').glob('*')), [])

    def test_enable_passes_the_branch_setting_to_the_service(self):
        app = Path(os.path.realpath(self.app))
        plist = self.root / 'LaunchAgents/fixture.plist'

        def enable():
            with mock.patch.object(updater, 'PLIST', plist), \
                    mock.patch.object(updater, 'HOME_STATE', self.folder), \
                    mock.patch.object(updater.sys, 'argv', ['dev_auto_update.py', 'enable', '--to', str(app)]), \
                    mock.patch.object(updater, 'unload'), \
                    mock.patch.object(updater.subprocess, 'run'), mock.patch('builtins.print'):
                updater.main()
            return plistlib.loads(plist.read_bytes())['EnvironmentVariables']
        with mock.patch.dict(os.environ, {'CONTEXTOS_DEV_UPDATE_BRANCHES': 'main,trial'}):
            self.assertEqual(enable()['CONTEXTOS_DEV_UPDATE_BRANCHES'], 'main,trial')
        with mock.patch.dict(os.environ):
            os.environ.pop('CONTEXTOS_DEV_UPDATE_BRANCHES', None)
            self.assertEqual(list(enable()), ['PATH'])


if __name__ == '__main__':
    unittest.main(verbosity=2)
