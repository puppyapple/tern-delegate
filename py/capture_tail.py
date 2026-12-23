#!/usr/bin/env python3
"""Return a raw scrollback tail or a cleaned, smaller inline snapshot."""

import re
import subprocess
import sys
import time

MAX_BYTES = 200 * 1024
SNAPSHOT_BYTES = 16 * 1024

ANSI = re.compile(
    r"(?:\x1b[\]PX^_]|[\x90\x98\x9d-\x9f]).*?(?:\x07|\x1b\\|\x9c|\Z)"
    r"|(?:\x1b\[|\x9b)[0-?]*[ -/]*[@-~]?"
    r"|\x1b[ -/]*[0-~]",
    re.DOTALL,
)
SECRET = re.compile(
    r"(?:^\s*|\b(?:export|env)\s+)[A-Z_][A-Z0-9_]*="
    r"|(?<!\S)(?-i:[A-Z_][A-Z0-9_]+)="
    r"|(?:password|passwd|secret|token|(?:api|access|secret|private)[-_ ]?key|authorization|cookie)"
    r"""["']?\s*[:=]"""
    r"|(?:\bbearer|--password|--token|--api-key)\s+"
    r"|\b(?:sk-|gh[pousr]_|github_pat_|xox[baprs]-)[\w-]{8,}"
    r"|://[^\s/:@]+:[^\s/@]+@",
    re.IGNORECASE,
)


def snapshot_tail(raw: bytes) -> bytes:
    text = ANSI.sub("", raw.decode("utf-8", errors="ignore"))
    text = re.sub(
        r"-----BEGIN [^-]*PRIVATE KEY-----.*?(?:-----END [^-]*PRIVATE KEY-----|\Z)",
        "[redacted]",
        text,
        flags=re.DOTALL,
    )
    lines = []
    for line in text.splitlines():
        line = "".join(c for c in line.expandtabs() if c.isprintable()).rstrip()
        if SECRET.search(line):
            line = "[redacted]"
        if line or (lines and lines[-1]):
            lines.append(line)
    text = "\n".join(lines).rstrip().replace("<", "&lt;").replace(">", "&gt;")
    tail = text.encode("utf-8")[-SNAPSHOT_BYTES:]
    return tail.decode("utf-8", errors="ignore").encode("utf-8")


def write_snapshot(raw: bytes) -> int:
    tail = snapshot_tail(raw)
    if not tail.strip():
        return 1
    sys.stdout.buffer.write(tail)
    return 0


def main() -> int:
    args = sys.argv[1:]
    if args == ["--snapshot-stdin"]:
        data = sys.stdin.buffer.read(MAX_BYTES + 1)
        return write_snapshot(data) if len(data) <= MAX_BYTES else 1
    snapshot = args[:1] == ["--snapshot"]
    if snapshot:
        args = args[1:]
        if (
            len(args) != 5
            or args[1] != "--window"
            or args[3:] != ["--scrollback", "--surfaces"]
            or not args[0].isdecimal()
            or args[2].startswith("-")
        ):
            return 1
    else:
        time.sleep(0.2)
    try:
        result = subprocess.run(["tern", "capture", *args], capture_output=True, timeout=2)
    except (OSError, subprocess.TimeoutExpired):
        return 1
    if result.returncode:
        return result.returncode
    if snapshot:
        return write_snapshot(result.stdout)
    tail = result.stdout[-MAX_BYTES:].decode("utf-8", errors="ignore").encode("utf-8")
    sys.stdout.buffer.write(tail)
    return 0


if __name__ == "__main__":
    sys.exit(main())
