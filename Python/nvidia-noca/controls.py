#!/home/jman/miniconda3/envs/nvidia-noca/bin/python -I
"""Interactive controls for a local NOCA installation."""

import json
import os
from pathlib import Path
import re
import select
import shutil
import socket
import subprocess
import sys
import textwrap
import time
from uuid import uuid4

ROOT = Path(__file__).resolve().parent
NOCA = ROOT / "bin/noca"
ACTIVE = {"running", "starting", "awaiting_feedback", "interrupted", "paused"}
FINISHED = {"completed", "failed", "stopped"}
ORDINARY = {"computer_action", "terminal", "browser", "accessibility", "computer"}
INTERACTIVE = sys.stdin.isatty() and sys.stdout.isatty()
COLOR = sys.stdout.isatty() and "NO_COLOR" not in os.environ and os.getenv("TERM") != "dumb"
VIEWER = "noca-desktop.service"
PORT = 46861


class ControlError(Exception):
    pass


def safe(value):
    return "".join(c if c.isprintable() or c == "\n" else repr(c)[1:-1] for c in str(value))


def ink(text, color=96):
    text = safe(text)
    return f"\033[1;{color}m{text}\033[0m" if COLOR else text


def width():
    return min(124, max(36, shutil.get_terminal_size().columns - 2))


def title(text, color=96):
    print("  " + ink(text, color), flush=True)


def heading(label):
    line = "-" * max(1, width() - len(label) - 5)
    print(f"\n  {ink(label.upper(), 96)}   {ink(line, 34)}")


def paragraph(value, indent=2):
    pad = " " * indent
    for part in safe(value).splitlines():
        print(textwrap.fill(part, width=width(), initial_indent=pad, subsequent_indent=pad))


def badge(state):
    text = {"awaiting_feedback": "Needs input"}.get(state, state.replace("_", " ").capitalize())
    if state in {"running", "connected", "ready", "completed"}:
        return ink(text, 92)
    if state in {"starting", "paused", "awaiting_feedback"}:
        return ink(text, 93)
    if state in {"failed", "interrupted", "error"}:
        return ink(text, 91)
    return ink(text, 37)


def shortcuts(*options):
    used = 0
    for item in options:
        key, label = item.split(" ", 1)
        if used and used + 3 + len(item) > width() - 2:
            print()
            used = 0
        color = 91 if key in {"[O]", "[S]", "[D]"} else 93 if key == "[B]" else 96
        print(("   " if used else "  ") + ink(key, color) + " " + safe(label), end="")
        used += len(item) + 3
    print()


def ask(prompt):
    if prompt.startswith("["):
        shortcuts(*prompt.removesuffix(" > ").split("   "))
        prompt = "Choose > "
    print("  " + ink(prompt, 93), end="", flush=True)
    return input().strip()


def run(*argv, timeout=90):
    result = subprocess.run(
        argv,
        capture_output=True,
        text=True,
        errors="replace",
        stdin=subprocess.DEVNULL,
        timeout=timeout,
    )
    if result.returncode:
        raise ControlError(
            (result.stderr or result.stdout).strip() or f"{argv[0]} exited {result.returncode}"
        )
    return result.stdout.strip()


def records(data, key):
    items = data[key]
    if not isinstance(items, list) or not all(isinstance(i, dict) for i in items):
        raise ControlError(f"Unexpected NOCA response for {key}")
    return items


def read(*args):
    data = json.loads(run(NOCA, *args, "-o", "json"))
    if not isinstance(data, dict):
        raise ControlError("Expected a NOCA JSON object")
    return data


def boxes():
    return records(read("sandbox", "list"), "sandboxes")


def tasks(box):
    return records(read("task", "list", box["id"]), "tasks")


def task_args(action, box, tid):
    return (NOCA, "task", action, box["id"], "--task-id", tid)


def status(box, tid):
    data = read("task", "status", box["id"], "--task-id", tid)
    if data["task_id"] != tid:
        raise ControlError("Task identity changed. Refresh the list.")
    return data


def pending(data):
    return [r for r in records(data, "requests") if r["status"] == "pending" and r["kind"] == "input"]


def identity(box):
    return tuple(box[k] for k in ("id", "openshell_object_id", "gateway", "workspace", "linked_vm"))


