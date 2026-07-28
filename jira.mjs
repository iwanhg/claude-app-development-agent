#!/usr/bin/env node
// Jira REST helper for the autonomous agent.
//
// There is no published Jira MCP server, and the official Atlassian remote MCP
// needs an interactive OAuth browser flow, unusable from a scheduler. This
// script is the agent's only Jira interface. It is deliberately the single
// allowlisted entry point: `Bash(node claude-agents/jira.mjs:*)`.
//
// Uses /rest/api/3/search/jql, the old /rest/api/3/search was removed by
// Atlassian (CHANGE-2046).
//
// Commands:
//   whoami
//   next                                 top eligible ticket per CLAUDE.md JQL
//   search [--jql "..."] [--max N]
//   get <KEY>
//   transitions <KEY>
//   transition <KEY> "<Status Name>"
//   comment <KEY> "<text>"
//   assign <KEY> [accountId]
//
// Mutating commands honour --dry-run (or DRY_RUN=1): they print the request
// they would send and exit 0 without calling Jira.
//
// Set JIRA_ASSIGNEE in .env to scope 'next'/'search' to one engineer's tickets
// (email, accountId, "currentUser()", or "unassigned").

import { readFileSync, existsSync } from 'fs';
import { dirname, join } from 'path';
import { fileURLToPath } from 'url';

const SCRIPT_DIR = dirname(fileURLToPath(import.meta.url));

// .env fills in anything not already exported, so run_agent.sh's `set -a;
// source .env` and a bare `node jira.mjs` both work.
const envFile = join(SCRIPT_DIR, '.env');
if (existsSync(envFile)) {
  for (const line of readFileSync(envFile, 'utf-8').split('\n')) {
    if (line.startsWith('#') || !line.trim()) continue;
    const eq = line.indexOf('=');
    if (eq < 0) continue;
    const key = line.slice(0, eq).trim();
    if (process.env[key] === undefined) process.env[key] = line.slice(eq + 1).trim();
  }
}

const {
  JIRA_HOST,
  JIRA_EMAIL,
  JIRA_API_TOKEN,
  JIRA_PROJECT_KEY,
  JIRA_JQL,
  JIRA_ASSIGNEE,
  AGENT_JIRA_ACCOUNT_ID,
} = process.env;
for (const [k, v] of Object.entries({ JIRA_HOST, JIRA_EMAIL, JIRA_API_TOKEN })) {
  if (!v) fail(`${k} is not set (check claude-agents/.env)`);
}
if (!JIRA_PROJECT_KEY && !JIRA_JQL) {
  fail('JIRA_PROJECT_KEY is not set (check claude-agents/.env). Set JIRA_JQL instead for full control.');
}

// JIRA_ASSIGNEE scopes task selection to one engineer's tickets, so several
// engineers can point the agent at the same board without racing each other for
// the same ticket. Accepts an email, an accountId, the literal "currentUser()",
// or "unassigned" — all verified against the live API. Only applies to the
// generated JQL below; JIRA_JQL is a full override, so add your own assignee
// clause to it if you need one.
function assigneeClause(raw) {
  const v = (raw || '').trim();
  if (!v) return null;
  if (/^unassigned$/i.test(v)) return 'assignee is EMPTY';
  if (/^currentUser\(\)$/i.test(v)) return 'assignee = currentUser()';
  return `assignee = "${v.replace(/"/g, '\\"')}"`;
}

// Ordered by Rank, the field behind the board's drag-and-drop position, so
// the agent picks tickets in the order they appear in the Work view. Priority is
// intentionally not in the sort: if it led, a High-priority ticket lower on the
// board would jump the queue and the board would no longer reflect run order.
//
// JIRA_JQL overrides this entirely, for boards whose workflow doesn't fit this
// shape (different statuses, extra issue types, a non-"open sprint" model).
const DEFAULT_JQL =
  JIRA_JQL ||
  [
    `project = ${JIRA_PROJECT_KEY}`,
    'sprint in openSprints()',
    'status = "To Do"',
    'issuetype in (Story, Bug)',
    assigneeClause(JIRA_ASSIGNEE),
  ]
    .filter(Boolean)
    .join(' AND ') + ' ORDER BY Rank ASC';

