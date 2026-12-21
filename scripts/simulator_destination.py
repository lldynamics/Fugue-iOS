"""Resolve one iOS simulator per family, respecting the shared foreground session."""
import json
import os
import re
import subprocess
import sys
import time


def springboard_start(pid):
    # Simulator processes run on the Mac. Scope the log to this process
    # lifetime, even for a second test several minutes into a held session.
    started = subprocess.check_output(
        ["ps", "-p", pid, "-o", "lstart="], env=dict(os.environ, LC_ALL="C"), text=True, timeout=5
    )
    return time.strftime("%Y-%m-%d %H:%M:%S", time.strptime(started.strip(), "%a %b %d %H:%M:%S %Y"))


def wait_for_duo(udid, timeout=60):
    """Verify the current SpringBoard and migration results before handing Duo to XCTest."""
    deadline = time.monotonic() + timeout

    def simctl(*args):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ValueError("Timed out waiting for Duo migration and SpringBoard.")
        return subprocess.check_output(["xcrun", "simctl", *args], timeout=remaining, text=True)

    # On Duo, bootstatus can exit zero with Status=3 before SpringBoard has
    # checked in. A second invocation can just report "already booted".
    milestone = "FBSServiceMilestoneDataMigrationCompleted"
    while True:
        service = simctl("spawn", udid, "launchctl", "print", "user/foreground/com.apple.SpringBoard")
        pid = re.search(r"^\s*pid = (\d+)$", service, re.MULTILINE)
        if pid:
            events = simctl("spawn", udid, "log", "show", "--start", springboard_start(pid.group(1)), "--style", "compact",
                            "--process", pid.group(1), "--predicate", f'eventMessage CONTAINS "{milestone}"')
            if milestone in events:
                break
        time.sleep(1)

    details = simctl("bootstatus", udid, "-d")
    plugins = [line.strip() for line in details.splitlines() if "status:" in line]
    if not plugins:
        raise ValueError("No Duo migration plugin results available.")
    for plugin in plugins:
        if not plugin.endswith("status: success"):
            raise ValueError(f"Duo migration did not succeed: {plugin}")
    print(f"Duo SpringBoard ready, {len(plugins)} migration plugins succeeded.", file=sys.stderr)


def destination(family, requested, inventory, assigned=None, *, pool=None):
    if not assigned or (requested and requested != "platform=iOS Simulator,id=" + assigned):
        raise ValueError(f"{family} destination does not match the shared simulator session.")
    # The shared tool pins the exact runtime and UDID. Only its Duo lane
    # uses an iOS runtime with a hardware suffix.
    duo = pool == "duo"
    pattern = r"com\.apple\.CoreSimulator\.SimRuntime\.iOS-(\d+(?:-\d+)*)"
    if duo:
        pattern += r"-iPhone\d+-\d+"
    candidates = []
    for runtime, items in inventory["devices"].items():
        version = re.fullmatch(pattern, runtime)
        if not version:
            continue
        if int(version.group(1).split("-")[0]) < 18:
            continue
        for item in items:
            if (item["deviceTypeIdentifier"] == "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo") != duo:
                continue
            model = item["deviceTypeIdentifier"].split(".")[-1]
            if not model.startswith(family + "-") or not item.get("isAvailable"):
                continue
            if item["udid"] == assigned:
                candidates.append((model, runtime, item["state"]))
    if len(candidates) != 1:
        raise ValueError(f"No unique available {family} simulator running iOS 18 or later.")
    model, runtime, state = candidates[0]
    target = "platform=iOS Simulator,id=" + assigned
    print(f"{model} {runtime} {target} managed state: {state}", file=sys.stderr)
    if state != "Booted":
        raise ValueError("Managed device is not ready.")
    return target


def assignment(family, environment):
    managed = environment["CODEX_SIM_MANAGED_UDID"]
    if family not in ("iPhone", "iPad") or not managed or managed != environment["CODEX_SIM_" + family.upper() + "_UDID"]:
        raise ValueError("Managed device and family assignment must match.")
    return managed


def main():
    family, requested = sys.argv[1:]
    pool = os.path.expanduser("~/.codex/bin/simulator-session.py")
    try:
        fd = int(os.environ["CODEX_SIM_SESSION_FD"])
        subprocess.run([pool, "--check-held", os.environ["CODEX_SIM_POOL"]], pass_fds=(fd,), check=True)
        assigned = assignment(family, os.environ)
        inventory = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"]))
        target = destination(family, requested, inventory, assigned, pool=os.environ["CODEX_SIM_POOL"])
        if os.environ["CODEX_SIM_POOL"] == "duo":
            wait_for_duo(assigned)
        print(target)
    except (KeyError, ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f"Valid shared simulator session required: {error}")


if __name__ == "__main__":
    main()
