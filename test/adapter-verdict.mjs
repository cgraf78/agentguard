// adapter-verdict.mjs ADAPTER pi|opencode COMMAND [CHILD]: what the adapter tells its
// host about a shell command, from the guards that it finds. The command is only
// judged. Prints the verdict and, after a tab, the first line of the reason.
//
// CHILD is the ID of a subagent's session below the session "text". Pi has none of
// its own: a subagent there is another process with its own session.
const [file, runtime, command, child] = process.argv.slice(2);
const session = child || "text";
const adapter = await import(file);
let reason;
if (runtime === "pi") {
  const handlers = {};
  const api = new Proxy(
    {
      getAllTools: () => [{ name: "bash", sourceInfo: { source: "builtin" } }],
      on: (e, h) => {
        handlers[e] = [...(handlers[e] ?? []), h];
      },
    },
    { get: (target, key) => target[key] ?? (() => undefined) },
  );
  adapter.default(api);
  const sessionManager = {
    getSessionId: () => session,
    getSessionFile: () => undefined,
    getBranch: () => [],
    getEntries: () => [],
  };
  const ctx = {
    cwd: "/tmp",
    mode: "tui",
    hasUI: false,
    ui: { notify() {}, setStatus() {} },
    sessionManager,
  };
  const call = { toolCallId: "text", toolName: "bash" };
  for (const start of handlers.tool_execution_start ?? [])
    await start({ ...call, args: { command } }, ctx);
  for (const judge of handlers.tool_call) {
    const answer = await judge({ ...call, input: { command } }, ctx);
    if (answer?.block) reason = answer.reason;
  }
} else {
  const quiet = new Proxy(() => Promise.resolve({ data: {} }), {
    get: (_target, key) => (key === "then" ? undefined : quiet),
  });
  const hooks = await adapter.AgentGuardPlugin({
    client: quiet,
    directory: "/tmp",
    worktree: "/tmp",
    project: { id: "text" },
  });
  if (child)
    await hooks.event?.({
      event: { type: "session.created", properties: { info: { id: child, parentID: "text" } } },
    });
  try {
    await hooks["tool.execute.before"](
      { tool: "bash", sessionID: session, callID: "text" },
      { args: { command } },
    );
  } catch (error) {
    reason = error.message;
  }
}
const verdict =
  reason === undefined ? "ran" : reason.trim() ? "refused with a text" : "refused silently";
console.log(`${verdict}\t${(reason ?? "").trim().split("\n")[0]}`);
process.exit(0);
