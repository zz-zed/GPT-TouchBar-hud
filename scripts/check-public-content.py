#!/usr/bin/env python3
"""Check the exact Git or publication payload; never print matched content."""

import argparse
import json
import hashlib
import os
from pathlib import Path, PurePosixPath
import re
import struct
import subprocess
import sys
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo
import zlib


TEXT_EXTENSIONS = {".md", ".txt", ".rst", ".adoc", ".json", ".yaml", ".yml", ".toml", ".html", ".xml", ".csv", ".tsv"}
ARCHIVE_DIRS = {"validation", "evidence", "archive"}
PLACEHOLDER_USERS = {"user", "username", "your_user", "your_username", "example", "example-user", "shared", "public", "default", "guest", "runner", "runneradmin"}
HOME_PATHS = (
    re.compile(r"(?<![\w/])/(?:Users|home)/([^/\\\s`\"<>]+)"),
    re.compile(r"\b[A-Za-z]:[\\/]+(?:Users|Documents and Settings)[\\/]+([^/\\\s`\"<>]+)"),
)
INTERNAL_SESSION = re.compile(r"\b(?!https?://|file://)[a-z][a-z0-9+.-]*://(?:threads?|chats?|conversations?|sessions?)/[a-z0-9][a-z0-9._~%/-]*", re.I)
PRIVATE_CONVERSATION = re.compile(r"(?:chatgpt-conversation://|https?://(?:chatgpt\.com|chat\.openai\.com)/(?:g/[^/]+/)?c/)[a-z0-9_-]+", re.I)
PRIVATE_CODEX = re.compile(r"(?:codex://(?:threads?|tasks?|chats?|sessions?)/|https?://(?:chatgpt\.com|chat\.openai\.com)/(?:codex/(?:tasks?|threads?|sessions?)/|(?:g/[^/]+/)?codex/(?:tasks?|threads?|sessions?)/))[a-z0-9_-]+", re.I)
PRIVATE_WORKTREE = re.compile(r"(?<!\w)\.[\w.-]+[\\/]+worktrees?[\\/]+[^\s/\\<>`\"']+")
PROMPT_KEYS = {"prompt", "prompts", "negative_prompt", "system_prompt", "developer_prompt"}
CALL_KEYS = {"tool", "model", "references", "source_file", "total_calls", "attempts", "requests", "responses"}
PNG_TEXT_LIMIT = 1024 * 1024
# Known image/colour representation chunks. Other ancillary chunks need review.
PNG_IMAGE_CHUNKS = {b"IHDR", b"PLTE", b"IDAT", b"IEND", b"tRNS", b"cHRM", b"gAMA",
                    b"sBIT", b"sRGB", b"bKGD", b"hIST", b"pHYs", b"cICP"}
PNG_REVIEWED_METADATA_CHUNKS = {b"tEXt", b"zTXt", b"iTXt", b"caBX", b"eXIf", b"iCCP"}


def png_text(kind, payload):
    """Decode one text chunk with a bounded compressed output size."""
    keyword, data = payload.split(b"\0", 1)
    if not 1 <= len(keyword) <= 79:
        raise ValueError("invalid PNG text keyword")
    compressed = False
    encoding = "latin-1"
    labels = []
    if kind == b"zTXt":
        if not data or data[0] != 0:
            raise ValueError("invalid PNG compression method")
        compressed, data = True, data[1:]
    elif kind == b"iTXt":
        if len(data) < 2 or data[0] not in (0, 1) or data[1] != 0:
            raise ValueError("invalid PNG international text header")
        compressed, encoding = data[0] == 1, "utf-8"
        language, translated, data = data[2:].split(b"\0", 2)
        labels = [language.decode("ascii"), translated.decode("utf-8")]
    if compressed:
        decoder = zlib.decompressobj()
        data = decoder.decompress(data, PNG_TEXT_LIMIT + 1)
        if not decoder.eof or decoder.unused_data or decoder.unconsumed_tail:
            raise ValueError("invalid or oversized PNG compressed text")
    if len(data) > PNG_TEXT_LIMIT:
        raise ValueError("PNG text exceeds the review size limit")
    return keyword.decode("latin-1"), data.decode(encoding), labels


METADATA_LIMIT = 1024 * 1024
METADATA_DEPTH = 24


def metadata_text(value, path):
    return bool(scan_nested_text(value, path.with_suffix('.json')))


