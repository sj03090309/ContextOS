#!/usr/bin/env python3
"""Install/update/restore only inside a disposable directory, never the user's app."""
import argparse
import hashlib
import os
import pathlib
import plistlib
import shutil
import subprocess
import sys
import tempfile

parser=argparse.ArgumentParser()
parser.add_argument('--app',required=True,type=pathlib.Path)
args=parser.parse_args()
source=args.app.resolve()
installer=pathlib.Path(__file__).with_name('install_app.py').resolve()

def digest(root):
    return {str(p.relative_to(root)):hashlib.sha256(p.read_bytes()).hexdigest() for p in root.rglob('*') if p.is_file()}

with tempfile.TemporaryDirectory(prefix='contextos-install-test-') as directory:
    root=pathlib.Path(directory)
    target=root/'Applications/ContextOS.app'
    home=root/'home'
    home.mkdir()
    def install(app,restore=False,success=True):
        command=[sys.executable,str(installer),str(app),'--to',str(target)]
        if restore:
            command+=['--restore']
        result=subprocess.run(command,capture_output=True,text=True,timeout=30,env=dict(os.environ,HOME=str(home)))
        assert (result.returncode==0)==success,(result.stdout,result.stderr)
        return result.stdout+result.stderr
    install(source)
    first=digest(target)
    assert first==digest(source)
    install(source)
    backups=list(target.parent.glob('ContextOS.previous-*.app'))
    assert len(backups)==1 and digest(backups[0])==first
    assert '자동 업데이트' not in install(backups[0],restore=True)
    assert digest(target)==first
    # An enabled development updater for this very app would undo the restore.
    agents=home/'Library/LaunchAgents'
    agents.mkdir(parents=True)
    (agents/'com.contextos.dev-auto-update.broken.plist').write_text('<?xml version="1.0"?><plist><dict>')
    agent=agents/'com.contextos.dev-auto-update.fixture.plist'
    for app,warned in [('/Applications/Other/ContextOS.app',False),(str(target),True)]:
        agent.write_bytes(plistlib.dumps({'ProgramArguments':['python3','/checkout/scripts/dev_auto_update.py','run','--to',app]}))
        assert ('/checkout/scripts/dev_auto_update.py disable' in install(backups[0],restore=True))==warned
        assert '자동 업데이트' not in install(source)
    bad=root/'Bad.app'
    shutil.copytree(source,bad)
    info_path=bad/'Contents/Info.plist'
    with info_path.open('rb') as stream:
        info=plistlib.load(stream)
    info['CFBundleIdentifier']='com.example.unrelated'
    with info_path.open('wb') as stream:
        plistlib.dump(info,stream)
    install(bad,success=False)
    assert digest(target)==first
    # Invalid package metadata must still fail when Python assertions are
    # disabled, and a widget cannot silently carry a different build.
    verifier=pathlib.Path(__file__).with_name('verify_bundle.py').resolve()
    bad_executable=root/'WrongExecutable.app'
    shutil.copytree(source,bad_executable)
    info_path=bad_executable/'Contents/Info.plist'
    info=plistlib.loads(info_path.read_bytes())
    info['CFBundleExecutable']='missing'
    info_path.write_bytes(plistlib.dumps(info))
    result=subprocess.run([sys.executable,'-O',str(verifier),str(bad_executable)],capture_output=True,text=True,timeout=30)
    assert result.returncode!=0 and 'Incorrect host executable' in result.stderr,(result.stdout,result.stderr)
    bad_dock_policy=root/'WrongDockPolicy.app'
    shutil.copytree(source,bad_dock_policy)
    info_path=bad_dock_policy/'Contents/Info.plist'
    regular_info=plistlib.loads(info_path.read_bytes())
    for flag in ('LSUIElement','LSBackgroundOnly'):
        info_path.write_bytes(plistlib.dumps(regular_info | {flag: True}))
        result=subprocess.run([sys.executable,'-O',str(verifier),str(bad_dock_policy)],capture_output=True,text=True,timeout=30)
        assert result.returncode!=0 and 'Host must be a regular Dock application' in result.stderr,(result.stdout,result.stderr)
    no_execute=root/'NotExecutable.app'
    shutil.copytree(source,no_execute)
    host=no_execute/'Contents/MacOS/ContextOSApp'
    host.chmod(host.stat().st_mode & ~0o111)
    result=subprocess.run([sys.executable,'-O',str(verifier),str(no_execute)],capture_output=True,text=True,timeout=30)
    assert result.returncode!=0 and 'Executable permission missing' in result.stderr,(result.stdout,result.stderr)
    extension=source/'Contents/PlugIns/ContextOSWidgets.appex'
    if extension.exists():
        bad_widget=root/'WrongWidget.app'
        shutil.copytree(source,bad_widget)
        info_path=bad_widget/'Contents/PlugIns/ContextOSWidgets.appex/Contents/Info.plist'
        info=plistlib.loads(info_path.read_bytes())
        info['CFBundleVersion']='999999'
        info_path.write_bytes(plistlib.dumps(info))
        result=subprocess.run([sys.executable,'-O',str(verifier),str(bad_widget)],capture_output=True,text=True,timeout=30)
        assert result.returncode!=0 and 'Host/widget version mismatch' in result.stderr,(result.stdout,result.stderr)
    # A live installer excludes a second one; one that was killed does not, nor
    # does the lock folder an older version left behind.
    holder=subprocess.Popen([sys.executable,'-c','import fcntl,os,sys,time\n'
        'fcntl.flock(os.open(sys.argv[1],os.O_RDONLY),fcntl.LOCK_EX)\nprint(flush=True)\ntime.sleep(60)',str(target.parent)],stdout=subprocess.PIPE)
    holder.stdout.readline()
    assert 'Another installation is running' in install(source,success=False)
    assert digest(target)==first
    holder.kill()
    holder.wait()
    (target.parent/'.contextos-install.lock').mkdir()
    install(source)
    assert digest(target)==first and not (target.parent/'.contextos-install.lock').exists()
    # Only a process started from the target itself blocks the installation.
    binary=str(target/'Contents/MacOS/ContextOSApp')
    for name,success in [('/Users/nobody'+binary,True),(binary+'Helper',True),(binary,False),(os.path.realpath(binary),False)]:
        process=subprocess.Popen([name,'60'],executable='/bin/sleep')
        try:
            message=install(source,success=success)
            assert success or 'Quit the ContextOS app' in message,message
        finally:
            process.kill()
            process.wait()
print('Install smoke passed: fresh install, retained update, previous-app restore, invalid bundle, installer lock, running-app check and updater warning. Disposable target only.')
