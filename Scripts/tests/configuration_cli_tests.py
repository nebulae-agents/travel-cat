import importlib.util
import json
import subprocess
import sys
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location('base', Path(__file__).with_name('agentx_cli_tests.py'))
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)


class ConfigurationCliTests(unittest.TestCase):
    def setUp(self):
        base.AgentXCliTests.setUp(self)
        self.snapshot = {'appID': 'pilot', 'revision': 3, 'application': {'id': 'pilot', 'name': '\u001b[31m\u202eevil'}, 'instances': []}
        self.run_record.clear()
        self.run_record.update(self.snapshot)
        owner = self
        previous = self.server.RequestHandlerClass
        class Handler(previous):
            def do_GET(self):
                try:
                    super().do_GET()
                except (BrokenPipeError, ConnectionResetError):
                    # An over-limit response is deliberately abandoned by the CLI.
                    pass

            def do_POST(self):
                body = self.rfile.read(int(self.headers['Content-Length']))
                owner.requests.append((self.command, self.path, self.headers))
                owner.last_body = body
                self.send_response(owner.response_status)
                self.end_headers()
                self.wfile.write(json.dumps(owner.response_body).encode())
        self.server.RequestHandlerClass = Handler
        self.response_status, self.response_body = 200, self.snapshot

    def config(self, operation, command=None, raw=None):
        args = [sys.executable, str(base.CLI), '--root', str(self.root), 'configuration', operation, '--app', 'pilot']
        if command is not None or raw is not None:
            file = self.root / 'command.json'
            file.write_bytes(raw if raw is not None else json.dumps(command).encode())
            args += ['--file', str(file)]
        return subprocess.run(args, text=True, capture_output=True)

    def test_configuration_show_escapes_terminal_and_authenticates(self):
        result = self.config('show')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), self.snapshot)
        self.assertNotIn('\u001b', result.stdout)
        self.assertNotIn('\u202e', result.stdout)
        self.assertEqual(self.requests[-1][1], '/v1/apps/pilot/configuration')
        self.assertEqual(self.requests[-1][2]['Authorization'], 'Bearer test-only-token')

    def test_command_preserves_request_and_prints_conflict(self):
        command = {'requestID': 'user-retry:1', 'expectedRevision': 2, 'operation': 'renameApplication', 'name': 'new'}
        for status, body in [(200, self.snapshot), (409, {'error': 'revision_conflict', 'snapshot': self.snapshot}), (409, {'error': 'request_id_conflict'})]:
            self.response_status, self.response_body = status, body
            result = self.config('command', command)
            self.assertEqual(result.returncode == 0, status == 200, result.stderr)
            self.assertEqual(json.loads(result.stdout), body)
            self.assertEqual(json.loads(self.last_body), command)
            self.assertNotIn('Idempotency-Key', self.requests[-1][2])

    def test_large_snapshot_and_conflict_exceed_command_limit(self):
        self.snapshot['application']['workflow'] = {'revisions': [{'number': 1, 'definition': {'name': 'large', 'steps': [{'id': 'one', 'name': 'one', 'instanceID': 'pi', 'instruction': 'x' * 700000}]}}]}
        shown = self.config('show')
        self.assertEqual(shown.returncode, 0, shown.stderr)
        self.assertEqual(json.loads(shown.stdout), self.snapshot)
        self.response_status = 409
        self.response_body = {'error': 'revision_conflict', 'snapshot': self.snapshot}
        command = dict(requestID='large-conflict', expectedRevision=2, operation='publishWorkflow')
        conflict = self.config('command', command)
        self.assertNotEqual(conflict.returncode, 0)
        self.assertEqual(json.loads(conflict.stdout), self.response_body)
        self.assertIn('HTTP 409', conflict.stderr)

    def test_response_over_limit_is_explicitly_rejected(self):
        self.snapshot['application']['padding'] = 'x' * (16 * 1024 * 1024)
        result = self.config('show')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(result.stdout)
        self.assertIn('configuration response exceeds 16777216 bytes', result.stderr)

    def test_all_operations_use_only_their_payload(self):
        for operation, payload in [('addInstance', {'instance': {}}), ('updateInstance', {'instance': {}}), ('saveWorkflowDraft', {'workflowDraft': {}}), ('publishWorkflow', {}), ('saveExperienceDraft', {'experienceDraft': {}}), ('publishExperience', {})]:
            command = dict(requestID='explicit', expectedRevision=3, operation=operation, **payload)
            self.assertEqual(self.config('command', command).returncode, 0)
            self.assertEqual(json.loads(self.last_body), command)

    def test_configuration_invalid_input_never_sends(self):
        valid = {'requestID': 'retry-1', 'expectedRevision': 3, 'operation': 'renameApplication', 'name': 'new'}
        for command in [{}, dict(valid, expectedRevision=True), dict(valid, expectedRevision=-1), dict(valid, requestID=''), dict(valid, operation='unknown'), dict(valid, revisions=[]), dict(valid, instance={}), dict(valid, name=3)]:
            with self.subTest(command=command):
                self.assertNotEqual(self.config('command', command).returncode, 0)
        for raw in [b'x' * 640001, b'{', b'null', b'{"requestID":"a","requestID":"b"}']:
            self.assertNotEqual(self.config('command', raw=raw).returncode, 0)
        self.assertFalse(self.requests)


if __name__ == '__main__':
    unittest.main()