def check_target(box):
    if not any(identity(b) == identity(box) for b in boxes()):
        raise ControlError("Sandbox or target changed. Review the refreshed list.")


def scope(data):
    cp = data["checkpoint"]
    return (data["task_id"], data["original_query"], cp["configuration"], cp["target"])


def ordinary(request):
    calls = request["payload"].get("approvals")
    return (
        isinstance(calls, list)
        and bool(calls)
        and all(
            isinstance(c, dict)
            and c.get("tool") in ORDINARY
            and isinstance(c.get("args"), dict)
            and not c["args"].get("overwrite")
            for c in calls
        )
    )


def show_request(req):
    payload = req["payload"]
    heading("Decision needed")
    paragraph(payload.get("question", ""))
    for index, call in enumerate(payload.get("approvals", []), 1):
        title(f"{index}. {call['tool']}", 93)
        for key, value in call["args"].items():
            if key == "state_id":
                continue
            name = key.replace("_", " ").capitalize()
            detail = json.dumps(value, ensure_ascii=False)
            print("    " + ink(name, 36))
            paragraph(detail, 6)
    print()


def respond(box, data, req, value, *, automatic=False):
    check_target(box)
    tid = data["task_id"]
    fresh = status(box, tid)
    if (
        fresh["state"] != "awaiting_feedback"
        or scope(fresh) != scope(data)
        or fresh["revision"] != data["revision"]
        or req not in pending(fresh)
        or (automatic and (not auto_allowed(box, fresh) or not all(map(ordinary, pending(fresh)))))
    ):
        raise ControlError("Request changed. No decision sent.")
    option = "--decision" if req["payload"].get("approvals") else "--message"
    if option == "--decision" and value not in {"approve", "deny"}:
        raise ControlError("Expected approve or deny")
    if automatic and select.select([sys.stdin], [], [], 0)[0]:
        raise ControlError("Session approvals ended before the decision was sent.")
    run(*task_args("respond", box, tid), "--request-id", req["id"], f"{option}={value}")
    print(
        f"Recorded {value if option == '--decision' else 'answer'} for {safe(req['id'])}",
        flush=True,
    )
    after = status(box, tid)
    if after["state"] == "awaiting_feedback" and not pending(after) and scope(after) == scope(data):
        print("Resuming the same task...", flush=True)
        run(*task_args("start", box, tid))


def auto_allowed(box, data):
    cp = data.get("checkpoint") or {}
    return (
        box["agent_runtime"] == "native"
        and box["linked_vm"]
        and box["openshell_object_id"]
        and cp.get("configuration")
        and cp.get("require_reapproval") is False
        and cp.get("recovery") is None
        and cp.get("approve_tools") is False
        and data["state"] in {"starting", "running", "awaiting_feedback"}
    )


