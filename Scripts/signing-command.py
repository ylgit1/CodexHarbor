#!/usr/bin/env python3
"""Bound one signing stage; never log passwords or change keychain policy."""
import os
import signal
import subprocess
import sys


def main():
    if len(sys.argv) < 4:
        return 2
    try:
        timeout = int(sys.argv[1])
    except ValueError:
        return 2
    if not 1 <= timeout <= 600:
        return 2
    stage, argv = sys.argv[2], sys.argv[3:]
    print(f"==> {stage}（最多 {timeout} 秒）", flush=True)
    try:
        # The child inherits the local GUI session but not an interactive stdin.
        # Use its own process group to retire only this signing operation.
        process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, start_new_session=True)
    except OSError as error:
        print(f"{stage}：无法启动签名工具（{error.strerror}）", file=sys.stderr, flush=True)
        return 6
    def interrupted(_signum, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupted)
    try:
        result = process.wait(timeout=timeout)
    except (subprocess.TimeoutExpired, KeyboardInterrupt):
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
        # The driver may have exited before its compiler or signing child.
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        print(f"{stage}：超时或取消。请确认 Mac 已解锁，并处理钥匙串授权弹窗；不会自动换签。", file=sys.stderr, flush=True)
        return 124
    if result:
        print(f"{stage}：失败（退出码 {result}）。请检查原签名证书、钥匙串锁定及私钥授权；不会自动换签。", file=sys.stderr, flush=True)
        return 6
    return 0


if __name__ == "__main__":
    sys.exit(main())
