#!/usr/bin/env python3
"""Small, local release identity and per-architecture artifact helpers."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

ARCHES = ("arm64", "x86_64")


class ReleaseError(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise ReleaseError(message)


def sha(value):
    require(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{40}", value), "Expected a full commit SHA")
    return value


def validate_tag(tag, version):
    require(isinstance(tag, str) and re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag),
            "Expected a stable vMAJOR.MINOR.PATCH tag")
    require(tag == f"v{version}", "Tag does not match the application version")


def git(*args, cwd=None):
    result = subprocess.run(["git", *args], cwd=cwd, text=True, capture_output=True)
    require(result.returncode == 0, f"git {args[0]} failed; details omitted")
    return result.stdout.strip()


def version_fields(data):
    info = plistlib.loads(data)
    version, build = info["CFBundleShortVersionString"], str(info["CFBundleVersion"])
    validate_tag(f"v{version}", version)
    require(build.isdecimal(), "Invalid application build number")
    return version, build


def source_metadata(source):
    return version_fields((Path(source) / "Resources/Info.plist").read_bytes())


def resolve_tag(source, tag, expected_sha=None):
    validate_tag(tag, tag.removeprefix("v"))
    reference = f"refs/tags/{tag}"
    kind = git("cat-file", "-t", reference, cwd=source)
    require(kind in ("commit", "tag"), "Release tag must point to a commit")
    if kind == "tag":
        header = git("cat-file", "-p", reference, cwd=source).split("\n\n", 1)[0].splitlines()
        require("type commit" in header, "Release tag must point directly to a commit")
    commit = sha(git("rev-parse", "--verify", reference + "^{commit}", cwd=source))
    if expected_sha:
        require(commit == sha(expected_sha), "Tag moved since the triggering push")
    git("merge-base", "--is-ancestor", commit, "origin/main", cwd=source)
    version, build = version_fields(git("show", f"{commit}:Resources/Info.plist", cwd=source).encode())
    validate_tag(tag, version)
    return {"source_sha": commit, "version": version, "build": build, "tag": tag}


def tag_reference_commit(reference, load_tag):
    """Resolve an existing lightweight or directly annotated version tag."""
    require(isinstance(reference, dict), "Release tag is missing")
    target = reference.get("object", {})
    if target.get("type") == "tag":
        target = load_tag(sha(target.get("sha"))).get("object", {})
    require(target.get("type") == "commit", "Release tag must point to a commit")
    return sha(target.get("sha"))


def file_record(path):
    path = Path(path)
    require(path.is_file() and not path.is_symlink(), "Not a regular file")
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return {"sha256": digest.hexdigest(), "size": path.stat().st_size}


def asset_name(version, arch):
    require(arch in ARCHES, "Unsupported architecture")
    return f"GPT-TouchBar-HUD-{version}-{arch}.dmg"


def write_json(path, value):
    Path(path).write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def github_output(path, values):
    if path:
        with open(path, "a", encoding="utf-8") as output:
            for key, value in values.items():
                value = str(value)
                require("\n" not in value and "\r" not in value, "Unsafe workflow output")
                output.write(f"{key}={value}\n")


def artifact_identity(source_sha, repository, run_id, arch, version, build):
    sha(source_sha)
    require(isinstance(repository, str) and re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository),
            "Invalid repository")
    require(type(run_id) is int and run_id > 0, "Invalid workflow run ID")
    return {"schema_version": 2, "repository": repository, "source_sha": source_sha,
            "version": version, "build": build, "architecture": arch, "run_id": run_id}


def checkout_artifact_identity(source, source_sha, repository, run_id, arch):
    require(git("rev-parse", "HEAD", cwd=source) == sha(source_sha), "Source checkout does not match the locked SHA")
    return artifact_identity(source_sha, repository, run_id, arch, *source_metadata(source))


def require_artifact_files(folder, names):
    require(folder.is_dir() and not folder.is_symlink(), "Invalid architecture directory")
    require({entry.name for entry in folder.iterdir()} == names, "Unexpected or missing architecture files")


def check_artifact_checksum(folder, name, record):
    checksum = folder / "SHA256SUMS.txt"
    file_record(checksum)
    require(checksum.read_text(encoding="utf-8") == f"{record['sha256']}  {name}\n", "Checksum mismatch")


def create_artifact(source, source_sha, repository, run_id, arch, dmg, output):
    identity = checkout_artifact_identity(source, source_sha, repository, run_id, arch)
    dmg, output = Path(dmg), Path(output)
    name = asset_name(identity["version"], arch)
    require(dmg.name == name, "DMG filename does not match the version and architecture")
    record = file_record(dmg)
    require(record["size"] > 0, "DMG is empty")
    require(not output.exists() or not any(output.iterdir()), "Artifact output must be empty")
    output.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(dmg, output / name)
    (output / "SHA256SUMS.txt").write_text(f"{record['sha256']}  {name}\n", encoding="utf-8")
    manifest = {**identity, "file": {"name": name, **record}}
    write_json(output / "manifest.json", manifest)
    return manifest


def record_artifact(source, source_sha, repository, run_id, arch, directory):
    from private_work import external_output_path

    identity = checkout_artifact_identity(source, source_sha, repository, run_id, arch)
    name = asset_name(identity["version"], arch)
    folder = Path(directory)
    require_artifact_files(folder, {name, "SHA256SUMS.txt"})
    folder = external_output_path(folder, root=source)
    record = file_record(folder / name)
    require(record["size"] > 0, "DMG is empty")
    check_artifact_checksum(folder, name, record)
    manifest = {**identity, "file": {"name": name, **record}}
    # Install a complete manifest without replacing an existing file.
    with tempfile.NamedTemporaryFile(dir=folder) as temporary:
        write_json(temporary.name, manifest)
        os.link(temporary.name, folder / "manifest.json")
    return manifest


def validate_artifact(folder, source_sha, repository, run_id, arch, version, build):
    def unique_pairs(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, "Duplicate architecture manifest field")
            result[key] = value
        return result
    expected = artifact_identity(source_sha, repository, run_id, arch, version, build)
    folder = Path(folder)
    name = asset_name(version, arch)
    require_artifact_files(folder, {name, "SHA256SUMS.txt", "manifest.json"})
    file_record(folder / "manifest.json")
    manifest = json.loads((folder / "manifest.json").read_text(encoding="utf-8"), object_pairs_hook=unique_pairs)
    require(isinstance(manifest, dict) and set(manifest) == set(expected) | {"file"},
            "Architecture manifest fields mismatch")
    for key, value in expected.items():
        require(type(manifest[key]) is type(value) and manifest[key] == value,
                "Architecture manifest mismatch")
    entry = manifest["file"]
    require(isinstance(entry, dict) and set(entry) == {"name", "sha256", "size"}
            and type(entry["size"]) is int and isinstance(entry["name"], str)
            and isinstance(entry["sha256"], str), "Architecture manifest file fields mismatch")
    record = {"name": name, **file_record(folder / name)}
    require(record["size"] > 0 and manifest["file"] == record, "DMG digest or size mismatch")
    check_artifact_checksum(folder, name, record)
    return record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    resolve = commands.add_parser("resolve")
    resolve.add_argument("--source", type=Path, default=Path("."))
    resolve.add_argument("--tag", required=True)
    resolve.add_argument("--expected-sha", help="Original push commit; reject a tag moved while queued")
    resolve.add_argument("--github-output")
    for name in ("create", "record", "verify"):
        artifact = commands.add_parser(name)
        artifact.add_argument("--source", type=Path, default=Path("."))
        for argument in ("source-sha", "repository", "arch"):
            artifact.add_argument("--" + argument, required=True)
        artifact.add_argument("--run-id", type=int, required=True)
        if name == "create":
            artifact.add_argument("--dmg", type=Path, required=True)
            artifact.add_argument("--output", type=Path, required=True)
        else:
            artifact.add_argument("--directory", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "resolve":
        expected = args.expected_sha
        if os.environ.get("GITHUB_EVENT_NAME") == "push":
            require(os.environ.get("GITHUB_REF") == f"refs/tags/{args.tag}", "Release push must be its version tag")
            expected = expected or os.environ.get("GITHUB_SHA")
        result = resolve_tag(args.source, args.tag, expected)
        github_output(args.github_output, result)
    elif args.command == "verify":
        require(git("rev-parse", "HEAD", cwd=args.source) == sha(args.source_sha), "Source checkout mismatch")
        version, build = source_metadata(args.source)
        result = validate_artifact(args.directory, args.source_sha, args.repository, args.run_id,
                                   args.arch, version, build)
    elif args.command == "record":
        result = record_artifact(args.source, args.source_sha, args.repository, args.run_id,
                                 args.arch, args.directory)
    else:
        result = create_artifact(args.source, args.source_sha, args.repository, args.run_id,
                                 args.arch, args.dmg, args.output)
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (ReleaseError, OSError, ValueError, KeyError, TypeError):
        print("Release metadata failed; details omitted", file=sys.stderr)
        sys.exit(1)
