"""
Focused tests for ops-watch. Run: /home/jman/miniconda3/bin/python -I -m unittest test_ops_watch
from this folder, with OPS_WATCH_BIN pointing at the script (default ~/.local/bin/ops-watch).
"""

from __future__ import annotations

import importlib.machinery
import importlib.util
import os
import subprocess
import tempfile
import time
import unittest
from datetime import UTC, datetime
from pathlib import Path
from unittest import mock

SCRIPT = Path(os.environ.get("OPS_WATCH_BIN", Path.home() / ".local/bin/ops-watch"))
loader = importlib.machinery.SourceFileLoader("ops_watch", str(SCRIPT))
spec = importlib.util.spec_from_loader("ops_watch", loader)
ow = importlib.util.module_from_spec(spec)
loader.exec_module(ow)


class StateTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        patches = {
            "STATE": root,
            "DB_PATH": root / "ops.db",
            "PAUSE_FILE": root / "AGENTS_PAUSED",
            "OPENROUTER_FLAG": root / "OPENROUTER_EXHAUSTED",
            "REPORTS": root / "reports",
            "WORK": root / "work",
            "MIRRORS": root / "repos",
            "LOCKS": root / "locks",
        }
        patches |= {
            "PROJECT_ID": "test-project",
            "APP_SERVICES": {
                "backend-worker": ("o/app", root / "app"),
                "backend-gateway": ("o/app", root / "app"),
            },
            "DATA_SERVICES": ("Postgres",),
            "HEALTH_URLS": {
                "backend-worker": "https://worker.example/readyz",
                "backend-gateway": "https://gateway.example/readyz",
            },
            "OVERDUE_PROBE": {
                "name": "reminders",
                "service": "backend-worker",
                "script": "x",
            },
            "AUTH_PROBE": {},
        }
        self.patchers = [mock.patch.object(ow, k, v) for k, v in patches.items()]
        for p in self.patchers:
            p.start()
        os.environ["OPS_WATCH_NO_NOTIFY"] = "1"
        self.conn = ow.db()

    def tearDown(self) -> None:
        for p in self.patchers:
            p.stop()
        os.environ.pop("OPS_WATCH_NO_NOTIFY", None)
        ow.close_all()
        self.tmp.cleanup()


class RedactionTests(unittest.TestCase):
    def test_secrets_and_personal_data_are_removed(self) -> None:
        text = (
            "key sk-or-v1-abcdef0123456789 password=hunter2 "
            "rediss://default:pw@host:6379 mail jeff@example.com " + "A1b2" * 12
        )
        out = ow.redact(text)
        for leaked in (
            "abcdef0123456789",
            "hunter2",
            "pw@host",
            "jeff@example.com",
            "A1b2" * 12,
        ):
            self.assertNotIn(leaked, out)
        self.assertIn("password=<redacted>", out)

    def test_paths_and_prose_survive_redaction(self) -> None:
        text = "worker/memory/prospective_parts/scheduler.py:580 needs a claim token that is issued later"
        self.assertEqual(ow.redact(text), text)

    def test_bearer_tokens_are_removed(self) -> None:
        self.assertNotIn("abc.def-123", ow.redact("Authorization: Bearer abc.def-123"))

    def test_signature_ignores_numbers_and_ids(self) -> None:
        a = ow.signature("Timeout after 1532 ms for record 9f8e7d6c5b4a")
        b = ow.signature("Timeout after 88 ms for record 0011223344aa")
        self.assertEqual(a, b)


