#!/usr/bin/env python3
"""CLI integration smoke tests using a disposable Foundation home only."""
import argparse
import base64
import hashlib
import json
import os
import pathlib
import subprocess
import tempfile

parser=argparse.ArgumentParser()
parser.add_argument('--binary',required=True,type=pathlib.Path)
args=parser.parse_args()
binary=args.binary.resolve()
with tempfile.TemporaryDirectory(prefix='contextos-cli-home-') as directory:
    home=pathlib.Path(directory)
    env=dict(os.environ,CFFIXED_USER_HOME=str(home))
    def run(*arguments,success=True):
        result=subprocess.run([str(binary),*arguments],env=env,capture_output=True,text=True,timeout=30)
        assert (result.returncode==0)==success,(arguments,result.stdout,result.stderr)
        assert 'DUMMY_PRIVATE_VALUE' not in result.stdout+result.stderr
        return result
    def ours(command):
        # Foundation spells a build under /private/tmp as /tmp; same file.
        return command.endswith(' hook') and os.path.realpath(command[:-5])==str(binary)
    def snapshot():
        return {str(p.relative_to(home)):hashlib.sha256(p.read_bytes()).hexdigest()
                for p in home.rglob('*') if p.is_file() and '.contextos-backups' not in p.parts}
    (home/'.claude.json').write_text('{"user_key":"DUMMY_PRIVATE_VALUE","mcpServers":{"other":{"command":"keep"}}}')
    (home/'.codex').mkdir()
    (home/'.codex/config.toml').write_text('# keep my comments\nmodel="fixture"\n[mcp_servers.other]\ncommand="keep"\n')
    (home/'.codex/hooks.json').write_text('{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/keep/other-hook","timeout":5}]}]}}')
    # The user's own rules in one instruction file, no file at all for the other.
    rules='# my rules\r\nkeep  \n'.encode()
    (home/'.claude').mkdir()
    (home/'.claude/CLAUDE.md').write_bytes(rules)
    before=snapshot()
    run('connect','--agent','Claude Code'); run('connect','--agent','Codex')
    assert snapshot()==before
    assert not (home/'.contextos-backups').exists()
    for agent in ['Claude Code','Codex']:
        run('connect','--agent',agent,'--apply')
        connected=snapshot()
        # Connect writes no instruction block: the file is not touched or created.
        assert (home/'.claude/CLAUDE.md').read_bytes()==rules
        assert not (home/'.codex/AGENTS.md').exists()
        if agent=='Claude Code':
            hooks=json.loads((home/'.claude/settings.json').read_text())['hooks']
            assert {event:[g.get('matcher') for g in hooks[event]] for event in hooks}=={
                'UserPromptSubmit':[None],'Stop':[None],'PreToolUse':['Read'],'PostToolUse':['Bash|Grep']},hooks
            assert all(ours(h['command']) for groups in hooks.values() for g in groups for h in g['hooks']),hooks
        if agent=='Codex':
            assert set(json.loads((home/'.codex/hooks.json').read_text())['hooks'])=={'UserPromptSubmit','Stop'}
            stop=json.loads((home/'.codex/hooks.json').read_text())['hooks']['Stop']
            commands=[h['command'] for g in stop for h in g['hooks']]
            assert commands[:-1]==['/keep/other-hook'] and ours(commands[-1]),stop
        run('connect','--agent',agent,'--apply')
        assert snapshot()==connected
        run('disconnect','--agent',agent,'--apply')
        disconnected=snapshot()
        run('disconnect','--agent',agent,'--apply')
        assert snapshot()==disconnected
        run('restore-settings','--agent',agent,'--apply')
        assert snapshot()==connected
        run('restore-settings','--agent',agent,'--apply')
        assert snapshot()==connected
    assert json.loads((home/'.claude.json').read_text())['user_key']=='DUMMY_PRIVATE_VALUE'
    assert '# keep my comments' in (home/'.codex/config.toml').read_text()
    assert '/keep/other-hook' in (home/'.codex/hooks.json').read_text()
    assert (home/'.claude/CLAUDE.md').read_bytes()==rules and not (home/'.codex/AGENTS.md').exists()
    # A block an earlier connect wrote and recorded: applying again removes
    # exactly it, shows that in the preview, and restore puts it back.
    block='<!-- ContextOS:begin -->\nwritten by an earlier connect\n<!-- ContextOS:end -->'
    earlier=rules+block.encode()+b'\n## added later\n'
    (home/'.claude/CLAUDE.md').write_bytes(earlier)
    receipt=home/'.contextos-backups/owners/claude.json'
    record=json.loads(receipt.read_text())
    record['mutations'].append({'kind':'instruction','file':'.claude/CLAUDE.md','path':[],
                                'after':base64.b64encode(block.encode()).decode()})
    receipt.write_text(json.dumps(record))
    before=snapshot()
    preview=run('connect','--agent','Claude Code').stdout
    assert '.claude/CLAUDE.md' in preview and '지워요' in preview,preview
    assert snapshot()==before
    run('connect','--agent','Claude Code','--apply')
    assert (home/'.claude/CLAUDE.md').read_bytes()==rules+b'## added later\n'
    assert '변경할 설정이 없습니다' in run('connect','--agent','Claude Code','--apply').stdout
    run('restore-settings','--agent','Claude Code','--apply')
    assert (home/'.claude/CLAUDE.md').read_bytes()==earlier
    # Edited by the user, or never ContextOS's: left as it is, and said so.
    edited=earlier.replace(b'written by',b'rewritten after')
    (home/'.claude/CLAUDE.md').write_bytes(edited)
    (home/'.codex/AGENTS.md').write_bytes(b'<!-- ContextOS:begin -->\nmy own note\n')
    for agent,file in [('Claude Code','.claude/CLAUDE.md'),('Codex','.codex/AGENTS.md')]:
        kept=(home/file).read_bytes()
        assert '손대지 않았어요' in run('connect','--agent',agent,'--apply').stdout
        assert (home/file).read_bytes()==kept
    (home/'.claude/settings.json').write_text('{"secret":"DUMMY_PRIVATE_VALUE",')
    before=snapshot()
    run('connect','--agent','Claude Code','--apply',success=False)
    assert snapshot()==before
print('CLI smoke passed: preview/cancel, Claude hook events and matchers, connect repetition, disconnect, restore, Codex hooks.json, instruction files untouched and an earlier block removed, malformed settings; temporary home only.')
