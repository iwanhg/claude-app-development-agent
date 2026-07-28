#!/usr/bin/env bash
# This is the script your scheduler (cron / CI job / queue worker) invokes.
# It runs ONE agent pass: check active sprint -> claim a ticket -> implement
# -> test -> PR.
#
# Usage:
#   ./run_agent.sh              # real run
#   DRY_RUN=1 ./run_agent.sh    # read-only: no git sync, no ticket claim, no push
#
# Exit code 0 = agent completed (whether or not a ticket was found/worked)
# Exit code non-zero = something actually broke (see logs)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"          # one level up = repo root
LOG_DIR="$SCRIPT_DIR/agent-logs"
TIMESTAMP=$(date -u +"%Y%m%dT%H%M%SZ")
LOG_FILE="${LOG_DIR}/run_${TIMESTAMP}.json"
ERR_FILE="${LOG_DIR}/run_${TIMESTAMP}.stderr"
DRY_RUN="${DRY_RUN:-0}"

mkdir -p "$LOG_DIR"

# Load secrets from claude-agents/.env
set -a
# shellcheck disable=SC1091
source "$SCRIPT_DIR/.env"
set +a

: "${GITHUB_TOKEN:?GITHUB_TOKEN not set}"
: "${JIRA_HOST:?JIRA_HOST not set}"
: "${JIRA_EMAIL:?JIRA_EMAIL not set}"
: "${JIRA_API_TOKEN:?JIRA_API_TOKEN not set}"
: "${REPO_SLUG:?REPO_SLUG not set (e.g. your-org/your-repo), see claude-agents/.env.example}"

BASE_BRANCH="${BASE_BRANCH:-development}"
REPO_CLONE_URL="${REPO_CLONE_URL:-git@github.com:${REPO_SLUG}.git}"

# --- workspace safety ----------------------------------------------------
# The git sync below is destructive (reset --hard + clean -fd). If AGENT_WORKSPACE
# points at a dedicated clone we use that. Otherwise we operate on the repo this
# script lives in, but refuse to destroy uncommitted work.
WORK_DIR="${AGENT_WORKSPACE:-$REPO_DIR}"

# A dedicated clone is disposable, so it is always safe to hard-reset, including
# on dry runs. Skipping the sync there just means the agent tests stale code: the
# first dry run against a fresh clone failed because the clone was still on `main`
# and had no claude-agents/ directory at all.
IS_DEDICATED=0
if [ -n "${AGENT_WORKSPACE:-}" ] && [ "$WORK_DIR" != "$REPO_DIR" ]; then
  IS_DEDICATED=1
fi

if [ "$DRY_RUN" = "1" ] && [ "$IS_DEDICATED" = "0" ]; then
  echo "DRY RUN in your own checkout ($WORK_DIR): skipping git sync so nothing is destroyed."
  echo "         The agent sees your working tree, NOT a clean $BASE_BRANCH."
else
  if [ ! -d "$WORK_DIR/.git" ]; then
    echo "AGENT_WORKSPACE=$WORK_DIR is not a git clone. Clone it first:"
    echo "  git clone $REPO_CLONE_URL $WORK_DIR"
    exit 1
  fi

  if [ "$WORK_DIR" = "$REPO_DIR" ] && [ -n "$(git -C "$WORK_DIR" status --porcelain)" ]; then
    echo "REFUSING TO RUN: $WORK_DIR has uncommitted changes and would be wiped by"
    echo "'git reset --hard' + 'git clean -fd'. Commit/stash them, or set"
    echo "AGENT_WORKSPACE in claude-agents/.env to a dedicated clone."
    exit 1
  fi

  echo "Syncing $WORK_DIR to latest $BASE_BRANCH..."
  git -C "$WORK_DIR" fetch origin || exit 1

  # Clean BEFORE checkout. The root CLAUDE.md this script writes is untracked on
  # some branches, and git refuses to switch branches when an untracked file
  # would be overwritten, which aborted the sync until this was reordered.
  # -fd (never -fdx) so gitignored node_modules, .env and agent-logs survive.
  git -C "$WORK_DIR" clean -fd -e claude-agents/.env -e claude-agents/agent-logs

  git -C "$WORK_DIR" checkout -B "$BASE_BRANCH" "origin/$BASE_BRANCH" || exit 1
  git -C "$WORK_DIR" reset --hard "origin/$BASE_BRANCH" || exit 1
