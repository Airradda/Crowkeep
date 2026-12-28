"""Exercise the installed pause helper with a disposable Flatpak stand-in."""
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time

import pause


def wait_state(pid, expected):
    for _ in range(250):
        if pause.stopped(pid) == expected:
            return
        time.sleep(0.02)
    raise AssertionError("Unexpected pause state")


with tempfile.TemporaryDirectory() as tmp, subprocess.Popen(["sleep", "60"]) as app:
    try:
        root = Path(tmp)
        (root / "subscriptions").mkdir()
        fake = root / "flatpak"
        fake.write_text(f"#!/bin/sh\necho app.grayjay.Grayjay {app.pid}\n")
        fake.chmod(0o700)
        os.environ.update(GRAYJAY_DATA_DIR=tmp, PATH=tmp + ":" + os.environ["PATH"])
        export = [os.environ["GRAYJAY_MGR"], "subscriptions", "export", "--pause", str(root / "out.json")]
        subprocess.run(export, check=True)
        wait_state(app.pid, False)
        assert subprocess.call(export) != 0
        wait_state(app.pid, False)
        # Only the disposable process is eligible for the interruption test.
        pause.targets = lambda: {app.pid}
        pid = os.fork()
        if pid == 0:
            pause.run(["sleep", "2"])
            os._exit(0)
        wait_state(app.pid, True)
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
        wait_state(app.pid, False)
        app.send_signal(signal.SIGSTOP)
        wait_state(app.pid, True)
        assert pause.run(["true"]) == 0
        assert pause.stopped(app.pid)
    finally:
        app.kill()