def watch(box, data, blanket):
    tid = data["task_id"]
    if blanket:
        if not auto_allowed(box, data):
            raise ControlError("This task cannot use session approvals.")
        title("Blanket approval for this task while watching", 33)
        print("This permits VM shell commands, browser and desktop actions, including edits.")
        print("Questions, transfers and unfamiliar tools still need review.")
        if ask(f"Type YES to allow these for {safe(tid)} only > ") != "YES":
            return
        original = scope(data)
    heading("Live activity")
    title(tid, 97)
    shortcuts("[Enter] End session approvals and go back" if blanket else "[Enter] Back to controls")
    seen = set()
    empty_polls = 0
    previous = None
    last_event = 0
    while True:
        if select.select([sys.stdin], [], [], 0)[0]:
            input()
            return
        if blanket:
            check_target(box)
        current = status(box, tid)
        state = current["state"]
        count = current.get("used_requests", 0)
        steps = ", ".join((current.get("checkpoint") or {}).get("in_flight", []))
        summary = (state, count, steps)
        if summary != previous:
            label = steps.replace("_", " ").replace("-", " ") or (
                "Planning" if state == "starting" else ""
            )
            print(
                "  "
                + ink(time.strftime("%H:%M:%S"), 36)
                + "   "
                + badge(state)
                + "   "
                + ink(f"{count} calls", 97)
                + "   "
                + safe(label),
                flush=True,
            )
            previous = summary
            recent = read("task", "events", box["id"], "--task-id", tid, "--limit", "12")
            for event in records(recent, "events"):
                if event["seq"] <= last_event:
                    continue
                last_event = event["seq"]
                info = event["data"]
                if info.get("event") == "tool_started":
                    args = info.get("arguments") or {}
                    action = args.get("action") or args.get("command") or ""
                    if not action and args.get("actions"):
                        action = args["actions"][0].get("action", "")
                    print(
                        "             " + ink(info["tool"].replace("_", " "), 96) + "  " + safe(action)
                    )
                elif info.get("event") in {"tool_error", "model_error"}:
                    title(f"           {info.get('tool', 'Model')}   {info.get('error', 'Failed')}", 91)
        if blanket and (not auto_allowed(box, current) or scope(current) != original):
            print("Task state or scope changed. Session approvals ended.")
            return
        if state == "awaiting_feedback":
            waiting = pending(current)
            if blanket and not waiting and seen and empty_polls < 3:
                empty_polls += 1
                time.sleep(1)
                continue
            if not blanket or not waiting or not all(ordinary(r) for r in waiting):
                if blanket:
                    title("Session approvals ended. Review this task manually.", 93)
                return
            empty_polls = 0
            req = waiting[0]
            if req["id"] in seen:
                raise ControlError("Repeated request. Review it manually.")
            show_request(req)
            seen.add(req["id"])
            if select.select([sys.stdin], [], [], 0)[0]:
                input()
                return
            respond(box, current, req, "approve", automatic=True)
        elif state not in {"starting", "running"}:
            return
        if select.select([sys.stdin], [], [], 3)[0]:
            input()
            return


def new_task(box, query=""):
    if any(t["state"] in ACTIVE for t in tasks(box)):
        raise ControlError("A task already owns this sandbox. Select it to watch, resume or stop.")
    heading("New task")
    title(f"{box['id']}    /    {box.get('linked_vm') or 'unlinked'}", 97)
    query = query or ask("Task instructions (one line, Enter cancels) > ")
    if not query:
        return
    paragraph(query)
    flags = []
    if box["agent_runtime"] == "native":
        heading("Choose approval mode")
        paragraph(
            "Blanket lets this task use the VM desktop, browser and terminal without asking. Manual lets you review each requested action."
        )
        paragraph("Overwrites during file transfers and recovery may still need approval.")
        print()
        choice = ask("[B] Blanket approval   [M] Manual approval   [Enter] Cancel > ").lower()
        if choice == "b":
            flags.append("--approve-tools")
        elif choice != "m":
            return
    elif box["agent_runtime"] != "codex":
        raise ControlError("Unsupported task runtime.")
    elif ask("Codex runs without tool prompts. Type YES to start > ") != "YES":
        return
    check_target(box)
    tid = "run-" + uuid4().hex[:12]
    print("Starting", tid, flush=True)
    run(*task_args("start", box, tid), *flags, f"--query={query}")
    watch(box, status(box, tid), False)
    task_menu(box, tid)


