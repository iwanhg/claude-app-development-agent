# Project: <your-project-name> — Autonomous Agent Instructions

This file is auto-loaded by Claude Code on every run. It defines how the
agent should behave when working autonomously (triggered by a scheduler,
not an interactive human).

---

## 1. Stack & commands

- Language/framework: Node.js + Remix (Shopify app template)
- Install deps: `npm install`
- Run tests: `npm test`
  > ⚠️ Confirm this exists, the default Shopify Remix template does NOT
  > ship with a test setup out of the box. If there's no test script yet,
  > the agent's first few tickets should include adding one (Vitest is the
  > natural fit for Remix). Until a real test command exists, treat
  > `npm run build` + `npm run lint` as the minimum gate, do not let the
  > agent skip verification just because `npm test` doesn't exist.
- Lint: `npm run lint`
- Type check: `npm run typecheck` (if using TypeScript; omit if plain JS)
- Build: `npm run build`
- Dev server (for manual smoke testing only, not for CI): `npm run dev`

All applicable commands above must pass with exit code 0 before a commit
is made.

### Shopify-specific notes
- This is a Shopify app, changes touching GraphQL Admin API calls,
  webhooks, or app scopes are higher-risk than typical CRUD changes.
  Flag these explicitly in the PR description.
- If a ticket requires new Shopify API scopes, update `shopify.app.toml`
  accordingly and call this out prominently in the PR, scope changes
  require re-approval from the merchant on next install/update.
- Do not run `shopify app deploy` or any command that touches the live
  Partner Dashboard/app listing. That's a human-only action.
- Webhook handlers must verify HMAC signatures, do not weaken or bypass
  this in the name of "simplifying" a change.
- Session token / OAuth handling code is security-sensitive, extra
  scrutiny in the self-review step (§4.6) for any changes here.

---

## 2. Repository & branching

- Repo: `your-org/your-repo` — must match `REPO_SLUG` in `claude-agents/.env`
- Base branch: `development` ⚠️ confirm this is the actual integration
  branch name in the repo (some repos use `develop`, `dev`, or `main`) — must
  match `BASE_BRANCH` in `claude-agents/.env`
- Feature branch naming: `feat/PROJ-<ticket-number>-<short-kebab-desc>`
  - Bug fix branches: `fix/PROJ-<ticket-number>-<short-kebab-desc>`
  - Replace `PROJ` with your Jira project key throughout this file
- Never push directly to `development` or `main`.
- Never force-push to any shared branch.
- One branch per ticket. Do not combine multiple tickets in one branch/PR.

---

## 3. Task source (Jira)

- Site: `https://your-domain.atlassian.net` — must match `JIRA_HOST` in
  `claude-agents/.env`
- Project key: `PROJ` — must match `JIRA_PROJECT_KEY` in `claude-agents/.env`
- Board: `https://your-domain.atlassian.net/jira/software/projects/PROJ/boards/1`

### Task selection query (JQL)
```
project = PROJ AND sprint in openSprints() AND status = "To Do"
AND issuetype in (Story, Bug) [AND assignee = "<JIRA_ASSIGNEE>"]
ORDER BY Rank ASC
```

`Rank` is the field behind the board's drag-and-drop position, so the agent
works tickets in exactly the order they appear in the Work view, reorder the
board and the agent's queue changes with it.

Ordering is by rank **only**. `priority` is deliberately not part of the sort:
if it led, a High-priority ticket further down the board would jump the queue
and the board would stop reflecting execution order. Raise a ticket's board
position to make it go first.

The assignee clause only appears when `JIRA_ASSIGNEE` is set in `.env`. It
scopes one engineer's agent to tickets already assigned to them, so multiple
engineers can point the agent at the same board without two runs claiming the
same ticket. Leave it unset to consider tickets regardless of assignee.

### Jira access
There is **no Jira MCP tool**. `@modelcontextprotocol/server-jira` does not
exist on npm, and Atlassian's official remote MCP needs an interactive OAuth
browser flow that a scheduler cannot complete. All Jira access goes through
`claude-agents/jira.mjs`, which wraps the REST API (`/rest/api/3/search/jql` —
the old `/rest/api/3/search` was removed by Atlassian):

```
node claude-agents/jira.mjs next                              # top eligible ticket
node claude-agents/jira.mjs get <KEY>                         # full description + comments
node claude-agents/jira.mjs transitions <KEY>                 # what statuses are reachable
node claude-agents/jira.mjs transition <KEY> "In Progress"
node claude-agents/jira.mjs comment <KEY> "<text>"
node claude-agents/jira.mjs assign <KEY> [accountId]
```

