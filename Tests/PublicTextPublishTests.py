#!/usr/bin/env python3
"""Offline tests of the checked public text transport."""
import importlib.util
import json
from pathlib import Path
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("text_publish", ROOT / "scripts/publish-public-text.py")
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)


class PublicTextPublishTests(unittest.TestCase):
    def test_actions_send_the_checked_serialization(self):
        for action, kwargs in (("pr-create", dict(title="Title", body="Body", head="feature", base="main")),
                               ("pr-update", dict(number=4, title="Title", body="Body")),
                               ("comment-create", dict(number=4, body="Body")),
                               ("comment-update", dict(number=8, body="Body"))):
            with self.subTest(action=action), mock.patch.object(publisher.subprocess, "run") as run, \
                    mock.patch.object(publisher.checker, "scan_content", return_value=[]) as check:
                run.return_value.returncode = 0
                self.assertEqual(publisher.execute(action, "owner/project", send=True, **kwargs), "sent")
                self.assertEqual(check.call_args.args[1], run.call_args.kwargs["input"])
                self.assertEqual(json.loads(run.call_args.kwargs["input"])["body"], "Body")

    def test_default_and_unsafe_payload_do_not_send(self):
        with mock.patch.object(publisher.subprocess, "run") as run:
            self.assertEqual(publisher.execute("comment-create", "owner/project", 1, body="Safe"), "checked")
            unsafe = "/" + "Users/" + "synthetic-private-marker/project"
            with self.assertRaises(publisher.PublicationError) as error:
                publisher.execute("comment-create", "owner/project", 1, body=unsafe, send=True)
            self.assertNotIn(unsafe, str(error.exception))
            run.assert_not_called()

if __name__ == "__main__":
    unittest.main()
