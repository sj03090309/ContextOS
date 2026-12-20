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
    env=dict(os.environ,CFFIXED_USER_HOME=str(home),HOME=str(home))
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
    # Slim (claude.ai connectors and unused skill descriptions), managed apart
    # from the connection: preview writes nothing and never shows prompt text,
    # apply then off is byte-exact, connect/disconnect/restore-settings work
    # while it is on, and a key the user set is never changed.
    settings=home/'.claude/settings.json'
    connected_settings=settings.read_bytes()
    session=home/'.claude/projects/-work/session.jsonl'
    session.parent.mkdir(parents=True)
    session.write_text('\n'.join([
        json.dumps({'type':'attachment','timestamp':'2026-12-10T00:00:00Z','attachment':{'type':'skill_listing','content':'DUMMY_PRIVATE_VALUE','names':['unused-skill','used-skill','plugin:other']}},separators=(',',':')),
        json.dumps({'type':'user','message':{'role':'user','content':'DUMMY_PRIVATE_VALUE prompt'}},separators=(',',':')),
        '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Skill","input":{"skill":"used-skill"}}]}}',
        '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_2","name":"mcp__claude_ai_Vercel__list_projects","input":{}}]}}'])+'\n')
    def slim(*arguments,success=True):
        return run('slim','--agent','Claude Code',*arguments,success=success).stdout
    def overrides():
        return json.loads(settings.read_text()).get('skillOverrides')
    before=snapshot()
    preview=slim()
    assert '현재: 꺼짐' in preview and 'Vercel 1회' in preview and 'unused-skill' in preview and 'used-skill,' not in preview,preview
    assert 'plugin:other' not in preview and snapshot()==before,preview
    slim('--apply')
    on=settings.read_bytes()
    assert json.loads(on)['disableClaudeAiConnectors'] is True and overrides()=={'unused-skill':'name-only'}
    again=slim()
    assert '현재: 켜짐' in again and '변경할 설정이 없습니다' in again,again
    # Restore-settings while on: the connection is already as restored.
    assert '변경할 설정이 없습니다' in run('restore-settings','--agent','Claude Code','--apply').stdout
    slim('--off','--apply')
    assert settings.read_bytes()==connected_settings
    # Disconnect, turn on, restore the connection: it comes back with these entries kept.
    run('disconnect','--agent','Claude Code','--apply')
    slim('--apply')
    restored=run('restore-settings','--agent','Claude Code','--apply').stdout
    assert '켜진 채로 둬요' in restored,restored
    assert settings.read_bytes()==on,settings.read_text()
    kept=run('disconnect','--agent','Claude Code','--apply').stdout
    assert '그대로 둬요' in kept and overrides()=={'unused-skill':'name-only'},kept
    run('connect','--agent','Claude Code','--apply')
    slim('--off','--apply')
    assert json.loads(settings.read_text())==json.loads(connected_settings)
    # Turned off after connecting while on: restore goes back to before that
    # connect with these entries left out, and connect brings it back.
    undone=run('restore-settings','--agent','Claude Code','--apply').stdout
    assert '빼 둔 채로 복구해요' in undone,undone
    restored_json=json.loads(settings.read_text())
    assert 'disableClaudeAiConnectors' not in restored_json and 'skillOverrides' not in restored_json,restored_json
    assert restored_json!=json.loads(connected_settings),restored_json
    run('connect','--agent','Claude Code','--apply')
    assert json.loads(settings.read_text())==json.loads(connected_settings)
    # A connectors key the user set stays as it is; skills are still offered.
    user=json.loads(connected_settings); user['disableClaudeAiConnectors']=False
    settings.write_text(json.dumps(user))
    mine=settings.read_bytes()
    assert '그대로 둬요' in slim('--apply')
    assert json.loads(settings.read_text())['disableClaudeAiConnectors'] is False and overrides()=={'unused-skill':'name-only'}
    slim('--off','--apply')
    assert settings.read_bytes()==mine
    run('slim','--agent','Codex',success=False)
    run('slim','--agent','Claude Code','--days','0',success=False)
    settings.write_bytes(connected_settings)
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
    run('slim','--agent','Claude Code','--apply',success=False)
    assert snapshot()==before
    run('connect','--agent','Claude Code','--apply',success=False)
    assert snapshot()==before
print('CLI smoke passed: preview/cancel, Claude hook events and matchers, connect repetition, disconnect, restore, Codex hooks.json, instruction files untouched and an earlier block removed, slim on/off byte-exact beside the connection and never over a user key, malformed settings; temporary home only.')
