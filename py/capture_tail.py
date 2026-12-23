#!/usr/bin/env python3
"""Give the Tern surface time to flush and return a bounded scrollback tail."""

import subprocess
import sys
import time

MAX_BYTES = 200 * 1024


def main() -> int:
    time.sleep(0.2)
    try:
        result = subprocess.run(["tern", "capture", *sys.argv[1:]], capture_output=True, timeout=2)
    except (OSError, subprocess.TimeoutExpired):
        return 1
    if result.returncode == 0:
        tail = result.stdout[-MAX_BYTES:].decode("utf-8", errors="ignore")
        sys.stdout.buffer.write(tail.encode("utf-8"))
    return result.returncode


if __name__ == "__main__":
    sys.exit(main())