class IncidentTests(StateTest):
    def test_one_open_incident_per_cause_and_reopen_after_recovery(self) -> None:
        with ow.tx(self.conn):
            first = ow.open_incident(self.conn, "outage:x", "down", {}, urgent=True)
            again = ow.open_incident(self.conn, "outage:x", "down", {}, urgent=True)
        self.assertIsNotNone(first)
        self.assertIsNone(again)
        with ow.tx(self.conn):
            ow.recover_incident(self.conn, "outage:x")
            third = ow.open_incident(self.conn, "outage:x", "down", {}, urgent=True)
        self.assertNotEqual(first, third)
        rows = self.conn.execute("SELECT status FROM incidents ORDER BY id").fetchall()
        self.assertEqual([r[0] for r in rows], ["recovered", "open"])

    def test_alert_retries_confirmed_failures_twice_and_never_retries_unknown(
        self,
    ) -> None:
        os.environ.pop("OPS_WATCH_NO_NOTIFY")
        with ow.tx(self.conn):
            ow.open_incident(self.conn, "outage:a", "down", {}, urgent=True)
            ow.open_incident(self.conn, "outage:b", "down", {}, urgent=True)
        outcomes = {"outage:a": "failed", "outage:b": "unknown"}
        calls = []

        def fake_send(title: str, body: str, urgent: bool) -> str:
            cause = title.split(": ", 1)[1]
            calls.append(cause)
            return outcomes[cause]

        with mock.patch.object(ow, "send_notification", fake_send):
            for _ in range(5):
                ow.deliver_alerts(self.conn)
        self.assertEqual(calls.count("outage:b"), 1)
        self.assertEqual(calls.count("outage:a"), 3)
        states = dict(
            self.conn.execute("SELECT cause, notify_state FROM incidents").fetchall()
        )
        self.assertEqual(states, {"outage:a": "undelivered", "outage:b": "unknown"})

    def test_recovery_while_the_open_alert_is_pending_sends_only_the_recovery(
        self,
    ) -> None:
        os.environ.pop("OPS_WATCH_NO_NOTIFY")
        with ow.tx(self.conn):
            ow.open_incident(self.conn, "outage:c", "down", {}, urgent=True)
            self.conn.execute("UPDATE incidents SET notify_attempts = 2")
            ow.recover_incident(self.conn, "outage:c")
        titles = []

        def fake_send(title: str, body: str, urgent: bool) -> str:
            titles.append(title.split(" ", 1)[0])
            return "failed"

        with mock.patch.object(ow, "send_notification", fake_send):
            for _ in range(4):
                ow.deliver_alerts(self.conn)
        self.assertEqual(titles, ["RECOVERED"] * 3)


class ErrorBurstTests(StateTest):
    def deployments(self) -> dict:
        dep = {
            "id": "dep-1",
            "status": "SUCCESS",
            "createdAt": "2026-12-01T00:00:00Z",
            "meta": {},
        }
        return {s: [dep] for s in ow.APP_SERVICES}

    def run_check(self, lines: list[dict]) -> None:
        def fake(args: list[str], timeout: float = 90) -> list[dict]:
            return lines if "backend-worker" in args else []

        with mock.patch.object(ow, "railway_json", fake), ow.tx(self.conn):
            ow.check_error_logs(self.conn, self.deployments(), 960, {})

    def test_three_matching_errors_open_one_incident_and_replay_adds_nothing(
        self,
    ) -> None:
        base = time.time() - 60
        lines = [
            {
                "timestamp": datetime.fromtimestamp(base + i, UTC)
                .isoformat()
                .replace("+00:00", "Z"),
                "message": f"DB timeout after {n} ms",
            }
            for i, n in enumerate((10, 20, 30))
        ]
        self.run_check(lines[:2])
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM incidents").fetchone()[0], 0
        )
        self.run_check(lines)
        self.run_check(lines)
        rows = self.conn.execute("SELECT cause FROM incidents").fetchall()
        self.assertEqual(len(rows), 1)
        self.assertTrue(rows[0][0].startswith("errors:backend-worker:"))
        events = self.conn.execute("SELECT COUNT(*) FROM events").fetchone()[0]
        self.assertEqual(events, 3)

    def test_a_burst_inside_a_monitoring_gap_still_opens_an_incident(self) -> None:
        base = time.time() - 3 * 3600
        lines = [
            {
                "timestamp": datetime.fromtimestamp(base + i * 60, UTC)
                .isoformat()
                .replace("+00:00", "Z"),
                "message": "Worker lost Redis connection",
            }
            for i in range(3)
        ]

        def fake(args: list[str], timeout: float = 90) -> list[dict]:
            return lines if "backend-worker" in args else []

        with mock.patch.object(ow, "railway_json", fake), ow.tx(self.conn):
            ow.check_error_logs(self.conn, self.deployments(), 4 * 3600, {})
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM incidents").fetchone()[0], 1
        )


