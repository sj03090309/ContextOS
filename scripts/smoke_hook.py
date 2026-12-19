#!/usr/bin/env python3
"""Run the built `contextos hook` on stdin JSON, in a disposable home and projects only."""
import argparse
import fcntl
import json
import os
import pathlib
import shutil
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

    def built(root, seconds=60):
        """Wait until a background index build of `root` has finished."""
        lock = root / '.contextos/index.lock'
        for _ in range(seconds * 10):
            if (root / '.contextos/index.sqlite').exists() and lock.exists():
                with open(lock) as handle:
                    try:
                        fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)
                        return
                    except BlockingIOError:
                        pass
            time.sleep(0.1)
        raise AssertionError(f'no index for {root}')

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
    # (b2) What a host put in front of the prompt (the desktop app's artifact view,
    # a moved Codex conversation's header) is not read for names; what follows is.
    artifact = ('<artifact-view-context artifact="00000000-0000-0000-0000-000000000000">\n'
                '{"context":{"files":["src/login.py","src/a_step.py"]}}\n</artifact-view-context>\n\n')
    assert prompt(project, 'w1', artifact + '이 화면 색을 바꿔줘') == b''
    moved = '[Codex에서 옮겨온 대화 · 원래 제목: login.py 정리 · 시작일 2026-11-25 · 도구 실행 기록은 빠지고 대화 글만 담김]\n\n'
    assert prompt(project, 'w1', moved + '이 화면 색을 바꿔줘') == b''
    assert context(prompt(project, 'w1', artifact + 'login.py 에서 check 가 항상 True 를 돌려줘요')) == HEADER + '- src/login.py  L4 check\n'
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
    assert searched.split('\n')[0].endswith('개에서 찾은 결과(grep -rnw와 같음):'), searched
    # The function's body follows, so the list points at it: the line goes out once.
    assert '`run_a` 1곳:\n  src/a_step.py:1 (아래 본문)\n\nsrc/a_step.py L1-2 `run_a`:\n1: def run_a(value):\n' in searched, searched
    assert searched.count('def run_a(value):') == 1, searched
    assert 'src/a_step.py  ' not in searched, searched   # the name list adds nothing the search shows
    assert prompt(project, 's6', '`run_a` 가 값을 그대로 돌려줘요') == b''

    # (c3) A name is found as a whole name (`tally_rows`, not `tally_rows_twice`); the call comes
    # before the line that is only a comment; a name found only inside longer ones says so.
    (project / 'src/tally.py').write_text('# tally_rows feeds the report\ndef tally_rows(rows):\n    return len(rows)\n\n'
                                          'def tally_rows_twice(rows):\n    return tally_rows(rows) * 2\n')
    whole = context(prompt(project, 's8', '`tally_rows` 가 틀린 값을 돌려줘요'))
    assert ('`tally_rows` 3곳:\n  src/tally.py:2 (아래 본문)\n  src/tally.py:6: return tally_rows(rows) * 2\n'
            '  src/tally.py:1: # tally_rows feeds the report\n') in whole, whole
    assert 'src/tally.py:5' not in whole and whole.count('def tally_rows(rows):') == 1, whole
    inside = context(prompt(project, 's8', '`tally_row` 는 어디에 있나요'))
    assert '`tally_row` 4곳(코드에서는 더 긴 이름의 일부로만):\n' in inside and '없음' not in inside, inside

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

    # (h) "기억해:" at the start of a prompt is saved as `remember` would save
    # it, and the agent is told; not from a notification, not a secret.
    noted = base / 'noted'
    noted.mkdir()
    (noted / 'package.json').write_text('{"name": "noted"}\n')
    said = context(prompt(noted, 'm1', '기억해: 패키지 관리자는 pnpm만 씁니다.\n그리고 빌드를 고쳐줘'))
    assert said.startswith('[ContextOS] 사용자가 요청한 대로 ContextOS 기억에 저장했어요: 패키지 관리자는 pnpm만 씁니다. ('), said
    memory = (noted / '.contextos/memory.md').read_text()
    assert '패키지 관리자는 pnpm만 씁니다.' in memory and '빌드를 고쳐줘' not in memory, memory
    assert '이미 있어' in context(prompt(noted, 'm2', 'Remember this: 패키지 관리자는 pnpm만 씁니다'))
    refused = context(prompt(noted, 'm3', '기억: ab'))
    assert '저장하지 못했어요' in refused and '너무 짧습니다' in refused, refused
    secret = context(prompt(noted, 'm4', '기억해: 배포 키는 AKIAIOSFODNN7EXAMPLE 입니다'))
    assert '비밀값' in secret and 'AKIAIOSFODNN7EXAMPLE' not in secret, secret
    assert prompt(noted, 'm5', '<task-notification>기억해: 알림에 붙은 문장</task-notification>') == b''
    assert (noted / '.contextos/memory.md').read_text() == memory
    usage = subprocess.run([str(cli), 'usage', '--days', '1'], env=env, capture_output=True, timeout=60).stdout.decode()
    assert '  remember: 4회' in usage, usage

    # (j) After a search for a name written as code, the one definition the
    # index holds follows the output (PostToolUse), once per conversation; a
    # subagent starts without it. Other tool calls, a project with no index
    # and events this version does not know get nothing at all.
    follow = base / 'follow'
    (follow / 'src').mkdir(parents=True)
    (follow / 'package.json').write_text('{"name": "follow"}\n')
    (follow / 'src/orders.py').write_text('def build_order(items, discount):\n    total = sum(items)\n'
                                          '    if discount:\n        total = total - discount\n    return total\n\n\n'
                                          'def ship_order(order):\n    return order\n')
    (follow / 'src/caller.py').write_text('from src.orders import build_order\n\nresult = build_order([1, 2], 0)\n')

    def post(cwd, session, command=None, grep=None, response=None, **more):
        if grep is not None:
            return hook('PostToolUse', cwd, session, tool_name='Grep', tool_input=grep, tool_response=response, **more)
        ran = subprocess.run(command, shell=True, cwd=str(cwd), capture_output=True, text=True)
        return hook('PostToolUse', cwd, session, tool_name='Bash', tool_input=dict(command=command),
                    tool_response=dict(stdout=ran.stdout, stderr=ran.stderr, interrupted=False, isImage=False), **more)

    def followed(out):
        output = json.loads(out)['hookSpecificOutput']
        assert output['hookEventName'] == 'PostToolUse', output
        return output['additionalContext']

    search = 'grep -rn "build_order" src | head -20'
    assert post(follow, 'f1', search) == b''                     # no index yet: nothing, and none is built
    assert not (follow / '.contextos').exists()
    prompt(follow, 'f0', 'orders.py 를 봐줘')
    built(follow)
    started = time.monotonic()
    body = followed(post(follow, 'f1', search))
    took_follow = time.monotonic() - started
    assert body == ('[ContextOS] 정의: src/orders.py:1 `build_order`\n1: def build_order(items, discount):\n'
                    '2:     total = sum(items)\n3:     if discount:\n4:         total = total - discount\n'
                    '5:     return total\n'), body
    assert post(follow, 's-other', 'ls src') == b''
    assert post(follow, 'f1', search) == b''                     # once per conversation
    assert followed(post(follow, 'f1', search, agent_id='agent-9')) == body   # a subagent has not seen it
    assert post(follow, 'f1', 'grep -rn "build.*order" src') == b''           # a regex, not a name
    # The Grep tool: found nowhere under its glob, so where the index defines it.
    where = followed(post(follow, 'f3', grep=dict(pattern='ship_order', glob='*.ts'),
                          response=dict(mode='files_with_matches', filenames=[], numFiles=0)))
    assert where.endswith('  src/orders.py:8 function `ship_order`\n'), where
    # The prompt hook already gave this function's body: the search adds nothing.
    shown = context(prompt(follow, 'f4', '`ship_order()` 가 주문을 그대로 돌려줘요'))
    assert 'src/orders.py L8-9 `ship_order`' in shown, shown
    assert post(follow, 'f4', 'grep -rn "ship_order(" src') == b''
    assert followed(post(follow, 'f5', 'grep -rn "ship_order(" src')).startswith('[ContextOS] 정의: src/orders.py:8 `ship_order`')
    # Events this version does not answer pass through without a word.
    for event in ('SessionStart', 'PostToolUseFailure', 'SubagentStop'):
        assert hook(event, follow, 'f6', prompt='`build_order` 를 고쳐줘', tool_name='Bash',
                    tool_input=dict(command=search)) == b'', event
    usage = subprocess.run([str(cli), 'usage', '--days', '1'], env=env, capture_output=True, timeout=60).stdout.decode()
    assert '검색 뒤 정의 안내(search_followup): 4회' in usage, usage
    # A leading `cd <project>;` is read like `cd <project> &&`, unless a path would
    # leave the project had that `cd` failed.
    assert followed(post(follow, 'f7', f'cd {follow}; grep -rn "build_order" src | head -20')) == body
    assert post(follow, 'f8', f'cd {follow}/src; grep -rn "build_order" .. | head -20') == b''
    assert post(follow, 'f9', 'grep -rl "build_order" src') == b''             # which files, not what it is
    print(f'note: a PostToolUse hook that followed a search took {took_follow * 1000:.0f} ms')

    # (k) An agent standing below the project root (after `cd backend`, or in
    # a session started there): the project is the nearest indexed folder
    # above, paths are written from where the agent stands (absolute outside
    # that folder), and the session's state stays in the project root.
    mono = base / 'mono'
    (mono / 'backend/app').mkdir(parents=True)
    (mono / 'frontend/src').mkdir(parents=True)
    (mono / 'package.json').write_text('{"name": "mono"}\n')
    (mono / 'backend/pyproject.toml').write_text('[project]\nname = "backend"\n')   # a marker of its own
    orders = ('def build_order(items, discount):\n    total = sum(items)\n    if discount:\n        total = total - discount\n'
              '    return total\n\n\ndef ship_order(order):\n    return order\n')
    (mono / 'backend/app/orders.py').write_text(orders)
    (mono / 'backend/app/api.py').write_text('from app.orders import build_order\n\n\ndef create(items):\n    return build_order(items, 0)\n')
    (mono / 'frontend/src/cart.ts').write_text('export function cartTotal(items: number[]): number {\n  return items.length;\n}\n')
    (mono / 'backend/.venv/bin').mkdir(parents=True)
    (mono / 'backend/.venv/bin/pytest').write_text('#!/bin/sh\n')
    (mono / 'backend/.venv/bin/python').symlink_to('/nonexistent/python3')
    prompt(mono, 'k0', 'orders.py 를 봐줘')
    built(mono)
    inner, beside = mono / 'backend', mono / 'frontend'

    def absolute(text, tail):
        """The absolute path in `text` that ends with `tail`; it must name the file in `mono`."""
        found = [word.split(':')[0] for word in text.split() if word.startswith('/')]
        found = [path for path in found if path.endswith('/' + tail)]
        assert found and all(os.path.samefile(path, mono / tail) for path in found), (text, tail)
        return found[0]

    named = context(prompt(inner, 'k1', '`build_order` 가 할인을 두 번 빼요'))
    # The definition's line points at the body below it; both are named from the agent's folder.
    assert '`build_order` 3곳(파일 2개):\n  app/orders.py:1 (아래 본문)\n  app/api.py:5: return build_order' in named, named
    assert '\napp/orders.py L1-5 `build_order`:\n1: def build_order(items, discount):\n' in named, named
    assert 'backend/' not in named, named
    assert named.endswith('\n' + PYTEST + '\n'), named            # in the environment's folder: no `cd`
    assert not (inner / '.contextos').exists()                    # from the project's index, not one made for the subfolder
    assert context(prompt(inner / 'app', 'k2', '`ship_order()` 가 주문을 그대로 돌려줘요')).startswith(
        HEADER + '- orders.py  L8 ship_order\n\norders.py L8-9 `ship_order`:\n8: def ship_order(order):\n'), 'k2'
    elsewhere = context(prompt(beside, 'k3', 'orders.py 를 봐줘'))
    far = absolute(elsewhere, 'backend/app/orders.py')
    enter = absolute(elsewhere, 'backend')
    assert elsewhere == HEADER + f'- {far}\n\n테스트 실행: cd {enter} && .venv/bin/python -m pytest -q\n', elsewhere
    # A search run in the subfolder: the definition, named from there.
    assert followed(post(inner, 'k4', 'grep -rn "build_order" app/api.py')).startswith(
        '[ContextOS] 정의: app/orders.py:1 `build_order`\n1: def build_order(items, discount):\n'), 'k4'
    assert post(inner, 'k4', 'grep -rn "build_order" app/api.py') == b''
    nowhere = followed(post(beside, 'k5', 'grep -rn "ship_order" src'))
    assert nowhere.endswith(f"  {absolute(nowhere, 'backend/app/orders.py')}:8 function `ship_order`\n"), nowhere
    # The outline of a large file read from the subfolder.
    (inner / 'app/big.py').write_text(big.read_text())
    flag.write_bytes(b'')
    if not managed_read_rules():
        reason = json.loads(hook('PreToolUse', inner, 'k6', tool_name='Read',
                                 tool_input=dict(file_path=str(inner / 'app/big.py'))))['hookSpecificOutput']['permissionDecisionReason']
        assert '전달되지 않았습니다. app/big.py는 ' in reason and 'step_79' in reason, reason
        assert len(list((mono / '.contextos').glob('.outline-*'))) == 1
    flag.unlink()
    # One project, one state folder: nothing was indexed or kept in the subfolders.
    assert not (inner / '.contextos').exists() and not (beside / '.contextos').exists()
    kept = {path.name for path in (mono / '.contextos').glob('.hook-k*')}
    assert {'.hook-k1.terms.json', '.hook-k1.runner.json', '.hook-k2.json', '.hook-k2.bodies.json', '.hook-k3.json',
            '.hook-k3.runner.json', '.hook-k4.bodies.json', '.hook-k5.bodies.json'} <= kept, kept
    # Another checkout inside the project (a worktree, as Claude Code makes
    # them) is not the project around it: nothing from the outer index, and
    # its first prompt indexes the checkout itself.
    tree = mono / '.claude/worktrees/feature'
    (tree / 'backend/app').mkdir(parents=True)
    (tree / '.git').write_text('gitdir: /nonexistent/.git/worktrees/feature\n')
    (tree / 'backend/app/orders.py').write_text('# moved\n\n' + orders)
    assert post(tree, 'k7', 'grep -rn "build_order" backend') == b''
    assert post(tree / 'backend', 'k7', 'grep -rn "build_order" app') == b''
    assert not (tree / '.contextos').exists()
    own = context(prompt(tree, 'k8', '`build_order` 가 할인을 두 번 빼요'))
    assert '  backend/app/orders.py:3 (아래 본문)\n' in own and '\n3: def build_order(items, discount):\n' in own, own
    assert 'api.py' not in own, own
    assert (tree / '.contextos/index.sqlite').is_file()
    assert followed(post(tree / 'backend', 'k9', 'grep -rn "ship_order" app')).startswith('[ContextOS] 정의: app/orders.py:10 `ship_order`\n'), 'k9'

    # (i) No index yet in a larger project: the first prompt does not build it
    # inside the hook. It is built in a separate process, which the hook waits
    # for only briefly, and the next prompt uses it.
    large = base / 'large'
    (large / 'src').mkdir(parents=True)
    (large / 'package.json').write_text('{"name": "large"}\n')
    for i in range(3000):
        (large / f'src/mod{i}.ts').write_text(''.join(
            f'export function step_{i}_{k}(value: number): number {{\n  return value * {k + 2} + {i};\n}}\n' for k in range(30)))
    started = time.monotonic()
    prompt(large, 'l1', '`step_42_7` 이 틀린 값을 돌려줘요')
    took = time.monotonic() - started
    assert took < 6, took
    built(large)
    found = context(prompt(large, 'l2', '`step_42_7` 이 틀린 값을 돌려줘요'))
    assert 'src/mod42.ts:22 (아래 본문)\n\nsrc/mod42.ts L22-24 `step_42_7`:\n22: export function step_42_7' in found, found
    # A plain sentence in a project with no index never waits for one.
    plain = base / 'plain'
    shutil.copytree(large / 'src', plain / 'src')
    (plain / 'package.json').write_text('{"name": "plain"}\n')
    started = time.monotonic()
    assert prompt(plain, 'p1', '로그인이 왜 느린지 알려줘') == b''
    assert time.monotonic() - started < 1.5, time.monotonic() - started
    built(plain)   # the build it started, before the folder is removed
    print(f'note: first prompt in a 3,000-file project without an index took {took:.2f}s')

    # (l) A conversation whose last request sent 200K tokens or more gets one
    # line for the user: `systemMessage`, which Claude Code shows and does not
    # send to the model. Once per 200K step, on any typed prompt, outside a
    # project too; never on an automatic notification.
    transcript = base / 'long.jsonl'

    def spent(tokens):
        transcript.write_text(json.dumps({'type': 'assistant', 'isSidechain': False, 'message': {'usage': {
            'input_tokens': 2, 'cache_creation_input_tokens': 0, 'cache_read_input_tokens': tokens}}}) + '\n')

    def typed(cwd, session, text):
        return hook('UserPromptSubmit', cwd, session, prompt=text, transcript_path=str(transcript))

    spent(150_000)
    assert typed(home, 'n1', '계속') == b''
    spent(231_000)
    assert typed(home, 'n1', '<task-notification>done</task-notification>') == b''
    said = json.loads(typed(home, 'n1', '계속'))
    assert set(said) == {'systemMessage'}, said
    assert '약 23만 토큰' in said['systemMessage'] and '/clear' in said['systemMessage'], said
    assert typed(home, 'n1', '계속') == b''
    both = json.loads(typed(project, 'n2', 'login.py 에서 check 가 항상 True 를 돌려줘요'))
    assert '약 23만 토큰' in both['systemMessage'], both
    assert 'src/login.py' in both['hookSpecificOutput']['additionalContext'], both
    # Turned off in the app: silent, and the step is not used up.
    switch = home / 'Library/Application Support/ContextOS/long-session-notice-off'
    switch.write_bytes(b'')
    assert typed(home, 'n3', '계속') == b''
    switch.unlink()
    assert 'systemMessage' in json.loads(typed(home, 'n3', '계속'))

    # Nothing was written outside the temporary home and projects by name.
    assert not (home / '.claude').exists() and not (home / '.contextos-backups').exists()

print('Hook smoke passed: named hint, silent prompt, host wrappers not read for names, third file next, code name search once, model record, outline on/off, '
      'stale state cleanup, test command once, typed memory note, definition after a search, first index built apart; '
      'temporary home and projects only.')
