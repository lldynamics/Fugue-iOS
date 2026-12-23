"""Optional local simulator input for managed XCTest runs. No server or device lifecycle changes."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


ACTIVITY = re.compile(r"\s*t =\s*[\d.]+s\s+Fugue simulator (touch|keys|pinyin) ([A-F0-9-]{36})\s*")


def candidate_steps(*words):
    # The first suggestion for "shouji" may be 手机. Select the exact candidate by ID.
    return [step for keys, text in words for step in (f"type {keys}", f"tap --id {text}")]


PINYIN_STEPS = {
    ("commandPalette.search", "检视器"): candidate_steps(("jianshi", "检视"), ("qi", "器")),
    ("commandPalette.search", "林舟"): candidate_steps(("lin", "林"), ("zhou", "舟")),
    ("commandPalette.search", "WebDAV"): candidate_steps(("WebDAV", "WebDAV")),
    ("friendMemory.newEntryInput", "每周日清晨在"): candidate_steps(("meizhouri", "每周日"), ("qingchen", "清晨"), ("zai", "在")),
    ("friendMemory.newEntryInput", "东山步道观鸟"): candidate_steps(("dongshan", "东山"), ("budao", "步道"), ("guanniao", "观鸟")),
    ("friendMemory.summaryInput", "常交流田野"): candidate_steps(("chang", "常"), ("jiaoliu", "交流"), ("tianye", "田野")),
    ("friendMemory.summaryInput", "观察手记"): candidate_steps(("guancha", "观察"), ("shouji", "手记")),
    # Pinyin also composes Latin words. After a confirmed word the space bar is labeled 选定.
    ("reading.noteText", "A"): ["tap --id shift", "tap --label A", "tap --id A"],
    ("reading.noteText", " walking"): candidate_steps(("walking", "walking")),
    ("reading.noteText", " route"): candidate_steps(("route", "route")),
}


def note_screen(screen, prefix):
    def elements(nodes):
        if not isinstance(nodes, list) or not all(isinstance(node, dict) for node in nodes):
            raise ValueError("Invalid keyboard hierarchy")
        for node in nodes:
            yield node
            yield from elements(node.get("children") or [])

    roots = [screen] if isinstance(screen, dict) else screen
    nodes = list(elements(roots))
    if not nodes or [n.get("AXValue") for n in nodes if n.get("AXUniqueId") == "reading.noteText"] != [prefix]:
        raise ValueError("Expected the current reading note")
    if len(roots) != 1 or not isinstance(nodes[0].get("frame"), dict):
        raise ValueError("Expected a single keyboard window")
    return nodes


def note_space_tap(screen, prefix):
    # iPad mini can expose the same physical space bar twice. A label-only tap is ambiguous.
    nodes = note_screen(screen, prefix)
    bounds = nodes[0]["frame"]
    width, height = bounds.get("width", 0), bounds.get("height", 0)
    if not all(type(v) in (int, float) and 0 < v <= 4096 for v in (width, height)):
        raise ValueError("Invalid keyboard window")
    frames = set()
    for node in nodes:
        if node.get("AXLabel") != "选定" or node.get("type") not in ("Button", "AXButton"):
            continue
        frame = node.get("frame")
        if not isinstance(frame, dict):
            raise ValueError("Missing space bar frame")
        rect = tuple(frame.get(key) for key in ("x", "y", "width", "height"))
        if not node.get("enabled") or not all(type(v) in (int, float) and 0 < v <= 4096 for v in rect):
            raise ValueError("Invalid space bar")
        frames.add(rect)
    if len(frames) != 1:
        raise ValueError("Expected one visible space bar")
    x, y, w, h = frames.pop()
    if not (x + w <= width and height * 0.75 < y < y + h <= height and w > 2 * h):
        raise ValueError("Expected a wide key at the bottom of the keyboard")
    return ["touch", "-x", str(x + w / 2), "-y", str(y + h / 2), "--down", "--up", "--delay", "0.11"]


def read_input(request, action):
    if request.resolve(strict=True) != request or not request.is_file() or request.stat().st_size > 256:
        raise ValueError("Invalid simulator input file")
    if abs(time.time() - request.stat().st_mtime) > 6:
        raise ValueError("Expired simulator input")
    values = json.loads(request.read_text())
    if action == "pinyin":
        if (os.environ.get("FUGUE_SIMULATOR_PINYIN") != "1" or not isinstance(values, list)
                or len(values) != 2 or not all(isinstance(item, str) for item in values)):
            raise ValueError("Expected an opted-in keyboard fixture")
        if tuple(values) not in PINYIN_STEPS:
            raise ValueError("Unexpected editor or text")
        return tuple(values)
    if action == "keys":
        # Only this synthetic settings query may be typed. Never send shortcuts or a return key.
        if values != "WebDAV":
            raise ValueError("Unexpected command palette input")
        return ["type", values]
    if action != "touch" or not isinstance(values, list) or len(values) != 5 or not all(
        type(value) in (int, float) and 0 < value <= 4096 for value in values
    ):
        raise ValueError("Invalid simulator touch values")
    x, y, width, height, duration = values
    if not (x < width and y < height and duration in (1, 0.11)):
        raise ValueError("Invalid simulator point or duration")
    return ["touch", "-x", str(x), "-y", str(y), "--down", "--up", "--delay", str(duration)]


def check_session():
    fd = int(os.environ["CODEX_SIM_SESSION_FD"])
    subprocess.run(
        [Path.home() / ".codex/bin/simulator-session.py", "--check-held", os.environ["CODEX_SIM_POOL"]],
        pass_fds=(fd,), check=True, timeout=5,
    )


def deliver(tool, udid, runner, action, token):
    # Finish before the XCTest activity expires. A failed action must never be retried.
    deadline = time.monotonic() + 18
    check_session()
    data = subprocess.check_output(
        ["xcrun", "simctl", "get_app_container", udid, runner, "data"], text=True, timeout=5
    ).strip()
    container = Path(data).resolve(strict=True)
    if udid not in container.parts:
        raise ValueError("UI test runner is on a different simulator")
    request = container / "tmp" / ("fugue-" + token)

    def remaining(limit):
        seconds = deadline - time.monotonic()
        if seconds <= 0 or not request.is_file():
            raise ValueError("Expired simulator activity")
        return min(limit, seconds)

    def describe_ui():
        return json.loads(subprocess.check_output([tool, "describe-ui", "--udid", udid], timeout=remaining(6)))

    def send(args):
        subprocess.run([tool, *args, "--udid", udid], check=True, timeout=remaining(10), stdout=subprocess.DEVNULL)

    args = read_input(request, action)
    if action == "pinyin":
        field, phrase = args
        if field == "reading.noteText" and phrase.startswith(" "):
            # Sending a letter before the space has landed can confirm a Chinese candidate.
            prefix = {" walking": "A", " route": "A walking"}[phrase]
            send(note_space_tap(describe_ui(), prefix))
            note_screen(describe_ui(), prefix + " ")
        steps = ["batch", "--ax-cache", "perStep", "--tap-style", "physical", "--wait-timeout", "2"]
        for command in PINYIN_STEPS[args]:
            steps.extend(["--step", command])
        send(steps)
    else:
        send(args)
    with tempfile.TemporaryDirectory(dir=request.parent) as temporary:
        ack = Path(temporary) / "ack"
        ack.write_text("ok")
        ack.replace(request.with_suffix(".done"))


def main(args):
    tool = Path(os.environ["FUGUE_SIMULATOR_AXE"])
    if not tool.is_absolute() or not tool.is_file() or not os.access(tool, os.X_OK):
        raise ValueError("FUGUE_SIMULATOR_AXE must point to an executable using its absolute path")
    check_session()
    udid = os.environ["CODEX_SIM_MANAGED_UDID"]
    bundle = os.environ.get("REGRESSION_BUNDLE_ID", "com.iosbox.app.regression")

    def has_option(name, value):
        return args.count(name) == 1 and (name, value) in zip(args, args[1:])

    if (not args or args[0] != "test-without-building"
            or not has_option("-destination", f"platform=iOS Simulator,id={udid}")
            or not has_option("-parallel-testing-enabled", "NO")
            or f"IOSBOX_BUNDLE_ID={bundle}" not in args):
        raise ValueError("Expected the managed single-device test command")
    environment = dict(os.environ, TEST_RUNNER_FUGUE_SIMULATOR_TOUCH="1",
                       TEST_RUNNER_FUGUE_SIMULATOR_PINYIN=os.environ.get("FUGUE_SIMULATOR_PINYIN", "0"))
    seen = {}
    failed = False
    with subprocess.Popen(
        ["xcodebuild", *args], env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, errors="replace",
    ) as process:
        for line in process.stdout:
            print(line, end="", flush=True)
            match = ACTIVITY.fullmatch(line)
            if match and match[2] not in seen:
                action, token = match.groups()
                seen[token] = action
                try:
                    deliver(tool, udid, bundle + ".uitests.xctrunner", action, token)
                except (OSError, ValueError, subprocess.SubprocessError) as error:
                    failed = True
                    print(f"Simulator input failed: {error}", file=sys.stderr)
        result = process.wait()
    keys = sum(action in ("keys", "pinyin") for action in seen.values())
    print(f"Managed simulator touches: {len(seen) - keys} requested")
    print(f"Managed simulator keyboard inputs: {keys} requested")
    return result or int(failed)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (KeyError, ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f"Cannot run managed simulator touches: {error}")
