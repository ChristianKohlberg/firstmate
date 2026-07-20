# taskstore MCP server

A thin [Model Context Protocol](https://modelcontextprotocol.io) server that exposes the
taskstore HTTP API as native MCP tools, so agents (Claude Code, Codex, ...) can drive the
tracker directly instead of shelling out to a CLI. It is a **drop-in replacement for a
beads/beans-style MCP** for taskstore.

It is a pure client: it makes ordinary HTTP calls to an existing taskstore server and does
not change or embed the server in any way.

## What it does

- Speaks MCP over **stdio** using the official TypeScript SDK.
- Wraps each tracker verb as one MCP tool returning compact JSON.
- **Tracks claim fences in memory** for the life of the process, keyed by ticket id, so
  `start` / `transition` / `done` / `release` include the fencing token automatically. Pass
  an explicit `fence` argument to override.
- **Relays store errors verbatim.** On a 409/403 the tool result carries the store's own
  `message`, `remedy`, `current_state`, and `allowed_transitions`, so the agent can
  self-correct. It works for any workflow shape (`simple`, `factory-default`, ...) because
  convenience verbs resolve target states from the project's workflow definition by
  category, not by hard-coded names.
- Sends an explicit `User-Agent: taskstore-mcp/0.1` on every request, which is required to
  get past the store's edge WAF (a default library User-Agent is served an HTML 403 block
  page). Any non-JSON response is surfaced as a transport error rather than parsed.

## Tools

| Tool | Purpose |
| --- | --- |
| `taskstore_new` | Create a ticket (`project`, `title`, `type`, `priority`, `parent`, `labels`, `body`). Auto Idempotency-Key; surfaces `similar` duplicates. |
| `taskstore_list` | List tickets with filters (`project`, `state`, `type`, `priority`, `label`, `limit`, `cursor`). |
| `taskstore_ready` | List the ready queue (optionally by `project`). |
| `taskstore_show` | Fetch one full ticket by `id` (plus any lease you hold). |
| `taskstore_claim` | Claim a specific ticket by `id`; remembers the fence. |
| `taskstore_next` | Atomically claim the next ready ticket (`project`/`type`/`priority` filters, optional `wait` seconds to poll). |
| `taskstore_start` | Claim if needed, then move into the workflow's in-progress state (override with `to`). |
| `taskstore_transition` | Move a ticket to an explicit `to` state (fence auto-included). |
| `taskstore_done` | Move to the workflow's terminal `done` state. |
| `taskstore_block` | Move to the workflow's blocked state; optional `comment` recorded first. |
| `taskstore_cancel` | Move to the workflow's cancelled terminal state. |
| `taskstore_comment` | Add a comment (`id`, `body`). |
| `taskstore_link` | Attach/update a named link (`key`, `value`), merging with existing links. |
| `taskstore_dep` | Record that a ticket is `blocked_by` another. |
| `taskstore_release` | Release your claim, echoing the fence; clears the remembered fence. |
| `taskstore_projects` | List projects and their workflows. |
| `taskstore_workflow` | Show a project's workflow (states/categories/transitions). |
| `taskstore_whoami` | Identify the token holder if `/whoami` exists; graceful note if not. |

## Install & build

Requires Node.js >= 18.

```bash
cd clients/mcp
npm install
npm run build   # compiles TypeScript to dist/
```

This produces `dist/index.js`, the stdio entrypoint.

## Environment

| Variable | Required | Default |
| --- | --- | --- |
| `TASKSTORE_TOKEN` | yes | — (bearer token, `ts_...`) |
| `TASKSTORE_URL` | no | `https://taskstore-h2dx.onrender.com/v1` |

## Wiring: Claude Code

From a machine where you built `dist/`, add the server (replace the absolute path and
token):

```bash
claude mcp add taskstore \
  --env TASKSTORE_URL=https://taskstore-h2dx.onrender.com/v1 \
  --env TASKSTORE_TOKEN=ts_your_token_here \
  -- node /absolute/path/to/clients/mcp/dist/index.js
```

Or add it to a project's `.mcp.json`:

```json
{
  "mcpServers": {
    "taskstore": {
      "command": "node",
      "args": ["/absolute/path/to/clients/mcp/dist/index.js"],
      "env": {
        "TASKSTORE_URL": "https://taskstore-h2dx.onrender.com/v1",
        "TASKSTORE_TOKEN": "ts_your_token_here"
      }
    }
  }
}
```

Verify with `claude mcp list` (should show `taskstore: ... - ✓ Connected`), then in a session
the tools appear as `taskstore_new`, `taskstore_next`, etc.

## Wiring: Codex

Codex reads MCP servers from `~/.codex/config.toml`:

```toml
[mcp_servers.taskstore]
command = "node"
args = ["/absolute/path/to/clients/mcp/dist/index.js"]

[mcp_servers.taskstore.env]
TASKSTORE_URL = "https://taskstore-h2dx.onrender.com/v1"
TASKSTORE_TOKEN = "ts_your_token_here"
```

## Test (live)

`test/e2e.mjs` spawns the built server through the MCP SDK client and drives a full
lifecycle against the live store in a throwaway project (`mcptest` by default):

```bash
npm run build
TASKSTORE_TOKEN=ts_your_token_here npm test
```

It initializes, lists tools, then runs new -> ready -> next -> start -> comment -> done, plus
one deliberately illegal transition to confirm the store's error text passes through.
Override the project with `TASKSTORE_TEST_PROJECT`.

## Notes

- The `wait` option on `taskstore_next` is implemented client-side (polls the atomic
  ready/claim every ~2s up to `wait` seconds).
- Fences live only in this process. A fresh server process starts with no remembered leases;
  pass an explicit `fence`, or re-`claim`, after a restart.