def task_menu(box, tid):
    while True:
        data = status(box, tid)
        state = data["state"]
        heading("Task details")
        print("  " + ink(tid, 97) + "    " + badge(state) + "    " + safe(box["id"]))
        paragraph(data.get("original_query") or data.get("query", ""))
        if state in FINISHED:
            heading("Result")
            paragraph(
                (data.get("final") or {}).get("conclusion") or data.get("error") or state.capitalize()
            )
            if ask("[N] New run using these instructions   [Enter] Back > ").lower() == "n":
                new_task(box, data["original_query"])
            return
        cp = data.get("checkpoint") or {}
        if cp.get("require_reapproval"):
            title("Recovery requires fresh decisions. Read the question before continuing.", 33)
        print(
            "\n  Approval mode   "
            + (ink("Blanket", 93) if cp.get("approve_tools") else ink("Manual", 96))
        )
        waiting = pending(data) if state == "awaiting_feedback" else []
        actions = []
        if waiting:
            if len(waiting) > 1:
                title(f"{len(waiting)} requests waiting. Reviewing the first one.", 93)
            show_request(waiting[0])
            actions.append(
                "[A] Approve   [D] Deny" if waiting[0]["payload"].get("approvals") else "[I] Answer"
            )
        if state in {"running", "starting", "awaiting_feedback"}:
            actions.append("[W] Watch")
            if auto_allowed(box, data):
                actions.append("[B] Blanket while watching")
        if state in {"running", "starting"}:
            actions.append("[P] Pause")
        if state in {"paused", "interrupted", "awaiting_feedback"} and not waiting:
            actions.append("[R] Resume")
        heading("Task controls")
        shortcuts(*(key for group in actions for key in group.split("   ")))
        choice = ask("[S] Stop task   [Enter] Back > ").lower()
        if not choice:
            return
        if choice in {"w", "b"} and state in {
            "running",
            "starting",
            "awaiting_feedback",
        }:
            watch(box, data, choice == "b")
        elif waiting and choice in {"a", "d", "i"}:
            if waiting[0]["payload"].get("approvals"):
                if choice in {"a", "d"}:
                    respond(box, data, waiting[0], "approve" if choice == "a" else "deny")
            elif choice == "i" and (answer := ask("Answer > ")):
                respond(box, data, waiting[0], answer)
        elif choice == "r" and not waiting and state in {"paused", "interrupted", "awaiting_feedback"}:
            check_target(box)
            run(*task_args("start", box, tid))
        elif choice == "p" and state in {"running", "starting"}:
            pause_tasks([(box, data)])
            return
        elif choice == "s" and ask("Stop permanently and retain history? Type STOP > ") == "STOP":
            check_target(box)
            run(*task_args("stop", box, tid))
            return


def vm_states(timeout=90):
    # IP discovery tries SSH even while the guest is powering off.
    data = run("multipass", "list", "--no-ipv4", "--format", "json", timeout=timeout)
    return {v["name"]: v["state"] for v in records(json.loads(data), "list")}


def managed_vms():
    return [
        v["id"]
        for v in records(read("vm", "list"), "vms")
        if v["kind"] == "multipass" and v.get("linked_sandbox")
    ]


def user_units(pattern):
    return run(
        "systemctl",
        "--user",
        "list-units",
        "--state=active,activating",
        "--no-legend",
        "--plain",
        "--no-pager",
        pattern,
    ).splitlines()


def openshell(gateway):
    version = gateway["version"].removeprefix("v")
    if not re.fullmatch(r"\d+\.\d+\.\d+", version) or gateway["ownership"] != "owned":
        raise ControlError("Expected a NOCA-owned gateway with a release version.")
    binary = Path.home() / ".noca/openshell" / ("v" + version) / "linux-amd64/openshell"
    return binary, "--gateway", gateway["gateway"]


def change_box(box, command):
    check_target(box)
    cli = openshell(read("gateway", "status"))
    print(command.capitalize(), "sandbox", safe(box["id"]), flush=True)
    run(
        *cli,
        "--workspace",
        box["workspace"],
        "sandbox",
        command,
        box["id"],
        timeout=180,
    )


def pause_tasks(items):
    count = 0
    for box, t in items:
        if t["state"] in ACTIVE and status(box, t["task_id"])["state"] in {"starting", "running"}:
            check_target(box)
            run(*task_args("pause", box, t["task_id"]))
            count += 1
            print("Pause requested for", safe(t["task_id"]), flush=True)
            deadline = time.monotonic() + 45
            while (state := status(box, t["task_id"])["state"]) in {"starting", "running"}:
                if time.monotonic() >= deadline:
                    raise ControlError("Pause is still pending. Refresh to check its status.")
                time.sleep(1)
            title(f"{t['task_id']}    {state.replace('_', ' ')}", 92 if state == "paused" else 93)
    if count == 0:
        print("No tasks are executing.")


def power_action(gateway):
    if gateway["status"] == "connected":
        return "o"
    if gateway["lifecycle"] == "stopped":
        return "u"
    return None