const argv = process.argv.slice(2);
const DRY_RUN = argv.includes('--dry-run') || process.env.DRY_RUN === '1';
const args = argv.filter((a) => a !== '--dry-run');

function fail(msg) {
  console.error(`jira.mjs: ${msg}`);
  process.exit(1);
}

function flag(name, fallback = null) {
  const i = args.indexOf(`--${name}`);
  return i >= 0 && args[i + 1] ? args[i + 1] : fallback;
}

const authHeader =
  'Basic ' + Buffer.from(`${JIRA_EMAIL}:${JIRA_API_TOKEN}`).toString('base64');

async function api(path, { method = 'GET', body } = {}) {
  const res = await fetch(`${JIRA_HOST}${path}`, {
    method,
    headers: {
      Authorization: authHeader,
      Accept: 'application/json',
      ...(body ? { 'Content-Type': 'application/json' } : {}),
    },
    ...(body ? { body: JSON.stringify(body) } : {}),
  });

  const text = await res.text();
  if (!res.ok) {
    let detail = text;
    try {
      const j = JSON.parse(text);
      detail = (j.errorMessages || []).concat(Object.values(j.errors || {})).join('; ') || text;
    } catch {
      /* non-JSON error body, use raw text */
    }
    fail(`HTTP ${res.status} on ${method} ${path}: ${detail}`);
  }
  return text ? JSON.parse(text) : null;
}

// --- Atlassian Document Format ------------------------------------------

function adfToText(node, depth = 0) {
  if (!node) return '';
  if (typeof node === 'string') return node;

  const kids = (n) => (n.content || []).map((c) => adfToText(c, depth + 1)).join('');

  switch (node.type) {
    case 'doc':
      return (node.content || []).map((c) => adfToText(c, depth)).join('\n\n').trim();
    case 'paragraph':
      return kids(node);
    case 'heading':
      return `${'#'.repeat(node.attrs?.level || 1)} ${kids(node)}`;
    case 'bulletList':
    case 'orderedList':
      return (node.content || [])
        .map((item, i) => {
          const marker = node.type === 'orderedList' ? `${i + 1}.` : '-';
          return `${'  '.repeat(depth)}${marker} ${adfToText(item, depth).trim()}`;
        })
        .join('\n');
    case 'listItem':
      return (node.content || []).map((c) => adfToText(c, depth)).join('\n');
    case 'codeBlock':
      return '```\n' + kids(node) + '\n```';
    case 'blockquote':
    case 'panel':
      return (node.content || []).map((c) => `> ${adfToText(c, depth)}`).join('\n');
    case 'rule':
      return '---';
    case 'hardBreak':
      return '\n';
    case 'text': {
      let t = node.text || '';
      for (const m of node.marks || []) {
        if (m.type === 'code') t = `\`${t}\``;
        else if (m.type === 'strong') t = `**${t}**`;
        else if (m.type === 'em') t = `_${t}_`;
        else if (m.type === 'link' && m.attrs?.href) t = `[${t}](${m.attrs.href})`;
      }
      return t;
    }
    case 'inlineCard':
      return node.attrs?.url || '';
    case 'mention':
      return `@${node.attrs?.text || node.attrs?.id || ''}`;
    default:
      return kids(node);
  }
}

function textToAdf(text) {
  return {
    type: 'doc',
    version: 1,
    content: String(text)
      .split('\n\n')
      .map((para) => ({
        type: 'paragraph',
        content: para.split('\n').flatMap((line, i) =>
          i === 0
            ? [{ type: 'text', text: line }]
            : [{ type: 'hardBreak' }, { type: 'text', text: line }],
        ),
      })),
  };
}

// --- commands ------------------------------------------------------------

const SEARCH_FIELDS = 'summary,status,priority,issuetype,assignee';

function slim(issue) {
  const f = issue.fields || {};
  return {
    key: issue.key,
    type: f.issuetype?.name,
    status: f.status?.name,
    priority: f.priority?.name,
    assignee: f.assignee?.displayName || null,
    summary: f.summary,
  };
}

async function search(jql, max) {
  const params = new URLSearchParams({ jql, maxResults: String(max), fields: SEARCH_FIELDS });
  const data = await api(`/rest/api/3/search/jql?${params}`);
  return (data.issues || []).map(slim);
}

