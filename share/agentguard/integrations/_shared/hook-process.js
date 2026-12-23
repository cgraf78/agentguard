// Starting AgentGuard hooks from a JavaScript host: environment, lookup, time
// limits, verdicts, cleanup, and the audit recorder. Each adapter is installed
// as one file, so support/sync-hook-bootstrap copies this text into it. Edit
// share/agentguard/integrations/_shared/hook-process.js, not the copies.
//
// The adapter imports spawn, spawnSync, existsSync, constants as fsConstants,
// access, readFile, stat, and path from the node: modules, and defines HOST:
//   timeoutScale       variable that scales every time limit, for tests
//   environment(hook)  extra variables for one hook

const TIMEOUTS = new Map([
  ["agent-hook-pre-bash", 600_000],
  ["agent-hook-post-bash", 120_000],
  ["agent-hook-post-edit", 60_000],
  ["agent-hook-session-end", 30_000],
]);
const DEFAULT_TIMEOUT = 10_000;
// The passive audit recorder normally finishes in milliseconds. Nothing waits
// for it during a session; this bound only lets unload give a final SessionEnd
// record time to land before stopping recorders that are still running.
const RECORDER = "agent-hook-telemetry";
const RECORDER_DRAIN = 2_000;
// At host exit only recorders older than this are treated as hung and killed.
// A healthy recorder finishes in milliseconds and, detached in its own process
// group, completes its record after the host is gone.
const RECORDER_EXIT_GRACE = 1_000;

// Cleanup executes only after this adapter has declared a hook transaction
// unsafe. Never resolve its interpreter or process enumerator through a
// project-controlled PATH: an attacker able to replace either program could
// turn a fail-closed denial back into a surviving descendant. These root-owned
// locations are shared by supported Linux and macOS hosts; if neither exists,
// the narrower kernel process-group kill remains the non-executing fallback.
const TRUSTED_CLEANUP_PYTHON = ["/usr/bin/python3", "/bin/python3"].find(existsSync);
const TRUSTED_CLEANUP_PS = ["/bin/ps", "/usr/bin/ps"].find(existsSync);
const TRUSTED_CLEANUP_PATH = "/usr/bin:/bin:/usr/sbin:/sbin";
// A healthy sweep finishes in well under a second, including on loaded macOS CI.
// Together these cap the time a failed or timed-out hook can spend in cleanup at
// four seconds.
const SESSION_SWEEP_TIMEOUT = 2_000;
const SESSION_SWEEP_ATTEMPTS = 2;
// These variables are executable input to a newly started non-interactive
// shell, not ordinary application configuration. Inheriting them would let a
// project or outer agent run code before an AgentGuard hook's first line, which
// is too early for the hook launcher's own environment scrub to intervene.
const UNSAFE_SHELL_STARTUP_ENV = new Set([
  "BASH_ENV",
  "ENV",
  "BASHOPTS",
  "SHELLOPTS",
  "BASH_COMPAT",
  "BASH_XTRACEFD",
  "FUNCNEST",
  "POSIXLY_CORRECT",
]);

// Node can create a private POSIX session but cannot enumerate its members.
// The usual command-line shortcuts are not portable here: Apple's pkill omits
// the `-s` selector, while Apple's `ps sess` field is an opaque kernel pointer
// rather than the numeric session ID. When Python is available, its getsid(2)
// binding lets this small helper keep the cleanup boundary identical on macOS
// and Linux. The narrower process-group cleanup remains the safe fallback.
const POSIX_SESSION_KILLER = `
import os
import signal
import subprocess
import sys

session_id = int(sys.argv[1])
ps_path = sys.argv[2]

# The adapter kills the leader's process group before this broader sweep. Most
# hooks and descendants are therefore already stopped, closing the fork race
# before we enumerate helpers that deliberately moved into another group. Use
# two snapshots because those escaped helpers can still be disappearing while
# Node reaps the original group.
for _ in range(2):
    result = subprocess.run(
        [ps_path, "-A", "-o", "pid="],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
    )
    if result.returncode != 0:
        raise SystemExit(1)

    members = []
    for line in result.stdout.splitlines():
        try:
            pid = int(line)
            if os.getsid(pid) == session_id:
                members.append(pid)
        except (PermissionError, ProcessLookupError, ValueError):
            pass

    # Stop helpers before any surviving leader. The common leader group was
    # already killed atomically; this order keeps a separately grouped helper
    # from outliving another escaped process that it owns.
    members.sort(key=lambda pid: pid == session_id)
    for pid in members:
        try:
            # Revalidate the kernel-owned SID immediately before signaling so
            # PID reuse or a deliberate setsid(2) cannot widen the kill scope.
            if os.getsid(pid) == session_id:
                os.kill(pid, signal.SIGKILL)
        except (PermissionError, ProcessLookupError):
            pass
`;

