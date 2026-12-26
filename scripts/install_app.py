#!/usr/bin/env python3
"""Explicit local installation with a retained previous bundle. No data cleanup."""
import argparse
import contextlib
import datetime
import fcntl
import os
import pathlib
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import uuid

def identity(app):
    with (app/'Contents/Info.plist').open('rb') as stream:
        info=plistlib.load(stream)
    if info.get('CFBundleIdentifier')!='com.contextos.app':
        raise ValueError('Target must be a ContextOS bundle.')
    for relative in ['MacOS/ContextOSApp','Resources/contextos','Resources/contextos-mcp']:
        if not os.access(app/'Contents'/relative,os.X_OK):
            raise ValueError('ContextOS executable missing: '+relative)

def running(target):
    # Anchored: another path that merely contains this one is a different app.
    # A process may have been started through the real path of a linked folder.
    binary=target/'Contents/MacOS/ContextOSApp'
    names='|'.join(re.escape(path) for path in sorted({str(binary),os.path.realpath(binary)}))
    return subprocess.run(['/usr/bin/pgrep','-f','^('+names+')( |$)'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode==0

@contextlib.contextmanager
def exclusive(folder):
    """One installer per folder. The system drops the lock when its owner dies, however it dies."""
    descriptor=os.open(folder,os.O_RDONLY)
    try:
        try:
            fcntl.flock(descriptor,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError('Another installation is running in '+str(folder)+'.') from None
        with contextlib.suppress(OSError):
            (folder/'.contextos-install.lock').rmdir() # left by an older installer that was killed
        yield
    finally:
        os.close(descriptor)

def updater_script(target):
    """The development updater registered for this app, which would replace a restored one."""
    for path in (pathlib.Path.home()/'Library/LaunchAgents').glob('com.contextos.dev-auto-update.*.plist'):
        try:
            arguments=plistlib.loads(path.read_bytes())['ProgramArguments']
            if str(target) in arguments:
                return next(value for value in arguments if value.endswith('dev_auto_update.py'))
        except Exception: # unreadable or unrelated registration; the restore itself is done
            continue
    return None

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app',type=pathlib.Path)
    parser.add_argument('--to',type=pathlib.Path,default=pathlib.Path.home()/'Applications/ContextOS.app')
    parser.add_argument('--restore',action='store_true',help='Restore a retained older bundle; keep the current one as another backup.')
    args=parser.parse_args()
    source=args.app.resolve()
    target=args.to.absolute()
    if target.name!='ContextOS.app' or target.is_symlink() or source==target.resolve():
        raise ValueError('Choose a separate, non-symlink ContextOS.app target.')
    identity(source)
    if target.exists():
        identity(target) # never overwrite an unrelated app or arbitrary directory
    if running(target):
        raise ValueError('Quit the ContextOS app at the target path before installing.')
    target.parent.mkdir(parents=True,exist_ok=True)
    with exclusive(target.parent):
        install(source,target,args.restore)
    updater=updater_script(target) if args.restore else None
    if updater:
        print('주의: 개발용 자동 업데이트가 켜져 있어 복원한 앱을 현재 소스로 다시 덮어쓸 수 있습니다. 복원한 앱을 유지하려면 끄세요: python3 '+shlex.quote(updater)+' disable')

def install(source,target,restore):
    stage=None
    backup=None
    moved=False
    try:
        stage=pathlib.Path(tempfile.mkdtemp(prefix='.contextos-install-',dir=target.parent))
        staged=stage/'ContextOS.app'
        subprocess.run(['/usr/bin/ditto',str(source),str(staged)],check=True)
        identity(staged)
        # A restore is checked for an intact signature too: the bundle usually
        # comes out of an archive extracted into a folder others may write to.
        subprocess.run(['/usr/bin/codesign','--verify','--deep','--strict',str(staged)],check=True)
        if not restore:
            subprocess.run([sys.executable,str(pathlib.Path(__file__).with_name('verify_bundle.py')),str(staged)],check=True)
        if target.exists():
            stamp=datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ')
            backup=target.with_name('ContextOS.previous-'+stamp+'-'+uuid.uuid4().hex[:8]+'.app')
            os.replace(target,backup)
            moved=True
        os.replace(staged,target)
        moved=False
        print('Installed '+str(target)+'. No launch, agent-setting edits or data deletion performed.')
        if backup:
            print('Previous bundle kept at '+str(backup))
            print('Restore explicitly with install_app.sh <previous bundle> --restore --to <target>.')
    except BaseException:
        if moved and backup and not target.exists():
            os.replace(backup,target)
        raise
    finally:
        if stage:
            shutil.rmtree(stage)

if __name__=='__main__':
    try:
        main()
    except (OSError,ValueError,subprocess.CalledProcessError) as error:
        raise SystemExit('Installation stopped: '+str(error))
