---
title: "Claude Code Usage and Best Practices"
category: operation
tags: [claude code, ai, best practice, productivity, skills, plugins, workflow]
---

* TOC
{:toc}

# 1. Overview

Notes on using Anthropic's Claude Code CLI for day-to-day engineering work:
how to configure it (`CLAUDE.md`, tool allowlist, MCP servers, custom slash
commands), workflows that work in practice (Explore-Plan-Code-Commit, TDD
loop, screenshot-iterate, codebase Q&A, headless mode), and how plugins are
structured. The content is curated from Anthropic's own guidance and
community sources — links are inline so the original sources stay the
authority for anything that changes.

> Primary sources:
> - [Claude Code docs](https://docs.anthropic.com/claude-code)
> - [Claude Code: Best practices for agentic coding](https://www.anthropic.com/engineering/claude-code-best-practices) — Anthropic engineering blog
> - [awesome-claude-code](https://github.com/hesreallyhim/awesome-claude-code) — curated commands/files/workflows
> - [Claude Code Spec Workflow](https://github.com/pimzino/claude-code-spec-workflow#readme)
> - [How to Build Your Own Claude Code Plugin (Complete Guide)](https://agnost.ai/blog/claude-code-plugins-guide/)

# 2. Usages

Concrete recipes that come up often. Each one names the exact files,
flags, and prompt patterns rather than gesturing at the idea.

![Claude command cheat sheet](/assets/images/claude-code-command.jpg)

*Cheat sheet by Swadesh Kumar. Most entries are prompt-intent keywords
(`/brainstorm`, `/tldr`), not built-in Claude Code slash commands —
only a few (`/clear`, `/memory`, `/review`, …) ship with the CLI.*

## 2.1 Subagents: use cases and exact commands

A subagent is a separate Claude invocation with its own context window,
its own tool allowlist, and its own system prompt. The main session
dispatches it via the `Task` (a.k.a. `Agent`) tool and gets back a
single summary message — the agent's intermediate tool output never
touches the main context. That property is what makes subagents
worthwhile: they protect the main window from logs, search results,
and long file reads.

**When to reach for one**

- *Open-ended code search* across many files ("where is X handled?",
  "find every caller pattern of Y"). Use the built-in `Explore` agent
  — read-only, fast, won't pollute main context with file dumps.
- *Independent parallel work* — two refactors that don't share state,
  a research task plus a code change. Dispatch in one message with
  multiple `Task` calls so they run concurrently.
- *Verification / second opinion* — have one agent implement, another
  review the diff. The reviewer starts cold, so its read is genuinely
  independent.
- *Heavy-context one-shots* — auditing a large PR, summarizing a long
  log, ingesting a paper. The agent returns a digest; you keep the
  digest, not the raw input.

**Where subagents live**

Per-project: `.claude/agents/<name>.md`. User-global:
`~/.claude/agents/<name>.md`. The file is a markdown body (the
agent's system prompt) plus YAML frontmatter:

```markdown
---
name: pr-reviewer
description: Use proactively after a logical chunk of code is written, before opening a PR. Reviews staged + unstaged diff for correctness and project conventions.
tools: Bash, Read, Grep, Glob
---

You are a meticulous code reviewer for this repository.
Steps you must follow:
1. Run `git diff HEAD` to get the full change.
2. Cross-check against CLAUDE.md conventions.
3. Report findings as a punch list, severity-tagged.
Do not edit files.
```

The `description` field is what Claude's auto-dispatcher matches
against — write it like a routing label, not a tagline. Restrict
`tools:` to the minimum the agent actually needs; omitting the field
grants all tools.

**Slash commands and prompts**

- `/agents` — list, create, edit, and delete agents from the chat.
  Easier than hand-editing the YAML when you're prototyping.
- Explicit dispatch in a prompt: *"Use the `pr-reviewer` subagent to
  audit the staged diff and return a punch list."* Claude will spawn
  it through the `Task` tool.
- Parallel dispatch — ask in one message: *"In parallel, dispatch
  `Explore` to find all callers of `foo()`, and `Plan` to outline a
  refactor that removes the third argument."* Claude sends both
  `Task` calls in a single tool block, and they execute concurrently.

**Headless invocation**

For CI or scripted pipelines, headless mode picks the agent the same
way an interactive session does — through the prompt's wording:

```bash
claude -p "Use the pr-reviewer subagent to review the diff against origin/master; \
emit findings as JSON" \
  --output-format stream-json
```

## 2.2 Use Claude Code with git worktrees

Worktrees let you run several Claude sessions on the same repository
at the same time, each on its own branch, sharing one `.git`
directory. This is the lightweight version of "have multiple checkouts
of your repo" — no second clone, no duplicated object database.

**Bootstrap a worktree session**

```bash
# from the repo root
git worktree add ../myrepo-featX -b feat/X        # new branch
# or attach to an existing branch:
git worktree add ../myrepo-fix-Y fix/Y

cd ../myrepo-featX
claude                                            # one Claude session per worktree
```

Open each worktree in its own terminal (or `tmux` pane). The sessions
are fully independent: separate context windows, separate `/clear`
state, separate tool histories. You can have one driving a refactor
on `feat/X` while another investigates a regression on `fix/Y`.

**When it shines**

- *Trying two approaches to the same problem* — branch A and branch B
  in parallel worktrees, compare diffs, keep the winner.
- *Long-running task + interactive work* — kick off a slow refactor in
  worktree #1, keep coding in worktree #2 without waiting.
- *Subagent fan-out across worktrees* — main session in the primary
  checkout dispatches subagents into worktrees so each one operates
  on an isolated working tree.

**Cleanup**

```bash
git worktree remove ../myrepo-featX           # safe: refuses if dirty
git worktree prune                            # drop stale entries
```

The `superpowers:using-git-worktrees` skill automates the bootstrap
when starting feature work that needs isolation. The Agent tool also
accepts `isolation: "worktree"` to spawn a subagent into a fresh
temporary worktree — useful when a subagent's edits should not race
the main session's working tree.

## 2.3 Agent teams: multi-agent orchestration

> Official references:
> - [Orchestrate teams of Claude Code sessions](https://code.claude.com/docs/en/agent-teams) — Claude Code docs: the *native, experimental* Agent teams feature (lead + teammates, shared task list, mailbox messaging, in-process vs. split-pane display, dedicated hooks). Requires `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1` and Claude Code v2.1.32+.
> - [Create custom subagents](https://docs.anthropic.com/en/docs/claude-code/sub-agents) — Claude Code docs: subagent file shape, frontmatter (`name`, `description`, `tools`), built-in agents (`Explore`, `Plan`, `general-purpose`), invocation rules. Subagent definitions can be reused as teammate roles.
> - [How we built our multi-agent research system](https://www.anthropic.com/engineering/multi-agent-research-system) — Anthropic engineering write-up on the deep-research multi-agent system; the closest thing to a production orchestration case study.
> - [Claude Code Advanced Patterns: Subagents, MCP, and Scaling to Real Codebases](https://www.anthropic.com/webinars/claude-code-advanced-patterns) — Anthropic webinar covering subagent + MCP composition at scale (deck linked from the page).

### 2.3.1 Motivation

An *agent team* is a set of specialized subagents — planner,
explorer, implementer, reviewer — that one coordinator dispatches and
integrates. Each member sees only its own narrow slice of context,
so the team can handle work that would overflow a single session's
budget.

Three things this buys you: a reviewer with no `Write` tool
*cannot* "fix" code it doesn't understand; an `Explore` agent that
reads 200 files returns one paragraph, not 200 files; two
independent investigations run in parallel rather than serially.
The coordinator stays small because it sees digests, not raw tool
transcripts.

### 2.3.2 How to start the agents

Three mechanisms, ordered from most autonomous to most manual.

**In-session, via the `Task` tool.** The main Claude session spawns
subagents through `Task` calls; agents run inside the same Claude
process, each with its own isolated context window. The simplest
path is to just ask in prose:

> *"In parallel, dispatch `Explore` to map callers of `foo()` and
> `Plan` to sketch a refactor. Return one digest each."*

Multiple `Task` calls in a single message run concurrently;
sequential calls form a pipeline. Built-in agents (`Explore`,
`Plan`, `general-purpose`) cover most needs; custom roles live in
`.claude/agents/<name>.md` (shape covered in *Subagents* above).
This path is **fully autonomous**: dispatch routing is driven by
each agent's `description:` field and the main session selects,
spawns, and integrates without human intervention.

**Cross-process, via the native Agent teams feature.** Claude Code
v2.1.32+ ships an experimental `Agent teams` mode: a *lead* session
coordinates multiple *teammates*, each its own full Claude Code
instance with its own context window and the project's `CLAUDE.md`
loaded. Unlike subagents, teammates can message each other directly
through a built-in mailbox and self-claim work from a shared task
list. Enable it once in `~/.claude/settings.json`:

```json
{
  "env": { "CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS": "1" }
}
```

Then just ask the lead to spawn a team in prose:

> *"Create an agent team to review PR #142: one teammate on
> security, one on performance, one on test coverage. Have each
> review and report findings."*

The lead spawns teammates, assigns or lets them self-claim tasks,
and synthesizes results. Display mode defaults to `"auto"` —
split panes when you're already inside tmux or iTerm2, in-process
(one terminal, Shift-Down cycles teammates) otherwise. Set
`teammateMode` to `"tmux"` (or pass `--teammate-mode tmux`) to
force split-pane; the docs flag known OS limits on tmux split-pane
and recommend `tmux -CC` in iTerm2 as the smoothest entrypoint.
Quality gates wire in through three dedicated hooks: `TeammateIdle`,
`TaskCreated`, `TaskCompleted`. Subagent definitions in
`.claude/agents/*.md` double as teammate types — reference one by
name in the spawn prompt to reuse its `tools:` allowlist and
`model:`. Two caveats here: `skills` and `mcpServers` frontmatter do
*not* carry over to a teammate, and the definition body is
*appended* to the teammate's system prompt rather than substituted.

This is the right cross-process path on v2.1.32+ unless the
experimental flag is off-limits or the documented limitations bite
(no nested teams, the lead cannot be transferred, in-process
teammates don't survive `/resume` or `/rewind`).

**Cross-process, hand-rolled via tmux.** For pre-v2.1.32 deployments,
environments where the experimental flag is forbidden, or topologies
the native feature doesn't yet support (long-running watchers
sharing a pane with workers, custom out-of-band scratchpads), the
older recipe still works: one `claude` process per role, each in its
own tmux pane, manager dispatches with `send-keys`.

```bash
tmux new -s team
# split into manager + workers
tmux split-window -h -t team
tmux split-window -v -t team
# launch claude in each pane
tmux send-keys -t team.0 "claude" Enter   # manager
tmux send-keys -t team.1 "claude" Enter   # worker 1
tmux send-keys -t team.2 "claude" Enter   # worker 2
```

This path is **only semi-autonomous**. The human builds the
topology once (creating panes, launching workers) and tells each
Claude its role — the manager's prompt or `CLAUDE.md` overlay names
the worker panes and the dispatch protocol; each worker's overlay
says it receives tasks via stdin and emits a completion sentinel.

A minimal scaffolding looks like this. Manager overlay
(`.claude/CLAUDE.team-manager.md`, or just inlined into the boot
prompt):

```markdown
You are the team manager. Worker Claude sessions run in tmux panes
`team.1` and `team.2`. Dispatch tasks with `tmux send-keys -t
team.<N> "<prompt>; echo __DONE_<rand>__" Enter`, then poll with
`tmux capture-pane -p -t team.<N> -S -500` until the sentinel
appears. Integrate worker digests; never paste their raw output
into your reply. If a worker pane stays unresponsive past a
reasonable timeout for the task, report it rather than retrying
blindly.
```

Worker overlay:

```markdown
You are a worker in a tmux-based agent team. Tasks arrive on your
stdin as plain prompts. Do the work, print a digest as your final
output, then print the literal `__DONE_<token>__` sentinel that
was included in the prompt. Do not ask follow-up questions; if a
task is ambiguous, make the best assumption, note it in your
digest, and finish.
```

Both panes also need `tmux` on the `Bash` allowlist. Add to
`.claude/settings.json`:

```json
{
  "permissions": {
    "allow": ["Bash(tmux:*)"]
  }
}
```

Without that line every `tmux send-keys` and `tmux capture-pane`
call prompts the manager for permission — the dispatch loop grinds
to a halt.

After that scaffolding is in place, the manager dispatches
autonomously through `Bash` calls to `tmux` (protocol detailed in
*How the agents communicate* below).

A useful packaging pattern is to wrap the bootstrap in a one-shot
script (`team-up.sh` creates the panes, launches the workers, and
drops the overlays into place) and the dispatch loop in a custom
slash command, so the human is out of the loop once the team is
live. Open-source wrappers such as [smtg-ai/claude-squad](https://github.com/smtg-ai/claude-squad)
automate roughly this.

Reach for the hand-rolled path only when the native feature is
unavailable. A tmux pane crash loses the worker's context window
with no way to recover, and the manager has to address every
worker by its exact pane id, so one rename breaks the pipeline —
problems the native feature avoids by managing pane identity and
teammate lifecycle for you.

### 2.3.3 How the agents communicate

The transport differs by mechanism, but one rule spans all three:
hand off digests, never raw transcripts. The whole point of the
team is to keep each member's window small.

**In-session — digest hand-off.** Every `Task` call returns one
message: the subagent's digest. The coordinator either passes that
digest into the next `Task` (pipeline), merges digests from parallel
calls (fan-out + fan-in), or loops two agents over a shared artifact
like a diff (adversarial review). If you catch yourself piping a
file dump between agents, the boundary is in the wrong place.

**Native Agent teams — mailbox + shared task list.** Teammates send
messages to each other (or to the lead) by name, and the runtime
delivers them automatically — no polling. The shared task list is
the second channel: any teammate can claim an unblocked task with
file-locked semantics (no race), mark it in-progress, then complete.
Idle teammates notify the lead on their own. Team config lives at
`~/.claude/teams/<name>/config.json` and tasks at
`~/.claude/tasks/<name>/` — both managed by Claude Code; don't
hand-edit. Known limitations are listed in the docs: no nested
teams, the lead is fixed for the team's lifetime, in-process
teammates don't survive `/resume` or `/rewind`.

**Hand-rolled tmux — send-keys + capture-pane + sentinel.** Two
transports, both polled, neither shared-memory:

- *Inject a prompt into a worker's stdin* — the manager pane runs
  `tmux send-keys -t team.1 "<prompt>" Enter`.
- *Read the worker's reply* — `tmux capture-pane -p -t team.1 -S -200`
  dumps the worker pane's last 200 lines back to the manager.

`send-keys` is fire-and-forget, so the manager needs a printable
sentinel to know the worker actually finished:

```bash
MARK="__DONE_$RANDOM__"
tmux send-keys -t team.1 "<your prompt>; echo $MARK" Enter
# poll capture-pane every couple of seconds until $MARK appears
```

Without a sentinel the manager reads truncated output mid-run and
acts on garbage.

**Shared scratchpad for large payloads (hand-rolled tmux).** When a
hand-off is bigger than fits cleanly into a `send-keys` invocation —
a long plan, a file list, a diff — write it to a path both panes
agree on (`/tmp/claude/<run-id>/handoff-N.md`) and pass only the
*filename* through `send-keys`. The worker reads the file directly.
This also makes the hand-off resumable: the file survives if a pane
crashes.

## 2.4 Unattended runs: `/loop` and `/goal`

Both turn a one-shot session into something that keeps running on its
own. `/loop` repeats work on a schedule; `/goal` keeps a single run
going until a condition holds. They are the unattended-operation
primitives — pair them and Claude drives toward a target without you
approving each turn.

**`/loop` — repeat a prompt, two modes**

- *Cron mode (fixed interval)* — `/loop 5m /foo` runs the command or
  prompt every five minutes on a schedule. Use it for recurring
  chores: poll CI status, re-run a flaky test, sweep for newly-filed
  issues.
- *Dynamic mode (self-paced)* — `/loop <prompt>` with no interval: the
  whole input is the prompt and Claude picks its own delay before the
  next tick — longer when it is waiting on something slow, shorter when
  there is work queued. Use it when the cadence follows the task, not
  the clock.
- Iterations run inside the same session, so earlier context carries
  across ticks — unlike a subagent, which starts cold every time.

Worked example — link-rot sweep over this blog, in dynamic mode:

```
/loop Read the three most recent posts under _posts/. Check every
elixir.bootlin.com and man7.org link with `curl -sI`; for any that
return 404 or 301, find the current stable URL and fix it in place.
Report the diff each tick.
```

No interval, so Claude pulls a post, runs the (slow) network checks,
then self-paces the next tick; the carried context means it remembers
which posts it already swept.

**`/goal` — a stop condition Claude checks before it ends**

- `/goal <condition>` sets a target; Claude re-checks it before
  stopping and keeps working if it is not met yet. `/goal clear`
  removes it.
- Best with a mechanically checkable condition — *"all tests green"*,
  *"no `TODO(perf)` left under `src/`"*, *"the benchmark prints under
  200ms"* — not a vague *"make it good"* the agent can't evaluate.
- Trusted-workspace only, and it needs hooks enabled
  (`disableAllHooks` or safe mode disables it).

Worked example — gate a session on a clean Jekyll build:

```
/goal `bundle exec jekyll build` finishes with zero warnings and _site/
contains the rendered claude-code-usage post
```

Then keep working normally ("fix the Liquid error in the TOC include").
After each edit Claude re-runs the build, re-checks the condition, and
refuses to stop until it actually holds — exit status plus a file
existing is something it can test, which is what makes the goal
reliable. `/goal clear` cancels it.

**Combine them**

- `/goal all integration tests pass` plus `/loop fix the next failing
  test, then run the suite` runs the TDD loop unattended and stops the
  moment the suite is green — instead of pausing for approval after
  every fix.
- Division of labour: `/loop` decides *when* the next iteration fires,
  `/goal` decides *whether* there should be one at all.

## 2.5 Hooks: shell commands wired into the agent loop

> Official reference:
> - [Hooks reference](https://docs.anthropic.com/en/docs/claude-code/hooks) — Claude Code docs: full event list, matcher syntax, JSON I/O schema, decision-control fields.

Hooks are shell commands the Claude Code harness runs at fixed
lifecycle events: when a tool is about to execute, when it finishes,
when the assistant's turn ends, when the user submits a prompt, when
a session starts, and so on. They are configured in
`.claude/settings.json` (project, checked into git) or
`~/.claude/settings.json` (user-global) — *not* in `CLAUDE.md`, which
is just instructions to the model and cannot enforce anything.

The distinction that matters: hooks run *outside* the model. They
execute even if Claude "decides" not to call them. That is what makes
them the right tool for enforcement — formatting on save, blocking
edits to sensitive paths, audit logging — anywhere "trust the model
to remember" is too weak.

**Event cadences**

- *Per session* — `SessionStart`, `SessionEnd`. Bootstrap or
  tear-down: load secrets, warm a cache, dump a summary.
- *Per turn* — `UserPromptSubmit`, `Stop`, `StopFailure`,
  `Notification`. React to user input or end-of-turn state (the
  tmux-status-yellow trick uses `Stop`).
- *Per tool call* — `PreToolUse`, `PostToolUse`. Fire inside the
  agentic loop, on every tool invocation that matches the matcher.

**Schema**

```json
{
  "hooks": {
    "PostToolUse": [
      {
        "matcher": "Edit|Write",
        "command": "prettier --write \"$CLAUDE_FILE_PATHS\" 2>/dev/null || true"
      }
    ],
    "PreToolUse": [
      {
        "matcher": "Bash",
        "command": "/path/to/scripts/block-dangerous-bash.sh"
      }
    ],
    "Stop": [
      { "command": "tmux set -t claude status-style bg=yellow" }
    ]
  }
}
```

The matcher is a regex against the tool name (`Edit`, `Write`,
`Bash`, `Read`, …); omit it to match every tool of that event.
Context is delivered to the hook as JSON on stdin — full schema in
the docs reference linked above.

**Decision control**

A `PreToolUse` hook can *block* the tool: exit non-zero with a JSON
body like `{"decision": "block", "reason": "…"}` and the call is
denied; the model sees the reason and adjusts. This is how you
enforce "no `rm -rf` outside `/tmp`" or "no edits to
`prod/config/*`" *as a hard rule*, independent of what the prompt
told the model.

`PostToolUse` can transform a tool's output before the model sees it
via `updatedToolOutput`; `PreToolUse` can rewrite arguments via
`updatedInput`. These exist for the rare cases where filtering at the
boundary is cleaner than instructing the model.

**Typical recipes**

- *Auto-format on edit* — `PostToolUse` on `Edit|Write` runs the
  project formatter against the touched files. Eliminates the
  "Claude wrote unformatted code, lint complains, Claude reformats"
  loop entirely.
- *Path-based deny rule* — `PreToolUse` on `Edit|Write` checks the
  target path against an allowlist; exits with `"decision":
  "block"` for anything under `.env`, `secrets/`, `prod/`. Survives
  Claude "forgetting" the rule.
- *Bash safety gate* — `PreToolUse` on `Bash` rejects commands
  matching `rm -rf /`, `sudo`, `git push --force` unless an
  override env var is set.
- *Audit log* — `PostToolUse` (no matcher) appends every tool call
  to a JSONL file. Useful post-mortem when an agent run went
  sideways.
- *Tmux status flip on idle* — `Stop` hook flips the status bar so
  you can see from across the room that the session is waiting;
  `Notification` hook does the same for permission prompts.
- *Context injection at prompt time* — `UserPromptSubmit` writes
  extra context (current branch, last build status, today's date)
  into the conversation before Claude sees the prompt.

**Hookify**

The `hookify:writing-rules` skill (`/hookify` command from the
hookify plugin) generates hook rules from observed mistakes — point
it at a transcript where Claude did something wrong and it proposes
a `PreToolUse` hook that would have prevented it. Useful for turning
post-mortems into enforceable rules.

**Discipline**

- *Hooks run with your shell's privileges.* A buggy `PreToolUse`
  command that always exits non-zero will block every matching tool
  call until you fix it.
- *Keep hooks fast.* They run synchronously inside the agentic
  loop; a slow hook becomes a slow agent.
- *Prefer project-scoped hooks (`.claude/settings.json` checked
  into git)* for team-wide rules so they survive cloning. Reserve
  `~/.claude/settings.json` for personal hooks (notifications,
  shell-status tweaks).
- *Hooks are not where to teach the model conventions* — they are
  where to enforce constraints. Style guidance still belongs in
  `CLAUDE.md`. Treat hooks as the guardrail, not the manual.

# 3. Plugin

> Source: condensed from agnost.ai's [How to Build Your Own Claude Code Plugin (Complete Guide)](https://agnost.ai/blog/claude-code-plugins-guide/).

## 3.1 What a plugin is

A plugin is a git repo that lives at `~/.claude/plugins/<name>/` and
bundles custom slash commands, subagents, hooks, and/or MCP servers
into one shippable unit:

```text
my-plugin/
├── .claude-plugin/
│   └── plugin.json       # plugin metadata
├── commands/
│   └── hello.md          # custom slash command
├── agents/
│   └── helper.md         # subagent definition
└── hooks/
    └── hooks.json        # workflow hooks
```

Everything is markdown + JSON. No build step, no plugin SDK to
learn — write the files, drop them under `.claude-plugin/`, and the
CLI picks them up.

## 3.2 Sharing plugins across an org

A *marketplace* is a git repo that wraps multiple plugins. Layout:

```text
claude-plugins/
├── .claude-plugin/
│   └── marketplace.json
├── api-generator/
├── test-writer/
└── code-reviewer/
```

The marketplace manifest names and describes each plugin:

```json
{
  "name": "acme-tools",
  "owner": {"name": "ACME Corp"},
  "plugins": [
    {
      "name": "api-generator",
      "source": "./api-generator",
      "description": "Generate REST endpoints with tests"
    },
    {
      "name": "test-writer",
      "source": "./test-writer",
      "description": "Generate comprehensive test suites"
    }
  ]
}
```

Team members add the marketplace once, then install plugins by name:

```text
/plugin marketplace add github.com/acme/claude-plugins
/plugin install api-generator@acme-tools
```

# 4. Best practice

> Source: this section is a condensed digest, in the author's voice, of Anthropic's [Claude Code: Best practices for agentic coding](https://www.anthropic.com/engineering/claude-code-best-practices). The original is authoritative — for any tip that matters, read it there.

## 4.1 Customize your setup

- *`CLAUDE.md` at the repo root* is the primary lever — project
  conventions, build/test commands, gotchas. Loaded into every
  session, including subagent sessions.
- *Tool allowlist.* Pick "Always allow" when prompted during a
  session, or use `/permissions` to add patterns like `Edit`,
  `Bash(git commit:*)`, or `mcp__puppeteer__*`. For team-shared
  defaults, edit `.claude/settings.json` and commit it; for
  per-session overrides, pass `--allowedTools` on the CLI.
- *Install `gh`.* Claude uses it for almost every GitHub
  operation; without it, the workflow degrades to scraping the
  web UI.

## 4.2 Slash commands

Custom slash commands live in `.claude/commands/<name>.md` (project,
checked into git) or `~/.claude/commands/<name>.md` (personal).
Body is a prompt template; `$ARGUMENTS` is substituted from the
invocation. Example `fix-github-issue.md`:

```markdown
Please analyze and fix GitHub issue: $ARGUMENTS.

Follow these steps:
1. `gh issue view` to read the issue.
2. Find relevant files in the codebase.
3. Implement the fix.
4. Write and run tests.
5. Make linting and type-checking pass.
6. Write a descriptive commit message.
7. Push and open a PR.
```

Now `/project:fix-github-issue 1234` triggers the whole flow.
Beyond slash commands, give Claude more tools by (a) teaching it a
bash command's `--help` once and documenting it in `CLAUDE.md`,
(b) wiring an MCP server, or (c) using the *Hooks* mechanism above
to enforce constraints around tools rather than just describe them.

## 4.3 Workflows that work

- *Explore → plan → code → commit.* First ask Claude to read the
  relevant files (`read logging.py`) but *not* to write code. Then
  ask for a plan. Escalate thinking budget with `think` /
  `think hard` / `think harder` / `ultrathink` if the problem
  warrants it. Approve the plan, then ask for the implementation
  and commit.
- *TDD loop.* Ask for tests written against expected
  input/output pairs; confirm they fail; commit; ask for the
  implementation; iterate to green; commit. Works whenever the
  target is mechanically verifiable.
- *Screenshot iteration.* For UI work, give Claude a screenshot
  tool and a visual mock; let it iterate the diff against the
  target until they match.
- *Safe-YOLO.* `claude --dangerously-skip-permissions` skips
  every permission prompt. Safe inside a sandboxed or ephemeral
  environment (Docker, CI, throwaway VM); on a real workstation
  it surrenders the human-in-the-loop guardrail.
- *Codebase Q&A.* Treat Claude as a pair-programming colleague
  who already knows the project — ask "how does logging work",
  "what does this on line 134 mean", "why `foo()` here instead of
  `bar()`". Claude agentically searches the code to answer.
- *Git and GitHub.* Claude is reliable at commit messages,
  history search, conflict resolution, PR creation, and bulk
  issue triage. Many engineers route 90%+ of their git
  interactions through it.

## 4.4 Optimization tips

- *Be specific.* Vague prompts get vague output.
- *Images.* Paste screenshots, drag-and-drop, or pass file paths.
- *Mention files explicitly* by tab-completing repo paths.
- *URLs in prompts get fetched* — allowlist domains in
  `/permissions` to skip the per-request prompt.
- *Course-correct with Escape.* Single-Escape pauses Claude mid-action;
  double-Escape jumps back to a prior prompt for editing. Use it
  freely — cheaper than letting a wrong path run to completion.
- *`/clear` between tasks.* Context fills with irrelevant
  history; clearing it sharply improves quality on the next task.
- *Pass data in* via copy-paste, `cat foo.txt | claude`, or by
  asking Claude to fetch/read directly. The pipe is best for
  large logs and CSVs.

## 4.5 Headless mode for automation

`claude -p "<prompt>"` runs Claude non-interactively. Add
`--output-format stream-json` for machine-parsable streaming
output. Useful for CI, pre-commit hooks, build scripts, and
one-shot automation. Each invocation is independent — no session
state carries over, so configuration has to be passed every time.

## 4.6 Multi-Claude workflows

The Anthropic post's "Uplevel with multi-Claude workflows" section
covers patterns already documented above:

- *One Claude writes, another verifies* → see *Subagents* and
  *Agent teams: multi-agent orchestration* under *Usages*.
- *Multiple checkouts of the repo* and *git worktrees* → see
  *Use Claude Code with git worktrees* under *Usages*.
- *Headless mode with a custom harness* → headless mode above,
  composed with whatever orchestrator your CI uses.

## 4.7 tmux practices with Claude Code

### 4.7.1 Persistent sessions across SSH drops

A long Claude run — large refactor, codebase crawl, heavy test sweep —
dies the moment the terminal does. SSH timeout, laptop sleep, network
switch: the agent loses its conversation context with no way back.

Launching Claude inside tmux decouples the session from the terminal:

```bash
# First time on the box
ssh server
tmux new -s claude              # start a named session
claude                          # run Claude inside it
# ... work, then detach with Ctrl-b d, exit SSH

# From anywhere later — laptop, tablet, different network
ssh server
tmux attach -t claude           # resume exactly where you left off
```

The Claude process keeps running on the server through detach,
reconnect, and host changes. This is the single highest-value reason
to put Claude under tmux.

For a fully unattended bootstrap (e.g. from a script), start the
session detached and inject the command:

```bash
ssh server 'tmux new -d -s claude && tmux send-keys -t claude "claude" Enter'
```

### 4.7.2 Cross-process agent orchestration with `send-keys`

A second use of tmux: running multiple `claude` processes in
parallel panes and orchestrating them with `tmux send-keys` (manager
types into worker stdin) plus `tmux capture-pane` (manager reads
worker output). This is the **cross-process** variant of the
in-session subagent pattern. Pane layout, dispatch protocol, the
`$MARK` sentinel for completion, and the shared-scratchpad transport
all live in the *Agent teams: multi-agent orchestration* section
above — the tmux mechanics are just the transport for that pattern,
not a separate technique.

### 4.7.3 Multi-pane development dashboard

Split one tmux window into three panes so Claude's actions and their
side-effects are visible without window-switching:

- *Pane 1* — `claude`, the active session.
- *Pane 2* — live logs of whatever Claude is touching:
  `tail -f logs/development.log`, `journalctl -f -u <unit>`, or a
  `dmesg -w` for kernel work.
- *Pane 3* — a continuous validator: `npm run test:watch`,
  `cargo watch -x test`, or `htop` for resource pressure during heavy
  builds.

### 4.7.4 Asynchronous background execution

Kick off a long task (mass refactor, bulk syntax update, repo-wide
audit), detach with `Ctrl-b d`, and keep working in the foreground
shell. Re-attach when you want to inspect progress.

Add a Claude Code `Stop` hook in `.claude/settings.json` that flips
the tmux status bar so you don't have to re-attach to know the
session is idle and waiting:

```json
{
  "hooks": {
    "Stop": [
      { "command": "tmux set -t claude status-style bg=yellow" }
    ]
  }
}
```

A second hook on session start (or the next user prompt) resets the
colour. Same trick works for "waiting for permission" prompts via
the `Notification` hook.

### 4.7.5 Remote and mobile workflows

Run Claude on a beefy workstation or cloud VM, attach from anywhere:
tablet SSH client, lightweight laptop, phone. Because tmux decouples
session state from the display client, the workflow survives device
switches mid-task — review diffs from the tablet, finish the commit
from the laptop. (`/commit` is not a built-in slash command; either
ask Claude to commit in plain prose or define a custom
`.claude/commands/commit.md`.)

# 5. Workflows from the community

The sections above list single habits. This one collects whole workflows
built from skills.

## 5.1 The delivery chain: Grilling → Spec → Tickets → Implement → Code Review

Source: [mattpocock/skills][mp-skills] ("Skills For Real Engineers").

**Idea in one line:** do not give an Epic to `/implement`. Delivery is
not one command. It is a chain of **exit conditions**.

One sentence like *"support Billing Correction"* hides five different
unknowns. Each one is cheapest to fix at a different stage:

```
 what do we      where is       how to move      build one       right?
 want?           the edge?      safely?          ticket          good?
 #1 Grilling ──▶ #2 Spec ─────▶ #3 Tickets ────▶ #4 Implement ─▶ #5 Code Review
      ▲              ▲               ▲                │
      │              │               │                │ a premise fails:
      └─ decision ───┴─ boundary ────┴─ dependency ───┘ go back, with evidence
```

| # | Stage | Skill | It answers | Exit condition |
|---|-------|-------|------------|----------------|
| 1 | Grilling | [`/grill-me`][mp-grill-me], [`/grill-with-docs`][mp-grill-docs] | What do we want? | Shared understanding, and the human **confirms** it. A plan written by the agent is not enough. |
| 2 | Spec | [`/to-spec`][mp-to-spec] | What is the boundary? | A person who missed the grilling can say: what changes, where tests check it, what is **not** done. |
| 3 | Tickets | [`/to-tickets`][mp-to-tickets] | How to move with small risk? | Each ticket fits one session, and proves itself without waiting for another ticket. |
| 4 | Implement | [`/implement`][mp-implement] + [`/tdd`][mp-tdd] | How to finish this ticket inside the guard rails? | Tests at the agreed seam pass. The diff stays inside the ticket. |
| 5 | Code Review | [`/code-review`][mp-code-review] | Is it right? Is it good? | Checked on two axes: matches the Spec / Ticket, and meets the repo's engineering rules. Every finding has an owner. |

**It is not a waterfall.** Falling back is part of the design. The rule:
write down the evidence, decide which level it breaks, go back to that
stage.

| What the agent finds | Go back to |
|----------------------|------------|
| A seam is missing | Spec — add it |
| A ticket dependency is not real | Tickets — re-cut |
| A business rule was never decided | Grilling — ask the human |
| Code reading breaks a business premise | Grilling — do not quietly edit the Spec |

Falling back looks slow. But the rework happens while the code is still
small.

**Rules for one implement session:**

- Take **one** ticket, and only a *ready* one.
- Write or update tests at the agreed seam first.
- Run type check and single test files often; the full suite once at
  the end.
- If a premise fails, stop and go back with evidence. Do not invent a
  product or design decision.
- When done, hand over to review. Do not say *"it should be fine"*.

*One ticket, one session* is a context rule, not a format rule. In a long session the agent takes old guesses as
facts, and the scope grows.

**Cut tickets as vertical slices (tracer bullets).** The article's
example is a billing system. The first ticket is not *"build the admin
page"*. It is *"create one correction that is idempotent, audited, and
never changes the posted invoice"* — the most dangerous path, proved
first. Each finished ticket leaves a short delivery record:

```
# Delivery Record: T2 Create idempotent billing correction

Input          Ticket T2, from "Billing Correction v1" Spec
Seam           public behavior of createBillingCorrection
Change         - create a correction; Posted Invoice is not changed
               - same idempotency key returns the same result
               - write a domain audit event
Verification   - test: the original invoice is unchanged
               - test: a repeated submit makes no second correction
               - type check and local tests pass
Next           two-axis code review; no UI or report work yet
```

**Anti-pattern: the big diff.** *"One Epic, 60 files, 3 days"* looks
fast. It hides four stages in one diff nobody can review:

| What was skipped | Where it hides |
|------------------|----------------|
| Unconfirmed requirement | A default value |
| Unclear design | A helper function |
| Missing test | *"will add later"* |

The chain does not promise zero bugs. It gives each kind of risk an
earlier, cheaper place to show up.

**Who does what:**

| Agent | Human |
|-------|-------|
| Investigate, combine, slice, implement, verify | Business decisions, boundary confirmation, risk trade-offs |

**Try it** (Claude Code):

```bash
claude plugin install mattpocock-skills@claude-plugins-official
# then, once per repo, inside the agent:
/setup-matt-pocock-skills
```

**Example: add a `--json` output mode to a CLI tool.** The tool name
`diskstat` and the file names are made up; the flow is the real one.
Tracker here is "local files" (chosen in `/setup-matt-pocock-skills`).

```
 session A: align, spec, tickets        (one conversation: /to-spec reads it)
 ─────────────────────────────────────────────────────────────────────────
 > /grill-with-docs add a --json output mode to the diskstat CLI
     agent: rounds of questions, each with a recommended answer
     you:   answer, then confirm the shared understanding          exit #1
 > /to-spec
     agent: proposes the test seam, you confirm it
     agent: writes the spec, publishes it as ready-for-agent        exit #2
 > /to-tickets
     agent: numbered list: title / blocked by / what it delivers
     you:   approve, or ask to split / merge                        exit #3
     files: .scratch/diskstat-json/issues/01-json-one-device.md
            .scratch/diskstat-json/issues/02-json-all-devices.md
            .scratch/diskstat-json/issues/03-json-errors.md

 session B: one ticket                   (/clear, or start a new `claude`)
 ─────────────────────────────────────────────────────────────────────────
 > /implement .scratch/diskstat-json/issues/01-json-one-device.md
     agent: states the ticket title
            /tdd at the agreed seam: failing test, then code
            type check + single test files often, full suite at the end
            /code-review: Standards and Spec, two parallel subagents
            commit to the current branch                         exit #4, #5

 session C: next unblocked ticket        (fresh context again)
 ─────────────────────────────────────────────────────────────────────────
 > /implement .scratch/diskstat-json/issues/02-json-all-devices.md
```

| Step | You type | You decide |
|------|----------|------------|
| 1 | `/grill-with-docs <goal>` | Every open question: fields, units, what is out of scope |
| 2 | `/to-spec` | Is the test seam right? |
| 3 | `/to-tickets` | Is each ticket small enough, and are the blockers real? |
| 4 | `/implement <ticket>` | Nothing, unless a premise fails |
| 5 | `/code-review main` (also run by `/implement`) | Which findings to fix |

- The first four skills are user-invoked only (`disable-model-invocation:
  true`). The chain never moves to the next stage by itself. You type
  each step, so each exit condition is your decision.
- Ticket 01 is a full vertical slice: one device, real JSON on stdout,
  one test. Not *"add a JSON helper"*.
- Fall back, in the same example: in session B the agent finds that two
  code paths print sizes in different units. That was never decided. It
  stops, shows the two paths, and you go back to `/grill-with-docs` —
  the agent does not pick a unit itself.

## 5.2 Stop micromanaging: attention at both ends only

Source: Carl Lindberg's daily workflow (cloud consultant, Terraform on
Azure). Tools: [grill-me][mp-grill-me], [shipit][shipit],
[GitHub Spec Kit][spec-kit], [pstack][pstack].

**Idea in one line:** approving every step costs more attention than it
saves. Spend attention on planning and on the final review. The agent
owns the middle.

```
 attention   HIGH            none             none             HIGH
             #1 Grilling ──▶ #2 Ship ───────▶ #3 Agent ──────▶ #4 Human
                plan with       shipit or        review           review
                the human       pstack           (other agent)    and merge
 who         human + agent   agent            agents           human
                             └── "nothing waits for me" ──┘
```

1. **#1 Grill when there is fog.** Fog = anything unknown or undecided.
   Stop coding, start the interview. Time spent here compounds.
2. **#2 Lock the decisions, then walk away.** The agent must not stop to
   ask questions in the middle.
3. **#3 Another agent reviews.** The agent that wrote the code never
   reviews its own code.
4. **#4 The human reads as much as the risk needs.** Not more.

**Why grilling:** the most common failure is *misalignment*. The agent
delivers what you said, not what you meant.

| Round | It asks | Needs first |
|-------|---------|-------------|
| 1 | Every question that can be answered now (the "frontier") | The goal |
| 2 | Questions that depend on round 1 | Round 1 answers |
| 3 | Deeper ones, e.g. roles, migration | e.g. the auth answer |

- Each question comes with a recommended answer. You confirm or change it.
- Facts already in the code or the docs: a subagent looks them up.
- Not clear? Ask for a simpler explanation, or for a prototype. A fix
  here is much cheaper than rework on a PR.
- Output: one **consensus** text — what to do, what not to do, where
  the edges are.

**Stage 2 has two engines:**

| | [shipit][shipit] | [pstack][pstack] |
|---|--------|--------|
| What it is | Thin wrapper: grilling in front of [Spec Kit][spec-kit] (`specify → plan → tasks → implement`) | Lauren Tan's skill stack; [`poteto-mode`][pstack-poteto] routes the task |
| Setup cost | Add Spec Kit to the repo (about 7000 lines in one PR) | One sentence: *"Ship it. I'm stepping away."* |
| Open questions | Locked before the run | Agent decides and writes `decisions.tsv` |
| Stops when | The locked config says so | A one-way door: deploy, force push, delete data |
| Review | One expensive model, max 2 rounds | [`interrogate`][pstack-interrogate]: 3 subagents, each with its own context |
| Good for | Your own repo | Someone else's repo |

Spec Kit alone starts from the spec. It assumes you already know what
you want. shipit adds the missing alignment step in front.

**shipit locks seven decisions before work starts:**

| # | Decision | Options / default |
|---|----------|-------------------|
| 1 | Scope | The grilling output |
| 2 | Model split | Expensive model: specify / plan / tasks / review. Cheap model: implement / fix |
| 3 | Invocation overrides | Optional, confirmed before the run |
| 4 | After implement | Open PR, wait for CI, auto-fix; or stop after the review fixes |
| 5 | After CI is green | Stop; or merge and cut a release |
| 6 | Release bump | patch (bug fix) or minor (new feature) |
| 7 | Failure cap | 5 fix cycles for CI / release |

The review / fix loop is fixed at 2 cycles. It is not a question.

```bash
/shipit "Sort the changes by risk and flag delete and replace as one-way doors"
```

**Why every loop needs a limit:** an agent is a model in a loop with a
goal. With no limit, cost grows, it spins on a problem it cannot solve,
or it loops forever. At the limit it stops, writes a report, and the
human takes over.

**Stage 3 — why a different agent reviews:**

- A model scores its own code too high, like people do. A fresh context
  has no *"I wrote this"* bias.
- With three reviewers on different models, each one tries to break
  the change. A finding is kept only if a run proves it: a failing
  test, a repro script, command output.
- `interrogate` reports: intent / verified findings / dropped findings
  and why. It does not apply fixes.

**Stage 4 — how much should the human read?** Two questions: can we go
back (one-way or two-way door), and who gets hurt (blast radius). Line
count comes last.

| PR type | Review depth |
|---------|--------------|
| Small change | Merge |
| No behavior change (tests, guard rails, dependencies) | Quick look |
| New behavior | Run it, then do a product walk-through |
| Critical path (auth, passwords, money) | Let the agent explain it in full; ask a colleague |

**Green tests are not proof.** The agent can change the tests until they
pass.

| | Unit tests | Verification skill |
|---|-----------|--------------------|
| Proves | Functions match the asserts | The user path works |
| How | Run asserts | Drive the real app (browser, CLI, API) and keep the evidence |
| Easy to cheat? | Yes — edit the test | Hard — it runs the real app |

```bash
/pstack:create-verification-skill            # build a project-local verify skill
/wizard @.claude/skills/verify-<app>/ give me a product tour
```

[`create-verification-skill`][pstack-verify] is from pstack.
[`/wizard`][mp-wizard] is from mattpocock/skills: it writes a
step-by-step bash wizard for a human. Here it walks the human through
the product.

Limits, as the author says himself: this fits internal tools with a
small blast radius. And one question stays open — how much code a human
should read before merge.

## 5.3 loop-me: turn repeated work into a workflow spec

Source: [`loop-me`][mp-loop-me] in mattpocock/skills (`in-progress/`,
still experimental).

**Idea in one line:** the bottleneck of automation is not the tool. You
never wrote your own process down. `loop-me` does not run anything — it
grills you until the process is a spec.

```
 NOTES.md ───────────▶ /loop-me ─────────────▶ workflows/*.md ──────▶ any agent
 your world: tools,     grilling rounds,        the spec               builds and
 channels, your words   each question with      (source of truth)      runs it
                        a recommended answer
                              ▲       │
                              └───────┘  repeat until zero open questions
```

| Term | Meaning |
|------|---------|
| Loop | A pattern that repeats in your life: your week, your morning, a release |
| Workflow | The spec of one loop, stored in `workflows/*.md` |
| Trigger | What starts a run: an event (new mail, new issue) or a schedule. Events are usually better |
| Checkpoint | A place where a human must check or decide |
| Push right | Move the checkpoint as late as possible. Do the most work before it. Ask the human once, late, with everything ready |
| Brief | What the human sees at a checkpoint: what was done, why, links to the results. Not the raw draft |

```
 early checkpoints:   work ─▶ ask ─▶ work ─▶ ask ─▶ work ─▶ ask
 push right:          work ───────── work ───────── work ─▶ brief ─▶ ask once
```

**Done means:** an implementing agent can build the workflow without
asking one question.

```bash
npx skills@latest add mattpocock/skills --skill=loop-me   # not in the plugin
/loop-me                               # it looks for loops in NOTES.md and suggests one
/loop-me weekly report, Monday morning
```

| Know before use | |
|---|---|
| Experimental | Behavior and file layout may change |
| Spec only | You still need an agent to implement it |
| Needs patience | Many rounds of questions |

*Push right* is the same rule as the workflow above: one late, well-prepared
question is better than many early ones.

## 5.4 Three skill authors to learn from

Matt Pocock (author of `grill-me`) named his three favorite skill
authors.

| Author | Background | Repo | Main skill | What it encodes |
|--------|------------|------|------------|-----------------|
| Lauren Tan (`@poteto`) | Meta, Netflix, Cursor; React Compiler | [pstack][pstack] | [`poteto-mode`][pstack-poteto] | A senior engineer's *working order* |
| Dex Horthy (`@dexhorthy`) | Founder of HumanLayer | [humanlayer/skills][hl-skills] | [`show-me`][hl-show-me] | *How to communicate*: pick the right picture |
| Emil Kowalski (`@emilkowalski`) | Designer | [emilkowalski/skills][emil-skills] | [`emil-design-eng`][emil-design-eng] | A designer's *taste* |

```
 poteto-mode    task ─▶ classify ─▶ pick playbook ─▶ call /how /why /architect /tdd /interrogate
                        (bug, feature, refactor, perf, investigation)

 show-me        problem ─▶ smallest picture that explains it
                           algorithm  ─▶ pseudocode
                           call flow  ─▶ call tree
                           complex    ─▶ HTML page

 improve-       UI ─▶ audit: purpose & frequency, easing & duration, physicality,
 animations           interruptibility, performance, accessibility, cohesion,
                      missed opportunities
                   ─▶ a fix plan another agent can execute
```

- **pstack** — goal: the agent writes *less* code of *higher* quality,
  so that running many agents in parallel is safe.
- **show-me** — about 120 lines. One job: help the user *see* the
  problem.
- **emil-design-eng** — also says when *not* to animate.
  [`improve-animations`][emil-improve] scans the whole project. It
  only plans the fixes; it does not apply them.

**What they share:** each one starts from real practice, writes the
experience down as documents, then organizes the documents into skills.
A skill is written-down judgment, not a prompt trick.

# 6. Popular skills

A skill is a folder with a `SKILL.md`. Claude loads it when the task
matches its `description`, or when you type `/<name>`. Most skills ship
inside a plugin, and the plugin name becomes the prefix:
`superpowers:brainstorming`, `anthropic-skills:deep-research`. Some
entries below are plugins that also carry agents, hooks, or an MCP
server.

```
 learn ─────────────▶ plan & build ─────────▶ check ─────────────▶ explain
 6.1 research         6.3 process             6.5 review           6.6 writing
 6.2 codebase         6.4 Rust                & security           & diagrams
 ◀──────── 6.7 tune the tool itself: find skills, hooks, CLAUDE.md, usage ────────▶
```

## 6.1 Research and papers

| Skill | Use case |
|-------|----------|
| `anthropic-skills:deep-research` | Fans a question out to research subagents across many sources and merges the results into one narrative report — for comparisons, literature reviews, "state of X" questions. |
| [`claude-paper:study`][claude-paper] | Turns a paper (PDF path or URL) into a study kit under `~/claude-papers/` — summary, insights, Q&A, method notes, a runnable code demo, an HTML explorer — browsable with `claude-paper:webui`. |
| `claude-paper:summary` | One-pass summary of a paper's core ideas when a full study kit is overkill. |
| `mattpocock-skills:research` | Answers a question from high-trust primary sources and saves the findings as a Markdown file in the repo. |
| [`context7`][cpo] | MCP server that pulls current, version-specific library docs into context, so API answers do not come from stale training data. |

## 6.2 Codebase understanding

| Skill | Use case |
|-------|----------|
| [`understand-anything:understand`][ua] | Builds a knowledge graph of a repo (files, layers, import/call edges, a guided tour) and serves it as an interactive dashboard (`understand-dashboard`). |
| `understand-anything:understand-chat` / `-explain` / `-diff` / `-onboard` | Answer questions, explain one file or function, assess a diff's affected components and risk, or write an onboarding guide — all from that graph. |
| LSP plugins: [`clangd-lsp`, `rust-analyzer-lsp`, `gopls-lsp`, `pyright-lsp`][cpo] | Give Claude go-to-definition, find-references and compiler diagnostics instead of grep; on a kernel tree, generate `compile_commands.json` first (`make compile_commands.json`). |

## 6.3 Development process

| Skill | Use case |
|-------|----------|
| [`superpowers`][superpowers] | An enforced design → plan → build → verify pipeline: `brainstorming` → `writing-plans` → `subagent-driven-development` / `executing-plans`, gated by `test-driven-development`, `systematic-debugging` and `verification-before-completion` ("evidence before claims"). |
| [`mattpocock-skills`][mp-skills] | The grill → spec → tickets → implement → review chain (§5.1), plus standalone `diagnosing-bugs`, `prototype`, `domain-modeling`, `codebase-design`, `wizard` and `handoff`. |
| [`feature-dev`][cpo] | Anthropic's `/feature-dev`: explorer, architect and reviewer agents take one feature from codebase discovery to a reviewed implementation. |
| [`ralph-loop`][cpo] | A Stop hook blocks exit and feeds the same prompt back until a `--completion-promise` string appears — for long, mechanically checkable grinds. |

`superpowers` and `mattpocock-skills` cover the same ground. They
differ in how they load:

```
 superpowers        SessionStart hook (startup | clear | compact)
                    └─▶ injects using-superpowers: "invoke relevant skills BEFORE any response or action"
                        → shapes every turn, even one-line questions
 mattpocock-skills  no hooks
                    └─▶ a skill loads only on /name or a description match
```

## 6.4 Writing Rust

[`beautiful-rust`][beautiful-rust] distils the Google Rust Style Guide,
the Rust API Guidelines, Effective Rust, Rust Design Patterns and
Microsoft's Pragmatic Rust Guidelines into three skills that load on
their own whenever Rust is in play.

| Skill | Use case |
|-------|----------|
| `beautiful-rust:rust-best-practices` | Style and design rules applied while writing or refactoring Rust: error types, traits, async, `unsafe`/FFI, `Cargo.toml`, tests, rustdoc. |
| `beautiful-rust:rust-review` | Runs `cargo fmt` and clippy, then reports prioritized findings, each citing the rule it breaks and the smallest fix. |
| `beautiful-rust:rust-port` | Ports C, C++, Python, Go or JS/TS to idiomatic Rust (ownership for manual memory, `Result` for error codes, enums for flag ints) with tests that prove the port behaves the same. |

The repo also ships `lints/clippy.toml` and a `[lints]` table for
`Cargo.toml`, so the rules a machine can check are enforced by
`cargo clippy --all-targets --all-features -- -D warnings` in CI
instead of by the model.

## 6.5 Review, cleanup and security

| Skill | Use case |
|-------|----------|
| `/code-review` (built in) | Reviews the diff, a branch or a PR for correctness bugs and `CLAUDE.md` violations at a chosen effort level; `ultra` runs a multi-agent review in the cloud. |
| `/simplify` (built in) | Finds reuse, simplification and efficiency cleanups in the changed code and applies them; it does not hunt bugs. |
| `/security-review` (built in) | Security review of the pending changes on the current branch. |
| [`pr-review-toolkit`][cpo] | Six focused reviewer agents: comments, tests, error handling, type design, code quality, simplification. |
| [`security-guidance`][cpo] | Warns on risky edit patterns as they happen, reviews the diff on Stop, and checks each commit. |
| `superpowers:receiving-code-review` | Makes Claude verify each review comment before acting on it, instead of agreeing and applying blindly. |

## 6.6 Writing, diagrams and documents

| Skill | Use case |
|-------|----------|
| [`show-me`][hl-show-me] | Explains the current topic with the smallest picture that fits — pseudocode, call tree, or an HTML page (§5.4). |
| [`diagram-design`][diagram-design] | Architecture, flow, sequence, state and ER diagrams plus charts as self-contained HTML/SVG; exports PNG and redraws Mermaid, draw.io, Excalidraw and PlantUML. |
| [`humanizer`][humanizer] | Rewrites AI-sounding prose (not-X-but-Y contrasts, forced triads, dashes everywhere, inflated claims) without changing what it says. |
| `anthropic-skills:docx` / `pdf` / `pptx` / `xlsx` | Read, create and edit Office files and PDFs: extract tables, fill forms, merge and split, build decks and spreadsheets with formulas. |
| [`frontend-design`][cpo] | Production-grade HTML/UI that avoids the generic AI look. |

## 6.7 Extending Claude Code

| Skill | Use case |
|-------|----------|
| [`find-skills`][find-skills] | On "is there a skill for X?", searches the [skills.sh](https://skills.sh/) registry (`npx skills find <query>`), filters by install count and source reputation, and installs the pick with `npx skills add`. |
| `anthropic-skills:skill-creator` | Drafts a skill, runs evals against it, and tunes its description so it triggers when it should. |
| `superpowers:writing-skills`, `mattpocock-skills:writing-for-agents` | Rules for documents that agents read — `SKILL.md`, `CLAUDE.md`, `AGENTS.md`; `writing-skills` tests a skill against a subagent before shipping it. |
| [`plugin-dev`][cpo] | Seven skills for building plugins: structure, commands, agents, hooks, MCP integration, settings, skills. |
| [`hookify`][cpo] | Turns "stop doing X" into a markdown hook rule, from an explicit instruction or by mining the conversation for unwanted behavior. |
| [`claude-md-management`][cpo] | Audits `CLAUDE.md` quality and folds session learnings back into it. |
| [`session-report`][cpo] | HTML report of where the tokens went: cache efficiency, subagents, skills, the most expensive prompts. |

## 6.8 Install

```text
# Anthropic marketplace (usually pre-registered; else: /plugin marketplace add anthropics/claude-plugins-official)
/plugin install superpowers@claude-plugins-official
/plugin install feature-dev@claude-plugins-official     # same for pr-review-toolkit, security-guidance,
                                                        # hookify, plugin-dev, context7, clangd-lsp, ...
# third-party marketplaces: add once, then install
/plugin marketplace add mattpocock/skills
/plugin install mattpocock-skills@mattpocock
/plugin marketplace add Egonex-AI/Understand-Anything
/plugin install understand-anything@understand-anything
/plugin marketplace add alaliqing/claude-paper
/plugin install claude-paper@claude-paper
/plugin marketplace add humanlayer/skills
/plugin install show-me@skills
/plugin marketplace add cathrynlavery/diagram-design
/plugin install diagram-design@diagram-design
/plugin marketplace add blader/humanizer
/plugin install humanizer@humanizer
/plugin marketplace add morganlinton/BeautifulRust
/plugin install beautiful-rust@beautiful-rust
# skills.sh CLI: plain skill folders, shared across agents (-g = user-wide, -y = no prompts)
npx skills add vercel-labs/skills@find-skills -g -y
```

`anthropic-skills:*` (deep-research, docx/pdf/pptx/xlsx, skill-creator)
are Anthropic's built-in skills and come with a claude.ai login. The
document skills are also open source in [anthropics/skills][a-skills]
(`/plugin marketplace add anthropics/skills`, then
`/plugin install document-skills@anthropic-agent-skills`); deep-research
is not.

# 7. Useful blogs

## 7.1 The Map Is Not the Territory: Finding Your Unknowns with Claude Fable 5

[The Map Is Not the Territory: Finding Your Unknowns with Claude Fable 5](https://explainx.ai/blog/map-is-not-territory-fable-5-thariq-unknowns-2026) 

### 7.1.1 Help Claude help you

The most important part of this process is to give Claude context about  
your starting point. For example, tell it where you are in your thought  
process; disclose your experience with the problem and codebase; and let  
it work with you like a thought partner.


### 7.1.2 Pre-implementation

#### Blind Spot Pass

When starting work, one of the most useful things you can do is understand  
your blindspots. For example, if you’re writing a feature in a new part of   
the codebase or using Claude to help you with unfamiliar work like iterating   
on a design, you’re likely to have a lot of unknown unknowns.

You may not know what questions to ask, what good looks like, what historical  
work has been done or what potholes to avoid.

To do this, you can ask Claude to help you find your unknown unknowns and   
explain them to you. I like to use the literal words “blindspot pass” and   
“unknown unknowns”. Giving it context on who you are and what you know is   
usually important for

Example Prompts:

“I'm working on adding a new auth provider but I know nothing about the auth   
modules in this codebase. Can you do a blindspot pass to help me figure out   
my relevant unknown unknowns and help me prompt you better.”

“I don’t know what color grading is but I need to grade this video. Can you   
teach me to understand my unknown unknowns about color grading, so that I can   
prompt better?”

#### Brainstorms and prototypes

When I’m working in an area with a lot of unknown knowns, involving criteria  
I only know to define when I see it, I like to ask Claude to brainstorm and   
prototype with me.

It’s extremely valuable to identify and verbalize unknown knowns early during   
prototyping, because finding them out during implementation can be (relatively)   
expensive. Small changes in a feature or spec can cause drastically different   
implementations in code and it can be more difficult for your agent to revert   
previous changes.

I also start almost every coding session with an exploration or brainstorming   
phase. This helps me start with intent to define the project’s scope. Claude   
often finds high-value approaches I would have missed and sometimes misses   
the forest through the trees. Brainstorming prevents me from setting too   
narrow or too wide a scope.

Example prompts:

"I want a dashboard for this data but I have no visual taste and don't know  
what's possible. Make me an HTML page with 4 wildly different design directions  
so I can react to them.”

“Before wiring anything up, make a single HTML file mocking the new editor toolbar   
with fake data. I want to react to the layout before you touch the treal app."  

"Here's my rough problem: users churn after onboarding. Search the codebase and   
brainstorm 10 places we could intervene, from cheapest to most ambitious. I'll   
tell you which ones resonate."

#### Interviews

Once I’ve done sufficient brainstorming, I likely still have unknowns.

In this case, I ask Claude to interview me about any unknowns or ambiguities. When   
asking Claude to interview you, try and give it context about your problem to guide   
its questions. Here are some examples.

Example prompts:

"Interview me one question at a time about anything ambiguous, prioritize questions   
where my answer would change the architecture."

#### References

Sometimes you can’t describe what you want in detail. For example, you might not   
have the language or it might be so complicated that it would take you quite a while.  

In this case, the best answer is a reference. While you can include diagrams,   
documentation or pictures, the absolute best reference is source code.

If you have a library that implements something in a certain way or a design   
component you really like, just point Fable at the folder and tell it what to look   
for, even if it’s in a different language.

This is also the way Claude Design works. You don't have to hand it a file (  
although you can do that too). You can point it at a module on a website you   
like, and it reads the underlying code, not just the screenshot. This   
provides much richer detail around the markup, structure, and how the   
component is actually built.

Example prompts:

This Rust crate in vendor/rate-limiter implements the exact backoff behavior I  
want. Read it and reimplement the same semantics in our TypeScript API client.

### 7.1.3 Implementation Plans

When I think I’m ready to implement, I tend to ask Claude to put together  
an implementation plan for me to review that focuses on the parts that might   
be most likely to change, for example to review data models, type interfaces   
or UX flows. This allows Claude to surface things I might actually need to alter.  

Example Prompts:

"Write an implementation plan in HTML, but lead with the decisions I'm most   
likely to tweak with: data model changes, new type interfaces, and anything   
user-facing. Bury the mechanical refactoring at the bottom, I trust you on   
that part."

### 7.1.4 During implementation

#### Implementation notes

Once I am satisfied with my plan, I make a new session and pass any artifacts   
to the prompt. For example, I might pass in a spec file and a prototype and   
ask an agent to implement it.

But the truth is that no matter how much planning you do, there are always   
unknown unknowns lurking. The agent may find during its work that it needs   
to take a different tack due to an edge case it found in the code.

I ask Claude Code to keep a temporary ‘implementation-notes.md’ (or .html)   
file where it keeps track of decisions it makes so we can learn from our   
next attempt.

Example prompts:

"Keep an implementation-notes.md file. If you hit an edge case that forces   
you to deviate from the plan, pick the conservative option, log it under   
'Deviations', and keep going."

### 7.1.5 Post implementation

#### Pitches and explainers

One of the most important parts of shipping something is getting buy-in and   
approvals.Building pitch and explainer artifacts in the final document helps:  

- Accelerate understanding when reviewers start with the same unknowns you did  

- Accelerate approvals when experts want to see you accounted for the unknowns   
and common failure points they would have anticipated

Example prompts:

"Package the prototype, the spec, and the implementation notes into a single doc   
I can drop in Slack to get buy-in. Lead with the demo GIF."

### 7.1.6 Quizzes

After a long working session, Claude might have accomplished a lot more than I   
realized. Reading the code diffs can only give me a light understanding of what   
happened, since much of the behavior will depend on existing code paths.

Asking Claude to quiz me about the change after giving me a bunch of context  
helps me understand what happens. I only merge after I pass the quiz perfectly.  

Example prompts:

“I want to make sure I understand everything that's happened in this change. Give  
me a HTML report on the changes for me to read and understand with context,   
intuition, what was done, etc. and a quiz at the bottom on the changes that I must pass.”

### 7.1.7 How this comes together: launching Fable


### 7.1.8 discipline

The most durable part of the field guide isn't a specific tactic — it's a  
**discipline**. A few practices worth adopting directly:

- Have the agent restate the plan before executing.  
If Claude's paraphrase of your prompt surprises you, that's the map/territory  
gap surfacing early and cheaply, before any code changes.

- Treat every surprising first-pass output as a signal, not just a bug.  
When the agent does something reasonable-but-wrong, don't just fix the output —   
ask what assumption in your map was missing, and update CLAUDE.md or the relevant   
skill so the same gap doesn't reappear next session.

- Reserve high reasoning effort for genuinely ambiguous work.   
Effort level is itself a map decision — spending more of it on a well-specified,  
repeatable task wastes budget you'd rather spend on the parts of the codebase   
your map doesn't cover well.

- Don't mistake a complaint about the model for a complaint about the map.  
A chunk of the public frustration with new model releases traces back to prompts,   
skills, and context tuned for the previous model's blind spots — not an actual   
regression. Re-verify your map against the new model before assuming the territory changed.



# 8. Summary

**Main advantages**

- A single `CLAUDE.md` at the repo root carries project conventions into every
  session — the cheapest, highest-leverage configuration.
- Custom slash commands in `.claude/commands/` make repeated workflows
  (issue-fix, log triage, lint sweep) one keystroke away and share trivially
  via git.
- Headless mode (`-p`, `--output-format stream-json`) makes Claude Code usable
  from CI, pre-commit hooks, and one-shot scripts.
- Plugins are just a git repo of markdown files — no build step, no plugin SDK
  to learn; an org marketplace is one `marketplace.json` away.
- Multi-Claude patterns (writer + verifier, git worktrees, separate checkouts)
  scale beyond what a single interactive session can do.
- Running Claude inside tmux survives SSH drops, host switches, and laptop
  sleeps — the single cheapest reliability win for long agent runs.
- Hooks in `.claude/settings.json` enforce hard rules outside the model
  (formatters, path-based deny, audit logs, idle indicators) — guardrails
  the prompt cannot drift away from.

**Main problems / limitations**

- Context degrades as it fills; `/clear` between tasks is mandatory discipline,
  not a nice-to-have.
- `--dangerously-skip-permissions` ("Safe YOLO") only stays safe inside a
  sandboxed/ephemeral environment — running it on a real workstation
  surrenders the human-in-the-loop guardrail.
- Headless mode does not persist between sessions; configuration has to be
  passed each invocation.
- Cross-process orchestration via `tmux send-keys` is fragile — panes are not
  real isolation, the manager has to know each worker's exact pane address, and
  one rename breaks the pipeline. Prefer in-session `Task`-tool subagents
  unless you genuinely need separate processes.
- Best practices evolve quickly — the linked Anthropic engineering post is the
  authority; this page will lag.

[mp-skills]: https://github.com/mattpocock/skills
[mp-grill-me]: https://github.com/mattpocock/skills/tree/main/skills/productivity/grill-me
[mp-grill-docs]: https://github.com/mattpocock/skills/tree/main/skills/engineering/grill-with-docs
[mp-to-spec]: https://github.com/mattpocock/skills/tree/main/skills/engineering/to-spec
[mp-to-tickets]: https://github.com/mattpocock/skills/tree/main/skills/engineering/to-tickets
[mp-implement]: https://github.com/mattpocock/skills/tree/main/skills/engineering/implement
[mp-tdd]: https://github.com/mattpocock/skills/tree/main/skills/engineering/tdd
[mp-code-review]: https://github.com/mattpocock/skills/tree/main/skills/engineering/code-review
[mp-wizard]: https://github.com/mattpocock/skills/tree/main/skills/engineering/wizard
[mp-loop-me]: https://github.com/mattpocock/skills/tree/main/skills/in-progress/loop-me
[shipit]: https://github.com/carlzxc71/shipit
[spec-kit]: https://github.com/github/spec-kit
[pstack]: https://github.com/cursor/plugins/tree/main/pstack
[pstack-poteto]: https://github.com/cursor/plugins/tree/main/pstack/skills/poteto-mode
[pstack-interrogate]: https://github.com/cursor/plugins/tree/main/pstack/skills/interrogate
[pstack-verify]: https://github.com/cursor/plugins/tree/main/pstack/skills/create-verification-skill
[hl-skills]: https://github.com/humanlayer/skills
[hl-show-me]: https://github.com/humanlayer/skills/tree/main/plugins/show-me
[emil-skills]: https://github.com/emilkowalski/skills
[emil-design-eng]: https://github.com/emilkowalski/skills/tree/main/skills/emil-design-eng
[emil-improve]: https://github.com/emilkowalski/skills/tree/main/skills/improve-animations
[claude-paper]: https://github.com/alaliqing/claude-paper
[ua]: https://github.com/Egonex-AI/Understand-Anything
[superpowers]: https://github.com/obra/superpowers
[cpo]: https://github.com/anthropics/claude-plugins-official
[a-skills]: https://github.com/anthropics/skills
[diagram-design]: https://github.com/cathrynlavery/diagram-design
[humanizer]: https://github.com/blader/humanizer
[beautiful-rust]: https://github.com/morganlinton/BeautifulRust
[find-skills]: https://github.com/vercel-labs/skills