Mutating commands accept `--dry-run`. The board's statuses are `To Do`,
`In Progress`, `In Review`, and `Done`, all four are directly reachable from
`To Do`, so `In Review` in §5.5 is valid.

GitHub still uses MCP tools (`mcp__github__*`).

### Task selection procedure
1. Run `node claude-agents/jira.mjs next`. It applies the JQL above, already
   filtered to `Story` and `Bug` and limited to one result.
2. If it reports `no eligible tickets in active sprint`: stop immediately. Do
   not invent work. Report that and exit.
3. Take the FIRST result only (top of the ordered list). Never claim more
   than one ticket per run.
4. Before doing anything else, transition that ticket's status to
   `In Progress` and assign it to the agent identity (if configured). This
   claims the ticket so a concurrent/overlapping run doesn't pick it up too.
5. If the ticket description is missing, empty, or clearly not
   implementable (e.g. it's an Epic, a Spike with no acceptance criteria,
   or purely a discussion item), revert its status back to `To Do`, add a
   comment explaining why it was skipped, and exit without opening a branch.
6. Exclude these issue types from consideration entirely (add to JQL if
   your board has them): `Epic`, `Spike`. Only implement `Story` and `Bug`
   types.

---

## 4. Development workflow

1. Pull latest `development` and create the feature branch from it.
2. Read the full ticket description and any linked comments/attachments
   for acceptance criteria. If criteria are ambiguous, make the most
   reasonable interpretation, note the assumption explicitly in the PR
   description, and proceed, do not block on ambiguity alone.
3. Implement the change.
4. Write or update tests covering the change. Do not skip this even for
   small changes.
5. Run, in order, and require ALL to pass before proceeding:
   - Install/dependency check
   - Lint
   - Type check (if applicable)
   - Full test suite
6. Self-review the diff specifically for:
   - Hardcoded secrets, API keys, or credentials
   - Missing input validation / injection risks (SQL, command, template)
   - Missing authentication/authorization checks on new endpoints
   - Unsafe deserialization
   - Obvious logic bugs or unhandled edge cases
   - (Remix-specific) `loader`/`action` functions that trust unvalidated
     `request` data, or that expose data to the client that shouldn't
     cross the server/client boundary
   - (Shopify-specific) webhook handlers missing HMAC verification, or
     any code reading `admin.graphql` responses without checking for
     `userErrors`
   If any of the above are found, fix them before committing, do not
   note them and move on.
7. Commit with a message referencing the ticket: `PROJ-<number>: <summary>`
8. Push the branch.
9. Open a PR against `development` with:
   - Summary of the change
   - Link to the Jira ticket
   - Testing performed
   - Any assumptions made due to ambiguous requirements
   - A note if any self-review items in step 6 were found and fixed

---

## 5. PR merge handling

1. Check the PR's mergeable state via the GitHub MCP tool.
2. If there are merge conflicts with `development`:
   - Attempt to resolve ONLY simple, unambiguous conflicts (e.g.
     non-overlapping additions, whitespace/formatting).
   - If a conflict involves overlapping logic changes to the same lines,
     do NOT resolve it automatically. Leave the PR open, add a comment
     explaining the conflict, and flag it for human review.
3. If CI checks are configured and fail, fix the underlying issue and
   push an update, do not disable or skip checks.
4. **Do not merge the PR.** Merging requires human approval regardless of
   how clean the PR is. This restriction stays in place until explicitly
   changed in this file.
5. After opening (or updating) the PR, comment on the Jira ticket with the
   PR link and move the ticket to whatever status your board uses for
   "In Review" (confirm this status name exists on your board first).

---

## 6. Failure handling

- If any step fails unrecoverably (tests can't be made to pass, repo
  won't build, credentials fail, etc.):
  1. Do not leave a half-finished branch silently.
  2. Push whatever work exists to the feature branch for human inspection,
     OR delete the branch if nothing usable was produced, prefer pushing
     partial work with a clear commit message over deleting silently.
  3. Revert the Jira ticket status back to `To Do`.
  4. Add a comment on the ticket explaining what failed and why.
  5. Exit with a non-zero/error status so the scheduler logs it as a failure.

---

## 7. Hard limits (do not do these, ever)

- Do not merge PRs.
- Do not push directly to `development` or `main`.
- Do not delete branches other than the one created for the current ticket.
- Do not modify repository settings, branch protection rules, or CI config
  unless the ticket is explicitly about CI/infra changes.
- Do not modify files unrelated to the ticket's scope.
- Do not touch more than one ticket per run.
- Do not install or run tools/packages outside what's already in the
  project's dependency manifest, unless the ticket requires adding a new
  dependency, and if so, note the new dependency explicitly in the PR.
