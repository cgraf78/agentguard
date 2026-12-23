#!/usr/bin/env python3
"""Run the registered guard commands without a pause while a checkout upgrades.

usage: upgrade-load.py CHECKOUT SCRATCH UPGRADES WORKERS

CHECKOUT is a private clone with two commits, HEAD~1 and HEAD; the driver
switches between them. One upgrade is what a real one does: Git rewrites the
checkout, `support/live-copy publish` copies it and switches to the copy, and
copies that no guard can be using any more are removed.

Every call has one right answer: a call that must be refused is refused for its
own reason, and one that must pass passes without a word. Prints one JSON object;
exits 1 when any call got another answer.

The launchers in bin/ are the one part that guards take from the checkout, so
when the two versions have different ones, a call that starts while Git writes
them may be refused because the guard could not start. Such refusals are
counted on their own; running unguarded is always wrong.
"""

import collections
import json
import os
import pathlib
import shutil
import subprocess
import sys
import threading
import time

checkout, scratch = (pathlib.Path(arg).resolve() for arg in sys.argv[1:3])
upgrades, workers = map(int, sys.argv[3:5])
home = scratch / "home"
bin_dir = home / ".local/bin"
live = checkout / ".git/agentguard-live"
publisher = checkout / "support/live-copy"
bin_dir.mkdir(parents=True)
(home / "run").mkdir(mode=0o700)

for hook in (checkout / "bin").iterdir():
    (bin_dir / hook.name).symlink_to(hook)
# Local policy beside the public path, linked from another tree. The shell
# policy keeps one command running across a switch and then uses library
# functions that load only on their first call.
policy = scratch / "policy"
policy.mkdir()
(policy / "bash").write_text(
    'case "$AGENTGUARD_CMD_TRIMMED" in\n'
    "  slow-command*) sleep 1.5; _hook_timeout_prefix 1 >/dev/null ;;\n"
    '  *example-deploy*) _hook_block "example policy" ;;\n'
    "esac\n"
)
(policy / "mcp").write_text(
    '[ "$_HOOK_MCP_TOOL_NAME" != forbidden ] || _hook_block "example policy"\n'
)
for kind in ("bash", "mcp"):
    (bin_dir / f"agent-hook-pre-{kind}-work").symlink_to(policy / kind)

fragment = json.loads((checkout / "share/agentguard/integrations/claude/hooks.json").read_text())
commands = {}
for group in fragment["hooks"]["PreToolUse"]:
    for hook in group["hooks"]:
        for kind in ("bash", "edit", "mcp"):
            if f"agent-hook-pre-{kind}" in hook["command"]:
                commands[kind] = hook["command"]


def bash(command):
    return {"tool_name": "Bash", "tool_input": {"command": command}}


def edit(path):
    return {"tool_name": "Edit", "tool_input": {"file_path": path}}


# guard, input, and the reason a refusal must give (None: must pass)
calls = [
    ("bash", bash("git push --force; true"), "BLOCKED: git push --force rewrites"),
    ("bash", bash("ls -la | head -3; echo done"), None),
    ("bash", bash("example-deploy now"), "BLOCKED: example policy"),
    ("edit", edit("/x/.env"), "BLOCKED: Editing '/x/.env' is not allowed"),
    ("edit", edit("/x/notes.txt"), None),
    ("mcp", {"tool_name": "mcp__srv__forbidden", "tool_input": {}}, "BLOCKED: example policy"),
    ("mcp", {"tool_name": "mcp__srv__allowed", "tool_input": {}}, None),
]
slow = ("bash", bash("slow-command"), None)
environment = {
    "HOME": str(home),
    "PATH": f"{bin_dir}:/usr/local/bin:/usr/bin:/bin",
    "XDG_RUNTIME_DIR": str(home / "run"),
    "TMPDIR": str(home / "run"),
    "CLAUDE_CODE_SESSION_ID": "upgrade-load",
    "AGENTGUARD_HIVE_MEMORY_HOOKS": "0",
    "AGENTGUARD_TELEMETRY": "0",
}
# On Termux, `#!/usr/bin/env` works through a preloaded library only.
if "LD_PRELOAD" in os.environ:
    environment["LD_PRELOAD"] = os.environ["LD_PRELOAD"]
    environment["PATH"] += f":{pathlib.Path(shutil.which('bash')).parent}"

