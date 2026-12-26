#!/usr/bin/env python3
"""Exercise the publication checker through its command-line boundary."""

from pathlib import Path
import json
import runpy
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib


PRIVATE_PATH = ("/" + "Users/" + "private-personal-sentinel/project").encode()

CHECK = Path(__file__).resolve().parents[1] / "scripts/check-public-content.py"


def chunk(kind, payload):
    return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", zlib.crc32(kind + payload))


def box(kind, data):
    return struct.pack(">I", len(data) + 8) + kind + data


def provenance():
    return box(b"jumb", box(b"jumd", bytes(16) + b"\x03example\0") + box(b"cbor", b"\xa1\x66source\x67example"))


def icc(tag_type, content, *, apple_display=False):
    tag = tag_type + bytes(4) + content
    header = bytearray(128)
    header[0:4] = (144 + len(tag)).to_bytes(4, "big")
    header[36:40] = b"acsp"
    if apple_display:
        header[12:16] = b"mntr"
        header[40:44] = b"APPL"
    signature = b"mmod" if apple_display else b"test"
    profile = bytes(header) + struct.pack(">I4sII", 1, signature, 144, len(tag)) + tag
    return b"profile\0\0" + zlib.compress(profile)


def exif_entry(tag, data):
    return b"II" + struct.pack("<HIH", 42, 8, 1) + struct.pack("<HHII", tag, 2, len(data), 26) + bytes(4) + data


def png(*extra):
    header = chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0))
    pixels = chunk(b"IDAT", zlib.compress(b"\x00\x00\x00\x00\xff"))
    return b"\x89PNG\r\n\x1a\n" + header + b"".join(extra) + pixels + chunk(b"IEND", b"")