def read_cbor(data):
    """Read bounded definite-length CBOR; opaque byte strings remain bytes."""
    position = 0
    nodes = 0
    def item(depth):
        nonlocal position, nodes
        nodes += 1
        if nodes > 20000 or depth > METADATA_DEPTH or position >= len(data):
            raise ValueError()
        initial = data[position]
        position += 1
        major, info = initial >> 5, initial & 31
        if info < 24:
            length = info
        elif info in (24, 25, 26, 27):
            width = 1 << (info - 24)
            if position + width > len(data):
                raise ValueError()
            length = int.from_bytes(data[position:position + width], 'big')
            position += width
        else:
            raise ValueError()
        if major in (0, 1, 7):
            return None
        if major in (2, 3):
            if length > METADATA_LIMIT or position + length > len(data):
                raise ValueError()
            raw = data[position:position + length]
            position += length
            return raw if major == 2 else raw.decode('utf-8')
        if major == 4:
            if length > 20000: raise ValueError()
            return [item(depth + 1) for _ in range(length)]
        if major == 5:
            if length > 10000: raise ValueError()
            pairs = [(item(depth + 1), item(depth + 1)) for _ in range(length)]
            return {'__pairs__': pairs}
        if major == 6:
            return item(depth + 1)
        raise ValueError()
    result = item(0)
    if position != len(data): raise ValueError()
    return result


def scan_metadata_object(value, path):
    if isinstance(value, bytes):
        # Binary signatures and digests remain untouched; inspect readable runs.
        return metadata_text(value.decode('latin-1'), path)
    if isinstance(value, str):
        return metadata_text(value, path)
    if isinstance(value, list):
        return any(scan_metadata_object(v, path) for v in value)
    if isinstance(value, tuple):
        return any(scan_metadata_object(v, path) for v in value)
    if isinstance(value, dict):
        pairs = value['__pairs__']
        keys = {k.lower() for k, v in pairs if isinstance(k, str)}
        if any(isinstance(k, str) and k.lower() in PROMPT_KEYS and isinstance(v, (str, bytes, list, dict)) and v for k, v in pairs):
            return True
        return any(scan_metadata_object(pair, path) for pair in pairs)
    return False


def scan_jumbf(data, path):
    if len(data) > METADATA_LIMIT: raise ValueError()
    count = 0
    def boxes(content, depth):
        nonlocal count
        if depth > METADATA_DEPTH or not content: raise ValueError()
        pos = 0
        found = False
        while pos < len(content):
            count += 1
            if count > 20000 or pos + 8 > len(content): raise ValueError()
            size = int.from_bytes(content[pos:pos + 4], 'big')
            kind = content[pos + 4:pos + 8]
            if size < 8 or pos + size > len(content): raise ValueError()
            payload = content[pos + 8:pos + size]
            if depth == 0 and kind != b'jumb': raise ValueError()
            if kind == b'jumb':
                found |= boxes(payload, depth + 1)
            elif kind == b'cbor':
                found |= scan_metadata_object(read_cbor(payload), path)
            elif kind == b'jumd':
                if len(payload) < 17: raise ValueError()
                found |= metadata_text(payload[17:].decode('latin-1'), path)
            elif kind in (b'bfdb', b'bidb'):
                # The supported embedded file representation is text (e.g. SVG).
                found |= metadata_text(payload.decode('utf-8'), path)
            else:
                raise ValueError()
            pos += size
        return found
    return boxes(data, 0)


