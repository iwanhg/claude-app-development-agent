# claude-agents

An autonomous agent that pulls the top ticket off a Jira board (by rank —
board position, not creation date) and turns it into a PR: claim ticket →
branch → implement → lint/typecheck/test/build → commit → push → open PR →
comment the link back on the ticket → move it to "In Review". It never
merges, that's always a human call.

Everything project-specific lives in `claude-agents/.env`. The scripts
themselves are reusable as-is across repos/boards.

## Setup (new repo, or new engineer on this one)

1. **Copy `.env.example` to `.env`** and fill it in:

   ```
   REPO_SLUG=your-org/your-repo
   BASE_BRANCH=development            # the branch PRs target
   GITHUB_TOKEN=...                   # fine-grained PAT, see comments in .env.example
   JIRA_HOST=https://your-domain.atlassian.net
   JIRA_EMAIL=you@example.com
   JIRA_API_TOKEN=...
   JIRA_PROJECT_KEY=YOURKEY           # e.g. PROJ
   JIRA_ASSIGNEE=you@example.com      # optional, see "Task selection" below
   ```

   `.env` is gitignored, never commit it. It's per-engineer/per-machine — that's
   also why `JIRA_ASSIGNEE` lives here rather than in `CLAUDE.md`: each
   engineer's queue is their own.

2. **Register the GitHub MCP server:**

   ```bash
   bash claude-agents/setup_mcp.sh
   ```

   This also runs `node claude-agents/jira.mjs whoami` to confirm your Jira
   credentials work. There is no Jira MCP server, no such package exists on
   npm, and Atlassian's official remote MCP needs an interactive OAuth flow a
   scheduler can't complete. `jira.mjs` wraps the REST API instead; see its
   header comment for the full command list.

3. **Point `AGENT_WORKSPACE` at a dedicated clone.** `run_agent.sh` runs
   `git reset --hard` + `git clean -fd` on its working copy, do not run it
   against your day-to-day checkout.

   ```bash
   git clone git@github.com:your-org/your-repo.git ~/agent-workspaces/your-repo
   # then in claude-agents/.env:
   AGENT_WORKSPACE=/path/to/agent-workspaces/your-repo
   ```

   Without `AGENT_WORKSPACE`, the script operates on the repo it lives in,
   refuses to run if that tree is dirty, and falls back to a stricter
   permission allowlist instead of `bypassPermissions` (see the comment
   above `PERMISSION_MODE` in `run_agent.sh` for why).

4. **Adapt `CLAUDE.md`.** Sections 1 (stack/commands) and 4 (workflow gates)
   are inherently project-specific, they assume this repo's Node/Remix/
   Shopify stack. Copy the structure, swap in your own install/lint/test/
   build commands and any framework-specific self-review checks. Sections 2,
   3, 5, 6, 7 (branching, Jira access, PR handling, failure handling, hard
   limits) are largely reusable as-is.

5. **Dry-run it first:**

   ```bash
   DRY_RUN=1 bash claude-agents/run_agent.sh
   ```

   No file changes, no branches, no push, no Jira mutation, it reports the
   plan it would execute and any blockers. Confirm the ticket it picks
   matches what you expect before running for real.

6. **Run it:**

   ```bash
   bash claude-agents/run_agent.sh
   ```

## Task selection

Default JQL (built from `JIRA_PROJECT_KEY`):

```
project = <KEY> AND sprint in openSprints() AND status = "To Do"
AND issuetype in (Story, Bug) [AND assignee = "<JIRA_ASSIGNEE>"] ORDER BY Rank ASC
```

`Rank` is the field behind the board's drag-and-drop position, the agent
works tickets in exactly the order they appear in the Work view. To change
run order, reorder the board; there's no priority override baked into the
sort (see the comment in `jira.mjs` for why that's deliberate).

### Running the agent as multiple engineers

Set `JIRA_ASSIGNEE` in your own `.env` to scope your queue to tickets already
assigned to you — so two engineers running this against the same board don't
race to claim the same ticket. Accepts an email, an accountId, the literal
`currentUser()`, or `unassigned`. Leave it blank for the original
single-engineer behavior (any To Do ticket, regardless of who it's assigned
to).

Since the clause is `assignee = "..."`, a ticket a PM forgot to assign simply
won't be picked up by anyone with `JIRA_ASSIGNEE` set — assign it first, or
have someone with `JIRA_ASSIGNEE=unassigned` sweep it up.

If your board's workflow doesn't fit this shape, different statuses, more
issue types, no "open sprint" concept, set `JIRA_JQL` in `.env` to replace
the default outright. `JIRA_ASSIGNEE` is not layered on top of `JIRA_JQL` —
add your own `assignee = ...` clause if you're using both.

## Files

| File | Purpose |
|---|---|
| `run_agent.sh` | Entry point. Syncs the workspace, invokes `claude -p`, parses the result for pass/fail. |
| `jira.mjs` | Jira REST client: `whoami`, `next`, `search`, `get`, `transitions`, `transition`, `comment`, `assign`. All mutating commands accept `--dry-run`. |
| `setup_mcp.sh` | One-time MCP registration + credential check. |
| `.env` / `.env.example` | Per-repo configuration. Only `.env.example` is committed. |
| `CLAUDE.md` | The agent's operating instructions, stack, branching, Jira/GitHub access, workflow, PR handling, hard limits. Auto-loaded by Claude Code every run. |
| `agent-logs/` | One JSON + one stderr file per run. Gitignored. |

## Exit codes and the AGENT_RESULT marker

`claude -p` exits 0 even when the agent gives up mid-task, so `run_agent.sh`
doesn't trust the process exit code alone. The prompt requires the agent's
final line to be exactly one of:

```
AGENT_RESULT: NO_TICKETS
AGENT_RESULT: PR_OPENED <pr-url>
AGENT_RESULT: BLOCKED <one-line reason>
```

(`AGENT_RESULT: DRY_RUN_OK` in dry runs.) A missing marker, `BLOCKED`, or
`is_error` in the log all make the script exit non-zero. Permission denials
are logged as a warning but are not fatal on their own, the agent often
works around them (retries a different command shape), and failing the run
on those alone would page a human about what turned out to be a healthy run.

## Hard limits (enforced by prompt + CLAUDE.md, not by the script)

- Never merges a PR, human approval is always required.
- Never pushes directly to `BASE_BRANCH`.
- One ticket per run.
- Won't touch files outside the ticket's scope.

These are prompt-level instructions, not sandboxing, review `CLAUDE.md`
before pointing this at a repo where a stricter enforcement mechanism
matters more than an instruction the model is expected to follow.
