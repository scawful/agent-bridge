# agent-bridge

Lets Claude Code, the Claude desktop app, and Codex open files, docs, diffs, and plan
reviews in your running Emacs. Agents call the `emacs` MCP server; it calls
`emacsclient --eval "(agent-bridge-dispatch JSON)"`. No agent-supplied Lisp runs.

## Tools the agent sees

| Tool | Emacs does |
|---|---|
| `emacs_open_file` | Opens path at line in a right side window (focus stays) |
| `emacs_show_document` | Shows agent-written Markdown/Org in a read-only `*agent: title*` buffer |
| `emacs_show_diff` | Diff of a file vs proposed content; file untouched |
| `emacs_open_url` | Opens an http(s) URL (browser, or EWW with `agent-bridge-url-in-emacs`) |
| `emacs_request_review` | Adds a plan to the inbox; RET opens it in plan-review |
| `emacs_get_context` | Returns your current buffer, file, line, selection, visible files |
| `emacs_notify` | Leaves a message in the inbox |

Every request lands in `SPC o a i` (Agent Inbox). If Emacs is closed, requests queue in
`~/.local/state/agent-bridge/pending.jsonl` and replay on the next start.

## Registration (done 2026-09-26)

- Claude Code / desktop: `claude mcp add --scope user emacs -- ~/src/tools/agent-bridge/bin/emacs-agent mcp`
- Codex: `[mcp_servers.emacs]` in `~/.codex/config.toml`
- Shell: `emacs-agent open FILE --line N --reason "..."` (symlink in `~/.local/bin`)

## Options

- `agent-bridge-display`: `side` (default), `other`, or `inbox` (record only, never pop windows)
- `agent-bridge-allow-focus`: let an agent select the window when it passes `focus`
- `EMACS_SOCKET_NAME`: override socket discovery
