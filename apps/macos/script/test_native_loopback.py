#!/usr/bin/env python3
"""Run native fixture tests with a loopback-only WebKit proxy and clean test environment."""

import os
from pathlib import Path
import subprocess
import sys
import time


def main(log_path: Path, command: list[str]) -> int:
    blocked = log_path.with_name(log_path.name + ".blocked").resolve()
    if blocked.exists():
        raise SystemExit("Use a new loopback test log path")
    env = {
        key: os.environ[key]
        for key in ("HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "LC_ALL", "DEVELOPER_DIR")
        if key in os.environ
    }
    proxy_script = Path(__file__).resolve().parents[1] / "Tests/Fixtures/native-test-webkit-proxy.py"
    with log_path.open("xb") as log, subprocess.Popen(
        [sys.executable, str(proxy_script)], stdout=log, stderr=subprocess.STDOUT, env=env
    ) as proxy:
        try:
            for _ in range(100):
                ready = log_path.read_text().splitlines()
                if ready or proxy.poll() is not None:
                    break
                time.sleep(0.05)
            if len(ready) != 1 or not ready[0].isdigit() or proxy.poll() is not None:
                raise SystemExit("WebKit fixture proxy did not start")
            env["FUSION_NATIVE_TEST_WEBKIT_PROXY_PORT"] = ready[0]
            env["FUSION_NATIVE_TEST_NETWORK_VIOLATION"] = str(blocked)
            result = subprocess.run(command, env=env, check=False)
            if proxy.poll() is not None or log_path.read_text().splitlines() != ready or blocked.exists():
                raise SystemExit(f"Native fixture attempted non-loopback WebKit networking. See {log_path} and {blocked}.")
            return result.returncode
        finally:
            if proxy.poll() is None:
                proxy.terminate()


if __name__ == "__main__":
    if len(sys.argv) < 3:
        raise SystemExit("Usage: test_native_loopback.py PROXY_LOG COMMAND [ARG ...]")
    raise SystemExit(main(Path(sys.argv[1]), sys.argv[2:]))
