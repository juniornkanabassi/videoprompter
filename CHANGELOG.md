# Changelog

Video Prompter's release notes for its command line and MCP interface. Earlier releases are recorded in their tags and the project memory.

## [Unreleased]

## [3.1.0] - 2026-11-27

Maturity α.

### Added

- MCP: 2026-07-28 served per request beside `initialize`, with `server/discover`, `resultType`, server info in `_meta`, `ttlMs: 0` and `cacheScope: "private"`. A request is modern when it is `server/discover` or its `_meta` names the protocol version or client capabilities; both are then required (-32602 otherwise, -32022 for an unsupported version). Existing clients see no change.
- MCP: modern `tools/list` gives every one of the 47 tools a title, the four behaviour hints and an `outputSchema`; modern calls return `structuredContent` matching the JSON text. Unknown tools and non-object `arguments` (including `null`) are -32602, and invalid fields are an `isError` result naming the field, all before the CLI runs.
- MCP: `initialize` echoes 2025-11-25 when a client asks for it; every other offer still gets 2025-06-18.
- CLI: `videoprompter --version` prints `videoprompter 3.1.0`, offline.
- CLI: `mcp-manifest` adds an `about` object with each tool's title and hints. The `tools` entries are unchanged.
- `checks/agent-conformance.sh`, the shared conformance harness run against a fake control socket, with a baseline captured from 3.0.0.

### Fixed

- MCP: an invalid JSON-RPC request with a string or number id is answered with that id instead of `null`, so clients can match the error to the request.
