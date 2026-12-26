#!/usr/bin/env python3
"""Verify that report directories cannot resolve into a source checkout."""

import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("private_work", ROOT / "scripts/private_work.py")
work = importlib.util.module_from_spec(spec)
spec.loader.exec_module(work)


class PrivateWorkTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name).resolve()
        self.repo = self.base / "checkout"
        self.repo.mkdir()

    def test_rejects_checkout_and_ancestor_outputs(self):
        for path in (self.repo, self.repo / "ignored" / "report", self.base):
            with self.subTest(path=path), self.assertRaises(ValueError):
                work.external_output_path(path, self.repo)

    def test_resolves_links_and_parent_components(self):
        (self.base / "alias").symlink_to(self.repo, target_is_directory=True)
        for path in (self.base / "alias" / "report", self.repo / "sub" / ".." / "report"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                work.external_output_path(path, self.repo)
        self.assertEqual(work.external_output_path(self.repo / ".." / "reports", self.repo),
                         self.base / "reports")

    def test_new_directories_are_private_unique_and_external(self):
        with patch.dict(os.environ, {"HUD_WORK_ROOT": str(self.base)}, clear=False):
            first = work.new_work_directory("validation", self.repo)
            second = work.new_work_directory("validation", self.repo)
        self.assertNotEqual(first, second)
        self.assertEqual(first.parent, self.base)
        self.assertEqual(stat.S_IMODE(first.stat().st_mode), 0o700)

    def test_rejects_work_root_resolving_into_checkout_before_creating_files(self):
        (self.base / "alias").symlink_to(self.repo, target_is_directory=True)
        with patch.dict(os.environ, {"HUD_WORK_ROOT": str(self.base / "alias")}, clear=False):
            with self.assertRaises(ValueError):
                work.new_work_directory("validation", self.repo)
        self.assertEqual(list(self.repo.iterdir()), [])

    def test_rejects_file_output(self):
        path = self.base / "file"
        path.write_text("synthetic")
        with self.assertRaises(ValueError):
            work.external_output_path(path, self.repo)

    def test_cli_failure_does_not_echo_input(self):
        marker = "synthetic-private-marker"
        result = subprocess.run([sys.executable, str(ROOT / "scripts/private_work.py"),
                                 "validation", "--output", str(ROOT / marker)],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(marker, result.stdout + result.stderr)

    def test_benchmark_exporters_reject_checkout_output_before_reading_revisions(self):
        for name in ("benchmark-ci-efficiency.py", "benchmark-ui-test-reuse.py"):
            with self.subTest(script=name):
                result = subprocess.run([sys.executable, str(ROOT / "scripts" / name),
                                         "--baseline", "invalid-fixture-reference",
                                         "--candidate", "invalid-fixture-reference",
                                         "--output", str(ROOT / "build" / "private-work-test")],
                                        capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("outside the source checkout", result.stderr)

    def test_cpu_benchmark_has_no_implicit_live_input(self):
        environment = dict(os.environ)
        environment.pop("HUD_CPU_SOURCE_HOME", None)
        result = subprocess.run(["bash", str(ROOT / "scripts/benchmark-task-monitor-cpu.sh")],
                                env=environment, capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("synthetic fixture", result.stderr)

    def test_explicit_synthetic_fixture_copy_is_private_and_marked(self):
        source = self.base / "synthetic-input"
        source.mkdir()
        state = source / ".hud-task-state"
        state.mkdir()
        (state / "checkpoint-v1.json").write_text(json.dumps({"entries": []}))
        with sqlite3.connect(source / "state_5.sqlite") as database:
            database.execute("CREATE TABLE threads(id TEXT PRIMARY KEY, rollout_path TEXT, source TEXT, archived INT, updated_at INT)")
        output = self.base / "isolated-fixture"
        result = subprocess.run([sys.executable, str(ROOT / "scripts/task-monitor-cpu-fixture.py"),
                                 str(source), str(output)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((output / ".hud-benchmark-fixture").read_text(), "task-monitor-cpu-v1\n")
        self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE((output / "state_5.sqlite").stat().st_mode), 0o600)


if __name__ == "__main__":
    unittest.main()