async function resolveTransition(key, statusName) {
  const { transitions = [] } = await api(`/rest/api/3/issue/${key}/transitions`);
  const want = statusName.toLowerCase();
  const match =
    transitions.find((t) => t.to?.name?.toLowerCase() === want) ||
    transitions.find((t) => t.name?.toLowerCase() === want);
  if (!match) {
    const available = transitions.map((t) => `"${t.to?.name}" (via "${t.name}")`).join(', ');
    fail(
      `no transition from ${key}'s current status to "${statusName}". ` +
        `Reachable now: ${available || 'none'}`,
    );
  }
  return match;
}

function out(v) {
  console.log(typeof v === 'string' ? v : JSON.stringify(v, null, 2));
}

const [cmd, ...rest] = args;

switch (cmd) {
  case 'whoami': {
    const me = await api('/rest/api/3/myself');
    out({ accountId: me.accountId, displayName: me.displayName, email: me.emailAddress });
    break;
  }

  case 'next': {
    const issues = await search(DEFAULT_JQL, 1);
    // CLAUDE.md §3.2: zero results is a normal, successful outcome, the caller
    // must stop, not invent work. Exit 0 so the scheduler doesn't log a failure.
    out(issues.length ? issues[0] : { result: 'no eligible tickets in active sprint' });
    break;
  }

  case 'search': {
    out(await search(flag('jql', DEFAULT_JQL), Number(flag('max', '10'))));
    break;
  }

  case 'get': {
    const key = rest[0];
    if (!key) fail('usage: get <KEY>');
    const issue = await api(
      `/rest/api/3/issue/${key}?fields=summary,description,status,priority,issuetype,assignee,comment,labels`,
    );
    const f = issue.fields || {};
    out({
      ...slim(issue),
      labels: f.labels || [],
      url: `${JIRA_HOST}/browse/${issue.key}`,
      description: f.description ? adfToText(f.description) : null,
      comments: (f.comment?.comments || []).map((c) => ({
        author: c.author?.displayName,
        created: c.created,
        body: adfToText(c.body),
      })),
    });
    break;
  }

  case 'transitions': {
    const key = rest[0];
    if (!key) fail('usage: transitions <KEY>');
    const { transitions = [] } = await api(`/rest/api/3/issue/${key}/transitions`);
    out(transitions.map((t) => ({ id: t.id, name: t.name, to: t.to?.name })));
    break;
  }

  case 'transition': {
    const [key, status] = rest;
    if (!key || !status) fail('usage: transition <KEY> "<Status Name>"');
    const t = await resolveTransition(key, status);
    if (DRY_RUN) {
      out({ dryRun: true, would: `transition ${key} to "${t.to?.name}" via "${t.name}" (id ${t.id})` });
      break;
    }
    await api(`/rest/api/3/issue/${key}/transitions`, {
      method: 'POST',
      body: { transition: { id: t.id } },
    });
    out({ ok: true, key, status: t.to?.name });
    break;
  }

  case 'comment': {
    const [key, ...bodyParts] = rest;
    const body = bodyParts.join(' ');
    if (!key || !body) fail('usage: comment <KEY> "<text>"');
    if (DRY_RUN) {
      out({ dryRun: true, would: `comment on ${key}`, body });
      break;
    }
    const res = await api(`/rest/api/3/issue/${key}/comment`, {
      method: 'POST',
      body: { body: textToAdf(body) },
    });
    out({ ok: true, key, commentId: res.id });
    break;
  }

  case 'assign': {
    const key = rest[0];
    if (!key) fail('usage: assign <KEY> [accountId]');
    let accountId = rest[1] || AGENT_JIRA_ACCOUNT_ID;
    if (!accountId) accountId = (await api('/rest/api/3/myself')).accountId;
    if (DRY_RUN) {
      out({ dryRun: true, would: `assign ${key} to ${accountId}` });
      break;
    }
    await api(`/rest/api/3/issue/${key}/assignee`, { method: 'PUT', body: { accountId } });
    out({ ok: true, key, accountId });
    break;
  }

  default:
    fail(
      `unknown command "${cmd ?? ''}". ` +
        'Try: whoami | next | search | get | transitions | transition | comment | assign',
    );
}
