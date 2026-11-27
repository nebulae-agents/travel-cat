#!/usr/bin/env python3
"""Real sandboxed Pi -> Swift tools gateway -> owner approval, local model only."""
import argparse
import hashlib
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import traceback

HERE = Path(__file__).resolve().parent
multi = runpy.run_path(str(HERE / 'run-agentx-desktop-multi-app-acceptance.py'))
fixture, case = multi['fixture'], multi['case']
put = multi['pilot']['put']
READ_TEXT = 'Read fixture: 精确正文\nsecond line\n'

class Model(BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        assert self.path == '/v1/chat/completions'
        assert [x['function']['name'] for x in body['tools']] == ['read_file', 'write_file']
        assert body['parallel_tool_calls'] is False
        messages = body['messages']
        user = next(x['content'] for x in reversed(messages) if x['role'] == 'user')
        if isinstance(user, list): user = ''.join(x['text'] for x in user)
        second = messages[-1]['role'] == 'tool'
        self.server.calls.append((user, second))
        if second:
            assert messages[-1]['tool_call_id'] == 'call_1'
            content = messages[-1]['content']
            if isinstance(content, list):
                assert all(part['type'] == 'text' for part in content)
                content = ''.join(part['text'] for part in content)
            if user == 'read':
                assert content == READ_TEXT, repr(content)
            elif user == 'approved':
                assert content == f'Written {len(("approved-" + user).encode())} UTF-8 bytes.', repr(content)
            delta, finish = {'content': 'Tool round trip complete.'}, 'stop'
        else:
            path = {'link': 'state/link', 'hard': 'state/hard'}.get(user, 'state/' + user + '.txt')
            tool = 'read_file' if user == 'read' else 'write_file'
            arguments = {'path': path}
            if tool == 'write_file': arguments['text'] = 'approved-' + user
            delta, finish = {'tool_calls': [{'index': 0, 'id': 'call_1', 'type': 'function', 'function': {
                'name': tool, 'arguments': json.dumps(arguments)}}]}, 'tool_calls'
        self.send_response(200); self.send_header('Content-Type', 'text/event-stream'); self.end_headers()
        try:
            for value in [{'choices': [{'index': 0, 'delta': delta, 'finish_reason': None}]},
                          {'choices': [{'index': 0, 'delta': {}, 'finish_reason': finish}]},
                          {'choices': [], 'usage': {'prompt_tokens': 10, 'completion_tokens': 2}}]:
                self.wfile.write(('data: ' + json.dumps(value) + '\n\n').encode()); self.wfile.flush()
            self.wfile.write(b'data: [DONE]\n\n'); self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError): pass