def scan_iccp(data, path):
    """Inspect bounded ICC tags; unsupported profile structures need review."""
    name, compressed = data.split(b"\0", 1)
    if not 1 <= len(name) <= 79 or not compressed or compressed[0] != 0:
        raise ValueError()
    decoder = zlib.decompressobj()
    profile = decoder.decompress(compressed[1:], METADATA_LIMIT + 1)
    if (not decoder.eof or decoder.unused_data or decoder.unconsumed_tail
            or len(profile) > METADATA_LIMIT or len(profile) < 132):
        raise ValueError()
    def number(pos, size):
        if pos < 0 or pos + size > len(profile): raise ValueError()
        return int.from_bytes(profile[pos:pos + size], 'big')
    if number(0, 4) != len(profile) or profile[36:40] != b'acsp': raise ValueError()
    count = number(128, 4)
    if count > 4096 or 132 + count * 12 > len(profile): raise ValueError()
    found = metadata_text(name.decode('latin-1'), path)
    for i in range(count):
        entry = 132 + 12 * i
        start, length = number(entry + 4, 4), number(entry + 8, 4)
        if length < 8 or start < 132 + count * 12 or start + length > len(profile): raise ValueError()
        tag = profile[start:start + length]
        kind = tag[:4]
        if kind == b'text':
            found |= metadata_text(tag[8:].decode('ascii').rstrip('\0'), path)
        elif kind == b'desc':
            if len(tag) < 12: raise ValueError()
            size = int.from_bytes(tag[8:12], 'big')
            if not size or size > len(tag) - 12: raise ValueError()
            found |= metadata_text(tag[12:12 + size].decode('ascii').rstrip('\0'), path)
            # Optional Unicode and script descriptions require structured review.
            tail = tag[12 + size:]
            if any(tail): raise ValueError()
        elif kind == b'mluc':
            if len(tag) < 16: raise ValueError()
            n, width = int.from_bytes(tag[8:12], 'big'), int.from_bytes(tag[12:16], 'big')
            if n > 4096 or width != 12 or 16 + n * width > len(tag): raise ValueError()
            for j in range(n):
                rec = 16 + j * width
                size, pos = int.from_bytes(tag[rec + 4:rec + 8], 'big'), int.from_bytes(tag[rec + 8:rec + 12], 'big')
                if size % 2 or pos < 16 + n * width or pos + size > len(tag): raise ValueError()
                found |= metadata_text(tag[pos:pos + size].decode('utf-16-be'), path)
        elif kind in (b'XYZ ', b'curv', b'para', b'sf32', b'uf32'):
            # Scan readable runs as well as numerical values in standard types.
            found |= metadata_text(tag[8:].decode('latin-1'), path)
        else:
            raise ValueError()
    return found


def scan_exif(data, path):
    if len(data) > METADATA_LIMIT or len(data) < 8 or data[:2] not in (b'II', b'MM'):
        raise ValueError()
    order = 'little' if data[:2] == b'II' else 'big'
    def integer(start, size):
        if start < 0 or start + size > len(data): raise ValueError()
        return int.from_bytes(data[start:start + size], order)
    if integer(2, 2) != 42: raise ValueError()
    pending = [(integer(4, 4), 0)]
    visited = set()
    found = False
    widths = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 9: 4, 10: 8, 11: 4, 12: 8}
    while pending:
        offset, depth = pending.pop()
        if not offset: continue
        if depth > METADATA_DEPTH or offset in visited or len(visited) > 128: raise ValueError()
        visited.add(offset)
        count = integer(offset, 2)
        if count > 4096 or offset + 2 + count * 12 + 4 > len(data): raise ValueError()
        for i in range(count):
            entry = offset + 2 + i * 12
            tag, typ, n = integer(entry, 2), integer(entry + 2, 2), integer(entry + 4, 4)
            if typ not in widths or n > METADATA_LIMIT // widths[typ]: raise ValueError()
            length = n * widths[typ]
            start = entry + 8 if length <= 4 else integer(entry + 8, 4)
            if start + length > len(data): raise ValueError()
            raw = data[start:start + length]
            if tag in (0x8825, 0xa430, 0xa431, 0xa435):
                found = True  # Location and camera owner/device identity.
            elif tag in (0x8769, 0xa005):
                if typ != 4 or n != 1: raise ValueError()
                pending.append((integer(start, 4), depth + 1))
            elif tag in (0x0201, 0x0202, 0x927c):
                raise ValueError()  # Embedded thumbnails and proprietary maker notes.
            elif typ == 7:
                raise ValueError()  # Opaque EXIF values need manual review.
            elif typ in (1, 2):
                found |= metadata_text(raw.decode('latin-1'), path)
        pending.append((integer(offset + 2 + count * 12, 4), depth + 1))
    return found


