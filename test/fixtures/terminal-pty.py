"""Drive a disposable interactive shell through a real PTY without touching user dotfiles."""
import os
import pty
import select
import signal
import sys
import time
import errno

child, terminal = pty.fork()
if child == 0:
    os.execv(sys.argv[1], sys.argv[1:])

def read_until(text):
    marker = text.encode()
    output = bytearray()
    deadline = time.monotonic() + 5
    while marker not in output:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([terminal], [], [], remaining)[0]:
            sys.stdout.buffer.write(output)
            raise RuntimeError("Timed out while waiting for " + text)
        chunk = os.read(terminal, 8192)
        if not chunk:
            raise RuntimeError("Terminal closed before " + text)
        output.extend(chunk)
    sys.stdout.buffer.write(output)

reaped = False
try:
    read_until("ryssh-fixture$ ")
    os.write(terminal, b"printf 'loaded-%s\\n' \"$FIXTURE_PROFILE\"\n")
    read_until("ryssh-fixture$ ")
    if "RYSSH_FIXTURE_DIR" in os.environ:
        os.write(terminal, b'cd "$RYSSH_FIXTURE_DIR"\n')
        read_until("ryssh-fixture$ ")
    if "RYSSH_FIXTURE_EVIDENCE" in os.environ:
        for _ in range(2):
            os.write(terminal, b"printf 'fixture-%s\\n' issue >&2; (exit 7)\n")
            read_until("ryssh-fixture$ ")
        os.write(terminal, b" echo private-fixture\n")
        read_until("ryssh-fixture$ ")
    os.write(terminal, "服务器状态\n".encode())
    read_until("ryssh-fixture$ ")
    os.write(terminal, "帮我看看磁盘还有多少\n".encode())
    read_until("ryssh-fixture$ ")
    os.write(terminal, b"exit 0\n")
    deadline = time.monotonic() + 5
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([terminal], [], [], remaining)[0]:
            raise RuntimeError("Timed out waiting for shell exit")
        try:
            tail = os.read(terminal, 8192)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            break
        if not tail:
            break
        sys.stdout.buffer.write(tail)
    _, status = os.waitpid(child, 0)
    reaped = True
    if os.waitstatus_to_exitcode(status) != 0:
        raise RuntimeError("Shell exited unsuccessfully")
finally:
    os.close(terminal)
    if not reaped:
        try:
            os.kill(child, signal.SIGKILL)
        except ProcessLookupError:
            pass
        os.waitpid(child, 0)