// Long-running Bash checks need the same practical budget as the Claude and
// Codex integrations. Tests scale these values instead of weakening production
// behavior.
function scaled(milliseconds) {
  const scale = Number.parseFloat(process.env[HOST.timeoutScale] ?? "1");
  const safeScale = Number.isFinite(scale) && scale > 0 ? scale : 1;
  return Math.max(1, Math.round(milliseconds * safeScale));
}

function timeoutFor(hook) {
  return scaled(TIMEOUTS.get(hook) ?? DEFAULT_TIMEOUT);
}

function contextFrom(parsed) {
  // AgentGuard supports both its compact response and the Claude-compatible
  // hook envelope. Accepting both keeps this adapter policy-free.
  const context = parsed?.context ?? parsed?.hookSpecificOutput?.additionalContext;
  return typeof context === "string" && context.trim() ? context.trim() : "";
}

function hookEnvironment(overrides = {}) {
  const environment = {};
  for (const [name, value] of Object.entries(process.env)) {
    if (UNSAFE_SHELL_STARTUP_ENV.has(name)) continue;
    // Bash imports exported functions before a script can inspect its
    // environment. AgentGuard's launchers also defend against this form, but
    // dropping it here closes the earlier interpreter-startup boundary.
    if (name.startsWith("BASH_FUNC_") && name.endsWith("%%")) continue;
    environment[name] = value;
  }
  return { ...environment, ...overrides };
}

// Where a hook looks for the programs it calls. An agent started by a service or
// an editor can have a minimal PATH, so the usual install directories follow
// the caller's own entries. The declarative fragments append the same list.
function hookPath() {
  const home = process.env.HOME ?? process.env.USERPROFILE;
  const fallback = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"];
  if (home) fallback.unshift(path.join(home, ".local", "bin"));
  return [process.env.PATH, ...fallback].filter(Boolean).join(path.delimiter);
}

async function executable(hook) {
  // Prefer the conventional per-user installation even when a caller's PATH is
  // stale, then PATH and the usual system directories.
  const home = process.env.HOME ?? process.env.USERPROFILE;
  if (home) {
    const local = path.join(home, ".local", "bin", hook);
    try {
      await access(local, fsConstants.X_OK);
      return local;
    } catch {
      // Fall through to PATH for other installations.
    }
  }

  for (const directory of hookPath().split(path.delimiter)) {
    if (!directory) continue;
    const candidate = path.join(directory, hook);
    try {
      await access(candidate, fsConstants.X_OK);
      return candidate;
    } catch {
      // Continue through PATH.
    }
  }
}

// The status of a guard that allows a call when AGENTGUARD_CONFIRM_ALLOW is set.
const GUARD_ALLOWS = 10;

// A hook that never ran, or died before it read its input.
class HookStartError extends Error {}

// The caller's signal ended the hook before it answered.
class HookCancelledError extends Error {}