class PublicContentTests(unittest.TestCase):
    def check_files(self, files):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, data in files.items():
                target = root / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(data)
            (root / ".github").mkdir(exist_ok=True)
            (root / ".github/public-content-paths.txt").write_text("\n".join([".github/public-content-paths.txt", *files]) + "\n")
            file_list = root / "tracked-files"
            file_list.write_bytes(b"".join(name.encode() + b"\0" for name in files))
            result = subprocess.run([sys.executable, str(CHECK), "--root", str(root), "--files-from", str(file_list)], capture_output=True, text=True)
            for name, data in files.items():
                self.assertEqual((root / name).read_bytes(), data, "The checker must not rewrite assets")
            return result

    def test_native_interface_png_and_example_path_pass(self):
        result = self.check_files({"Marketing/interface.png": png(), "README.md": b"/Users/example/project\n"})
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_publication_images_keep_their_provenance_without_echoing(self):
        marker = provenance()
        for name in ["Marketing/interface.png", "assets/interface.png"]:
            with self.subTest(name=name):
                result = self.check_files({name: png(chunk(b"caBX", marker))})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("source", result.stdout + result.stderr)

    def test_application_resources_keep_their_provenance(self):
        result = self.check_files({"Resources/AppIcon.png": png(chunk(b"caBX", provenance()))})
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_malformed_publication_images_fail_closed(self):
        good = png()
        bad_crc = bytearray(good)
        bad_crc[-1] ^= 1
        header = chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0))
        for data in [b"", b"not a PNG", good[:-1], good + b"trailing metadata", bytes(bad_crc), good[:8] + chunk(b"IEND", b""), good[:8] + header + chunk(b"IEND", b""), png(header)]:
            with self.subTest(data=data[:20]):
                result = self.check_files({"Marketing/interface.png": data})
                self.assertEqual(result.returncode, 1)
                self.assertIn("invalid PNG container", result.stderr)

    def test_text_metadata_uses_the_same_privacy_rules(self):
        for value in [PRIVATE_PATH, b'{"prompt":"private-personal-sentinel","model":"example"}']:
            for kind, payload in [
                (b"tEXt", b"Description\0" + value),
                (b"zTXt", b"Description\0\0" + zlib.compress(value)),
                (b"iTXt", b"Description\0\0\0\0\0" + value),
                (b"iTXt", b"Description\0\1\0\0\0" + zlib.compress(value)),
            ]:
                with self.subTest(kind=kind, value=value[:10]):
                    result = self.check_files({"Marketing/interface.png": png(chunk(b"caBX", provenance()), chunk(kind, payload))})
                    self.assertEqual(result.returncode, 1)
                    self.assertIn("image text metadata", result.stderr)
                    self.assertNotIn("private-personal-sentinel", result.stdout + result.stderr)

    def test_duplicate_prompt_fields_cannot_hide_a_generation_record(self):
        data = png(chunk(b"tEXt", b"prompt\0private-personal-sentinel"), chunk(b"tEXt", b"prompt\0"))
        result = self.check_files({"assets/interface.png": data})
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("private-personal-sentinel", result.stdout + result.stderr)

    def test_benign_text_metadata_is_preserved(self):
        data = png(chunk(b"tEXt", b"Description\0Demonstration interface"), chunk(b"iTXt", b"Title\0\0\0\0\0" + "界面示意".encode()))
        result = self.check_files({"Marketing/interface.png": data})
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_invalid_or_oversized_compressed_metadata_is_rejected(self):
        for payload in [b"Description\0\0not-zlib", b"Description\0\0" + zlib.compress(b"x" * (1024 * 1024 + 1))]:
            result = self.check_files({"assets/interface.png": png(chunk(b"zTXt", payload))})
            self.assertEqual(result.returncode, 1)
            self.assertIn("invalid or oversized text metadata", result.stderr)

    def test_international_keyword_translation_is_checked(self):
        data = png(chunk(b"iTXt", b"Description\0\0\0en\0" + PRIVATE_PATH + b"\0Example"))
        result = self.check_files({"Marketing/interface.png": data})
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("private-personal-sentinel", result.stdout + result.stderr)

    def test_metadata_limit_applies_across_chunks(self):
        part = chunk(b"zTXt", b"Description\0\0" + zlib.compress(b"x" * (600 * 1024)))
        result = self.check_files({"Marketing/interface.png": png(part, part)})
        self.assertEqual(result.returncode, 1)
        self.assertIn("invalid or oversized text metadata", result.stderr)


    def test_private_codex_links_and_structured_records(self):
        private_link = b"https://chatgpt.com/" + b"codex/tasks/" + b"sensitive-sentinel"
        for content in [private_link, b"```yaml\npro" + b"mpt: sensitive-sentinel\nmodel: example\n```", b"tool: image\npro" + b"mpt: sensitive-sentinel\n"]:
            result = self.check_files({"README.md": content})
            self.assertEqual(result.returncode, 1)
            self.assertNotIn("sensitive-sentinel", result.stdout + result.stderr)

    def test_json_records_in_fences_nested_objects_and_image_assets(self):
        prompt_key = "pro" + "mpt"
        marker = "synthetic-raw-sentinel"
        cases = [
            ("README.md", ("```json\n" + json.dumps({prompt_key: marker, "model": "example"}) + "\n```").encode()),
            ("README.md", json.dumps({prompt_key: marker, "request": {"model": "example"}}).encode()),
            ("assets/example.json", json.dumps({prompt_key: marker}).encode()),
        ]
        for name, data in cases:
            with self.subTest(name=name):
                result = self.check_files({name: data})
                self.assertEqual(result.returncode, 1)
                self.assertIn("PC006", result.stderr)
                self.assertNotIn(marker, result.stdout + result.stderr)

    def test_payload_checks_decoded_body_records(self):
        prompt_key = "pro" + "mpt"
        marker = "synthetic-raw-sentinel"
        bodies = [
            prompt_key + ": " + marker + "\nmodel: example",
            "```json\n" + json.dumps({prompt_key: marker, "model": "example"}) + "\n```",
        ]
        with tempfile.TemporaryDirectory() as directory:
            payload = Path(directory) / "payload.json"
            for body in bodies:
                payload.write_text(json.dumps({"body": body}))
                result = subprocess.run([sys.executable, str(CHECK), "--payload", str(payload)], capture_output=True, text=True)
                self.assertEqual(result.returncode, 1)
                self.assertIn("PC006", result.stderr)
                self.assertNotIn(marker, result.stdout + result.stderr)

    def test_c2pa_prompt_only_is_rejected_without_echo(self):
        marker = b"synthetic-raw-sentinel"
        key = b"pro" + b"mpt"
        cbor = b"\xa1" + bytes([0x60 + len(key)]) + key + bytes([0x60 + len(marker)]) + marker
        data = png(chunk(b"caBX", box(b"jumb", box(b"cbor", cbor))))
        result = self.check_files({"Resources/example.png": data})
        self.assertEqual(result.returncode, 1)
        self.assertIn("image metadata", result.stderr)
        self.assertNotIn(marker.decode(), result.stdout + result.stderr)

    def test_normal_templates_and_ordinary_terms_pass(self):
        data = b"Codex invokes a tool and chooses a model.\n\n" + b"prompt: Describe {subject}\n"
        result = self.check_files({"README.md": data})
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_exif_and_c2pa_inspected_in_resources(self):
        secret = PRIVATE_PATH + b"\0"
        exif = b"II" + struct.pack("<HIH", 42, 8, 1) + struct.pack("<HHII", 270, 2, len(secret), 26) + bytes(4) + secret
        cbor_text = b"\xa1\x64note\x78" + bytes([len(PRIVATE_PATH)]) + PRIVATE_PATH
        for metadata in [chunk(b"eXIf", exif), chunk(b"caBX", box(b"jumb", box(b"cbor", cbor_text)))]:
            result = self.check_files({"Resources/example.png": png(metadata)})
            self.assertEqual(result.returncode, 1)
            self.assertIn("image metadata", result.stderr)
            self.assertNotIn("private-personal-sentinel", result.stdout + result.stderr)

    def test_recursively_encoded_paths_in_payload_and_png_text(self):
        nested = json.dumps({"path": PRIVATE_PATH.decode()}).replace("/", "\\u002f")
        payload = json.dumps({"body": nested}).encode()
        result = self.check_files({"data.json": payload})
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("private-personal-sentinel", result.stdout + result.stderr)
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "publication.json"
            target.write_bytes(payload)
            result = subprocess.run([sys.executable, str(CHECK), "--payload", str(target)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 1)
            self.assertNotIn("private-personal-sentinel", result.stdout + result.stderr)
        image = png(chunk(b"tEXt", b"Comment\0" + nested.encode()))
        result = self.check_files({"Resources/example.png": image})
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("private-personal-sentinel", result.stdout + result.stderr)

    def test_structured_decoding_limits_fail_closed(self):
        nested = "safe"
        for _ in range(28): nested = {"item": nested}
        for value in [nested, list(range(10001)), "x" * (2 * 1024 * 1024 + 1)]:
            result = self.check_files({"data.json": json.dumps(value).encode()})
            self.assertEqual(result.returncode, 1)
            self.assertIn("review limits", result.stderr)

    def test_invalid_image_chunk_structure_requires_review(self):
        for kind, payload in [(b"pHYs", PRIVATE_PATH), (b"sRGB", b"\x04"), (b"gAMA", bytes(3)), (b"cICP", bytes([1, 1, 1, 2])), (b"PLTE", b"xx")]:
            result = self.check_files({"Resources/example.png": png(chunk(kind, payload))})
            self.assertEqual(result.returncode, 1)
            self.assertIn("requires manual review", result.stderr)
            self.assertNotIn("private-personal-sentinel", result.stdout + result.stderr)

    def test_icc_text_and_unsupported_profiles(self):
        marker = b"synthetic-raw-sentinel"
        secret = PRIVATE_PATH + b"\0"
        safe = png(chunk(b"iCCP", icc(b"text", b"Copyright example\0")))
        result = self.check_files({"Resources/example.png": safe})
        self.assertEqual(result.returncode, 0, result.stderr)
        for payload in [icc(b"text", secret), icc(b"text", b"pro" + b"mpt: " + marker + b"\nmodel: example"), icc(b"zzzz", marker), b"profile\0\0" + zlib.compress(b"x" * (1024 * 1024 + 1))]:
            result = self.check_files({"Resources/example.png": png(chunk(b"iCCP", payload))})
            self.assertEqual(result.returncode, 1)
            self.assertNotIn(marker.decode(), result.stdout + result.stderr)
            self.assertNotIn("private-personal-sentinel", result.stdout + result.stderr)

    def test_capture_candidate_preserves_color_pixels_and_provenance(self):
        artwork = runpy.run_path(str(CHECK.parents[1] / "Marketing/readme-menu-artwork.py"))
        candidate = artwork["candidate_bytes"]
        color = chunk(b"cICP", bytes((12, 13, 0, 1)))
        device = chunk(b"iCCP", icc(b"mmod", bytes(32), apple_display=True))
        title = chunk(b"tEXt", b"Title\0Native menu demo")
        self.assertEqual(candidate(png(device, color, title)), png(color, title))
        generic = png(chunk(b"iCCP", icc(b"text", b"Copyright example\0")))
        self.assertEqual(candidate(generic), generic)
        for original in [png(device, title), png(device, color, chunk(b"caBX", provenance()))]:
            with self.assertRaises(artwork["ArtworkError"]):
                candidate(original)

    def test_exif_location_and_device_identifiers_are_rejected(self):
        for tag in [0x8825, 0xa430, 0xa431, 0xa435]:
            result = self.check_files({"Resources/example.png": png(chunk(b"eXIf", exif_entry(tag, b"synthetic-id\0")))})
            self.assertEqual(result.returncode, 1)
            self.assertIn("image metadata", result.stderr)
            self.assertNotIn("synthetic-id", result.stdout + result.stderr)

    def test_unknown_png_chunk_requires_review_without_echo(self):
        marker = b"synthetic-raw-sentinel"
        data = png(chunk(b"ruST", b"pro" + b"mpt: " + marker))
        result = self.check_files({"Resources/example.png": data})
        self.assertEqual(result.returncode, 1)
        self.assertIn("requires manual review", result.stderr)
        self.assertNotIn(marker.decode(), result.stdout + result.stderr)

    def test_standard_color_and_resolution_chunks_are_supported(self):
        data = png(chunk(b"sRGB", b"\0"), chunk(b"pHYs", struct.pack(">IIB", 2835, 2835, 1)))
        result = self.check_files({"Resources/example.png": data})
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_unknown_malformed_and_deep_metadata_fail_for_review(self):
        deep = box(b"cbor", b"\x80")
        for _ in range(26): deep = box(b"jumb", deep)
        for metadata in [chunk(b"caBX", b"invalid"), chunk(b"caBX", box(b"xxxx", b"")), chunk(b"caBX", deep), chunk(b"eXIf", b"IIbroken"), chunk(b"caBX", b"x" * (1024 * 1024 + 1))]:
            result = self.check_files({"Resources/example.png": png(metadata)})
            self.assertEqual(result.returncode, 1)
            self.assertIn("requires manual review", result.stderr)

    def test_personal_paths_are_flagged_without_echoing(self):
        result = self.check_files({"README.md": PRIVATE_PATH + b"\n"})
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("private-personal-sentinel", result.stdout + result.stderr)

    def test_tests_are_checked_without_a_directory_bypass(self):
        result = self.check_files({"Tests/sample.json": b'{"path":"' + PRIVATE_PATH + b'"}'})
        self.assertEqual(result.returncode, 1, result.stderr)


if __name__ == "__main__":
    unittest.main()