def valid_png_image_chunk(kind, payload):
    """Validate the supported fixed-form image chunks before accepting them."""
    size = len(payload)
    if kind == b'IHDR':
        if size != 13: return False
        width, height, depth, color, compression, filtering, interlace = struct.unpack('>IIBBBBB', payload)
        depths = {0: {1, 2, 4, 8, 16}, 2: {8, 16}, 3: {1, 2, 4, 8}, 4: {8, 16}, 6: {8, 16}}
        return 0 < width <= 0x7fffffff and 0 < height <= 0x7fffffff and depth in depths.get(color, set()) and compression == 0 and filtering == 0 and interlace in (0, 1)
    if kind == b'PLTE': return 3 <= size <= 768 and size % 3 == 0
    if kind == b'IDAT': return True
    if kind == b'IEND': return size == 0
    if kind == b'tRNS': return 1 <= size <= 256
    if kind == b'cHRM': return size == 32
    if kind == b'gAMA': return size == 4 and any(payload)
    if kind == b'sBIT': return 1 <= size <= 4 and all(1 <= v <= 16 for v in payload)
    if kind == b'sRGB': return size == 1 and payload[0] <= 3
    if kind == b'bKGD': return size in (1, 2, 6)
    if kind == b'hIST': return 2 <= size <= 512 and size % 2 == 0
    if kind == b'pHYs': return size == 9 and payload[8] in (0, 1)
    if kind == b'cICP': return size == 4 and payload[3] in (0, 1)
    return False


def scan_png(data, path):
    """Review publication PNG containers without changing their provenance."""
    if len(data) > 64 * 1024 * 1024:
        return [(0, "publication image exceeds the review size limit")]
    invalid = [(0, "publication image has an invalid PNG container")]
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        return invalid
    offset = 8
    found_pixels = False
    text_fields = {}
    text_size = 0
    extra_size = 0
    findings = []
    first = True
    while offset + 12 <= len(data):
        size = struct.unpack_from(">I", data, offset)[0]
        kind = data[offset + 4:offset + 8]
        end = offset + 12 + size
        if (end > len(data) or (first and (kind != b"IHDR" or size != 13))
                or (not first and kind == b"IHDR")):
            return invalid
        payload = data[offset + 8:end - 4]
        expected_crc = struct.unpack_from(">I", data, end - 4)[0]
        if zlib.crc32(kind + payload) != expected_crc:
            return invalid
        first = False
        if kind not in PNG_IMAGE_CHUNKS | PNG_REVIEWED_METADATA_CHUNKS:
            return [(0, "image metadata requires manual review (unsupported PNG chunk)")]
        if kind in PNG_IMAGE_CHUNKS and not valid_png_image_chunk(kind, payload):
            return [(0, "image metadata requires manual review (invalid PNG chunk structure)")]
        found_pixels |= kind == b"IDAT"
        if kind in {b"tEXt", b"zTXt", b"iTXt"}:
            try:
                key, value, labels = png_text(kind, payload)
            except (ValueError, UnicodeError, zlib.error):
                return [(0, "publication image contains invalid or oversized text metadata")]
            text_size += sum(len(item.encode("utf-8")) for item in [key, value, *labels])
            if text_size > PNG_TEXT_LIMIT:
                return [(0, "publication image contains invalid or oversized text metadata")]
            if any(metadata_text(item, path) for item in [key, value, *labels]):
                findings.append((0, "private path, session or generation record in image text metadata"))
            # Keep duplicate fields: a later benign value must not hide an earlier prompt.
            text_fields.setdefault(key, []).append(value)
        if kind in {b"caBX", b"eXIf", b"iCCP"}:
            extra_size += len(payload)
            if extra_size > METADATA_LIMIT:
                return [(0, "image metadata requires manual review (unsupported or invalid structure)")]
            try:
                flagged = (scan_jumbf(payload, path) if kind == b"caBX" else
                           scan_exif(payload, path) if kind == b"eXIf" else scan_iccp(payload, path))
            except (ValueError, UnicodeError, RecursionError, OverflowError, zlib.error):
                return [(0, "image metadata requires manual review (unsupported or invalid structure)")]
            if flagged:
                findings.append((0, "private path, session or generation record in image metadata"))
        offset = end
        if kind == b"IEND":
            if size or end != len(data) or not found_pixels:
                return invalid
            if any(k.lower() in PROMPT_KEYS and any(v.strip() for v in values) for k, values in text_fields.items()) or prompt_record(json.dumps(text_fields), path.with_suffix(".json")):
                findings.append((0, "raw generation record in image text metadata"))
            return findings
    return invalid


