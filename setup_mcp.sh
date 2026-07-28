#!/usr/bin/env bash
# Run this ONCE to register the MCP servers with Claude Code.
# Lives at <repo>/claude-agents/setup_mcp.sh, sources ./.env automatically.
#
# Jira is NOT an MCP server here: no Jira MCP server is published on npm, and
# the official Atlassian remote MCP requires an interactive OAuth browser flow
# that a scheduler cannot complete. The agent uses claude-agents/jira.mjs
# (plain REST) instead.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "Loading environment from $SCRIPT_DIR/.env..."
set -a
# shellcheck disable=SC1091
source "$SCRIPT_DIR/.env"
set +a

echo "Checking required environment variables..."
: "${GITHUB_TOKEN:?GITHUB_TOKEN is not set. Check claude-agents/.env}"
: "${JIRA_HOST:?JIRA_HOST is not set.}"
: "${JIRA_EMAIL:?JIRA_EMAIL is not set.}"
: "${JIRA_API_TOKEN:?JIRA_API_TOKEN is not set.}"
: "${JIRA_PROJECT_KEY:?JIRA_PROJECT_KEY is not set (e.g. PROJ). Check claude-agents/.env}"
: "${REPO_SLUG:?REPO_SLUG is not set (e.g. your-org/your-repo). Check claude-agents/.env}"

# Drop the stale registrations: @modelcontextprotocol/server-jira does not
# exist on npm (404), and server-github is archived + was getting no token.
echo "Removing stale MCP servers (ignore 'not found' warnings)..."
claude mcp remove jira 2>/dev/null || true
claude mcp remove github 2>/dev/null || true

echo "Adding GitHub MCP server (official remote, header auth)..."
claude mcp add --transport http github https://api.githubcopilot.com/mcp/ \
  --header "Authorization: Bearer ${GITHUB_TOKEN}"

echo ""
echo "Verifying Jira REST access (no MCP server involved)..."
node "$SCRIPT_DIR/jira.mjs" whoami

echo ""
echo "Done. Verify MCP with:"
echo "  claude mcp list"
echo ""
echo "Test GitHub access with:"
echo "  claude -p \"Using the GitHub MCP tools, list branches in ${REPO_SLUG}.\""
echo ""
echo "Test Jira access with:"
echo "  node claude-agents/jira.mjs next"