// The refusal for a guard that did not reach a verdict. It says what the
// registered commands of the other runtimes say (their hooks.json), with the
// repair text from the same one-line file.
async function cannotStart(detail) {
  const home = process.env.HOME ?? process.env.USERPROFILE ?? "";
  const file = path.join(home, ".config", "agentguard", "repair-hint");
  let hint = "";
  try {
    // Only a small regular file: reading a pipe could wait for ever.
    const info = await stat(file);
    if (info.isFile() && info.size <= 4096) {
      const text = await readFile(file, "utf8");
      hint = text
        .split("\n", 1)[0]
        .replace(/\p{Cc}/gu, "")
        .slice(0, 300)
        .trim();
    }
  } catch {
    // Nobody configured a repair text.
  }
  hint ||= "Reinstall or update AgentGuard from your own terminal.";
  return new Error(
    `AgentGuard could not start, so this call was refused. ${hint} (${detail.trim()})`,
  );
}

// Kill every member of a hook's private session, including helpers that moved
// to another process group. The group kill has already succeeded in the common
// case, so a failed sweep would otherwise leave such a helper running without a
// trace. Log each failure so the cause is visible, and retry once: a second ps
// snapshot covers a transient failure, while the fixed attempt count and
// per-attempt timeout keep a fail-closed denial's added latency bounded.
async function sweepSession(leaderPid, log) {
  for (let attempt = 1; attempt <= SESSION_SWEEP_ATTEMPTS; attempt += 1) {
    const result = await new Promise((resolve) => {
      let error;
      let sweep;
      try {
        sweep = spawn(
          TRUSTED_CLEANUP_PYTHON,
          ["-I", "-c", POSIX_SESSION_KILLER, String(leaderPid), TRUSTED_CLEANUP_PS],
          {
            // `-I` removes the current directory and PYTHON* environment from
            // module discovery. A neutral cwd and fixed system PATH are defense
            // in depth: cleanup must never import a checkout module or execute
            // a project/toolchain replacement for Python or ps.
            cwd: path.parse(process.execPath).root,
            env: hookEnvironment({ PATH: TRUSTED_CLEANUP_PATH }),
            stdio: "ignore",
            timeout: SESSION_SWEEP_TIMEOUT,
            killSignal: "SIGKILL",
          },
        );
      } catch (thrown) {
        resolve({ error: thrown });
        return;
      }
      sweep.once("error", (emitted) => {
        error = emitted;
        // A process that never started reports no exit.
        if (sweep.pid === undefined) resolve({ error });
      });
      sweep.once("exit", (status, signal) => resolve({ status, signal, error }));
    });
    if (result.status === 0) return true;
    log(
      `session cleanup sweep attempt ${attempt}/${SESSION_SWEEP_ATTEMPTS} failed: ` +
        `status ${result.status ?? "none"}, signal ${result.signal ?? "none"}, ` +
        `error ${result.error?.code ?? "none"}`,
    );
  }
  return false;
}

// One line of JSON for a hook. Half a surrogate pair is legal in a JavaScript
// string and in JSON, but jq rejects it, and then a hook knows nothing about the
// call. Every program that writes such text as UTF-8 writes U+FFFD in its place,
// so that is what hooks get. JSON.stringify escapes only unpaired halves.
function serialize(payload) {
  const text = JSON.stringify(payload).replace(
    /\\(?:\\|u[dD][89a-fA-F][0-9a-fA-F]{2})/g,
    (match) => (match === "\\\\" ? match : "\uFFFD"),
  );
  return `${text}\n`;
}