fi

# Keep the root CLAUDE.md in sync with the canonical copy. (A symlink is not
# reliable under Git Bash on Windows, so copy.) Source it from the workspace's
# own tracked copy, not this repo's, so a dedicated clone stays self-consistent
# with the code it just synced.
if [ -f "$WORK_DIR/claude-agents/CLAUDE.md" ]; then
  cp "$WORK_DIR/claude-agents/CLAUDE.md" "$WORK_DIR/CLAUDE.md"
else
  echo "WARNING: $WORK_DIR/claude-agents/CLAUDE.md is missing, is the workspace synced?"
fi

# jira.mjs reads claude-agents/.env, which is gitignored and therefore absent
# from a fresh clone. It falls back to already-exported vars, which the
# `set -a; source .env` above provides, so this works in a dedicated workspace.

PROMPT='Follow CLAUDE.md exactly.

You are already in the repository root. Do NOT prefix commands with `cd`, do NOT
use `git -C <path>`, and do NOT chain commands with `&&`. Allowlisted
permissions match on command prefix, so compound commands get denied and the
run dies. Run one plain command per Bash call.

Jira is reached ONLY through the helper script, there is no Jira MCP tool:
  node claude-agents/jira.mjs next
  node claude-agents/jira.mjs get <KEY>
  node claude-agents/jira.mjs transition <KEY> "In Progress"
  node claude-agents/jira.mjs comment <KEY> "<text>"
GitHub is reached through the github MCP tools.

Step 1: Run `node claude-agents/jira.mjs next` to get the single top ticket.

Step 2: If it reports "no eligible tickets in active sprint", say exactly that
and stop, do not proceed further and do not invent work.

Step 3: If a ticket was found, read it in full with `jira.mjs get <KEY>`, claim
it (transition to "In Progress"), then implement it per the workflow in
CLAUDE.md: branch, code, test, lint, typecheck, self-review for security
issues, commit, push, open PR against development.

Step 4: Do not merge. Comment the PR link on the ticket, move it to "In Review",
then report the PR URL and a summary of what was done.

Step 5 (MANDATORY): the very last line of your final message must be exactly one
of the following, with nothing after it. The scheduler parses this line to decide
whether the run succeeded, omitting it is treated as a failure.
  AGENT_RESULT: NO_TICKETS
  AGENT_RESULT: PR_OPENED <pr-url>
  AGENT_RESULT: BLOCKED <one-line reason>
Use BLOCKED whenever you could not finish, including when you stop to ask a
question. Do not use PR_OPENED unless a PR actually exists.'

if [ "$DRY_RUN" = "1" ]; then
  PROMPT="DRY RUN, INVESTIGATE AND REPORT ONLY. Do NOT modify any file, do NOT
create branches, do NOT commit, do NOT push, do NOT open a PR, and do NOT
transition or comment on any Jira ticket. Read the top ticket and report the
plan you WOULD execute, plus anything that would have blocked you.

In a dry run the mandatory last line is one of:
  AGENT_RESULT: DRY_RUN_OK
  AGENT_RESULT: NO_TICKETS
  AGENT_RESULT: BLOCKED <one-line reason>

$PROMPT"
fi

# Permission strategy.
#
# A strict allowlist matches on command PREFIX, so any shape the agent invents
# that you didn't predict ("cd x && npm run lint", "git -C ...", a pipe) is
# denied, and in headless mode a denial silently kills the run. That is what
# broke the earlier runs.
#
# Dry runs stay on a tight read-only allowlist: nothing may mutate, and a
# denial there is harmless.
#
# Real runs need to survive unpredictable commands, so they use
# bypassPermissions, but ONLY inside a dedicated throwaway clone. Without
# AGENT_WORKSPACE we fall back to the allowlist and accept the flakiness
# rather than turn off the brakes in your working checkout.
if [ "$DRY_RUN" = "1" ]; then
  PERMISSION_MODE="acceptEdits"
  ALLOWED_TOOLS="Read,Glob,Grep,TodoWrite,\
Bash(node claude-agents/jira.mjs:*),\
Bash(git status:*),Bash(git log:*),Bash(git diff:*),Bash(git branch:*),\
Bash(npm run lint:*),Bash(npm run typecheck:*),Bash(npm run build:*),\
Bash(npm test:*),Bash(npm ls:*),\
Bash(ls:*),Bash(cat:*),Bash(grep:*),Bash(head:*),Bash(tail:*),\
mcp__shopify-dev-mcp__*"
elif [ -n "${AGENT_WORKSPACE:-}" ]; then
  PERMISSION_MODE="bypassPermissions"
  ALLOWED_TOOLS=""
