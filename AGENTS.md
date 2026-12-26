# Repository publication boundary

Only application code, required resources, build/release scripts, tests, CI,
licenses, stable usage/maintenance documentation and reviewed marketing assets
belong in this repository. The exact admitted paths are registered in
`.github/public-content-paths.txt`. A new path requires a clear project purpose;
do not populate the registry automatically from untracked files.

Keep task plans, execution diaries, handoffs, raw prompts, sessions and tool I/O
outside the repository, even when they contain no sensitive information. Do not
export or archive conversations automatically. When needed, create only minimal
sanitized working material in an external temporary directory. Do not use an
ignored directory inside the repository as the default workspace for these records.
Use `scripts/private_work.py` to allocate an external working directory. Build
caches remain rebuildable outputs; reports and raw execution evidence are not
publication inputs. Never add existing local working directories to the path
registry automatically.

Follow CONTRIBUTING.md. Reuse the public-content checker for staged files,
outgoing commits and final PR/Release/API payloads. Direct API/MCP writes require
checking the exact final text/files immediately before sending; changing the
payload invalidates that check. Hooks cannot intercept those writes. Never bypass
checks with `--no-verify` or broad test/directory exceptions. Use synthetic fixtures.
Use `scripts/publish-public-text.py` for supported PR/comment writes and the
release publisher for release attachments. Their default checks do not authorize
an external write. Direct connector writes still require checking the exact final
payload. CI runs after transmission and cannot replace either local gate.

Review changed public text for original instructions, iterative attempts,
authorization/handoff narratives and unnecessary tool-specific context. Inspect
new images visually as well as checking metadata. Unsupported image metadata must
be resolved in the checker or replaced with a reviewed asset; do not add a broad
bypass. Changes to publication rules, path lists and upload workflows require the
same review as their payloads.

Preserve reviewed promotional images, their normal provenance, licenses and code
attribution. Product prompt templates are allowed when needed by the application;
raw development/generation records are not. Do not edit existing bot comments as
part of repository hygiene.