function spawnHook(command, hook, payload, { cwd, sessionID, name, environment, abort, log }) {
  return new Promise((resolve, reject) => {
    // A timed-out hook may have spawned helpers. A separate POSIX process group
    // lets us enforce the timeout across the whole tree instead of leaving
    // detached descendants to mutate state after the host has denied the call.
    const grouped = process.platform !== "win32";
    const options = {
      cwd,
      detached: grouped,
      env: hookEnvironment({
        PATH: hookPath(),
        AGENTGUARD_NAME: name,
        AGENTGUARD_SESSION_ID: sessionID,
        ...HOST.environment(hook),
        ...environment,
        // An empty or cut-short script ends with 0, so ask guards for a status
        // of their own when they allow a call. runHook() maps it back.
        ...(hook.startsWith("agent-hook-pre-") ? { AGENTGUARD_CONFIRM_ALLOW: "1" } : {}),
      }),
      stdio: ["pipe", "pipe", "pipe"],
    };
    let child;
    try {
      child = spawn(command, [], options);
    } catch (error) {
      // Some failures arrive as an event and others are thrown, for example
      // that of an empty file on macOS.
      reject(new HookStartError(`${hook} launch failed: ${error.message}`));
      return;
    }
    let stdout = "";
    let stderr = "";
    let settled = false;
    let terminated;

    // Every caller waits for the one cleanup. It runs without blocking the
    // host, which may be drawing a terminal or serving another session.
    function terminate() {
      terminated ??= stopSession();
      return terminated;
    }

    async function stopSession() {
      if (grouped && child.pid) {
        let groupKilled = false;
        try {
          // `detached` makes the child a private session and process-group
          // leader. Kill that group first: the kernel selects all ordinary
          // descendants in one operation, so none can fork between a userspace
          // process snapshot and the signal that is meant to stop it.
          process.kill(-child.pid, "SIGKILL");
          groupKilled = true;
        } catch {
          // It may have exited between timeout detection and cleanup. Still
          // sweep the session because a separately grouped helper can remain.
        }

        // Shells may place background helpers in additional process groups
        // inside the private session. A negative PID cannot reach those groups;
        // enumerate the full session or a denied hook could leave one alive to
        // mutate files after the host has returned.
        //
        // This runs only while handling a timeout, a cancellation, or a protocol
        // failure. Callers wait for it, so no owned session member is left
        // running when the hook promise rejects.
        const sessionSwept =
          Boolean(TRUSTED_CLEANUP_PYTHON && TRUSTED_CLEANUP_PS) &&
          (await sweepSession(child.pid, log));
        if (sessionSwept || groupKilled) return;

        // A damaged or unusually minimal environment may omit Python or ps.
        // Retry the original process group as a safe, narrower fallback because
        // this adapter created it and retained its leader PID for this boundary.
        try {
          process.kill(-child.pid, "SIGKILL");
          return;
        } catch {
          // The group may have exited between detection and cleanup.
        }
      }
      child.kill("SIGKILL");
    }

    // Settle once, and reject only after the session is gone.
    function fail(error, stop = true) {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      abort?.removeEventListener("abort", cancel);
      const stopped = stop ? terminate().catch(() => {}) : undefined;
      Promise.resolve(stopped).then(() => reject(error));
    }

    function cancel() {
      fail(new HookCancelledError(`${hook} was cancelled`));
    }

    const timer = setTimeout(
      () => fail(new Error(`${hook} timed out after ${timeoutFor(hook)}ms`)),
      timeoutFor(hook),
    );
    if (abort?.aborted) cancel();
    else abort?.addEventListener("abort", cancel, { once: true });

    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk) => {
      stdout += chunk;
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk;
    });
    child.stdin.on("error", (error) => {
      // A hook that exits before consuming a large payload can raise EPIPE on
      // the parent stream. Without a listener Node terminates the host; treating
      // it as a protocol failure keeps protected pre-hooks fail closed.
      fail(new HookStartError(`${hook} input failed: ${error.message}`));
    });
    child.on("error", (error) => {
      fail(new HookStartError(`${hook} launch failed: ${error.message}`), false);
    });
    child.on("close", (code, signal) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      abort?.removeEventListener("abort", cancel);
      // Keep the private-session cleanup capability with the completed result.
      // JSON/protocol validation happens one layer above because it needs hook
      // semantics, but that validation must still be able to stop descendants
      // before rejecting a protected call whose leader already exited.
      resolve({ code: code ?? 1, signal, stdout, stderr, terminate });
    });
    child.stdin.end(serialize(payload));
  });
}