class OutageTests(StateTest):
    def test_shared_network_outage_opens_one_incident_not_one_per_service(self) -> None:
        with (
            mock.patch.object(ow, "http_status", return_value=0),
            mock.patch.object(ow.time, "sleep"),
            ow.tx(self.conn),
        ):
            ow.check_health(self.conn, {})
        causes = [r[0] for r in self.conn.execute("SELECT cause FROM incidents")]
        self.assertEqual(causes, ["monitor-blind:jserverpc-network"])

    def test_one_service_down_opens_its_own_outage(self) -> None:
        def status(url: str, **_: object) -> int:
            return 503 if "worker" in url else 200

        with (
            mock.patch.object(ow, "http_status", status),
            mock.patch.object(ow.time, "sleep"),
            ow.tx(self.conn),
        ):
            ow.check_health(self.conn, {})
        causes = [r[0] for r in self.conn.execute("SELECT cause FROM incidents")]
        self.assertEqual(causes, ["outage:backend-worker"])

    def test_lost_railway_access_marks_the_run_partial_without_false_incidents(
        self,
    ) -> None:
        def broken(*_: object, **__: object) -> list[dict]:
            raise RuntimeError("railway deployment list failed: Unauthorized")

        with (
            mock.patch.object(ow, "railway_json", broken),
            mock.patch.object(ow, "check_health"),
            mock.patch.object(ow, "check_auth"),
            mock.patch.object(ow, "check_scheduled_inputs"),
            mock.patch.object(
                ow, "run", side_effect=subprocess.TimeoutExpired("railway", 1)
            ),
        ):
            code = ow.cmd_railway(None)
            ow.cmd_railway(None)
        self.assertEqual(code, 1)
        causes = [r[0] for r in self.conn.execute("SELECT cause FROM incidents")]
        self.assertEqual(causes, ["monitor-blind:overdue-reminders"])
        ok = [r[0] for r in self.conn.execute("SELECT ok FROM runs")]
        self.assertEqual(ok, [0, 0])


class OpenRouterTests(unittest.TestCase):
    TABLE = """API keys in this workspace:
NAME                LABEL               STATUS   CREATED     EXPIRES     TODAY    WEEK     MONTH    TOTAL    LIMIT      REMAINING
server key          sk-or-v1-111...aaa  enabled  2026-01-01  2027-01-01  $1.0000  $7.0000  $9.0000  $9.0000  $50.0000   $41.0000
open key            sk-or-v1-222...bbb  enabled  2026-01-02  2027-01-02  $0.1000  $0.2000  $1.0000  $3.0000  -          -
"""

    def test_keys_table_parses_limits_and_missing_limits(self) -> None:
        keys = ow.parse_keys_table(self.TABLE)
        self.assertEqual(keys[0]["name"], "server key")
        self.assertAlmostEqual(keys[0]["week"], 7.0)
        self.assertEqual(keys[0]["limit"], 50.0)
        self.assertIsNone(keys[1]["limit"])

    def test_limit_proposal_projects_the_month_with_headroom(self) -> None:
        self.assertEqual(ow.propose_limit(10.0, datetime(2026, 12, 20)), 25.0)
        self.assertEqual(ow.propose_limit(0.0, datetime(2026, 12, 20)), 5.0)