def prompt_record(text, path):
    """Detect structured records, while leaving standalone product templates intact."""
    blocks = [text]
    blocks.extend(match.group(1) for match in re.finditer(r"```[^\n`]*\n([\s\S]*?)```", text))
    for candidate in blocks:
        try:
            pending = [json.loads(candidate)]
        except (ValueError, RecursionError):
            continue
        keys = set()
        has_prompt = False
        while pending:
            value = pending.pop()
            if isinstance(value, dict):
                for key, item in value.items():
                    key = str(key).lower()
                    keys.add(key)
                    if key in PROMPT_KEYS and isinstance(item, (str, list, dict)) and item:
                        has_prompt = True
                    pending.append(item)
            elif isinstance(value, list):
                pending.extend(value)
        if has_prompt and (keys & CALL_KEYS or path.parts[0].lower() in {"marketing", "assets"}):
            return True
    # YAML and fenced records use key/value lines. Limit association to a block,
    # avoiding incidental mentions of these common terms in prose or code.
    for block in re.split(r"\n\s*\n|```", text):
        keys = set()
        for line in block.splitlines():
            match = re.match(r"^\s*[-]?\s*[\"']?([a-z_]+)[\"']?\s*:\s*(\S.*?)\s*$", line, re.I)
            if match and match.group(2) not in {"null", "~", "[]", "{}", "''", '\"\"'}:
                keys.add(match.group(1).lower())
        if keys & PROMPT_KEYS and keys & CALL_KEYS:
            return True
    return False


def scan_text(text):
    findings = []
    for number, line in enumerate(text.splitlines(), 1):
        normalized = line.replace("\\/", "/")
        for pattern in HOME_PATHS:
            for match in pattern.finditer(normalized):
                user = match.group(1).strip().lower()
                if user not in PLACEHOLDER_USERS and not user.startswith(("$", "%", "{", "[")):
                    findings.append((number, "PC010 personal absolute home path; use a relative path or placeholder"))
                    break
        if INTERNAL_SESSION.search(normalized) or PRIVATE_CONVERSATION.search(normalized) or PRIVATE_CODEX.search(normalized):
            findings.append((number, "PC011 internal conversation or session link"))
        if PRIVATE_WORKTREE.search(normalized):
            findings.append((number, "PC012 private worktree location"))
    return findings


def scan_nested_text(text, path):
    """Scan recursively encoded JSON strings under explicit work and depth limits."""
    pending = [(text, 0)]
    nodes = 0
    decoded_size = 0
    findings = []
    while pending:
        value, depth = pending.pop()
        nodes += 1
        if nodes > 10000 or depth > 24:
            return [(0, "structured text exceeds review limits")]
        if isinstance(value, str):
            decoded_size += len(value.encode('utf-8'))
            if decoded_size > 2 * 1024 * 1024:
                return [(0, "structured text exceeds review limits")]
            findings.extend(scan_text(value))
            if prompt_record(value, path): findings.append((1, "PC006 raw generation prompt/call record"))
            if WORK_HEADINGS.search(value): findings.append((1, "PC005 private development process document"))
            if value.lstrip().startswith(('{', '[', '"')):
                try:
                    nested = json.loads(value)
                except ValueError:
                    continue
                except RecursionError:
                    return [(0, "structured text exceeds review limits")]
                if isinstance(nested, (dict, list, str)) and nested != value:
                    pending.append((nested, depth + 1))
        elif isinstance(value, dict):
            pending.extend((item, depth + 1) for pair in value.items() for item in pair)
        elif isinstance(value, list):
            pending.extend((item, depth + 1) for item in value)
    return findings


POLICY = ".github/public-content-paths.txt"
# Names identify working records, not product concepts such as a prompt template.
WORK_NAMES = re.compile(r"^(?:task[-_]plan|findings|progress|handoff(?:[-_].*)?|execution[-_]log|session[-_]transcript|raw[-_]prompts?)(?:\.[^.]+)?$", re.I)
WORK_HEADINGS = re.compile(r"^\s*(?:#{1,6}\s+)(?:task plan|implementation plan|execution log|work log|session transcript|conversation transcript|session summary|chat history|任务执行计划|任务计划|执行记录|执行日志|交接记录|会话原文|原始提示词)\s*$", re.I | re.M)
NO_REPLY = re.compile(r"^[^<>\s@]+@users\.noreply\.github\.com$", re.I)
ZERO = "0" * 40


class CheckError(Exception):
    """Messages are fixed categories, never subprocess output or input data."""