// Run one hook and judge its result. Resolves to { missing, context }. An error
// for a hook that ran to its end carries its exit status in `hookStatus`.
//
// Options: cwd, sessionID and name of the agent; protectedPre for a guard;
// environment for extra variables; abort, a signal that cancels; log for notes.
//
// A protected pre-hook must reach a verdict. One that is missing, does not
// start, or ends with anything but an allow or a denial (2) refuses the call.
// A missing hook of any other kind is the caller's to report.
async function runHook(hook, payload, options) {
  const { protectedPre = false, log } = options;
  const command = await executable(hook);
  if (!command) {
    if (protectedPre) throw await cannotStart(`${hook} not found`);
    return { missing: true, context: "" };
  }

  let result;
  try {
    result = await spawnHook(command, hook, payload, options);
  } catch (error) {
    if (protectedPre && error instanceof HookStartError) throw await cannotStart(error.message);
    throw error;
  }
  try {
    const failure = () =>
      `${hook} failed with ${result.signal ? `signal ${result.signal}` : `exit ${result.code}`}`;
    if (protectedPre) {
      if (result.signal || ![GUARD_ALLOWS, 2].includes(result.code)) {
        throw await cannotStart(result.stderr.trim() || failure());
      }
      if (result.code === GUARD_ALLOWS) result.code = 0;
    }
    let parsed;
    if (result.stdout.trim()) {
      try {
        parsed = JSON.parse(result.stdout);
      } catch (error) {
        if (protectedPre || result.code === 0) {
          throw new Error(`Invalid AgentGuard output from ${hook}: ${error.message}`);
        }
      }
    }
    const context = contextFrom(parsed);

    if (result.code === 0) {
      if (result.stderr.trim()) log(result.stderr.trim());
      return { missing: false, context };
    }
    if (protectedPre && result.code === 2) {
      throw new Error(
        result.stderr.trim() || context || result.stdout.trim() || `${hook} denied the tool`,
      );
    }
    throw new Error(result.stderr.trim() || failure());
  } catch (error) {
    // A hook leader can exit after starting a redirected background helper.
    // Any outcome that is rejected here is a failed protocol transaction, so
    // stop the entire private session before the caller observes the denial.
    // Successful hooks are intentionally left alone: lifecycle extensions may
    // own asynchronous work beyond the immediate callback.
    await result.terminate();
    if (!result.signal) error.hookStatus = result.code;
    throw error;
  }
}

// Recorders whose leader is still running, mapped to their start time. Their
// children and watchdogs are unref'd so they never hold the host open; without
// this a wedged recorder, with its process group, would outlive a host that
// exits without unloading the plugin. The listener exists only while one is
// live.
const liveRecorders = new Map();

function stopLiveRecorders() {
  // Exit handlers run synchronously and must never throw: each stop is a
  // non-blocking SIGKILL that already swallows a lost race. Young recorders
  // are spared: a host that exits right after a tool call must still leave
  // that call's record, which an orphaned recorder finishes on its own.
  const cutoff = Date.now() - scaled(RECORDER_EXIT_GRACE);
  for (const [terminate, started] of liveRecorders) {
    if (started > cutoff) continue;
    try {
      terminate();
    } catch {
      // Keep stopping the rest.
    }
  }
  liveRecorders.clear();
}

function trackRecorder(terminate) {
  if (liveRecorders.size === 0) process.on("exit", stopLiveRecorders);
  liveRecorders.set(terminate, Date.now());
}

function untrackRecorder(terminate) {
  if (liveRecorders.delete(terminate) && liveRecorders.size === 0) {
    process.removeListener("exit", stopLiveRecorders);
  }
}