def shutdown():
    # Stopping a task is permanent. Only pause live tasks, never destroy a sandbox.
    machines = managed_vms()
    heading("Shut down the local NOCA project")
    paragraph(
        "Pauses active work, stops sandboxes, viewer, relay, router, gateway and linked Multipass VMs."
    )
    title("Save your work first. Open VM windows will close.", 93)
    paragraph("Linked VMs    " + (", ".join(machines) or "none"))
    if ask("Type OFF to continue > ") != "OFF":
        return
    states = vm_states()
    if machines != managed_vms() or any(
        states.get(vm) not in {"Running", "Stopped", "Suspended"} for vm in machines
    ):
        raise ControlError(
            "The VM list changed or a VM is still starting or stopping. Refresh before shutdown."
        )
    gateway = read("gateway", "status")
    if power_action(gateway) == "o":
        cli = openshell(gateway)
        managed = boxes()
        inventory = json.loads(run(*cli, "sandbox", "list", "-o", "json"))
        known = {b["openshell_object_id"] for b in managed}
        if inventory.get("next_page_token") or any(
            s["id"] not in known for s in records(inventory, "sandboxes")
        ):
            raise ControlError("Gateway also has untracked sandboxes. Shutdown canceled.")
        ready = [b for b in managed if b["state"] == "ready"]
        if any(b["state"] not in {"ready", "stopped"} for b in managed):
            raise ControlError("Wait until all sandboxes are ready or stopped.")
        pause_tasks([(b, t) for b in ready if b["interface"] != "lite" for t in tasks(b)])
        for b in ready:
            if b["interface"] != "lite" and any(
                t["state"] not in FINISHED | {"paused", "awaiting_feedback", "interrupted"}
                for t in tasks(b)
            ):
                raise ControlError("Still waiting for task pause. Check status before retrying.")
        for row in user_units("com.nvidia.noca.relay.*.service"):
            unit = row.split()[0]
            command = run("systemctl", "--user", "show", unit, "-p", "ExecStart", "--value")
            args = command.partition("argv[]=")[2].split(";")[0].split()
            if any(
                args[1:] == ["relay-worker", b["id"], "--instance", b["openshell_object_id"]]
                for b in managed
            ):
                run("systemctl", "--user", "stop", unit)
        if user_units("com.nvidia.noca.relay.*.service"):
            raise ControlError("An unrecognized NOCA relay is still active. Check it before shutdown.")
        for b in ready:
            change_box(b, "stop")
        run(NOCA, "gateway", "stop")
    else:
        raise ControlError("Gateway state changed. Shutdown canceled.")
    if user_units(VIEWER):
        run("systemctl", "--user", "stop", VIEWER)
    run(NOCA, "router", "stop")
    states = vm_states()
    for vm in machines:
        if states.get(vm) == "Running":
            print("Stopping VM", safe(vm), flush=True)
            # The Ubuntu greeter intercepts Multipass's simulated power button.
            # Schedule a clean poweroff so the guest can acknowledge it before SSH closes.
            run(
                "multipass",
                "exec",
                vm,
                "--",
                "sudo",
                "-n",
                "systemd-run",
                "--on-active=2s",
                "/usr/bin/systemctl",
                "poweroff",
            )
            start = time.monotonic()
            next_update = 5
            while True:
                elapsed = time.monotonic() - start
                if elapsed >= 120:
                    raise ControlError(f"Timed out waiting for {vm} to shut down.")
                if elapsed >= next_update:
                    title(f"Waiting for {vm} to power off ({elapsed:.0f}s of 120s)")
                    next_update += 5
                try:
                    state = vm_states(timeout=min(5, 120 - elapsed)).get(vm)
                except subprocess.TimeoutExpired:
                    continue
                if state == "Stopped":
                    title(f"VM {vm} stopped.", 92)
                    break
                time.sleep(1)
    states = vm_states()
    if (
        any(states.get(v) not in {"Stopped", "Suspended"} for v in machines)
        or read("gateway", "status")["lifecycle"] != "stopped"
        or read("router", "status")["pid"]
        or user_units(VIEWER)
        or user_units("com.nvidia.noca.relay.*.service")
    ):
        raise ControlError("Shutdown incomplete. Check component status.")
    title("[NOTICE] NOCA stopped. Shared Docker and Multipass daemons are unchanged.", 32)


