#!/usr/bin/env python3
"""Check a narrowly scoped GitHub text write; use --send to execute it."""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys

spec = importlib.util.spec_from_file_location("public_content", Path(__file__).with_name("check-public-content.py"))
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)


class PublicationError(ValueError):
    pass


def prepare(action, repository, number, title, body):
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise PublicationError("Invalid repository")
    if number is not None and number <= 0:
        raise PublicationError("Invalid number")
    if action not in {"pr-update", "comment-create", "comment-update"}:
        raise PublicationError("Invalid action")
    if number is None:
        raise PublicationError("Action requires a number")
    if action == "pr-update":
        if title is None and body is None:
            raise PublicationError("PR update requires title or body")
        payload = {k: v for k, v in (("title", title), ("body", body)) if v is not None}
        path, method = f"pulls/{number}", "PATCH"
    else:
        if title is not None or body is None:
            raise PublicationError("Comment requires a body")
        payload = {"body": body}
        path = f"issues/{number}/comments" if action == "comment-create" else f"issues/comments/{number}"
        method = "POST" if action == "comment-create" else "PATCH"
    return path, method, payload


def execute(action, repository, number=None, title=None, body=None, head=None, base=None, send=False):
    if action == "pr-create":
        if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
            raise PublicationError("Invalid repository")
        if number is not None or not title or body is None or not head or not base:
            raise PublicationError("PR creation requires title, body, head and base")
        if not all(re.fullmatch(r"[A-Za-z0-9_.:/-]+", ref) for ref in (head, base)):
            raise PublicationError("Invalid branch")
        path, method = "pulls", "POST"
        payload = {"title": title, "body": body, "head": head, "base": base}
    else:
        if head is not None or base is not None:
            raise PublicationError("Branches are only valid for PR creation")
        path, method, payload = prepare(action, repository, number, title, body)
    data = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if checker.scan_content("payload.json", data, force_text=True):
        raise PublicationError("Publication payload failed the public content check; matched values omitted")
    if send:
        result = subprocess.run(["gh", "api", "--hostname", "github.com", "--method", method,
                                 f"repos/{repository}/{path}", "--input", "-"],
                                input=data, capture_output=True)
        if result.returncode:
            raise PublicationError("GitHub command failed; details omitted")
    return "sent" if send else "checked"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("pr-create", "pr-update", "comment-create", "comment-update"))
    parser.add_argument("--repository", required=True)
    parser.add_argument("--number", type=int, help="PR/issue number, or comment ID for comment-update")
    parser.add_argument("--title")
    parser.add_argument("--body-file", type=Path)
    parser.add_argument("--head")
    parser.add_argument("--base")
    parser.add_argument("--send", action="store_true")
    args = parser.parse_args()
    body = args.body_file.read_text(encoding="utf-8") if args.body_file else None
    print(execute(args.action, args.repository, args.number, args.title, body, args.head, args.base, args.send))


if __name__ == "__main__":
    try:
        main()
    except (PublicationError, OSError, UnicodeError, ValueError):
        print("Public text publication failed; details omitted", file=sys.stderr)
        sys.exit(1)