// The recorder only observes, so none of its outcomes may reach the host: it
// bypasses runHook()'s fail-closed protocol, its output is discarded, and every
// failure is silent. It still gets the guard hooks' sanitized environment and
// private process group so a wedged recorder can be stopped with its helpers.
function spawnRecorder(command, body, directory, sessionID, runtimeName) {
  const grouped = process.platform !== "win32";
  let child;
  try {
    child = spawn(command, [], {
      cwd: directory,
      detached: grouped,
      env: hookEnvironment({
        PATH: hookPath(),
        AGENTGUARD_NAME: runtimeName,
        AGENTGUARD_SESSION_ID: sessionID,
      }),
      stdio: ["pipe", "ignore", "ignore"],
    });
  } catch {
    return { done: Promise.resolve(), terminate() {} };
  }
  let exited = false;
  let timer;

  function terminate() {
    // Only a leader that is still running is stopped. Once it exits, its
    // detached retention sweep must be allowed to finish on its own.
    if (exited) return;
    try {
      if (grouped && child.pid) {
        process.kill(-child.pid, "SIGKILL");
      } else {
        child.kill("SIGKILL");
      }
    } catch {
      // It exited between the check and the signal.
    }
  }

  const done = new Promise((resolve) => {
    child.once("error", resolve);
    child.once("exit", resolve);
  }).then(() => {
    exited = true;
    clearTimeout(timer);
    untrackRecorder(terminate);
  });
  trackRecorder(terminate);
  // A wedged recorder gets the ordinary hook budget, then stops, so repeated
  // stalls cannot accumulate processes over a long session.
  timer = setTimeout(terminate, timeoutFor(RECORDER));
  // Fire-and-forget must also hold at host shutdown: neither the child, its
  // watchdog, nor a large payload still queued for a slow reader may keep
  // the host's event loop alive.
  timer.unref?.();
  child.unref();
  child.stdin.unref?.();
  // A recorder that exits without draining a large payload raises EPIPE here;
  // unhandled, that error would terminate the host itself.
  child.stdin.on("error", () => {});
  child.stdin.end(body);
  return { done, terminate };
}

// Wait for all promises, but not longer. Resolves to whether they settled.
async function settleWithin(promises, milliseconds) {
  let timer;
  const deadline = new Promise((resolve) => {
    timer = setTimeout(() => resolve(false), milliseconds);
  });
  const settled = await Promise.race([Promise.allSettled(promises).then(() => true), deadline]);
  clearTimeout(timer);
  return settled;
}

// The audit records that are still being written, for one agent process.
//
// A record takes its cwd from the payload, so the recorder itself starts in
// `directory`: a call naming a missing workdir must still leave its record, even
// though its guard cannot run.
function createRecorders(name, directory) {
  const entries = new Set();

  // Write one record. Returns its completion, so that a later record can be
  // ordered behind it with `after`.
  //
  // Nothing awaits this work, so a slow or hung recorder cannot delay a
  // callback. Resolution matches the guard hooks, and absence is silent:
  // unlike a guard, a missing recorder changes nothing the user relies on.
  // Until the child exists, stopping the entry cancels the spawn, so unload
  // cannot leave behind a recorder that resolved its path just afterwards.
  function record(body, sessionID, after) {
    const entry = {
      terminate() {
        entry.cancelled = true;
      },
    };
    // Records are stamped when their recorder finishes, so a record spawned
    // behind `after` cannot land before it: a fast tool's PostToolUse would
    // otherwise often precede its own PreToolUse in the timeline.
    entry.done = Promise.resolve(after)
      .then(() => executable(RECORDER))
      .then((command) => {
        if (!command || entry.cancelled) return;
        const child = spawnRecorder(command, body, directory, sessionID, name);
        entry.terminate = child.terminate;
        return child.done;
      })
      .catch(() => {})
      .finally(() => entries.delete(entry));
    entries.add(entry);
    return entry.done;
  }

  // Unload is the one point that waits, briefly, so a SessionEnd record written
  // just before it can land. Stragglers are owned children and are stopped
  // rather than left to outlive the adapter.
  async function drain(milliseconds = scaled(RECORDER_DRAIN)) {
    if (entries.size === 0) return;
    await settleWithin(
      [...entries].map((entry) => entry.done),
      milliseconds,
    );
    for (const entry of entries) entry.terminate();
  }

  return { record, drain };
}