else
  echo "WARNING: AGENT_WORKSPACE is not set, so this run uses a strict allowlist"
  echo "         instead of bypassPermissions. Expect occasional permission"
  echo "         denials. Set AGENT_WORKSPACE to a dedicated clone for unattended use."
  PERMISSION_MODE="acceptEdits"
  ALLOWED_TOOLS="Read,Write,Edit,Glob,Grep,TodoWrite,\
Bash(node claude-agents/jira.mjs:*),\
Bash(git:*),Bash(npm:*),Bash(npx:*),\
mcp__github__*,mcp__shopify-dev-mcp__*"
fi

echo "Starting agent run at ${TIMESTAMP} in $WORK_DIR (DRY_RUN=$DRY_RUN, mode=$PERMISSION_MODE)"

cd "$WORK_DIR" || exit 1

CLAUDE_ARGS=(-p "$PROMPT" --output-format json --permission-mode "$PERMISSION_MODE")
[ -n "$ALLOWED_TOOLS" ] && CLAUDE_ARGS+=(--allowedTools "$ALLOWED_TOOLS")

# stderr goes to its own file, merging it into the JSON corrupts the log.
claude "${CLAUDE_ARGS[@]}" > "$LOG_FILE" 2> "$ERR_FILE"

STATUS=$?

# `claude -p` exits 0 even when the agent gives up, so inspect the result payload
# for a real failure signal (CLAUDE.md §6).
#
# Permission denials are NOT fatal. The first successful run opened PR #1 while
# hitting 3 denials it simply worked around; failing on those would page a human
# about a healthy run. They are reported as a warning instead.
#
# Success is decided by the AGENT_RESULT marker the prompt mandates. Free-text
# output is not a signal: the runs that died with no Jira tool still ended with a
# perfectly articulate paragraph explaining why they had given up.
if [ $STATUS -eq 0 ]; then
  VERDICT=$(node -e '
    const fs = require("fs");
    try {
      const r = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
      const denials = (r.permission_denials || []).map(d => d.tool_name + ": " +
        JSON.stringify(d.tool_input).slice(0, 120));
      // stderr here is passed through to the console; only stdout is captured
      // as the verdict.
      if (denials.length) {
        console.error("WARNING: " + denials.length + " permission denial(s), the agent " +
          "worked around these, but consider widening the allowlist:");
        for (const d of denials) console.error("  - " + d);
      }
      const summary = String(r.result || "").trim();
      const marker = (summary.match(/^AGENT_RESULT:.*$/gm) || []).pop();
      if (r.is_error) console.log("FAIL\tagent reported is_error");
      else if (!marker) console.log("FAIL\tno AGENT_RESULT marker, agent did not finish the protocol");
      else if (/^AGENT_RESULT:\s*BLOCKED/.test(marker)) console.log("FAIL\t" + marker);
      else console.log("OK\t" + marker);
    } catch (e) {
      console.log("FAIL\tunparseable log: " + e.message);
    }
  ' "$LOG_FILE")

  if [ "${VERDICT%%$'\t'*}" = "FAIL" ]; then
    STATUS=1
  fi
  echo "${VERDICT#*$'\t'}"
fi

if [ $STATUS -eq 0 ]; then
  echo "Run completed. Log: ${LOG_FILE}"
else
  echo "Run FAILED (exit ${STATUS}). Log: ${LOG_FILE}  stderr: ${ERR_FILE}"
fi

# TODO once you decide on a notification channel (Slack/email), pipe a
# summary of $LOG_FILE there, especially on non-zero exit and on PR creation.

exit $STATUS
