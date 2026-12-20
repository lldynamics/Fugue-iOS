"""Resolve one iOS simulator per family, respecting the shared foreground session."""
import json
import os
import re
import subprocess
import sys


def destination(family, requested, inventory, assigned=None):
    if not assigned or (requested and requested != "platform=iOS Simulator,id=" + assigned):
        raise ValueError(f"{family} destination does not match the shared simulator session.")
    candidates = []
    for runtime, items in inventory["devices"].items():
        version = re.search(r"\.iOS-(\d+(?:-\d+)*)$", runtime)
        if not version:
            continue
        if int(version.group(1).split("-")[0]) < 18:
            continue
        for item in items:
            model = item["deviceTypeIdentifier"].split(".")[-1]
            if not model.startswith(family + "-") or not item.get("isAvailable"):
                continue
            if item["udid"] == assigned:
                candidates.append((model, runtime, item["state"]))
    if len(candidates) != 1:
        raise ValueError(f"No unique available {family} simulator running iOS 18 or later.")
    model, runtime, state = candidates[0]
    target = "platform=iOS Simulator,id=" + assigned
    print(f"{model} {runtime} {target} initial state: {state}", file=sys.stderr)
    if state != "Shutdown":
        raise ValueError("Shared device is already active. Verify ownership before running tests.")
    return target


def portable_destination(family, requested, inventory):
    """Resolve a simulator destination when no shared simulator session tool is installed."""
    if requested:
        return requested
    candidates = []
    for runtime, items in inventory["devices"].items():
        version = re.search(r"\.iOS-(\d+(?:-\d+)*)$", runtime)
        if not version:
            continue
        parts = tuple(int(p) for p in version.group(1).split("-"))
        if parts[0] < 18:
            continue
        for item in items:
            model = item["deviceTypeIdentifier"].split(".")[-1]
            if not model.startswith(family + "-") or not item.get("isAvailable"):
                continue
            booted_rank = 1 if item.get("state") == "Booted" else 0
            candidates.append((parts, booted_rank, model, item["udid"], runtime, item.get("state", "Unknown")))
    if not candidates:
        raise ValueError(f"No available {family} simulator running iOS 18 or later.")
    candidates.sort(key=lambda row: (row[0], row[1], row[2], row[3]), reverse=True)
    _, _, model, udid, runtime, state = candidates[0]
    target = "platform=iOS Simulator,id=" + udid
    print(f"[portable] {model} {runtime} {target} state: {state}", file=sys.stderr)
    return target


def main():
    args = sys.argv[1:]
    portable = False
    if args and args[0] == "--portable":
        portable = True
        args = args[1:]
    family, requested = args
    inventory = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"]))
    if portable:
        try:
            print(portable_destination(family, requested, inventory))
        except ValueError as error:
            sys.exit(str(error))
        return
    pool = os.path.expanduser("~/.codex/bin/simulator-session.py")
    try:
        fd = int(os.environ["CODEX_SIM_SESSION_FD"])
        subprocess.run([pool, "--check-held", "primary"], pass_fds=(fd,), check=True)
        assigned = os.environ["CODEX_SIM_" + family.upper() + "_UDID"]
    except (KeyError, ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"Valid shared simulator session required: {error}")
    try:
        print(destination(family, requested, inventory, assigned))
    except ValueError as error:
        sys.exit(str(error))


if __name__ == "__main__":
    main()