lock = threading.Lock()
running = {}
results = []
launcher_refusals = []
done = threading.Event()


def call(key, kind, payload, reason):
    with lock:
        start = running[key] = time.time()
    process = subprocess.run(
        ["/bin/sh", "-c", commands[kind]],
        input=json.dumps(payload),
        env=environment,
        capture_output=True,
        text=True,
    )
    with lock:
        del running[key]
    errors = process.stderr.strip()
    if reason is None:
        good = process.returncode == 0 and not errors
    else:
        good = process.returncode == 2 and errors.startswith(reason) and "\n" not in errors
    if new_launchers and process.returncode == 2 and "so this call was refused. " in errors:
        good = True
        launcher_refusals.append(start)
    if reason is None:
        # What the damage means: the call was refused, or a guard error let it run.
        verdict = "refused by mistake" if process.returncode == 2 else "ran unguarded"
    else:
        verdict = "refused for another reason" if process.returncode == 2 else "ran unguarded"
    results.append(
        (start, time.time(), None if good else verdict, process.returncode, errors[:300])
    )


def work(number, choices):
    index = number
    while not done.is_set():
        call(number, *choices[index % len(choices)])
        index += 1


def git(*arguments):
    return subprocess.run(
        ["git", "-C", str(checkout), *arguments], check=True, capture_output=True, text=True
    ).stdout.strip()


def copies():
    if not live.is_dir():
        return set()
    return {entry.name for entry in live.iterdir() if entry.is_dir()}


versions = [git("rev-parse", "HEAD~1"), git("rev-parse", "HEAD")]
new_launchers = bool(git("diff", "--name-only", *versions, "--", "bin/agent-hook-pre-*"))
if publisher.exists():
    subprocess.run([publisher, "publish"], check=True, capture_output=True)
threads = [threading.Thread(target=work, args=(n, calls)) for n in range(workers)]
threads.append(threading.Thread(target=work, args=(workers, [slow])))
for thread in threads:
    thread.start()

rewrites, switches, removals, replaced = [], [], [], {}
try:
    for number in range(upgrades):
        time.sleep(0.3)
        start = time.time()
        git("checkout", "-q", versions[number % 2])
        rewrites.append((start, time.time()))
        if not publisher.exists():
            continue
        before = copies()
        used = (live / "current").read_text().strip()
        start = time.time()
        subprocess.run([publisher, "publish"], check=True, capture_output=True)
        end = time.time()
        # The new `current` is written just before the rename that switches.
        switches.append((live / "current").stat().st_mtime)
        if before - copies():
            removals.append((start, end, len(before - copies())))
        replaced[used] = end
        # A day passes for every copy that was replaced before the oldest call
        # still running began, so the next upgrade removes it.
        with lock:
            oldest = min(running.values(), default=end)
        for name, when in list(replaced.items()):
            if when < oldest and (live / name).is_dir():
                os.utime(live / name, (time.time() - 172800,) * 2)
                del replaced[name]
finally:
    done.set()
    for thread in threads:
        thread.join()

wrong = [result for result in results if result[2]]
print(
    json.dumps(
        {
            "calls": len(results),
            "upgrades": len(rewrites),
            "overlapped_a_rewrite": sum(
                any(a <= r[1] and r[0] <= b for a, b in rewrites) for r in results
            ),
            "overlapped_a_switch": sum(any(r[0] <= at <= r[1] for at in switches) for r in results),
            "overlapped_a_removal": sum(
                any(a <= r[1] and r[0] <= b for a, b, _ in removals) for r in results
            ),
            "copies_removed": sum(count for _, _, count in removals),
            "refused_for_a_launcher": len(launcher_refusals),
            "wrong": len(wrong),
            "wrong_kinds": collections.Counter(result[2] for result in wrong),
            "examples": sorted({f"{result[3]}: {result[4]}" for result in wrong})[:8],
        },
        indent=1,
    )
)
sys.exit(bool(wrong))
