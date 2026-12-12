#!/usr/bin/env python3
"""Native session lab: one entry point for services, scenarios, captures and evidence."""
import argparse
import json
from pathlib import Path
import signal
import subprocess
import sys
import time
from urllib.request import urlopen
from catalog import DEVICE, checkpoint, states

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
DEVICE_NAME = "OpenCode Session Lab"


def get(port, path):
    with urlopen(f"http://127.0.0.1:{port}{path}", timeout=2) as response:
        return json.load(response)


def service(port):
    try:
        data = get(port, "/lab/state" if port == 4110 else "/api/catalog")
        valid = data.get("lab") == "session-rendering-v1" if port == 4110 else isinstance(data.get("media"), list) and isinstance(data.get("notebook"), dict)
        return {"port": port, "ready": valid, "identity": "session-fixture" if port == 4110 else "session-review", **({"checkpoint": data.get("checkpoint")} if port == 4110 else {"captures": len(data.get("media", []))})}
    except Exception as error:
        return {"port": port, "ready": False, "error": str(error)}


def device(identifier):
    payload = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "--json"]))
    match = next((d for devices in payload["devices"].values() for d in devices if d["udid"] == identifier), None)
    if not match or match["name"] != DEVICE_NAME:
        raise ValueError(f"--device must name the dedicated {DEVICE_NAME} simulator")
    return {"id": identifier, "name": match["name"], "state": match["state"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("status", help="Read service readiness as JSON")
    catalog = commands.add_parser("catalog", help="List reproducible native state IDs")
    catalog.add_argument("--json", action="store_true")
    reproduce = commands.add_parser("reproduce", help="Build and capture one catalog state in Simulator")
    reproduce.add_argument("state", type=checkpoint)
    reproduce.add_argument("--device", default=DEVICE)
    reproduce.add_argument("--appearance", choices=["both", "light", "dark"], default="both")
    web = commands.add_parser("capture-web", help="Capture matched states in the real V2 web app")
    web.add_argument("state", nargs="?", type=checkpoint)
    up = commands.add_parser("up", help="Boot dedicated simulator; keep owned local services running until Ctrl-C")
    up.add_argument("--device", default=DEVICE)
    up.add_argument("--open", action="store_true", help="Open the review gallery in your browser")
    show = commands.add_parser("show", help="Select a synthetic checkpoint and read back state")
    show.add_argument("checkpoint", type=checkpoint)
    capture = commands.add_parser("capture", help="Build and record real native checkpoints; defaults to both appearances")
    capture.add_argument("--device", default=DEVICE)
    capture.add_argument("--appearance", choices=["both", "light", "dark"], default="both")
    args = parser.parse_args()
    if args.command == "catalog":
        if args.json:
            print(json.dumps({"schema": "opencode-ios-catalog-v1", "states": states()}, indent=2))
        else:
            for state in states():
                print(f"{state['id']:28} {state['title']}")
        return 0
    if args.command == "capture-web":
        return subprocess.call(["bun", str(HERE / "capture-web.mjs"), *([args.state] if args.state else [])], cwd=ROOT)
    if args.command == "status":
        status = [service(p) for p in [4110, 4111]]
        print(json.dumps({"services": status}, indent=2))
        return 0 if all(s["ready"] for s in status) else 1
    if args.command == "show":
        return subprocess.call([sys.executable, str(ROOT / "scripts/session-lab.py"), "show", args.checkpoint], cwd=ROOT)
    target = device(args.device)
    print(json.dumps({"target": target, "operation": args.command}), flush=True)
    if args.command in ("capture", "reproduce"):
        if not all(service(port)["ready"] for port in [4110, 4111]):
            raise RuntimeError("Start the lab first: python3 tools/session-review/lab.py up")
        selection = ["--state", args.state] if args.command == "reproduce" else []
        return subprocess.call([sys.executable, str(HERE / "capture.py"), "--device", args.device, "--appearance", args.appearance, *selection], cwd=ROOT)
    if target["state"] != "Booted":
        subprocess.run(["xcrun", "simctl", "boot", args.device], check=True)
    subprocess.run(["xcrun", "simctl", "bootstatus", args.device, "-b"], check=True)
    owned = []
    logs = []
    directory = ROOT / ".lab-output/services"
    directory.mkdir(parents=True, exist_ok=True)
    try:
        for port, command, cwd in [
            (4110, [sys.executable, "scripts/session-lab.py", "serve"], ROOT),
            (4111, ["bun", "run", "dev"], HERE),
        ]:
            if service(port)["ready"]:
                continue
            log = (directory / f"{port}.log").open("a")
            logs.append(log)
            process = subprocess.Popen(command, cwd=cwd, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
            owned.append(process)
            deadline = time.monotonic() + 20
            while not service(port)["ready"]:
                if process.poll() is not None:
                    raise RuntimeError(f"Service {port} failed; inspect {directory / f'{port}.log'}")
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"Service {port} readiness timed out")
                time.sleep(.1)
        print(json.dumps({"ready": True, "gallery": "http://127.0.0.1:4111", "comparison": "http://127.0.0.1:4111/compare", "ownedProcesses": [p.pid for p in owned]}), flush=True)
        if args.open:
            subprocess.run(["open", "http://127.0.0.1:4111"], check=True)
        if not owned:
            return 0
        # Remain the lifetime owner; a failing service terminates this command.
        while all(p.poll() is None for p in owned):
            time.sleep(.25)
        raise RuntimeError("An owned lab service exited; inspect .lab-output/services")
    finally:
        import os
        for process in owned:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()
        for log in logs:
            log.close()


if __name__ == "__main__":
    def stop(_signal, _frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except TimeoutError as error:
        print(str(error), file=sys.stderr); sys.exit(2)
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        print(str(error), file=sys.stderr); sys.exit(1)
