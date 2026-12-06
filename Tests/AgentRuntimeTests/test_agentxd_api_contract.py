"""Exercise the published agentxd HTTP contract against a private two-app service."""
import http.client
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest


REPO = Path(__file__).resolve().parents[2]
APP_PATH = "/v1/apps/{appId}/runs"
RUN_PATH = APP_PATH + "/{runId}"
CONFIG_PATH = "/v1/apps/{appId}/configuration"


class TestAgentxdApiContract(unittest.TestCase):
    def test_documented_routes_and_statuses_match_service(self):
        with tempfile.TemporaryDirectory() as workspace:
            root = Path(workspace).resolve()
            for app in ("alpha", "beta"):
                directory = root / "apps" / app
                (directory / "runs").mkdir(parents=True)
                (directory / "app.yaml").write_text("id: " + app + "\n")
                (directory / "runs/shared.json").write_text(json.dumps({
                    "appID": app, "id": "shared", "instanceID": "pi", "status": "completed",
                    "prompt": "fixture", "response": app, "startedAt": 0, "endedAt": 1,
                    "stopEvidence": "confirmedExited", "isRead": False,
                }))
            (root / ".agentxd-pilot.json").write_text(json.dumps({
                "root": str(root), "version": 2, "apps": [{"appID": "alpha"}, {"appID": "beta"}],
            }))
            with subprocess.Popen(
                [sys.executable, "-B", str(REPO / "Tests/AgentRuntimeTests/agentxd_reference.py"), "--root", str(root)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                text=True,
            ) as service:
                try:
                    endpoint = self.wait_for_endpoint(root, service)
                    self.assert_published_contract(root, endpoint)
                finally:
                    if service.poll() is None:
                        service.terminate()
                    try:
                        service.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        service.kill()
                        service.wait(timeout=10)

    def assert_published_contract(self, root, endpoint):
        document = REPO / "api" / "agentxd.openapi.json"
        self.assertTrue(document.is_file(), "the shared agentxd HTTP contract is missing")
        contract = json.loads(document.read_bytes())
        # Configuration is served by the desktop writer. The reference service
        # authenticates both requests but cannot serve or mutate configuration.
        for method in ("get", "post"):
            operation = contract["paths"][CONFIG_PATH][method]
            self.assertIs(operation["x-agentx-desktop-only"], True)
            snapshot = operation["responses"]["200"]["content"]["application/json"]["schema"]
            self.assertEqual(snapshot["$ref"], "#/components/schemas/ConfigurationSnapshot")
        runtime = contract["paths"]["/v1/apps/{appId}/runtime"]["get"]
        self.assertIs(runtime["x-agentx-desktop-only"], True)
        self.assertIn("400", contract["paths"][CONFIG_PATH]["get"]["responses"])
        conflict = contract["components"]["schemas"]["ConfigurationConflict"]
        errors = {value for branch in conflict["oneOf"]
                  for value in branch["properties"]["error"]["enum"]}
        self.assertIn("instance_busy", errors)
        self.assertNotIn("busy", errors)
        command = contract["paths"][CONFIG_PATH]["post"]["requestBody"]
        self.assertTrue(command["required"])
        self.assertEqual(command["content"]["application/json"]["schema"]["$ref"],
                         "#/components/schemas/ConfigurationCommand")
        cases = [
            ("GET", CONFIG_PATH, "", None, 404),
            ("POST", CONFIG_PATH, "", {"requestID": "rename", "expectedRevision": 0,
                                       "operation": "renameApplication", "name": "Updated"}, 404),
            ("GET", APP_PATH, "", None, 200),
            ("POST", APP_PATH, "", {"instanceId": "pi", "prompt": "fixture"}, 503),
            ("GET", RUN_PATH, "", None, 200),
            ("PATCH", RUN_PATH, "", {"expectedRevision": 0, "isRead": True}, 200),
            ("PATCH", RUN_PATH, "", {"expectedRevision": 0, "isRead": False}, 409),
            ("GET", RUN_PATH + "/events", "?after=0", None, 200),
            ("GET", RUN_PATH + "/events", "?after=99", None, 409),
            ("POST", RUN_PATH + "/stop", "", {}, 409),
            ("GET", RUN_PATH + "/audit", "", None, 503),
        ]
        declared = {(method.upper(), path) for path, entry in contract["paths"].items()
                    for method in entry if method in {"get", "post", "patch"} and not entry[method].get("x-agentx-desktop-only")}
        # Keep every reference-service route mandatory even if its metadata changes.
        expected_shared = {(method, path) for method, path, _, _, _ in cases if path != CONFIG_PATH}
        self.assertEqual(declared, expected_shared)
        self.assertEqual(contract["security"], [{"localBearer": []}])

        for method, template, query, body, expected in cases:
            with self.subTest(method=method, template=template, expected=expected):
                statuses = contract["paths"][template][method.lower()]["responses"]
                self.assertIn("401", statuses)
                self.assertIn(str(expected), statuses)
                path = template.format(appId="beta", runId="shared") + query
                self.assertEqual(self.exchange(endpoint, method, path, body, authorize=False)[0], 401)
                status, data = self.exchange(endpoint, method, path, body)
                self.assertEqual(status, expected, data)
                if (method, template) == ("GET", RUN_PATH):
                    fields = contract["components"]["schemas"]["Run"]["properties"]
                    for name, value in {
                        "appID": "beta", "prompt": "fixture", "response": "beta",
                        "startedAt": 0, "endedAt": 1, "stopEvidence": "confirmedExited",
                    }.items():
                        with self.subTest(field=name):
                            self.assertIn(name, fields)
                            self.assertEqual(data[name], value)
                    evidence = fields["stopEvidence"]["$ref"].split("/")[-1]
                    self.assertIn(data["stopEvidence"], contract["components"]["schemas"][evidence]["enum"])
                if isinstance(data, dict) and "appID" in data:
                    self.assertEqual(data["appID"], "beta")
        self.assertFalse(self.exchange(endpoint, "GET", "/v1/apps/alpha/runs/shared", None)[1]["isRead"])
        cli = subprocess.check_output(
            [sys.executable, "-B", str(REPO / "Scripts/agentx"), "--root", str(root),
             "run", "show", "--app", "beta", "--run", "shared"], timeout=8,
        )
        cli_run = json.loads(cli)
        self.assertEqual((cli_run["appID"], cli_run["response"], cli_run["isRead"]), ("beta", "beta", True))

    def wait_for_endpoint(self, root, service):
        path = root / ".agentxd-endpoint.json"
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            if path.is_file():
                return json.loads(path.read_bytes())
            if service.poll() is not None:
                self.fail(service.stderr.read())
            time.sleep(0.03)
        self.fail("service did not publish its endpoint")

    @staticmethod
    def exchange(endpoint, method, path, body, authorize=True):
        connection = http.client.HTTPConnection("127.0.0.1", endpoint["port"], timeout=5)
        headers = {"Content-Type": "application/json", "Idempotency-Key": "contract-fixture"}
        if authorize:
            headers["Authorization"] = "Bearer " + endpoint["token"]
        try:
            connection.request(method, path, json.dumps(body) if body is not None else None, headers=headers)
            response = connection.getresponse()
            return response.status, json.load(response)
        finally:
            connection.close()
