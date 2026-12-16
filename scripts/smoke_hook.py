#!/usr/bin/env python3
"""Run the built `contextos hook` on stdin JSON, in a disposable home and projects only."""
import argparse
import json
import os
import pathlib
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser()
parser.add_argument('--cli', required=True, type=pathlib.Path)
cli = parser.parse_args().cli.resolve()

HEADER = '[ContextOS] 요청에 나온 이름이 있는 파일:\n'
PYTEST = '테스트 실행: .venv/bin/python -m pytest -q'
MANAGED = pathlib.Path('/Library/Application Support/ClaudeCode/managed-settings.json')


def managed_read_rules():
    """A machine-wide Read deny/ask rule (or unreadable file) keeps the outline off."""
    if not MANAGED.exists():
        return False
    try:
        permissions = json.loads(MANAGED.read_text()).get('permissions') or {}
        return any(str(rule).startswith('Read') for key in ('deny', 'ask') for rule in permissions.get(key) or [])
    except Exception:
        return True


with tempfile.TemporaryDirectory(prefix='contextos-hook-') as directory:
    base = pathlib.Path(directory).resolve()
    home = base / 'home'
    home.mkdir()
    env = {key: value for key, value in os.environ.items() if key not in ('CLAUDE_CONFIG_DIR', 'CONTEXTOS_MODEL')}
    env.update(CFFIXED_USER_HOME=str(home), HOME=str(home))

    def hook(event, cwd, session, **fields):
        payload = dict(hook_event_name=event, cwd=str(cwd), session_id=session, **fields)
        result = subprocess.run([str(cli), 'hook'], input=json.dumps(payload).encode(), env=env,
                                cwd=str(cwd), capture_output=True, timeout=60)
        assert result.returncode == 0, (payload, result.returncode, result.stderr)
        return result.stdout

    def context(out):
        output = json.loads(out)['hookSpecificOutput']
        assert output['hookEventName'] == 'UserPromptSubmit', output
        return output['additionalContext']

    def prompt(cwd, session, text):
        return hook('UserPromptSubmit', cwd, session, prompt=text)

    # A small project with no test environment.
    project = base / 'demo'
    (project / 'src').mkdir(parents=True)
    (project / 'backend').mkdir()
    (project / 'pyproject.toml').write_text('[project]\nname = "demo"\n')
    (project / 'src/login.py').write_text('def login(user, password):\n    return check(user, password)\n\n'
                                          'def check(user, password):\n    return True\n')
    for name in 'abc':
        (project / f'src/{name}_step.py').write_text(f'def run_{name}(value):\n    return value\n')
    state = project / '.contextos'

    # (a) A prompt that names a file gets the hint as hook JSON.
    assert context(prompt(project, 's1', 'login.py 에서 check 가 항상 True 를 돌려줘요')) == HEADER + '- src/login.py  L4 check\n'
    assert (state / 'index.sqlite').is_file()

    # (b) An ordinary sentence prints nothing at all.
    for text in ('로그인이 왜 느린지 알려줘', '결제 금액 계산을 다시 확인해줘'):
        assert prompt(project, 's1', text) == b'', text
    # A file name with a particle between two references once ended the process.
    prompt(project, 's1', 'src/main.c++을src/main.cpp로 바꿔줘')

    # (c) Three named files: two now, the third when it is named again.
    three = 'a_step.py, b_step.py, c_step.py 를 같이 고쳐줘'
    assert context(prompt(project, 's2', three)) == HEADER + '- src/a_step.py\n- src/b_step.py\n'
    assert context(prompt(project, 's2', three)) == HEADER + '- src/c_step.py\n'
    assert prompt(project, 's2', three) == b''

    # (c2) A name written as code: where it appears (the agent's first grep), once per session.
    searched = context(prompt(project, 's6', '`run_a` 가 값을 그대로 돌려줘요'))
    assert searched.startswith('[ContextOS] 요청에 나온 이름·문구를 색인된 파일 '), searched
    assert '`run_a` 1곳:\n  src/a_step.py:1: def run_a(value):\n' in searched, searched
    assert 'src/a_step.py  ' not in searched, searched   # the name list adds nothing the search shows
    assert prompt(project, 's6', '`run_a` 가 값을 그대로 돌려줘요') == b''

    # (d) A stop event from a subfolder leaves the model in the project; a subagent's does not.
    assert hook('Stop', project / 'backend', 's3', model='claude-opus-5-5') == b''
    assert json.loads((state / '.hook-s3.model.json').read_text()) == {'model': 'claude-opus-5-5'}
    assert not (project / 'backend/.contextos').exists()
    assert hook('Stop', project / 'backend', 's4', model='claude-haiku-5-5', agent_id='agent-1') == b''
    assert not (state / '.hook-s4.model.json').exists()

    # (e) The outline: off lets every Read through; on answers the first whole
    # Read of a large code file once per session, and nothing else.
    big = project / 'src/big.py'
    big.write_text('\n'.join(f'def step_{i}(value):\n' + '    value = value * 1000 + 1234567\n' * 8 + '    return value\n'
                             for i in range(80)))
    assert len(big.read_text()) > 20_000

    def read(session, path, **more):
        return hook('PreToolUse', project, session, tool_name='Read', tool_input=dict(file_path=str(path), **more))

    assert read('s5', big) == b''
    assert not list(state.glob('.outline-*'))
    flag = home / 'Library/Application Support/ContextOS/outline-first'
    flag.parent.mkdir(parents=True, exist_ok=True)
    flag.write_bytes(b'')
    if managed_read_rules():
        assert read('s5', big) == b''
        print('note: managed Claude settings hold a Read rule here; the outline stays out, as designed.')
    else:
        assert read('s5', project / 'src/login.py') == b''      # small: through, and not marked
        assert read('s5', big, offset=1, limit=50) == b''       # a ranged read is not a whole read
        assert not list(state.glob('.outline-*'))
        decision = json.loads(read('s5', big))['hookSpecificOutput']
        assert decision['hookEventName'] == 'PreToolUse' and decision['permissionDecision'] == 'deny', decision
        reason = decision['permissionDecisionReason']
        assert '파일 내용은 아직 전달되지 않았습니다' in reason and 'step_0' in reason and 'step_79' in reason, reason
        assert '1234567' not in reason
        assert len(list(state.glob('.outline-*'))) == 1
        assert read('s5', big) == b''                           # the same Read again goes through
        assert len(list(state.glob('.outline-*'))) == 1
        flag.unlink()
        assert read('s6', big) == b''                           # off again: a new session is not answered
        assert len(list(state.glob('.outline-*'))) == 1

    # A session's first state file clears state files last written over thirty
    # days ago, and nothing else in the folder.
    old = time.time() - 31 * 24 * 60 * 60
    for name in ('.hook-gone.json', '.hook-gone.model.json', '.outline-0000', 'memory.md', 'notes.json'):
        (state / name).write_text('[]')
        os.utime(state / name, (old, old))
    assert context(prompt(project, 's7', 'login.py 를 봐줘')).startswith(HEADER + '- src/login.py')
    assert not any((state / name).exists() for name in ('.hook-gone.json', '.hook-gone.model.json', '.outline-0000'))
    assert (state / 'memory.md').exists() and (state / 'notes.json').exists() and (state / 'index.sqlite').exists()
    assert (state / '.hook-s3.model.json').exists()

    # (f) A project with its own pytest gets the test command once per session,
    # on a prompt that names no file, from the first prompt of a fresh project.
    tested = base / 'tested'
    (tested / '.venv/bin').mkdir(parents=True)
    (tested / 'pyproject.toml').write_text('[project]\nname = "tested"\n')
    (tested / 'app.py').write_text('def total(items):\n    return sum(items)\n')
    (tested / '.venv/bin/pytest').write_text('#!/bin/sh\n')
    (tested / '.venv/bin/python').symlink_to('/nonexistent/python3')
    assert not (tested / '.contextos').exists()
    assert context(prompt(tested, 't1', '합계가 틀리게 나오는 이유를 찾아줘')) == PYTEST + '\n'
    assert prompt(tested, 't1', '합계가 틀리게 나오는 이유를 찾아줘') == b''
    assert context(prompt(tested, 't1', 'app.py 의 total 을 고쳐줘')) == HEADER + '- app.py  L1 total\n'
    assert context(prompt(tested, 't2', '합계가 틀리게 나오는 이유를 찾아줘')) == PYTEST + '\n'
    assert context(prompt(tested, 't3', 'app.py 의 total 을 고쳐줘')) == HEADER + '- app.py  L1 total\n\n' + PYTEST + '\n'
    # A rule file that names pytest without its path leaves the line in; one
    # that already says how to run tests keeps it out.
    (tested / 'AGENTS.md').write_text('`pytest -q` cover the complete local suite.\n')
    assert context(prompt(tested, 't4', '합계가 틀리게 나오는 이유를 찾아줘')) == PYTEST + '\n'
    (tested / '.claude').mkdir()
    (tested / '.claude/CLAUDE.md').write_text('테스트는 `uv run pytest`로 돌립니다.\n')
    assert prompt(tested, 't5', '합계가 틀리게 나오는 이유를 찾아줘') == b''

    # The environment in the one folder under the root: enter it first.
    nested = base / 'nested'
    (nested / 'backend/.venv/bin').mkdir(parents=True)
    (nested / 'frontend').mkdir()
    (nested / 'package.json').write_text('{"name": "nested"}\n')
    (nested / 'backend/app.py').write_text('def total(items):\n    return sum(items)\n')
    (nested / 'backend/.venv/bin/pytest').write_text('#!/bin/sh\n')
    (nested / 'backend/.venv/bin/python').symlink_to('/nonexistent/python3')
    assert context(prompt(nested, 'n1', '합계가 틀리게 나오는 이유를 찾아줘')) == '테스트 실행: cd backend && .venv/bin/python -m pytest -q\n'
    assert prompt(nested, 'n1', '합계가 틀리게 나오는 이유를 찾아줘') == b''
    (nested / 'worker/venv/bin').mkdir(parents=True)                # a second one: not guessed
    for tool in ('pytest', 'python'):
        (nested / 'worker/venv/bin' / tool).write_text('#!/bin/sh\n')
    assert prompt(nested, 'n2', '합계가 틀리게 나오는 이유를 찾아줘') == b''

    # (g) Codex runs the same hook with its own event JSON (turn_id, model on
    # every event): the same hint answer, and its model is not left for a
    # Claude Code session in the project to read.
    codex = dict(turn_id='turn-1', model='gpt-6.2-sol', permission_mode='default',
                 transcript_path=str(home / '.codex/sessions/rollout-2026-12-16T00-00-00-c1.jsonl'))
    assert context(hook('UserPromptSubmit', project, 'c1', prompt='login.py 를 봐줘', **codex)).startswith(HEADER + '- src/login.py')
    assert hook('Stop', project, 'c1', stop_hook_active=False, last_assistant_message='done', **codex) == b''
    assert not (state / '.hook-c1.model.json').exists()

    # Nothing was written outside the temporary home and projects by name.
    assert not (home / '.claude').exists() and not (home / '.contextos-backups').exists()

print('Hook smoke passed: named hint, silent prompt, third file next, code name search once, model record, outline on/off, '
      'stale state cleanup, test command once; temporary home and projects only.')