def verify(workspace, bundle, server, expiry):
    root = multi['configure'](workspace, server.server_port)
    for name in ('alpha', 'beta'):
        app = root / 'apps' / name / 'app.yaml'
        fields = json.loads(app.read_bytes())
        fields['manifest'] = {'permissions': {'files': ['self'], 'network': ['configured-provider'], 'secrets': [], 'shell': False, 'schedule': False}}
        put(app, fields)
    for app in ('alpha', 'beta'):
        for folder in ('state', 'artifacts'):
            (root / 'apps' / app / folder).mkdir(parents=True, exist_ok=True)
    (root / 'apps/alpha/state/read.txt').write_text(READ_TEXT, encoding='utf-8')
    marker = root / '.agentxd-pilot.json'; config = json.loads(marker.read_bytes())
    for app in config['apps']: app['runStore'] = 'events-v1'
    put(marker, config)
    put(root / 'manager/gateway.yaml', {'version': 1, 'applications': {name: {'provider': 'local', 'model': 'fixture',
        'max_output_tokens': 100, 'max_request_bytes': 1048576, 'timeout_seconds': 20} for name in ('alpha', 'beta')}})
    exe, env = fixture['prepare_desktop'](workspace, bundle)
    resources = exe.parents[1] / 'Resources/PiAgent'
    original_runner = (resources / 'runner.mjs').read_text()
    # This harness-only wrapper attempts actual filesystem bypasses and hostile callback
    # frames. Only fixed proof markers reach stdout; capability values are never persisted.
    wrapper = r'''
import {writeFileSync, readFileSync} from 'node:fs';
const root = ROOT;
for (const app of ['alpha', 'beta']) for (const folder of ['state', 'artifacts']) {
  let denied = false;
  try { writeFileSync(`${root}/apps/${app}/${folder}/bypass.txt`, 'must not write'); } catch (error) { denied = ['EPERM', 'EACCES'].includes(error.code); }
  if (!denied) process.exit(91);
}
let deniedRead = false;
try { readFileSync(`${root}/.agentxd-endpoint.json`); } catch (error) { deniedRead = ['EPERM', 'EACCES'].includes(error.code); }
if (!deniedRead) process.exit(92);

const originalFetch = globalThis.fetch;
let probed = false;
globalThis.fetch = async (input, init) => {
  if (String(input).endsWith('/tools')) {
    if (!probed) {
      probed = true;
      const fields = JSON.parse(init.body);
      const alteredArguments = fields.tool === 'read_file'
        ? {...fields.arguments, path:'state/tampered.txt'}
        : {...fields.arguments, text:'tampered'};
      const altered = {...fields, arguments:alteredArguments};
      const bad = await originalFetch(input, {...init, body:JSON.stringify(altered)});
      if (bad.status !== 400) process.exit(93);
      const cross = await originalFetch(String(input).replace('/apps/alpha/', '/apps/beta/'), init);
      if (cross.status !== 401) process.exit(94);
      const owner = await originalFetch(String(input).replace(/\/runs\/[^/]+\/tools$/, '/approvals/forged/decide'), {...init, body:'{}'});
      if (owner.status !== 401) process.exit(95);
    }
    const response = await originalFetch(input, init);
    if (response.ok) {
      const result = await response.clone().json();
      if (['completed','failed'].includes(result.state)) {
        const repeat = await originalFetch(input, init);
        if (repeat.status !== 401) process.exit(96);

      }
    }
    return response;
  }
  return originalFetch(input, init);
};

'''.replace('ROOT', json.dumps(str(root)))
    (resources / 'runner.mjs').write_text(wrapper + '\n' + original_runner)
    wait = fixture['wait_for']
    records = {}
    def approvals(endpoint, app='alpha'):
        code, value = case.exchange(endpoint, 'GET', f'/v1/apps/{app}/approvals', None)
        case.assertEqual(code, 200); return value
    def row(endpoint, rid):
        code, value = case.exchange(endpoint, 'GET', f'/v1/apps/alpha/runs/{rid}', None)
        case.assertEqual(code, 200); return value
    def terminal(endpoint, rid):
        value = row(endpoint, rid)
        return value if value['status'] in ('completed', 'failed', 'cancelled') and value.get('auditStatus') == 'confirmed' else None
    def pending(endpoint, process, prompt):
        code, run = multi['post'](endpoint, 'alpha', prompt, prompt); case.assertEqual(code, 201)
        def find():
            return next((a for a in approvals(endpoint) if a['runID'] == run['id'] and a['state'] == 'pending'), None)
        approval = wait(find, process, prompt + ' pending')
        case.assertFalse((root / 'apps/alpha/state' / (prompt + '.txt')).exists())
        case.assertEqual(approval['preview'], 'approved-' + prompt)
        case.assertEqual(approval['bytes'], len(('approved-' + prompt).encode()))
        case.assertEqual(len(approval['digest']), 64)
        records[prompt] = (run, approval)
        return run, approval
    def decide(endpoint, approval, decision='approve', app='alpha', hash_value=None):
        return case.exchange(endpoint, 'POST', f'/v1/apps/{app}/approvals/{approval["id"]}/decide',
                             {'decision': decision, 'hash': hash_value or approval['hash']})[0]
    with fixture['desktop'](exe, workspace, env) as (process, endpoint):
        code, read_run = multi['post'](endpoint, 'alpha', 'read', 'read'); case.assertEqual(code, 201)
        # No owner decision is issued: permitted reads must complete automatically.
        read_done = wait(lambda: terminal(endpoint, read_run['id']), process, 'read final answer without owner approval')
        case.assertEqual(read_done['status'], 'completed')
        case.assertEqual(read_done['response'], 'Tool round trip complete.')
        case.assertEqual(read_done['usage'], {'inputTokens': 20, 'outputTokens': 4})
        case.assertEqual(read_done['stopEvidence'], 'confirmedExited')
        read_records = [a for a in approvals(endpoint) if a['runID'] == read_run['id']]
        case.assertEqual(len(read_records), 1)
        read_approval = read_records[0]
        case.assertEqual(read_approval['tool'], 'read_file')
        case.assertEqual(read_approval['state'], 'consumed')
        case.assertEqual(read_approval['outcome'], 'completed')
        case.assertEqual((root / 'apps/alpha/state/read.txt').read_text(encoding='utf-8'), READ_TEXT)
        case.assertEqual(Counter(call for call in server.calls if call[0] == 'read'), Counter({('read', False): 1, ('read', True): 1}))
        print('PASS real Pi read, exact tool result, automatic permission, final answer and cumulative usage', flush=True)
        run, approval = pending(endpoint, process, 'approved')
        case.assertEqual(decide(endpoint, approval, app='beta'), 409)
        case.assertEqual(decide(endpoint, approval, hash_value='changed'), 409)
        forged = dict(endpoint, token='c' * 72)
        case.assertEqual(decide(forged, approval), 401)
        case.assertFalse((root / 'apps/alpha/state/approved.txt').exists())
        # Exercise the actual human-facing owner CLI, including exact digest binding.
        listed = json.loads(subprocess.check_output([HERE / 'agentx', '--root', root, 'approval', 'list', '--app', 'alpha']))
        case.assertTrue(any(a['id'] == approval['id'] for a in listed))
        subprocess.check_call([HERE / 'agentx', '--root', root, 'approval', 'approve', '--app', 'alpha', '--approval', approval['id'], '--hash', approval['hash']], stdout=subprocess.DEVNULL)
        done = wait(lambda: terminal(endpoint, run['id']), process, 'approved final answer')
        case.assertEqual(done['status'], 'completed'); case.assertEqual(done['response'], 'Tool round trip complete.')
        case.assertEqual(done['usage'], {'inputTokens': 20, 'outputTokens': 4})
        case.assertEqual((root / 'apps/alpha/state/approved.txt').read_text(), 'approved-approved')
        case.assertEqual(decide(endpoint, approval), 409)
        code, events = case.exchange(endpoint, 'GET', f'/v1/apps/alpha/runs/{run["id"]}/events?after=0', None)
        case.assertEqual(code, 200)
        event_text = json.dumps(events)
        # The wrapper exits nonzero unless every real probe receives EPERM/EACCES or the expected HTTP rejection.
        case.assertEqual(done['stopEvidence'], 'confirmedExited')
        print('PASS owner approval, single execution, model continuation, cumulative usage, actual sandbox and callback attacks', flush=True)
        run, approval = pending(endpoint, process, 'denied')
        case.assertEqual(decide(endpoint, approval, 'deny'), 200)
        wait(lambda: terminal(endpoint, run['id']), process, 'denial final')
        case.assertFalse((root / 'apps/alpha/state/denied.txt').exists())
        original = root / 'apps/alpha/state/original'; original.write_text('protected')
        (root / 'apps/alpha/state/link').symlink_to(original)
        os.link(original, root / 'apps/alpha/state/hard')
        for prompt in ('link', 'hard'):
            run, approval = pending(endpoint, process, prompt)
            case.assertEqual(decide(endpoint, approval), 200)
            wait(lambda: terminal(endpoint, run['id']), process, prompt + ' refused')
            case.assertEqual(original.read_text(), 'protected')
        run, approval = pending(endpoint, process, 'cancelled')
        case.assertEqual(case.exchange(endpoint, 'POST', f'/v1/apps/alpha/runs/{run["id"]}/stop', {})[0], 202)
        wait(lambda: terminal(endpoint, run['id']), process, 'cancel terminal')
        case.assertEqual(decide(endpoint, approval), 409)
        case.assertFalse((root / 'apps/alpha/state/cancelled.txt').exists())
        if expiry:
            run, approval = pending(endpoint, process, 'expired')
            print('Waiting for real 120-second approval expiry (model timeout remains 20 seconds)', flush=True)
            limit = time.monotonic() + 130
            while time.monotonic() < limit:
                current = next(a for a in approvals(endpoint) if a['id'] == approval['id'])
                if current['state'] == 'expired': break
                time.sleep(1)
            case.assertEqual(current['state'], 'expired')
            case.assertEqual(decide(endpoint, approval), 409)
            wait(lambda: terminal(endpoint, run['id']), process, 'expiry final')
            case.assertFalse((root / 'apps/alpha/state/expired.txt').exists())
        print('PASS denial, link/hardlink rejection, cancellation and expiry' if expiry else 'PASS denial, link/hardlink rejection and cancellation (expiry skipped)', flush=True)
    with fixture['desktop'](exe, workspace, env, interrupt=True) as (process, endpoint):
        run, approval = pending(endpoint, process, 'restart')
        process.kill(); process.wait(timeout=10)
    with fixture['desktop'](exe, workspace, env) as (process, endpoint):
        case.assertEqual(decide(endpoint, approval), 409)
        case.assertFalse((root / 'apps/alpha/state/restart.txt').exists())
        case.assertEqual(next(a for a in approvals(endpoint) if a['id'] == approval['id'])['state'], 'expired')
    ledger = json.loads((root / 'manager/tool-approvals-v1.json').read_bytes())
    approved_id = records['approved'][1]['id']
    events = [e['kind'] for e in ledger['events'] if e['id'] == approved_id]
    case.assertEqual(events, ['tool.requested', 'permission.allowed', 'approval.approved', 'permission.allowed', 'approval.consumed', 'tool.result'])
    case.assertEqual(sum(x == 'approval.consumed' for x in events), 1)
    case.assertNotIn('approved-approved', json.dumps(ledger['events']))
    app_journal = json.loads((root / 'apps/alpha/events/tool-events-v1.json').read_bytes())
    case.assertEqual(app_journal['appID'], 'alpha')
    case.assertEqual(app_journal['events'], [e for e in ledger['events'] if e['appID'] == 'alpha'])
    app_events = [e for e in app_journal['events'] if e['id'] == approved_id]
    case.assertEqual([e['kind'] for e in app_events], events)
    case.assertTrue(all(e['runID'] == records['approved'][0]['id'] for e in app_events))
    case.assertNotIn('approved-approved', json.dumps(app_journal))
    read_events = [e for e in app_journal['events'] if e['runID'] == read_run['id']]
    read_event_order = [e['kind'] for e in read_events]
    case.assertEqual(read_event_order, ['tool.requested', 'permission.allowed', 'approval.approved', 'permission.allowed', 'approval.consumed', 'tool.result'])
    case.assertTrue(all(e['id'] == read_approval['id'] and e['tool'] == 'read_file' for e in read_events))
    case.assertEqual(sum(e['kind'] == 'approval.consumed' for e in read_events), 1)
    case.assertEqual(read_events[-1]['outcome'], 'completed')
    case.assertNotIn(json.dumps(READ_TEXT, ensure_ascii=False)[1:-1], json.dumps(app_journal, ensure_ascii=False))
    case.assertEqual(Counter(call for call in server.calls if call[0] == 'approved'), Counter({('approved', False): 1, ('approved', True): 1}))


    for name in ('alpha', 'beta'):
        for folder in ('state', 'artifacts'): case.assertFalse((root / 'apps' / name / folder / 'bypass.txt').exists())
    return {'status': 'passed', 'binarySHA256': hashlib.sha256(exe.read_bytes()).hexdigest(), 'expiryExecuted': expiry, 'desktopStarts': 3, 'modelCalls': len(server.calls), 'approvedEventOrder': events, 'readEventOrder': read_event_order,
            'checks': ['real Pi tools', 'read without owner approval', 'exact read and write tool result text', 'read permission events and single consume', 'owner CLI approval', 'zero write while pending', 'one durable consume before write', 'tool result and final answer',
                       'cumulative usage', 'actual direct-write sandbox denial', 'tamper', 'cross-app', 'replay', 'forged owner token', 'denial', 'symlink', 'hardlink', 'cancel', 'restart']}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('pi_bundle', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--skip-expiry', action='store_true', help='development only; final acceptance must include expiry')
    args = parser.parse_args(); os.umask(0o077)
    args.output.mkdir(parents=True, mode=0o700, exist_ok=False)
    workspace = Path(tempfile.mkdtemp(prefix='agentxd-pi-e2e-tools-', dir='/private/tmp'))
    server = ThreadingHTTPServer(('127.0.0.1', 0), Model); server.calls = []
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        result = verify(workspace, args.pi_bundle, server, not args.skip_expiry)
        (args.output / 'summary.json').write_text(json.dumps(result, indent=2))
        shutil.copy2(workspace / 'gui.log', args.output / 'gui.log')
        shutil.rmtree(workspace)
        print(json.dumps(result), flush=True)
    except BaseException:
        (args.output / 'failure.json').write_text(json.dumps({'workspace': str(workspace), 'modelCalls': server.calls, 'traceback': traceback.format_exc()}, indent=2))
        raise
    finally: server.shutdown(); server.server_close()

if __name__ == '__main__': main()
