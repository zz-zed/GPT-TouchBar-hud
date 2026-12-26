#!/usr/bin/env python3
"""Prepare and promote the native menu screenshot."""

import argparse
import fcntl
import os
from pathlib import Path
import runpy
import stat
import struct
import subprocess
import sys
import tempfile
import zlib


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from private_work import external_output_path

PUBLIC_PATH = "Marketing/readme-native-menu-summary-v3.png"
PNG = b"\x89PNG\r\n\x1a\n"
DISPLAY_P3 = bytes((12, 13, 0, 1))
IMAGE_LIMIT = 64 * 1024 * 1024
ICC_LIMIT = 1024 * 1024


class ArtworkError(Exception):
    pass


def read_image(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > IMAGE_LIMIT:
            raise ArtworkError("Artwork must be a bounded regular file.")
        data = handle.read(IMAGE_LIMIT + 1)
    if len(data) > IMAGE_LIMIT:
        raise ArtworkError("Artwork exceeds the review size limit.")
    return data


def png_chunks(data):
    if not data.startswith(PNG):
        raise ArtworkError("Original is not a PNG.")
    chunks = []
    offset = len(PNG)
    while offset + 12 <= len(data):
        size, kind = struct.unpack_from(">I4s", data, offset)
        end = offset + 12 + size
        if end > len(data) or zlib.crc32(data[offset + 4:end - 4]) != struct.unpack_from(">I", data, end - 4)[0]:
            break
        chunks.append((kind, data[offset:end]))
        if kind == b"IEND" and end == len(data):
            return chunks
        if kind == b"IEND":
            break
        offset = end
    raise ArtworkError("Original has an invalid PNG chunk or CRC.")


def is_apple_display_profile(chunk):
    name, method = chunk[8:-4].split(b"\0", 1)
    if not 1 <= len(name) <= 79 or method[:1] != b"\0":
        raise ArtworkError("Original has an invalid ICC header.")
    decoder = zlib.decompressobj()
    profile = decoder.decompress(method[1:], ICC_LIMIT + 1)
    if (not decoder.eof or decoder.unused_data or decoder.unconsumed_tail
            or not 132 <= len(profile) <= ICC_LIMIT
            or struct.unpack_from(">I", profile)[0] != len(profile)
            or profile[36:40] != b"acsp"):
        raise ArtworkError("Original has an invalid or oversized ICC profile.")
    if profile[12:16] != b"mntr" or profile[40:44] != b"APPL":
        return False
    count = struct.unpack_from(">I", profile, 128)[0]
    table_end = 132 + 12 * count
    if count > 4096 or table_end > len(profile):
        raise ArtworkError("Original has an invalid ICC tag table.")
    # Recognize the device tag by layout without reading its identifier fields.
    for index in range(132, table_end, 12):
        name, start, size = struct.unpack_from(">4sII", profile, index)
        if name == b"mmod" and size == 40 and table_end <= start <= len(profile) - size:
            return profile[start:start + 4] == b"mmod"
    return False


def candidate_bytes(original):
    chunks = png_chunks(original)
    icc = [chunk for kind, chunk in chunks if kind == b"iCCP"]
    if len(icc) > 1:
        raise ArtworkError("Original has multiple ICC profiles.")
    if not icc or not is_apple_display_profile(icc[0]):
        return original
    if any(kind == b"caBX" for kind, _ in chunks):
        raise ArtworkError("Signed artwork needs a separate provenance review.")
    if [chunk[8:-4] for kind, chunk in chunks if kind == b"cICP"] != [DISPLAY_P3]:
        raise ArtworkError("Removing the device ICC requires an explicit Display P3 color marker.")
    return PNG + b"".join(chunk for kind, chunk in chunks if kind != b"iCCP")


def write_new(path, data):
    with path.open("xb") as handle:
        handle.write(data)


def verify_artwork(directory, original, candidate):
    checker = runpy.run_path(str(ROOT / "scripts/check-public-content.py"))
    registry = ROOT / checker["POLICY"]
    if registry.is_symlink() or registry.parent.is_symlink():
        raise ArtworkError("Publication registry must not use a symbolic link.")
    try:
        allowed = checker["policy_paths"](registry.read_bytes())
    except checker["CheckError"]:
        raise ArtworkError("Publication registry is invalid.") from None
    if PUBLIC_PATH not in allowed:
        raise ArtworkError("Screenshot path is outside the publication registry.")
    findings = checker["scan_content"](PUBLIC_PATH, candidate)
    if findings:
        raise ArtworkError("Artwork failed the public content check. " + " ".join(rule for _, rule in findings))

    # Feed the renderer copies of the exact bytes read and checked by this invocation.
    with tempfile.TemporaryDirectory(prefix="render-", dir=directory) as temporary:
        source = Path(temporary) / "original.png"
        output = Path(temporary) / "candidate.png"
        write_new(source, original)
        write_new(output, candidate)
        subprocess.run(["swift", str(ROOT / "Marketing/VerifyArtworkRender.swift"), str(source), str(output)], check=True)


def replace_public(target, previous, candidate):
    fd = os.open(target.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        current = read_image(target)
        if current == candidate:
            return
        if current != previous:
            raise ArtworkError("The public screenshot changed after capture. Prepare a fresh candidate.")
        mode = stat.S_IMODE(target.lstat().st_mode)
        temporary = None
        try:
            with tempfile.NamedTemporaryFile(dir=target.parent, prefix=".artwork-", delete=False) as handle:
                temporary = Path(handle.name)
                handle.write(candidate)
                os.fchmod(handle.fileno(), mode)
            temporary.replace(target)
        finally:
            if temporary is not None:
                temporary.unlink(missing_ok=True)
    finally:
        os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("prepare", "promote"))
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        directory = external_output_path(args.directory, root=ROOT)
        info = directory.stat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ArtworkError("Artwork review requires a private directory owned by the current user.")
        target = ROOT / PUBLIC_PATH
        if target.parent.is_symlink():
            raise ArtworkError("Public artwork directory must not be a symbolic link.")
        original = read_image(directory / "original.png")
        expected = candidate_bytes(original)
        if args.command == "prepare":
            previous = read_image(target)
            verify_artwork(directory, original, expected)
            write_new(directory / "previous-public.png", previous)
            write_new(directory / "candidate.png", expected)
            print("Review candidate.png against previous-public.png before promoting.")
        else:
            candidate = read_image(directory / "candidate.png")
            previous = read_image(directory / "previous-public.png")
            if candidate != expected:
                raise ArtworkError("The candidate differs from the verified transformation of the original.")
            verify_artwork(directory, original, candidate)
            replace_public(target, previous, candidate)
            print(f"Public artwork verified: {PUBLIC_PATH}")
        return 0
    except ArtworkError as error:
        print(error, file=sys.stderr)
    except subprocess.CalledProcessError:
        print("The macOS render comparison did not pass.", file=sys.stderr)
    except (OSError, ValueError, RuntimeError, zlib.error):
        print("Artwork could not be prepared or promoted. Check the private review directory and PNG inputs.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
