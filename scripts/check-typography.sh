#!/usr/bin/env bash
# Check tracked source and documentation files for typography rules:
# - No Unicode em-dash (U+2014), en-dash (U+2013), or smart quotes.
# - No trailing spaces or tabs.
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
    for lineno, line in enumerate(text.splitlines(), 1):
        if line.endswith(" ") or line.endswith("\t"):
            errors.append(f"{rel}:{lineno}: trailing whitespace")
        for ch, label in forbidden.items():
            if ch in line:
                errors.append(f"{rel}:{lineno}: forbidden {label}")

if errors:
    for e in errors:
        print(e, file=sys.stderr)
    sys.exit(1)

print(f"Typography check passed ({len(paths)} files).")
PY
