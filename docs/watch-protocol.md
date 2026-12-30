# Watch obligations

Pushing a branch or opening a pull request starts checks that run long
after the command returns. An agent that ends its turn there reports work
as done while CI is still running or red. AgentGuard tracks, per agent
session, the work that a separate watcher process should follow to the end,
and the Stop hook reminds (or, opted in, blocks once) when nobody watches it.

AgentGuard does not watch anything itself and never asks a network service.
A *producer* (a watcher such as `git pr-watch --wait` from
[git-tools](https://github.com/cgraf78/git-tools)) publishes small state
files while it watches; AgentGuard only reads them.

## Who owns what

| Part | Owns |
| --- | --- |
| producer (`git pr-watch`) | its domain semantics, the state directory layout, key and scope rules, liveness rules. For pull requests, `git-pr-watch(1)` section STATE FILES is normative. |
| `lib/agentguard/watch.sh` (engine) | obligations, liveness checks, the Stop and pre-bash policy, the session `watch/` layout, `AGENTGUARD_WATCH*`. Keys and scopes are opaque. |
| `lib/agentguard/watch-github.sh` and the post-bash recognizer | the one place that parses `gh pr ...`, `git pr-*`, `git push`, and their output, and maps them onto `git pr-watch` keys and scopes. |
| hook extensions (overlays) | wrapped commands the recognizer cannot see: they call the documented helpers below. |

Kinds of work other than pull requests are *overlay-defined kinds*: an
extension records them with its own producer's tool dir, keys, and hint, and
the engine treats them exactly like pull requests. No engine change is
needed for a new kind.

## Producer state

A producer writes under a state root: an absolute `$XDG_STATE_HOME`, or
`$HOME/.local/state` otherwise, in its *tool dir* (for pull requests,
`git-tools/pr-watch`). The engine reads the union of both candidate roots,
because the hook's environment may differ from the agent shell's.

```text
<root>/<tool dir>/
  watchers/<key>.<pid>            a watcher is following <key>
  watchers/pending.<pid>          a watcher still resolving: every key
  watchers/pending.<scope>.<pid>  the same, for every key with <scope>
  exited/<key>                    "<status> <state> <reason> <epoch>"
  done/<key>                      "<commit> <word> <epoch>"
```

- A *key* names one watched item and a *scope* groups keys (for pull
  requests, `<owner>_<repository>_<number>` and `<owner>_<repository>`,
  lowercased from the URL path). Both use only `A-Z a-z 0-9 . _ -` and are
  compared whole, never split: owners and repository names can contain `_`
  and `.`. The one exception is the push re-arm's same-repository fallback
  below. The host is not part of a pull request's key, so the same
  owner/repository/number on two hosts share one.
- A watcher file's pid is its last `.`-separated field; the name before it
  must equal the key exactly (`<key>.<digits>`). A pending file's scope may
  itself contain `.`.
- Names containing `~` are temporary files and are ignored.
- `done/<key>`: `<word>` is `green`, `merged`, or `closed`. `<epoch>` is when
  the check that judged it started (an epoch of `-` counts as before any
  event). The engine compares that epoch, never the file's mtime, with the
  time it recorded the work: a check that started before a push cannot have
  seen it, and one that started in the same second may not have, so equal
  epochs do not count.
- `exited/<key>` is written when a waiting run ends, for every pull request
  it had resolved, whatever its state (stalls included). Its fourth field is
  the epoch of the check behind the final result the run delivered for the
  pull request (exit status 0, 1, or 8, with it done, needing action, or
  stalled). A run cut short (a signal, an internal error, GitHub unreadable),
  and a pull request still pending when the run ended, get `-`, which counts
  as before any event. The engine reads the second field, the state, and
  that epoch: an exit with state `done` (a done result: green, no CI, or
  merged) and an epoch
  strictly newer than the key's counts like a newer `done/` record. The
  file's mtime matters only for re-arming an opted-in block (see below).

### Liveness

A watcher or pending file counts only while its pid is alive and that
process's argv[0] or argv[1] has the recorded basename (a script may run as
`bash /path/git-pr-watch ...`). On Linux, argv comes from
`/proc/<pid>/cmdline` with shell builtins; elsewhere from
`ps -o command= -p <pid>`, matched so a path containing spaces still works.
Where a launcher repeats the interpreter, as Termux does
(`bash /path/to/bash git-pr-watch`), a first argument whose basename the
second repeats is skipped and the same rule applied to the rest (twice at
most). A pid reused after a crash therefore does not count.

Per the producer contract, the engine lists `watchers/` before reading
`done/` and `exited/`, and lists it once more when nothing showed, because a
single listing can miss both files while one replaces the other.

### Trust

The engine trusts a path only when every component from the state root to the
file is a real directory or regular file (not a symlink) owned by the current
user (shell `-d`/`-f`, `! -L`, `-O`; no mode check, since producers create
their directories private). A component that exists and fails makes the
tool's state unusable: the engine then enforces nothing for that tool rather
than read it as "no watcher". A missing root, tool dir, or subdirectory just
contributes nothing. With no absolute candidate root at all, nothing is
enforced.

### Producer requirements

A producer that wants AgentGuard to see it must:

- write `watchers/<key>.<pid>` (content: the pid) for as long as it watches,
  and write the watcher files before removing a pending file;
- write `done/<key>` only once the item is really finished, with the epoch of
  the check that judged it;
- write `exited/<key>` as `<status> <state> <reason> <epoch>` when a
  watching run ends, including when it is cut short (before removing its
  watcher files): the engine reads two state words, `done` (a finished
  result, which satisfies the key when its epoch, that of the check behind
  the result, is newer than the key's) and `stall` (with status `8`, a
  reported stall, which never re-arms an opted-in block); every other state
  re-arms a block. The epoch is `-` when the run delivered no final result;
- replace files atomically through names containing `~`, create directories
  private to the user, and never put `~`, `/`, or whitespace in keys or scopes;
- keep its argv[0] or argv[1] basename stable.

## Session state

Under the hook state dir of the session (`$_HOOK_STATE_DIR`, see the README):

```text
watch/<tool-id>/          tool-id = tool dir with "/" replaced by "+"
  tool                    tool dir, watcher argv basename, hint (one line each)
  keys/<key>              "<epoch> <scope>" then the label
  blocked/<key>           the last Stop block for <key> (its mtime)
  forgotten/<key>         a forgotten key's record, as in keys/
```

Beside the tool directories, `quiet-before` holds the time of the last resume.

A key in both `keys/` and `forgotten/` (a re-arm racing a forget) counts as
recorded.

Names never contain `+`, so two tool dirs never share an id.

The session directory is the scope of an obligation: work recorded by one
session is enforced only at that session's Stop. Claude Code subagents share
their parent's session, so a subagent's push is enforced when the parent's
turn ends; a subagent's own Stop enforces nothing.

## Engine behavior

- **Record** (`_hook_watch_record`): a new submit of a key, replacing any
  earlier one. Its epoch is "now".
- **Re-arm** (`_hook_watch_rearm` by scope or `ALL`): new work restarted what
  the watchers follow, so matching recorded keys get a new epoch. Keys whose
  newest `done/` says `merged` or `closed` are skipped; only a per-key re-arm
  (`_hook_watch_rearm_key`) revives them (a reopened pull request).
- **Forget** (`_hook_watch_forget`): the item ended with nobody watching (a
  pull request merged or closed), so the key moves to `forgotten/` and its
  `blocked/` marker goes. Stop, collect, and scope or `ALL` re-arms read
  only `keys/`, so a forgotten key needs no watcher and a push does not
  revive it; a per-key re-arm does (a reopened pull request), with a new
  epoch, so earlier producer records do not satisfy it. AgentGuard never
  writes producer state to the same end: forgetting is the session's
  bookkeeping, not a result.
- **Resume** (`_hook_watch_resume`): when an ended session starts again
  (SessionStart with source `resume`, or without a source), `watch/quiet-before`
  gets the time, and Stop and collect skip every key that was a day old by then.
  What an ended session pushed long ago has mostly finished since, by hand or on
  another machine, and nothing here can tell. Those without a result are named
  once in the start's context. Newer keys are asked for as before; if the work
  finished meanwhile, one watcher run settles them. The records stay. A skipped
  key counts again when a watcher of it ends later (`exited/<key>` is newer than
  `quiet-before`; then only a result whose check started after the resume
  satisfies it, and the next resume takes this one as its date), and when it is
  recorded again or re-armed by key. A scope or `ALL` re-arm leaves skipped keys
  alone, and the reminder for the push only mentions them. A compaction, a new
  session, and a subagent's start change nothing, and neither does a
  `quiet-before` that lies ahead. Two windows on one session share it.
- **Satisfied**: a live watcher, a matching live pending file (an unscoped
  one matches every key; a scoped one matches keys recorded with exactly that
  scope, so never a key recorded with scope `-`), a `done/` record (green,
  merged, or closed) whose epoch is newer than the key's, or an `exited/`
  record with state `done` (a done result) whose epoch is newer
  than the key's. A red,
  needs-action, stalled, pending, or cut-short exit does not satisfy. All
  epoch comparisons are strict: a check that started in the key's own second
  may not have seen the work.
- **Stop** (foreground only, after extensions): an unsatisfied key gets one
  reminder on stderr per prompt per key and submit, stalls included. With
  `AGENTGUARD_WATCH_BLOCK=1` on Claude Code, a block replaces the reminder
  once per record, re-arm, or watcher exit: it is armed when no block was
  recorded since the key's latest record or re-arm, or when a trusted
  `exited/<key>` is newer (by mtime) than the last block and is not a stall
  the watcher reported (status 8, state `stall`). So a red, needs-action, or
  killed watcher exit re-arms one block (a run killed while the pull request
  was last judged stalled included), a reported stall never re-arms (it
  waits on something outside the pull request, which the agent should
  report rather than restart a watcher for), and any later Stop ends the
  turn. The block message itself carries the Claude Code background advice,
  so it survives a custom hint. Its wording is the pull-request one (push,
  green, stall) for every tool; an overlay-defined kind gets that wording
  with its own labels and hint. Every re-arm needs new work or a new watcher
  run, so blocks stay bounded. An unwritable state dir degrades a block to a
  reminder. Blocks are independent of extension blocks. A `<labels>` token
  in a tool's hint is replaced by the labels the message names.
- **Producer state off**: when the hook environment sets
  `GIT_PR_WATCH_STATE=0` (the variable that turns `git pr-watch`'s state
  files off), the Stop hook says so once per prompt instead of reminding or
  blocking for pull requests.
- **pre-bash**: a `git pr-watch --wait` or `-w` (also `git-pr-watch`, an
  interpreter running its script, or behind setsid, stdbuf, or caffeinate;
  not with `--help`) launched detached (`&`, nohup, setsid, disown) gets a
  warning on every runtime; one launched in the foreground on Claude Code
  without `run_in_background` gets a warning too. Both become blocks under
  `AGENTGUARD_WATCH_BLOCK=1`. Checked first: a watcher chained in one call
  behind a command that records or re-arms (`git push`, a `git pr-*` stack
  or create command, `gh pr create|new|ready|reopen|update-branch`, as in
  `git push && git pr-watch --wait`) gets advice to run that command in the
  foreground and the watcher alone in the background (on Pi, as its own
  foreground call), a block on Claude
  Code under `AGENTGUARD_WATCH_BLOCK=1` and a warning elsewhere: in the
  foreground the watcher dies at the tool timeout, and in the background
  post-bash sees the call before the push or the new pull request exists.
- **pre-bash, hidden exit status**: a pipe, `;`, `||`, or a later line after
  `git pr-watch --wait`, `git pr-land`, or `git pr-land-stack` (also their
  dashed forms) hands the call another command's exit status, so `| tail` or
  `; echo $?` can make a red check or a failed merge read as success. Such a
  watcher, and such a merge that runs in the background, gets a warning that
  says how to launch it next time. A background watcher on Claude Code is
  blocked instead under `AGENTGUARD_WATCH_BLOCK=1`, since nothing has run yet.
  A merge in the foreground has its output in front of the agent: only a pipe
  gets a note, once per prompt. No advice when the status still arrives:
  `&&`, a redirection, `|| exit`, `; exit $?`, `; rc=$?; ...; exit $rc`, an
  earlier `set -o pipefail`, or `; exit ${PIPESTATUS[0]}`. A command over
  8 KiB is not judged.
- Everything fails open: unreadable or untrusted state, or an unwritable
  session dir, means less enforcement, never a stuck turn.

### Exits: what satisfies and what re-arms

An opted-in block happens once per submit or watcher exit, with two
refinements. A watcher exit whose last result was green or merged (state
`done`) satisfies the key outright: in a multi-pull-request run, a pull
request that went green early keeps an old `done/` epoch after a later push,
yet the same run goes on judging it and ends with a newer green result. And
a stall exit never re-arms a block: the pull request waits on something
outside it (a review, an approval), so the agent should report the stall
instead of restarting a watcher. A red, needs-action, or killed exit does
re-arm one block, because the agent has something to fix and watch again;
the next Stop ends the turn.

### Settings

Read from the hook environment, which an agent's tool shell cannot change:

| Variable | Effect |
| --- | --- |
| `AGENTGUARD_WATCH=0` | turns recording, re-arming, forgetting, Stop checks, and launch advice off |
| `AGENTGUARD_WATCH_BLOCK=1` | Stop blocks once per record, re-arm, or non-stall watcher exit (Claude Code), and launch advice blocks (for a hidden exit status, only for a background watcher on Claude Code) |
| `AGENTGUARD_PR_WATCH_HINT` | replaces the pull-request watching advice in the post-bash reminder and the Stop message |

## Pull-request recognition (post-bash)

All of this happens only after a builtin prefilter matched a command in
command position, and only for a successful command (status 0). A call the
host runs in the background (a Claude Code `run_in_background` call, or a
shell Muse reports with `execution_state: "background_running"`) reports
before the command has done anything: it records nothing and re-arms only
through a push, which then re-arms everything (a nuisance re-arm beats a
missed one, and the producer's push-race guard covers an early check).

- **Record**: `gh pr create` or its alias `gh pr new` (not `--dry-run`),
  `git pr-open`, or `git pr-submit` (also the dashed `git-pr-*` forms; not
  `-n`, `--dry-run`, or `--help`), when the command printed a bare
  `https://<host>/<owner>/<repo>/pull/<n>` line (any host) and
  `git-pr-watch` is on `PATH`. The label is the URL.

- **`gh pr ready|reopen|update-branch`** (not `--help`, nor `ready
  --undo`): a URL argument, or `-R`/`--repo` `owner/repo` (or
  `host/owner/repo`) plus a number, re-arms that key, reviving it when
  forgotten; a bare number (a leading `#` is ignored) re-arms every recorded
  key ending in `_<n>`; a branch or no argument re-arms everything.
  `gh pr reopen` also revives forgotten keys: those ending in `_<n>` for a
  bare number, and all of them for a branch or no argument.

- **Forget**: `gh pr close`, or `gh pr merge` with `--merge`, `--squash`, or
  `--rebase` and without `--auto` or `--disable-auto` (neither with
  `--help`), forgets the pull request it names by URL or by `-R` plus a
  number. gh resolves a bare number in whatever repository it runs in, so a
  bare number forgets only when exactly one key of the session, recorded
  (open or terminal) or forgotten, ends in `_<n>` and it is open, and the
  command does not mention `GH_REPO` and the hook environment does not set
  it. A forget in error would hide checks
  nobody watches, so it also needs:
  - a call that did not run in the background;
  - a known exit status of 0: the payload's own status, or else a Claude
    Code PostToolUse that marks the call neither interrupted nor as a
    non-zero exit read as success (`returnCodeInterpretation`); Claude Code
    sends failed shell commands to PostToolUseFailure, which post-bash does
    not handle. A host that reports no status (Codex, Grok, a Muse
    call cancelled before its envelope) never forgets;
  - a status that is every command's: commands joined only by `&&`, with no
    pipe, `;`, `||`, `&`, newline, parentheses, backquote, or command
    substitution anywhere in the command text, quoted or not (a quoted `;`
    may be a `bash -c` script), and no `!` that starts the text or stands
    alone as a word; redirections such as `2>&1` are fine.

  Targets apply in command order, so `gh pr close 12 && gh pr reopen 12`
  leaves the key recorded, and a pull request the same command recorded or
  re-armed and then ended is left out of the labelled reminder (a command
  that also started checks may still get the general one once per prompt).
  A re-arm that a later merge or close of the same pull request in the same
  command ends is not made when the status proves that merge or close
  succeeded (the forget conditions above). "Ends" means a `gh pr close`, or
  a `gh pr merge` with a merge method and without `--auto`,
  `--disable-auto`, or `--help`. "The same" means the same key on both sides
  (a URL, or `-R` plus a number); a bare number, a branch, or no argument
  never matches, since what it names depends on the checkout and branch gh
  runs in, which the command can change in between. So, in a session that
  recorded it, `gh pr ready 12 -R o/r && gh pr merge 12 -R o/r --squash`
  forgets the pull request and reminds nothing. A create is always
  recorded (a proven merge or close then forgets it, so a later reopen can
  revive it). When the status does not prove the end
  (`gh pr ready 12 -R o/r | tail -1; gh pr merge 12 -R o/r --squash | tail
  -2`, where a refused merge still exits 0, or a runtime that reports no
  status), the re-arm stays with its reminder, and its pull request, when
  the session recorded or forgot it, also gets the one-shot
  `git pr-watch <url>` advice described below, once per prompt: if the
  merge went through, that publishes the merged result and the obligation
  is met without a waiting watcher. None is due when the producer already
  reports the pull request ended after it was recorded (except after a
  reopen).

  Redirections (`2>&1`, `>log`, `2> log`) are not read as a target. A
  command
  that only merges or closes gives no checks-started reminder. When its
  status is unknown, a foreground call instead recommends a one-shot
  `git pr-watch <url>` for its recorded, unambiguous targets, once per
  prompt (the advice above for an unproven end is the same). Targets from different
  repositories get separate commands, each run from its owning checkout.
  `AGENTGUARD_PR_WATCH_HINT`, when set, replaces this default advice too.
  This does not forget or change the obligation: the producer's structured
  merged/closed result confirms completion; pending and failed results leave
  it outstanding. An ambiguous bare number, an unrecorded target, or a newer
  producer result already marked merged/closed gets no reconciliation hint.
  Without a terminal, gh refuses a merge
  that names no method (`--admin` alone included) unless it merely joins a
  merge queue or finds the pull request queued or merged already, so only a
  merge method counts.

- **Push re-arm**: `git push` (not a dry run, a deletion, or `--help`, and
  not the other non-updating forms the reminder already ignores),
  `git pr-restack`, or `git pr-sync-stack` (not `-n`, `--dry-run`,
  `--no-push`, or `--help`), and only once the session recorded something.
  Its stdout and stderr are parsed:
  - each `To <url>` block (human or porcelain format, `\r` stripped) counts
    only with at least one successful non-tag update line (flags ` `, `+`,
    `*`; `[new tag]` and `refs/tags/` ignored);
  - a block's scope is the URL path's last two components, split on `/` or
    `:` (so `git@alias:owner/repo.git` works), `.git` and trailing `/`
    removed, lowercased;
  - counted scopes that match recorded scopes re-arm those; a counted block
    matching none re-arms recorded scopes ending in `_<repository>` (a fork
    keeps the repository name);
  - with no `To` block and no `Everything up-to-date`, a successful command
    with blank output (a quiet or redirected push or stack command) re-arms
    everything, and so does a `git push` with other output; a stack command
    that printed something else (it said it had nothing to push) re-arms
    nothing;
  - up-to-date, rejected-only, tag-only, and failed pushes re-arm nothing.

- **Reminder**: one per post-bash call. Whenever it recorded or re-armed, it
  recommends `git pr-watch --wait <labels>`, one command per repository
  because the command accepts only pull requests of the checkout it runs in
  (or `AGENTGUARD_PR_WATCH_HINT` instead), every time: each record or re-arm
  is new work. A `<labels>` token in `AGENTGUARD_PR_WATCH_HINT` is replaced
  by the labels here (and by `<pr>` in the general reminder, which knows
  none), as at Stop. Otherwise (nothing recorded or re-armed, or only a push
  summary or URL in the output of an indirect command) the general reminder
  fires once per prompt per command or output: it names
  `AGENTGUARD_PR_WATCH_HINT` when set, else `git pr-watch --wait <pr>` with
  the runtime's background advice when `git-pr-watch` is on `PATH`, else
  `gh pr checks <pr> --repo <owner/repo> --watch --fail-fast`. On Codex the
  default reminder and the saved Stop hint prefer a pull-request MCP watcher
  when the turn has one. The shell fallback still gives the command to run.
  An explicit hint or extension watcher command takes precedence. Claude
  Code uses its native background completion with `run_in_background: true`.
  Pi's shell has no background mode and no default timeout, so on Pi every
  text names a watcher alone in the foreground, without a timeout.

### Repositories without CI

No setting is needed: pull requests in a repository without CI are recorded
and re-armed like any other. `git pr-watch` reports such a pull request
`done` (reason `no-ci`) once it is mergeable with a `CLEAN` (or
`HAS_HOOKS`) merge state, writing a `green` `done/` record and a `done`
`exited/` record, which satisfy the key like any green result. A pull request
it holds `BLOCKED` or `BEHIND` (a required review or check), older producers,
and producers that read checks through the Actions API report "no checks"
instead and stall after their grace period: the record or re-arm still arms
its one opted-in Stop block, and the stall never re-arms it.

## API for hook extensions

Load the helpers with `_hook_load_watch` (engine), `_hook_load_watch_github`
(engine plus GitHub helpers), or `_hook_load_gh_helpers` (GitHub helpers
alone; `_hook_gh_watch_pass` loads the engine when it needs it) from
`hook-helpers.sh`. All functions return instead of exiting and are `set -u`
clean; all but the classifier-based ones (marked Bash 4) run under Bash 3.2.

| Function | Purpose |
| --- | --- |
| `_hook_watch_record <tool-dir> <key> <scope\|-> <argv-basename> <label> <hint>` | record new work; `<hint>` is free text telling the agent how to start a watcher, with an optional `<labels>` token |
| `_hook_watch_rearm <tool-dir> <scope>... \| ALL` | re-arm by scope; prints the labels it re-armed, and with a leading `?` those from before a resume that it left alone |
| `_hook_watch_rearm_key <tool-dir> <key>` | re-arm one key, reviving a terminal or forgotten one; prints its label |
| `_hook_watch_forget <tool-dir> <key>` | forget a recorded key whose item ended unwatched; succeeds when it did, with its label in `_HOOK_WATCH_KEY_LABEL` (meaningful only then); a key not recorded, or a failed move, stays as it was |
| `_hook_watch_list <tool-dir> [forgotten]` | prints `<key> <scope> <terminal\|open>` per recorded key; with `forgotten`, also `<key> <scope> forgotten` per forgotten key not recorded again |
| `_hook_watch_collect` | fills `_HOOK_WATCH_UNMET` with `<tool-id> <key>` entries |
| `_hook_watch_claim_block <tool-dir> <key>` | claims the one Stop block per record or re-arm |
| `_hook_watch_launch <option>[\|<option>...] <command> [<subcommand>]` | pre-bash only (needs the command classifier): whether the command runs a watcher with one of the options; sets `_HOOK_WATCH_DETACHED` |
| `_hook_status_advice <resolver> <key>` | pre-bash only (needs the command classifier; load it with `_hook_load_hidden_status`): the hidden exit status advice above for an extension's own tools and wrappers, see below |
| `_hook_gh_pr_key_scope <url>` | prints `<key> <scope>` for a pull-request URL and sets `_HOOK_GH_PR_KEY`, `_HOOK_GH_PR_SCOPE`, `_HOOK_GH_PR_NUMBER` |
| `_hook_gh_watch_pass <command-text> <output> <status\|-> <background\|-> [<watch-command>]` | Bash 4. The post-bash watch pass, the same code post-bash runs on the agent's own command: judges `<command-text>` (lines of shell) and, for a successful command, records created pull requests from the bare URL lines in `<output>`, re-arms after `gh pr ready\|reopen\|update-branch` and pushes (a push is also parsed with the hook payload's stderr), forgets after `gh pr merge\|close` under the conditions above (`AGENTGUARD_CMD_TRIMMED` must pass the same command-text check as `<command-text>`), and reminds as described above. `<status>` and `<background>` (`1` or `0`) may be `-` to read them from the hook payload. A `<status>` the caller passes counts as known, so a `0` lets a merge or close forget: pass `-` unless you know the unwrapped command's own exit status. `<watch-command>` (default `git pr-watch --wait`) is what the reminders and the stored hint recommend; recording still needs `git-pr-watch` on `PATH`. Fails, doing nothing, when the text runs no command that starts checks and none that ends a pull request it names (see Forget); such a merge or close alone gives no checks-started reminder, but unknown or unproven status may produce the one-shot reconciliation advice described above. Skips the general reminder when `_HOOK_GH_WATCH_REMINDED` is already set. Sets `_HOOK_GH_WATCH_LABELS` (labels recorded or re-armed), `_HOOK_GH_WATCH_PASS_REMINDED` (this call reminded; reset at entry), and `_HOOK_GH_WATCH_REMINDED` after any reminder and when it decided none is due (checks started only by re-arms a proven merge or close in the same command then ended) |
| `_hook_gh_watch_chain <variable>` | pre-bash only (needs the command classifier): stores in the named variable the first command in the hook's command that records or re-arms a pull request (`git push`, `git pr-open\|pr-submit\|pr-restack\|pr-sync-stack`, `gh pr create\|new\|ready\|reopen\|update-branch`) and succeeds; fails when there is none. Lets an extension advise against chaining a watcher behind such a command |
| `_hook_gh_checks_reminder [<watch-command>]` | the general reminder alone (hint, else the watch command when it can run, else `gh pr checks`); sets `_HOOK_GH_WATCH_REMINDED`; callers de-duplicate (see the contract below) |
| `_hook_gh_push_scopes <output> <command>` | prints the recorded scopes a successful push re-arms, `ALL`, or nothing. `<command>` decides two things: a dry-run, delete, `--no-push`, or help word means nothing re-arms, and only a command with a `push` word re-arms `ALL` when it printed output but no `To` block (blank output re-arms `ALL` for any command). Its words are split on whitespace without honoring quotes, so `-o 'x -n'` reads as `-n` |

An extension that runs pull-request commands through a wrapper should hand
the unwrapped commands to the watch pass, which keeps it in step with
post-bash:

```bash
_hook_load_gh_helpers &&
  _hook_gh_watch_pass "$unwrapped" "$_stdout" - - "wrapper watch"
```

The contract with an extension:

- The pass emits its own reminders (the labelled one after a record or
  re-arm, every time; otherwise the general one, once per prompt per
  command text), so the extension adds none of its own for those commands.
- post-bash judges the agent's own command before extensions run, and its
  output-evidence reminder (a push summary or pull-request URL in an
  indirect command's output, which a wrapper prints) runs after them, and
  only when no PR checks reminder was given yet in the hook process: a
  wrapped push gets one reminder, the pass's.
- `_HOOK_GH_WATCH_REMINDED` means the command's reminder is handled: set by
  every PR checks reminder, the base's and the pass's, by a pass that
  skipped its general reminder as a repeat within the prompt, and by a pass
  that decided no reminder is due (see the `_hook_gh_watch_pass` row), and never
  reset within the hook process; the pass and post-bash's output path skip
  their general reminder when it is set. `_HOOK_GH_WATCH_PASS_REMINDED` says
  whether the last call itself reminded (reset at entry, unset for such a
  repeat), and
  `_HOOK_GH_WATCH_LABELS` which pull requests it recorded or re-armed.
- A caller of `_hook_gh_checks_reminder` de-duplicates it itself, as post-bash
  does: `_hook_once_per_prompt "pr-checks-<cksum of a stable key>"`, the key
  being `command:<text>` for a command and `output:<evidence lines>` for
  output.

The lower-level helpers remain for other cases. An extension that records
by itself uses `_hook_gh_pr_key_scope` plus:

```bash
_hook_watch_record "$_HOOK_GH_PR_TOOL_DIR" "$_HOOK_GH_PR_KEY" \
  "$_HOOK_GH_PR_SCOPE" "$_HOOK_GH_PR_WATCH_ARGV" "$label" "$hint"
```

One that wraps a push re-arms with the output of `_hook_gh_push_scopes`
passed to `_hook_watch_rearm "$_HOOK_GH_PR_TOOL_DIR"`. An overlay-defined
kind uses its own tool dir, keys (`EXAMPLE-12`, say), scope or `-`, and
watcher basename.

### Hidden exit status: other tools and wrappers

pre-bash itself speaks only for the `git pr-*` tools in command position. An
extension adds its own tools with their traits, gives the simple commands of
the call, and says with a resolver which of them run a tool of the list:

```bash
_example_tool() {
  local text="${_HOOK_STATUS_FRAGMENTS[$1]}"
  case "$text" in
    example-wait*) _hook_status_tool "$text" ;;
    'via '*)
      _hook_status_tool "${text#via }" || return 1
      _HOOK_STATUS_NAME="via $_HOOK_STATUS_NAME"
      ;;
    *) return 1 ;;
  esac
}
_hook_load_command_classifier && _hook_load_hidden_status || return 0
_hook_status_add_tool example-wait wait,poll
_HOOK_STATUS_FRAGMENTS=()
while IFS= read -r fragment; do
  [ -z "$fragment" ] || _HOOK_STATUS_FRAGMENTS+=("$fragment")
done < <(_hook_executable_fragments "$AGENTGUARD_CMD_TRIMMED")
_hook_status_advice _example_tool example-note
```

- `_hook_status_tool <command>` succeeds when the simple command runs a tool of
  the list in a form that is judged, and sets `_HOOK_STATUS_WORD` (its name in
  the list) and `_HOOK_STATUS_NAME` (the name in the advice), which the resolver
  may change. A resolver must refuse a `git pr-*` tool without a wrapper, or the
  call gets two messages.
- The traits are explained in `hidden-status.sh`: `wait` (a watcher, judged with
  `--wait` or `-w`), `poll` (without it too), `block` (a background launch on
  Claude Code is blocked even without `AGENTGUARD_WATCH_BLOCK=1`), `act` (never
  told to run again), and `result` (an `act` tool that ends with a `result:`
  line).
- `<key>` limits the note about a pipe to one per prompt. Nothing is said when a
  guard already blocked the call, when this advice warned about it already (an
  extension speaks before pre-bash itself), or under `AGENTGUARD_WATCH=0`. The
  limits of 8 KiB and two seconds hold for pre-bash itself; an extension sets
  its own.
- `_hook_fragment_place <array> <index>` finds a simple command in the text of
  the call and stores what stands before and after it in `_HOOK_FRAGMENT_BEFORE`
  and `_HOOK_FRAGMENT_AFTER`.

## Documented gaps

- Codex subagents run as their own sessions, so their pushes are enforced at
  their own Stop, not the parent's.
- A producer started through Claude Code's `run_in_background` is not recorded
  as such; only its watcher files count. A pull-request creation run that
  way reports to post-bash before it has run, so it is not recorded, and a
  `gh pr ready|reopen|update-branch` run that way does not re-arm; a push run
  that way re-arms everything.
- A command that fails after pushing or printing a pull-request URL (a
  PostToolUseFailure event) neither records nor re-arms. Muse reports every
  failed command that way (its `error` string carries the result), so
  post-bash never sees a failed Muse command at all.
- A Codex command that outlives the shell tool's `yield_time_ms` keeps
  running as a polled session and gets no PostToolUse, so a long push or
  pull-request creation there neither records nor re-arms.
- On a host without `/proc` and without a `ps` that can report a live
  process's command line, liveness cannot be probed: any watcher file whose
  pid is alive (or, with no `ps` at all, any watcher file) then counts as a
  live watcher (fail open).
- Indirect pushes (a script, or a `git push` mixing deletions and updates in
  one refspec list) do not re-arm; the general reminder still fires on their
  printed summary.
- A renamed repository's push matches neither its recorded scope nor its
  repository part, so it does not re-arm. The repository-part fallback
  compares the scope's tail, so a push to a fork `me/r` also re-arms a
  recorded `alice_my_r` (a nuisance re-arm, never a missed one).
- `gh --repo owner/repo pr ...` (the long option before `pr`) is not
  recognized as a pull-request command; `-R` and `--repo=` are.
- Checks for the same commit reported by another pull request count toward
  `done/` as the producer judges them.
- A custom `XDG_STATE_HOME` that the agent runtime scrubs from the hook
  environment cannot be seen; the engine then reads only
  `$HOME/.local/state`.
- A push to a bare URL (rather than a configured remote) skips the producer's
  push-race guard.
- A re-arm while the producer state cannot be trusted (a symlinked or foreign
  component) cannot tell terminal keys apart, so it re-arms them too; the
  Stop check then enforces nothing for that tool anyway.
- A merged or closed record from an earlier lifetime of a pull request makes
  scope and `ALL` re-arms skip it until a per-key re-arm (such as
  `gh pr reopen <url>`) revives it.
- Same owner, repository, and number on two GitHub hosts share a key.
- The Stop reminder goes to stderr. Claude Code shows a successful Stop's
  stderr only in its transcript view, and the model never sees it; the
  post-bash reminder is the model-visible one. Opt into
  `AGENTGUARD_WATCH_BLOCK=1` for a model-visible Stop.
- A Stop during a watcher's startup, before it has written its pending file,
  sees no watcher.
- Sessions keyed by a process id (runtimes without a session id) can inherit
  an earlier session's records when the id is reused.
- The producer prunes `done/` and `exited/` records after 30 days, so a key
  recorded in a session active longer than that can read as unwatched.
- A symlinked state root, or any symlinked component under it, turns
  enforcement off for the tool (fail open).
- When the producer writes nothing (a sandbox that denies its state dir, or
  `GIT_PR_WATCH_STATE=0` set only in the agent shell, not the hook
  environment), the engine reminds about pull requests it cannot see being
  watched.
- Another session's watcher run satisfies this session's key: the pull
  request was watched, whoever watched it.
- Codex payloads carry no exit status, and a cancelled Muse call with empty
  output reads as status 0, so either can re-arm everything on a quiet push
  or revive a terminal key after a failed `gh pr reopen` (nuisance re-arms,
  never missed ones). Reminders for those unknown-status calls say checks
  may have started, rather than asserting success. Neither forgets on a
  merge or close: a one-shot `git pr-watch <url>` query can publish the
  authoritative merged/closed result without starting a waiting process.
- A merge or close by branch or with no argument (the current branch's pull
  request), with an ambiguous bare number, through a script or another tool,
  or chained other than by `&&` forgets nothing: the gate stays until a
  watcher reports the pull request merged or closed. `git pr-land` from
  git-tools is one such tool; it runs that one-shot `git pr-watch` itself
  after the merge, so its merge publishes the merged result.
- A bare number names a pull request of whatever repository gh runs in. A
  merge or close of another repository's pull request (one this session
  never recorded) whose number matches the session's one open key of that
  number forgets that key.
- `gh pr merge --delete-branch` can merge and then fail to delete the local
  branch (in a linked worktree, checking out the base branch fails while
  another worktree has it); the non-zero exit forgets nothing.
- On a branch with a merge queue, `gh pr merge` with a merge method and
  without `--admin` (which bypasses the queue) or `--delete-branch` (which
  gh refuses there) only adds
  the pull request to the queue, or enables auto-merge while its checks run,
  and a merge of a pull request already in a queue exits 0 whatever its
  options (`--admin` and `--delete-branch` included). Neither says so unless
  gh writes to a terminal. Both are forgotten anyway (and a same-key
  re-arm earlier in an `&&` chain is not made), so a queue that later
  rejects the pull request reminds nobody. Telling them apart would take
  parsing gh's display text or asking GitHub; AgentGuard does neither.
- Localized git translates `[new tag]`, so a localized tag-only push counts as
  a branch update and re-arms (a nuisance re-arm).
- Truncated output (`| head -1`, `| tail -n 3`) can lose the `To` block and
  with it a re-arm.
- Another mention of the watcher on the launch line, in a heredoc or in
  another command (`echo git pr-watch & git pr-watch --wait 12`), can make a
  real foreground launch read as detached (it matters only under
  `AGENTGUARD_WATCH_BLOCK=1`).
- The reminder groups labels by scope, not host, so pull requests of
  same-named repositories on two hosts share one suggested command.
- Launch advice is a heuristic: it does not see a detached watcher inside
  `bash -c '...'` or `{ ...; } &`, and an `&` inside `$(...)` or ANSI-C
  quoting on the launch line can read as backgrounding. A launch line over
  8 KiB is not checked for `&` at all (fail open, to stay inside the
  classification deadline); nohup, setsid, and disown are still seen.
