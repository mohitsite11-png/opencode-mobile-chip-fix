"""Sample the exact simulator app around Add, after the driver is ready."""
import pathlib
import selectors
import subprocess
import sys
import time

log, udid, output = sys.argv[1:]
tail = subprocess.Popen(["tail", "-n", "+1", "-F", log], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
selector = selectors.DefaultSelector()
selector.register(tail.stdout, selectors.EVENT_READ)
deadline = time.monotonic() + 90
pending = b""
try:
    while time.monotonic() < deadline:
        if not selector.select(max(0, deadline - time.monotonic())):
            break
        pending += tail.stdout.read1(65536)
        if b"PHOTO_PROFILE_READY" not in pending:
            continue
        container = subprocess.check_output(["xcrun", "simctl", "get_app_container", udid, "ai.opencode.mobilecode", "data"], text=True).strip()
        pid = (pathlib.Path(container) / "tmp/photo-profile.pid").read_text().strip()
        if not pid.isdigit():
            raise ValueError("Invalid photo profile PID")
        subprocess.run(["sample", pid, "4", "1", "-file", output], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
        break
finally:
    selector.close()
    tail.terminate()
    tail.wait()