def git(root, *args, data=None):
    result = subprocess.run(["git", *args], cwd=root, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise CheckError("Git object or reference unavailable; no coverage was skipped")
    return result.stdout


class Objects:
    def __init__(self, root):
        self.process = subprocess.Popen(["git", "cat-file", "--batch"], cwd=root,
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)

    def get(self, oid):
        if not re.fullmatch(r"[0-9a-f]{40,64}", oid):
            raise CheckError("Invalid Git object ID")
        self.process.stdin.write((oid + "\n").encode())
        self.process.stdin.flush()
        header = self.process.stdout.readline().split()
        if len(header) != 3 or not header[2].isdigit():
            raise CheckError("Git object unavailable")
        size = int(header[2])
        if size > 64 * 1024 * 1024:
            raise CheckError("Object exceeds the 64 MiB review limit")
        value = self.process.stdout.read(size)
        if len(value) != size or self.process.stdout.read(1) != b"\n":
            raise CheckError("Incomplete Git object read")
        return header[1].decode(), value

    def close(self):
        try:
            self.process.stdin.close()
        except OSError:
            pass
        self.process.stdout.close()
        self.process.wait()


def path_rules(name):
    if name.startswith("/") or "\\" in name or any(p in {".", "..", ""} for p in name.split("/")):
        return [(0, "invalid relative file path")]
    path = PurePosixPath(name)
    parts = tuple(p.lower() for p in path.parts)
    private_directory = any(p in {".local", ".impeccable", "designs", "sessions", "transcripts", "worktrees"} for p in parts[:-1])
    archived = parts[0] in {"documentation", "docs"} and any(p in ARCHIVE_DIRS for p in parts[1:-1])
    if private_directory or archived or WORK_NAMES.fullmatch(path.name):
        return [(0, "PC001 working records belong outside Git")]
    if path.suffix.lower() in {".log", ".jsonl", ".zip", ".tar", ".gz"}:
        return [(0, "PC002 raw logs or archives are not publication inputs")]
    return []


def scan_content(name, data, mode="100644", force_text=False):
    findings = path_rules(name)
    if findings:
        return findings
    if mode not in {"100644", "100755"}:
        return [(0, "PC003 symlinks and submodules require a separate publication design")]
    path = PurePosixPath(name)
    if path.suffix.lower() == ".png" and not force_text:
        return scan_png(data, path)
    try:
        text = data.decode("utf-8")
        if "\0" in text:
            raise UnicodeError()
    except UnicodeError:
        if force_text or path.suffix.lower() in TEXT_EXTENSIONS | {".swift", ".py", ".sh", ".mjs", ".js", ".plist"}:
            return [(0, "PC004 expected UTF-8 text")]
        return []  # Registered binary product assets; no rewriting or metadata stripping.
    findings = scan_text(text)
    if WORK_HEADINGS.search(text):
        findings.append((1, "PC005 private development process document"))
    json_path = PurePosixPath("payload.json") if force_text else path
    if prompt_record(text, json_path):
        findings.append((1, "PC006 raw generation prompt/call record"))
    if json_path.suffix.lower() == ".json":
        findings.extend(scan_nested_text(text, json_path))
    return sorted(set(findings))


def policy_paths(data):
    try:
        paths = data.decode("utf-8").splitlines()
    except UnicodeError:
        raise CheckError("Publication path registry must be UTF-8") from None
    if not paths or len(set(paths)) != len(paths) or POLICY not in paths or any(path_rules(p) for p in paths):
        raise CheckError("Invalid publication path registry")
    return set(paths)


class Review:
    def __init__(self, root):
        self.root = root
        self.objects = Objects(root)
        self.failures = []
        self.seen = set()
        self.checked = 0

    def add(self, label, findings):
        self.failures.extend((label, line, rule) for line, rule in findings)

    def entries(self, entries, scope):
        entries = list(entries)
        registry = next((oid for mode, oid, name in entries if name == POLICY and mode == "100644"), None)
        if registry is None:
            raise CheckError("Publication path registry is missing from the reviewed snapshot")
        allowed = policy_paths(self.objects.get(registry)[1])
        for mode, oid, name in entries:
            if name not in allowed:
                self.add(scope + ":" + name, [(0, "PC007 file is outside the reviewed publication path registry")])
                continue
            key = (mode, oid, name)
            if key in self.seen:
                continue
            self.seen.add(key)
            kind, data = self.objects.get(oid)
            self.add(scope + ":" + name, scan_content(name, data, mode) if kind == "blob" else [(0, "PC003 non-file object")])
            self.checked += 1

    def tree(self, oid):
        rows = git(self.root, "ls-tree", "-rz", "--full-tree", oid).split(b"\0")
        entries = []
        for row in filter(None, rows):
            meta, name = row.split(b"\t", 1)
            mode, kind, blob = meta.decode().split()
            entries.append((mode, blob, name.decode("utf-8")))
        self.entries(entries, oid[:12])
        return entries

    def index(self):
        entries = []
        for row in filter(None, git(self.root, "ls-files", "--stage", "-z").split(b"\0")):
            meta, name = row.split(b"\t", 1)
            mode, oid, stage = meta.decode().split()
            if stage != "0":
                raise CheckError("Resolve the unmerged index before publication")
            entries.append((mode, oid, name.decode("utf-8")))
        self.entries(entries, "index")

    def metadata(self, oid, kind, data):
        text = data.decode("utf-8")
        self.add(oid[:12] + ":" + kind, scan_text(text))
        headers, _, message = text.partition("\n\n")
        self.add(oid[:12] + ":" + kind, scan_content("metadata.json", message.encode(), force_text=True))
        keys = ("author ", "committer ") if kind == "commit" else ("tagger ",)
        for key in keys:
            header = next((s for s in headers.splitlines() if s.startswith(key)), "")
            match = re.search(r"<([^<>]+)>", header)
            if not match or not NO_REPLY.fullmatch(match.group(1)):
                self.add(oid[:12] + ":" + kind, [(0, "PC008 use a public GitHub noreply author/committer/tagger identity")])
        for email in re.findall(r"(?im)^co-authored-by:.*<([^<>]+)>", message):
            if not NO_REPLY.fullmatch(email):
                self.add(oid[:12] + ":" + kind, [(0, "PC008 use public noreply co-author identity")])

    def history(self, tips, excludes):
        if git(self.root, "rev-parse", "--is-shallow-repository").strip() != b"false":
            raise CheckError("Full Git history is required; shallow review is refused")
        commits = []
        for tip in tips:
            kind, data = self.objects.get(tip)
            visited = set()
            while kind == "tag":
                if tip in visited:
                    raise CheckError("Cyclic tag")
                visited.add(tip)
                self.metadata(tip, kind, data)
                tip = data.split(b"\n", 1)[0].removeprefix(b"object ").decode()
                kind, data = self.objects.get(tip)
            if kind != "commit":
                raise CheckError("Published refs must resolve to commits")
            self.tree(tip)  # Check the tip even if it was already reachable on the remote.
            commits.append(tip)
        revisions = "\n".join(commits + ["^" + oid for oid in excludes]) + "\n"
        for oid in git(self.root, "rev-list", "--stdin", data=revisions.encode()).decode().splitlines():
            kind, data = self.objects.get(oid)
            self.metadata(oid, kind, data)
            self.tree(oid)  # Includes files added then removed before the final tip.

    def worktree(self, names):
        if (self.root / ".github").is_symlink() or (self.root / POLICY).is_symlink():
            raise CheckError("Publication registry must not traverse symlinks")
        allowed = policy_paths((self.root / POLICY).read_bytes())
        for name in names:
            self.add(name, path_rules(name))
            if name not in allowed:
                self.add(name, [(0, "PC007 file is outside the reviewed publication path registry")])
                continue
            path = self.root / name
            if any((self.root / Path(*PurePosixPath(name).parts[:i])).is_symlink() for i in range(1, len(PurePosixPath(name).parts) + 1)):
                self.add(name, [(0, "PC003 symbolic link")])
            elif path.exists():
                if path.stat().st_size > 64 * 1024 * 1024:
                    raise CheckError("File exceeds the review size limit")
                self.add(name, scan_content(name, path.read_bytes()))
                self.checked += 1

    def report(self):
        for label, line, rule in self.failures[:40]:
            # A filename can itself contain a private path/session. Hide such labels too.
            if scan_text(label) or any(ord(c) < 32 for c in label):
                label = "location-" + hashlib.sha256(label.encode()).hexdigest()[:12]
            print(f"{json.dumps(label, ensure_ascii=True)}:{line}: {rule}", file=sys.stderr)
        if self.failures:
            print(f"Public content check failed: {len(self.failures)} findings. Matched values are omitted.", file=sys.stderr)
            return 1
        print(f"Public content check passed: {self.checked} unique files checked.")
        return 0


def remote_excludes(root, remote):
    # Query actual advertised refs; stale local tracking refs must not hide outgoing commits.
    output = git(root, "ls-remote", "--heads", "--tags", remote)
    excludes = set()
    for line in output.decode().splitlines():
        oid = line.split()[0]
        result = subprocess.run(["git", "rev-parse", "--verify", oid + "^{commit}"], cwd=root,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if result.returncode == 0:
            excludes.add(result.stdout.decode().strip())
        # An unavailable remote commit cannot cover a locally reachable outgoing commit.
    return sorted(excludes)


def export_source(root, objects, commit, entries):
    from private_work import new_work_directory

    directory = new_work_directory("source-export", root=root)
    path = directory / f"gpt-hud-source-{commit}.zip"
    try:
        with ZipFile(path, "x") as archive:
            for mode, oid, name in entries:
                # Use the reviewed blob bytes without Git archive attributes.
                entry = ZipInfo(name)
                entry.create_system = 3  # Unix permissions, including the executable bit.
                entry.external_attr = int(mode, 8) << 16
                archive.writestr(entry, objects.get(oid)[1], compress_type=ZIP_DEFLATED)
    except BaseException:
        path.unlink(missing_ok=True)
        directory.rmdir()
        raise
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--index", action="store_true", help="read exact staged blobs, not working files")
    modes.add_argument("--ref", help="review a commit/tag tree and its new history")
    modes.add_argument("--export-source", metavar="COMMIT", help="review and export a committed source snapshot as a ZIP")
    modes.add_argument("--pre-push", metavar="REMOTE", help="read Git pre-push updates from stdin")
    modes.add_argument("--files-from", type=Path, help="NUL-separated worktree file list")
    modes.add_argument("--payload", type=Path, action="append", help="final UTF-8 publication file; repeatable")
    parser.add_argument("--exclude", action="append", default=[], help="already reviewed commit, full SHA only")
    args = parser.parse_args()
    if args.export_source is not None:
        if args.exclude:
            parser.error("--export-source does not accept --exclude")
        os.environ["GIT_NO_REPLACE_OBJECTS"] = "1"
        os.environ["GIT_NO_LAZY_FETCH"] = "1"
    review = None
    archive = None
    try:
        root = args.root.resolve()
        review = Review(root)
        if args.payload:
            for number, path in enumerate(args.payload, 1):
                if path.is_symlink() or path.stat().st_size > 64 * 1024 * 1024:
                    raise CheckError("Invalid publication payload")
                review.add(f"payload-{number}", scan_content("payload" + path.suffix, path.read_bytes(), force_text=True))
                review.checked += 1
        elif args.index:
            review.index()
        elif args.export_source is not None:
            checkout = Path(os.fsdecode(git(root, "rev-parse", "--show-toplevel").removesuffix(b"\n"))).resolve()
            if checkout != root:
                raise CheckError("Source export requires the root of the checkout")
            commit = git(root, "rev-parse", "--verify", "--end-of-options",
                         args.export_source + "^{commit}").decode().strip()
            entries = review.tree(commit)
            if not review.failures:
                archive = export_source(root, review.objects, commit, entries)
        elif args.ref or args.pre_push:
            excludes = []
            for value in args.exclude:
                if not re.fullmatch(r"[0-9a-f]{40,64}", value):
                    raise CheckError("Exclusions require full commit IDs")
                excludes.append(value)
            tips = []
            if args.pre_push:
                updates = sys.stdin.read().splitlines()
                for row in updates:
                    fields = row.split()
                    if len(fields) != 4:
                        raise CheckError("Invalid pre-push update")
                    local_ref, oid, remote_ref, old = fields
                    review.add("ref-name", scan_text(local_ref + "\n" + remote_ref))
                    if oid != ZERO:
                        tips.append(oid)
                if tips:
                    excludes.extend(remote_excludes(root, args.pre_push))
            else:
                tips = [git(root, "rev-parse", "--verify", args.ref).decode().strip()]
            if tips:
                review.history(tips, excludes)
        else:
            raw = args.files_from.read_bytes() if args.files_from else git(root, "ls-files", "-z", "--cached")
            if raw and not raw.endswith(b"\0"):
                raise CheckError("File list requires NUL-terminated relative paths")
            review.worktree(sorted(set(p.decode("utf-8") for p in raw.split(b"\0") if p)))
        status = review.report()
        if archive is not None:
            print(archive)
        return status
    except CheckError as error:
        print(f"Public content check unavailable (PC009): {error}.", file=sys.stderr)
        return 2
    except (OSError, ValueError, RuntimeError):
        # No raw exception/command text: it may contain private content or local paths.
        print("Public content check could not complete (PC009 input, registry or Git history unavailable).", file=sys.stderr)
        return 2
    finally:
        if review:
            review.objects.close()


if __name__ == "__main__":
    raise SystemExit(main())
