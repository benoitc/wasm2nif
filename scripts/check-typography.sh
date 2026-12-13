#!/usr/bin/env bash
# Copyright (c) 2026 Benoit Chesneau.
# SPDX-License-Identifier: Apache-2.0
#
# Check tracked source and documentation files for typography and copyright rules:
# - No Unicode em-dash (U+2014), en-dash (U+2013), or smart quotes.
# - No trailing spaces or tabs.
# - Every source, header, test, bench, script, Makefile, config, and workflow
#   file carries the copyright and SPDX license header.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

python3 - "$ROOT" <<'PY'
import pathlib, subprocess, sys

root = pathlib.Path(sys.argv[1])
forbidden = {
    "\u2014": "U+2014 (em-dash)",
    "\u2013": "U+2013 (en-dash)",
    "\u2018": "U+2018 (left single smart quote)",
    "\u2019": "U+2019 (right single smart quote)",
    "\u201c": "U+201C (left double smart quote)",
    "\u201d": "U+201D (right double smart quote)",
}

def needs_copyright(rel: pathlib.Path) -> bool:
    name = rel.name
    if name in {"Makefile", "rebar.config"}:
        return True
    if name.endswith(".app.src"):
        return True
    if rel.suffix in {".erl", ".hrl", ".h", ".c", ".sh", ".yml", ".yaml"}:
        return True
    return False

res = subprocess.run(
    ["git", "-C", str(root), "ls-files", "--cached", "--others",
     "--exclude-standard"],
    capture_output=True, text=True, check=True,
)
paths = [root / line for line in res.stdout.splitlines() if line]

errors = []
for p in sorted(paths):
    if not p.is_file():
        continue
    try:
        text = p.read_text("utf-8")
    except UnicodeDecodeError:
        continue
    rel = p.relative_to(root)
    lines = text.splitlines()
    for lineno, line in enumerate(lines, 1):
        if line.endswith(" ") or line.endswith("\t"):
            errors.append(f"{rel}:{lineno}: trailing whitespace")
        for ch, label in forbidden.items():
            if ch in line:
                errors.append(f"{rel}:{lineno}: forbidden {label}")
    if needs_copyright(rel):
        head = "\n".join(lines[:6])
        if "Copyright (c) 2026 Benoit Chesneau." not in head:
            errors.append(f"{rel}: missing 'Copyright (c) 2026 Benoit Chesneau.' header")
        if "SPDX-License-Identifier: Apache-2.0" not in head:
            errors.append(f"{rel}: missing 'SPDX-License-Identifier: Apache-2.0' header")

if errors:
    for e in errors:
        print(e, file=sys.stderr)
    sys.exit(1)

print(f"Typography and copyright check passed ({len(paths)} files).")
PY
