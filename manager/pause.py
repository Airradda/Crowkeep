"""Supervise a bounded Linux Grayjay pause during a subscription export."""
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import time


def targets():
    apps = subprocess.check_output(
        ["flatpak", "ps", "--columns=application,child-pid"], text=True
    )
    roots = {int(line.split()[1]) for line in apps.splitlines()
             if line.split()[:1] == ["app.grayjay.Grayjay"]}
    if any(pid <= 1 for pid in roots):
        raise RuntimeError("Invalid Flatpak PID")
    children = {}
    for path in Path("/proc").glob("[0-9]*/status"):
        try:
            if path.stat().st_uid != os.getuid():
                continue
            fields = dict(line.split(":", 1) for line in path.read_text(errors="replace").splitlines() if ":" in line)
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
        pid = int(path.parent.name)
        if fields["Name"].strip().lower() == "grayjay":
            roots.add(pid)
        children.setdefault(int(fields["PPid"]), []).append(pid)
    pending = list(roots)
    while pending:
        for child in children.get(pending.pop(), []):
            if child not in roots:
                roots.add(child)
                pending.append(child)
    if os.getpid() in roots:
        raise RuntimeError("Cannot pause the exporter itself")
    return roots


def stopped(pid):
    status = Path(f"/proc/{pid}/status").read_text(errors="replace")
    return status.split("\nState:", 1)[1].split()[0] in ("T", "t")


def resume(handles):
    for fd in reversed(handles):
        try:
            signal.pidfd_send_signal(fd, signal.SIGCONT)
        except ProcessLookupError:
            pass


def run(command):
    pids = targets()
    if not pids:
        return subprocess.call(command)
    handles = {pid: os.pidfd_open(pid) for pid in pids if not stopped(pid)}
    if targets() != pids:
        raise RuntimeError("Grayjay processes changed, retry the export")
    # A detached child inherits the exact process handles. EOF means the
    # supervisor died before disarming the watchdog, including on SIGKILL.
    reader, writer = os.pipe()
    watchdog = os.fork()
    if watchdog == 0:
        os.close(writer)
        os.setsid()
        if not select.select([reader], [], [], 35)[0] or not os.read(reader, 1):
            resume(list(handles.values()))
        os._exit(0)
    os.close(reader)
    try:
        for fd in handles.values():
            signal.pidfd_send_signal(fd, signal.SIGSTOP)
        deadline = time.monotonic() + 2
        while not all(stopped(pid) for pid in pids):
            if time.monotonic() >= deadline:
                raise RuntimeError("Grayjay did not pause in time")
            time.sleep(0.02)
        if targets() != pids:
            raise RuntimeError("Grayjay processes changed, retry the export")
        return subprocess.call(command, timeout=30)
    finally:
        resume(list(handles.values()))
        os.write(writer, b"1")
        os.close(writer)
        os.waitpid(watchdog, 0)


if __name__ == "__main__":
    try:
        sys.exit(run(sys.argv[1:]))
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"Paused export failed: {error}")