class TestWeakeningTests(unittest.TestCase):
    def test_removed_test_lines_and_skip_markers_are_caught(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = Path(tmp)
            env = {
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "PATH": "/usr/bin:/bin",
                "HOME": tmp,
            }

            def git(*args: str) -> None:
                subprocess.run(
                    ["git", "-C", tmp, *args], check=True, capture_output=True, env=env
                )

            git("init", "-q")
            (tree / "tests").mkdir()
            (tree / "tests/test_a.py").write_text(
                "def test_a():\n    assert 1\n\ndef test_b():\n    assert 2\n"
            )
            git("add", "-A")
            git(
                "-c",
                "user.name=t",
                "-c",
                "user.email=t@t",
                "commit",
                "-q",
                "-m",
                "base",
            )
            base = subprocess.run(
                ["git", "-C", tmp, "rev-parse", "HEAD"],
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            ow.stage_changes(tree)
            self.assertEqual(ow.weakened_tests(tree, base), [])
            (tree / "tests/test_a.py").write_text(
                "import pytest\n\n@pytest.mark.skip\ndef test_a():\n    assert 1\n"
            )
            (tree / "tests/test_c.py").write_text(
                "import unittest\n\nclass T(unittest.TestCase):\n"
                "    def test_c(self):\n        self.skipTest('later')\n"
            )
            (tree / "conftest.py").write_text("collect_ignore = ['tests']\n")
            ow.stage_changes(tree)
            problems = ow.weakened_tests(tree, base)
            self.assertTrue(any("removed" in p for p in problems))
            self.assertTrue(any("skipTest" in p for p in problems))
            self.assertTrue(any("conftest.py" in p for p in problems))


class StagingTests(unittest.TestCase):
    def test_sandbox_placeholders_are_never_staged(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = Path(tmp)
            subprocess.run(["git", "init", "-q", tmp], check=True)
            (tree / "kept.py").write_text("x = 1\n")
            (tree / "tests").mkdir()
            (tree / "tests/__init__.py").write_text("")
            (tree / ".bashrc").write_text("")
            (tree / ".vscode").mkdir()
            (tree / ".vscode/settings.json").write_text("")
            ow.stage_changes(tree)
            staged = subprocess.run(
                ["git", "-C", tmp, "diff", "--cached", "--name-only"],
                capture_output=True,
                text=True,
                check=True,
            ).stdout.split()
        self.assertEqual(sorted(staged), ["kept.py", "tests/__init__.py"])


class AgentGateTests(StateTest):
    def test_pause_switch_stops_agents_and_reconciles_interrupted_tasks(self) -> None:
        with ow.tx(self.conn):
            self.conn.execute(
                "INSERT INTO tasks(created, priority, title, repo, scope, status, attempts, elapsed, pid)"
                " VALUES(?, 0, 't', '/nonexistent', 's', 'running', 1, 0, 999999999)",
                (time.time(),),
            )
        ow.PAUSE_FILE.write_text("paused")
        with mock.patch.object(ow, "run_claude") as claude:
            ow.cmd_agent(None)
            claude.assert_not_called()
        status, attempts = self.conn.execute(
            "SELECT status, attempts FROM tasks"
        ).fetchone()
        self.assertEqual((status, attempts), ("escalated", 2))
        causes = [r[0] for r in self.conn.execute("SELECT cause FROM incidents")]
        self.assertEqual(causes, ["task-escalated:1"])

    def test_an_interrupted_first_attempt_returns_to_ready_with_the_attempt_counted(
        self,
    ) -> None:
        with ow.tx(self.conn):
            self.conn.execute(
                "INSERT INTO tasks(created, priority, title, repo, scope, status, attempts,"
                " elapsed, started, pid) VALUES(?, 0, 't', '/x', 's', 'running', 0, 0, ?, 999999999)",
                (time.time(), time.time() - 120),
            )
            ow.reconcile_interrupted(self.conn)
        status, attempts, elapsed = self.conn.execute(
            "SELECT status, attempts, elapsed FROM tasks"
        ).fetchone()
        self.assertEqual((status, attempts), ("ready", 1))
        self.assertGreaterEqual(elapsed, 119)

    def test_a_task_without_acceptance_is_propose_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(["git", "init", "-q", tmp], check=True)
            args = ow.build_parser().parse_args(
                [
                    "task",
                    "add",
                    "--repo",
                    tmp,
                    "--title",
                    "t",
                    "--scope",
                    "s",
                    "--permit",
                    "edit,commit",
                ]
            )
            ow.cmd_task(args)
        status = self.conn.execute("SELECT status FROM tasks").fetchone()[0]
        self.assertEqual(status, "propose-only")

    def test_metered_environment_blocks_agent_runs(self) -> None:
        with mock.patch.dict(os.environ, {"ANTHROPIC_API_KEY": "x"}):
            self.assertIsNotNone(ow.metered_reason())


if __name__ == "__main__":
    unittest.main()