def startup():
    title("Starting local NOCA services")
    run(NOCA, "gateway", "start", timeout=180)
    if not read("router", "status")["healthy"]:
        run(ROOT / "apply-model.sh", timeout=180)
    machines = managed_vms()
    states = vm_states()
    for vm in machines:
        if states.get(vm) != "Running":
            print("Starting VM", safe(vm), flush=True)
            run("multipass", "start", vm, timeout=180)
        services = read("vm", "services", "status", vm)
        if services["state"] != "running":
            run(NOCA, "vm", "services", "start", vm, timeout=180)
            services = read("vm", "services", "status", vm)
        if not {"computer", "browser", "terminal"}.issubset(
            s["name"] for s in records(services, "services") if s["ready"]
        ):
            raise ControlError("VM controllers are still starting. Check status.")
    for box in boxes():
        if box["state"] == "stopped":
            change_box(box, "start")
        elif box["state"] != "ready":
            raise ControlError(f"Sandbox {box['id']} is {box['state']}")
        if (
            box.get("linked_vm") in machines
            and box["agent_runtime"] == "native"
            and box["interface"] != "lite"
        ):
            run(NOCA, "mcp", "relay", box["id"])
            run(NOCA, "router", "probe", box["id"])
    if len(machines) == 1 and not user_units(VIEWER):
        run(
            "systemd-run",
            "--user",
            "--collect",
            "--unit",
            VIEWER,
            NOCA,
            "vm",
            "tunnel",
            machines[0],
            "--local-port",
            str(PORT),
        )
    if len(machines) == 1:
        deadline = time.monotonic() + 12
        while True:
            try:
                with socket.create_connection(("127.0.0.1", PORT), timeout=2):
                    if not user_units(VIEWER):
                        raise ControlError("Viewer port is busy. Check noca-desktop.service.")
                break
            except ConnectionRefusedError:
                if time.monotonic() >= deadline:
                    raise ControlError("Desktop tunnel failed to start.")
                time.sleep(0.5)
    if read("gateway", "status")["status"] != "connected" or not read("router", "status")["healthy"]:
        raise ControlError("Gateway or router is not ready.")
    title("[NOTICE] NOCA started. Resume paused tasks individually.", 32)


def dashboard():
    print()
    print(
        "  "
        + ink("NVIDIA NOCA", 92)
        + ink("    Project controls", 97)
        + " " * max(2, width() - 41)
        + ink(time.strftime("%H:%M:%S"), 36)
    )
    heading("System")
    gateway = read("gateway", "status")
    health = read("router", "status")
    print(
        "  Gateway      "
        + badge(gateway["status"])
        + ("     " if width() >= 54 else "\n  ")
        + "Router      "
        + badge("running" if health["healthy"] else "stopped")
    )
    machines = managed_vms()
    states = vm_states()
    for name in machines:
        print("  Desktop      " + badge(states.get(name, "missing").lower()) + "       " + safe(name))
    if shutil.which("nvidia-smi"):
        try:
            gpu = run(
                "nvidia-smi",
                "--query-gpu=name,memory.used,memory.total",
                "--format=csv,noheader",
                timeout=5,
            )
            for line in gpu.splitlines():
                name, used, total = line.rsplit(", ", 2)
                print(
                    "  VRAM         "
                    + ink(used, 96)
                    + " of "
                    + safe(total)
                    + ("    " if width() >= 79 else "\n               ")
                    + safe(name)
                    + "  (all apps)"
                )
        except (ControlError, subprocess.TimeoutExpired):
            print("GPU memory unavailable")
    rows, available = [], []
    power = power_action(gateway)
    if power != "o":
        heading("Task history")
        if power == "u":
            paragraph("Press U to start NOCA and load saved tasks.")
        else:
            paragraph("Gateway unavailable. Press Enter to refresh.")
        return rows, available, power
    for box in boxes():
        if box["state"] != "ready" or box["interface"] == "lite":
            print(
                safe(box["id"]),
                safe(box["state"]),
                safe(box["interface"]),
                "- task history unavailable",
            )
            continue
        try:
            listed = tasks(box)
        except (ControlError, subprocess.TimeoutExpired) as error:
            print(safe(box["id"]), "unavailable:", safe(error))
            continue
        available.append(box)
        rows.extend((box, t) for t in listed)
    rows.sort(
        key=lambda row: (
            row[1]["state"] != "awaiting_feedback",
            row[1]["state"] not in ACTIVE,
        )
    )
    waiting = sum(t["state"] == "awaiting_feedback" for _, t in rows)
    running = sum(t["state"] in {"running", "starting"} for _, t in rows)
    heading(f"Tasks    {len(rows)} saved    {running} active")
    if waiting:
        title(f"{waiting} waiting for your decision. Select a number to review.", 93)
    size = width()
    if rows and size >= 64:
        print(ink("  No.    Status          Task ID                  Sandbox", 36))
    for number, (box, t) in enumerate(rows, 1):
        state = t["state"]
        name = "Needs input" if state == "awaiting_feedback" else state
        prefix = ink(f"[{number}]".ljust(7), 93 if state == "awaiting_feedback" else 96)
        task = safe(t["task_id"])
        print(
            "  "
            + prefix
            + badge(state)
            + " " * max(1, 16 - len(name))
            + ink(task, 97)
            + (" " * max(2, 25 - len(task)) if size >= 64 else "\n         ")
            + safe(box["id"])
        )
        query = " ".join(safe(t.get("original_query") or t.get("query", "")).split())
        if query:
            print("         " + textwrap.shorten(query, width=size - 9, placeholder="..."))
        if shutil.get_terminal_size().lines >= 3 * len(rows) + 16:
            print()
    if not rows:
        print("No persisted tasks found in available sandboxes.")
    return rows, available, power


