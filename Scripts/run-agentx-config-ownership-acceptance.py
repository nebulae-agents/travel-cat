#!/usr/bin/env python3
"""Exercise configuration ownership in two real, isolated desktop launches.

Uses the already-built debug app and the supplied Pi bundle only for runtime assets.
Never installs an app or sends a run request; any model request fails acceptance.
"""
import argparse
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import threading

HERE = Path(__file__).resolve().parent
multi = runpy.run_path(str(HERE / 'run-agentx-desktop-multi-app-acceptance.py'))
fixture, case = multi['fixture'], multi['case']


class NoModelCalls(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reject(self):
        self.server.calls.append(self.path)
        self.send_error(503, 'Configuration acceptance must never execute a model')

    do_GET = do_POST = reject


def files(folder):
    return {str(p.relative_to(folder)): p.read_bytes() for p in folder.rglob('*') if p.is_file()}


def cli(root, operation, command=None, expected=0):
    args = [sys.executable, str(HERE / 'agentx'), '--root', str(root), 'configuration', operation, '--app', 'alpha']
    if command is not None:
        path = root.parent / 'command.json'
        path.write_text(json.dumps(command))
        args += ['--file', str(path)]
    result = subprocess.run(args, capture_output=True, text=True, timeout=15)
    case.assertEqual(result.returncode == 0, expected == 0, result.stderr)
    return json.loads(result.stdout)


def raw(endpoint, path, body):
    connection = http.client.HTTPConnection('127.0.0.1', endpoint['port'], timeout=10)
    try:
        connection.request('POST', path, body=body, headers={'Authorization': 'Bearer ' + endpoint['token'], 'Content-Type': 'application/json'})
        response = connection.getresponse()
        response.read()
        return response.status
    finally:
        connection.close()


def verify(workspace, bundle, server):
    root = multi['configure'](workspace, server.server_port)
    marker = root / '.agentxd-pilot.json'
    registration = json.loads(marker.read_bytes())
    next(item for item in registration['apps'] if item['appID'] == 'alpha')['configurationStore'] = 'commands-v1'
    marker.write_text(json.dumps(registration))
    # Preserve a hand-authored extension and non-configuration memory.
    memory = root / 'apps/alpha/instances/pi-alpha/memory/manual.md'
    memory.parent.mkdir(parents=True)
    memory.write_text('Hand-authored memory must survive configuration writes.\n')
    memory_before = memory.read_bytes()
    beta_seed = files(root / 'apps/beta')
    exe, env = fixture['prepare_desktop'](workspace, bundle)
    path = '/v1/apps/alpha/configuration'
    receipts = []
    with fixture['desktop'](exe, workspace, env) as (app, endpoint):
        first_pid = app.pid
        initial = cli(root, 'show')
        case.assertEqual(initial['appID'], 'alpha')
        # Ordinary Controller bootstrap can canonicalize the seed JSON into YAML.
        # Configuration-command isolation starts after that normal initialization.
        beta_before = files(root / 'apps/beta')
        beta_bootstrap_changed = sorted(key for key in beta_seed.keys() | beta_before.keys()
                                        if beta_seed.get(key) != beta_before.get(key))
        for name in ('.agentx-config-state.json', '.agentx-config-owned'):
            case.assertNotIn(name, beta_before)
        case.assertEqual(case.exchange(endpoint, 'GET', '/v1/apps/beta/configuration', None)[0], 404)
        case.assertEqual(case.exchange(endpoint, 'POST', '/v1/apps/beta/configuration',
                         dict(requestID='beta-unowned', expectedRevision=0, operation='renameApplication', name='Forbidden'))[0], 404)
        current = initial

        def command(operation, **payload):
            nonlocal current
            value = dict(requestID='acceptance-' + str(len(receipts)), expectedRevision=current['revision'], operation=operation, **payload)
            result = cli(root, 'command', value)
            case.assertEqual(result['revision'], current['revision'] + 1)
            case.assertEqual(cli(root, 'command', value), result)
            # Freeze the sent request: later instance edits must not mutate retries.
            receipts.append((json.loads(json.dumps(value)), result))
            current = result
            return result

        renamed = command('renameApplication', name='Alpha owned configuration')
        case.assertEqual(renamed['application']['name'], 'Alpha owned configuration')
        stale = dict(requestID='stale-command', expectedRevision=initial['revision'], operation='renameApplication', name='stale overwrite')
        conflict = cli(root, 'command', stale, expected=1)
        case.assertEqual(conflict, {'error': 'revision_conflict', 'snapshot': current})
        different = dict(receipts[0][0], name='same-key-different-value')
        case.assertEqual(cli(root, 'command', different, expected=1)['error'], 'request_id_conflict')
        case.assertEqual(cli(root, 'show'), current)

        instance = dict(current['instances'][0], id='second', name='Second configured member')
        command('addInstance', instance=instance)
        instance['name'] = 'Updated configured member'
        instance['conversationModel'] = {'providerID': 'local', 'model': 'fixture'}
        changed = command('updateInstance', instance=instance)
        case.assertEqual(next(row for row in changed['instances'] if row['id'] == 'second'), instance)
        workflow = {'name': 'Configuration-only workflow', 'steps': [{'id': 'step-one', 'name': 'One', 'instanceID': 'second', 'instruction': 'Never executed in this acceptance'}]}
        command('saveWorkflowDraft', workflowDraft=workflow)
        workflow_published = command('publishWorkflow')
        case.assertEqual(len(workflow_published['application']['workflow']['revisions']), 1)
        experience = {'title': 'Fixture experience', 'intro': 'Local only', 'rules': '', 'sharedMemory': '', 'layout': 'conversation', 'sceneTheme': 'tavern', 'choices': [], 'memberOverrides': []}
        command('saveExperienceDraft', experienceDraft=experience)
        published = command('publishExperience')
        case.assertEqual(len(published['application']['experience']['revisions']), 1)

        case.assertEqual(case.exchange(endpoint, 'GET', path, None, authorize=False)[0], 401)
        case.assertEqual(case.exchange(endpoint, 'POST', path, stale, authorize=False)[0], 401)
        for app_id in ('missing', 'blackcat', 'manager'):
            case.assertEqual(case.exchange(endpoint, 'GET', '/v1/apps/' + app_id + '/configuration', None)[0], 404)
        crossapp = dict(requestID='cross-app', expectedRevision=current['revision'], operation='updateInstance', instance=dict(instance, appID='beta'))
        case.assertIn(case.exchange(endpoint, 'POST', path, crossapp)[0], (400, 422))
        for body in (b'{', b'null', b'{}', b'{"operation":"publishWorkflow","revisions":[]}'):
            case.assertIn(raw(endpoint, path, body), (400, 422))
        case.assertEqual(cli(root, 'show'), current)
        # Compare the whole beta inventory to the post-bootstrap, pre-command baseline.
        beta_initialized = files(root / 'apps/beta')
        case.assertEqual(beta_initialized, beta_before)
        alpha_saved = files(root / 'apps/alpha')

    with fixture['desktop'](exe, workspace, env) as (app, second_endpoint):
        case.assertNotEqual(app.pid, first_pid)
        case.assertNotEqual(endpoint['token'], second_endpoint['token'])
        case.assertEqual(cli(root, 'show'), current)
        for value, result in receipts:
            case.assertEqual(cli(root, 'command', value), result)
        case.assertEqual(cli(root, 'show'), current)
        case.assertEqual(files(root / 'apps/alpha'), alpha_saved)
        case.assertEqual(files(root / 'apps/beta'), beta_initialized)
        case.assertEqual(case.exchange(dict(second_endpoint, token=endpoint['token']), 'GET', path, None)[0], 401)
    case.assertEqual(memory.read_bytes(), memory_before)
    case.assertEqual(server.calls, [], 'configuration commands unexpectedly contacted a model')
    case.assertEqual(list(root.glob('apps/*/runs/*.json')), [])
    # Offline CLI cannot fall back to configuration files.
    result = subprocess.run([sys.executable, str(HERE / 'agentx'), '--root', str(root), 'configuration', 'show', '--app', 'alpha'], capture_output=True, timeout=10)
    case.assertNotEqual(result.returncode, 0)
    case.assertEqual(files(root / 'apps/alpha'), alpha_saved)
    return {'commands': len(receipts), 'revision': current['revision'], 'desktopLaunches': 2, 'modelCalls': len(server.calls), 'betaBytesPreservedAfterBootstrap': True, 'betaBootstrapChangedFiles': beta_bootstrap_changed}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('pi_bundle', type=Path, help='Existing bundle supplying Pi assets; never installed or modified')
    args = parser.parse_args()
    # Keep failed fixtures so startup and transaction evidence survives the error.
    folder = Path(tempfile.mkdtemp(prefix='agentxd-pi-e2e-', dir='/private/tmp'))
    try:
        with ThreadingHTTPServer(('127.0.0.1', 0), NoModelCalls) as server:
            server.calls = []
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                evidence = verify(folder, args.pi_bundle, server)
            finally:
                server.shutdown()
    except BaseException:
        print('FAILED fixture retained:', folder, file=sys.stderr)
        raise
    else:
        import shutil
        shutil.rmtree(folder)
    print('PASS: configuration ownership, conflict, persistent exact retry, single publication and isolated beta. ' + json.dumps(evidence))