def choose_box(available):
    if not available:
        raise ControlError("No available sandbox. Start the project first.")
    if len(available) == 1:
        return available[0]
    for i, b in enumerate(available, 1):
        print(i, safe(b["id"]), safe(b.get("linked_vm")))
    return choose(available, ask("Sandbox number > "))


def choose(items, value):
    if not value.isdecimal() or not 1 <= int(value) <= len(items):
        raise ControlError("Select a number from the list.")
    return items[int(value) - 1]


def main():
    if len(sys.argv) > 1:
        if sys.argv[1:] not in (["-h"], ["--help"]):
            raise SystemExit("Unknown arguments. Use --help.")
        title("NVIDIA NOCA    Project controls", 92)
        heading("Usage")
        print("  ./controls.py           Open the interactive menu")
        print("  ./controls.py --help    Show this guide")
        heading("Project")
        shortcuts(
            "[U] Start when stopped",
            "[O] Shut down when connected",
            "[P] Pause all tasks",
        )
        paragraph("Pause keeps the VM running. Shutdown preserves saved tasks.")
        heading("Tasks")
        shortcuts("[N] New task", "[Number] Select task", "[Enter] Refresh", "[Q] Quit controls")
        shortcuts("[W] Watch", "[B] Blanket approval", "[R] Resume", "[S] Stop task")
        shortcuts("[A] Approve", "[D] Deny", "[I] Answer")
        heading("Examples")
        paragraph("Start with N, enter your instructions, then choose B for automatic approval.")
        paragraph("Select a task marked Needs input to review a pending action or answer a question.")
        paragraph("For an existing manual task, B permits ordinary actions only while watching.")
        return
    while True:
        try:
            rows, available, power = dashboard()
            if not INTERACTIVE:
                return
            heading("Controls")
            options = []
            if power == "u":
                options.append("[U] Start project")
            elif power == "o":
                options.append("[O] Shut down project")
            if available:
                options.extend(("[P] Pause all tasks", "[N] New task"))
            shortcuts(*options, "[Enter] Refresh", "[Q] Quit controls")
            print()
            action = ask("Task number or command > " if rows else "Command > ").lower()
            if action == "q":
                return
            if action in {"u", "o"}:
                if action != power or action != power_action(read("gateway", "status")):
                    title("[NOTICE] Command unavailable. Refreshing controls.", 93)
                    continue
                if action == "u":
                    startup()
                else:
                    shutdown()
            elif action in {"p", "n"} and not available:
                title("[NOTICE] No task sandbox is available.", 93)
            elif action == "p":
                pause_tasks([(box, task) for box in available for task in tasks(box)])
            elif action == "n":
                new_task(choose_box(available))
            elif action:
                box, t = choose(rows, action)
                task_menu(box, t["task_id"])
        except (
            ControlError,
            OSError,
            ValueError,
            KeyError,
            TypeError,
            subprocess.TimeoutExpired,
        ) as error:
            if isinstance(error, subprocess.TimeoutExpired):
                error = "NOCA timed out. Check task state before trying again."
            title(f"[ERROR] {error}", 31)
            if not INTERACTIVE:
                raise SystemExit(1) from None
            if ask("Enter to refresh or Q to quit > ").lower() == "q":
                return


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        print("\nControls closed. NOCA tasks retain their saved policies.")
