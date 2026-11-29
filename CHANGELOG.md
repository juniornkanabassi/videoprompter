# Changelog

Video Prompter's release notes for its command line and MCP interface. Earlier releases are recorded in their tags and the project memory.

## [Unreleased]

### Fixed (3.3.0 beta 2, build 81)

- Full screen from the keyboard: View > Enter Full Screen (Control-Command-F, and the system's Globe-F) works again in every window, the presenter included.

## [3.3.0] - 2026-11-28 (Beta)

Maturity β. The first public Beta, a separate app ("Video Prompter Beta") beside Video Prompter with its own settings and data, updating from its own feed. Stable users are not offered it.

### Added

- LUMIX over USB-C (camera in PC (Tether) mode): record on the camera's own card from the presenter bar, a red REC tally on the prompter, and ISO, shutter, iris and white balance menus. CLI and MCP: `lumix status`, `lumix record on|off`, `lumix set`.
- HDMI REC tally through a Blackmagic DeckLink, for a LUMIX whose USB-C port holds an SSD: with the camera's time code counting up only while recording (REC RUN) and sent over HDMI, the prompter shows REC. Off until the input is named (`defaults write com.juniornkanabassi.VidPrompt.beta lumixHDMITimecodeInput "Cam A"`); it gives the input up whenever Video Prompter's own camera picture uses it.

## [3.2.1] - 2026-11-27

Maturity α. Installer fix only; the app, CLI and MCP interface are unchanged apart from the version number.

### Fixed

- `install.sh`: Ctrl-C, a closed terminal or a TERM while the old app is moved aside no longer leaves `/Applications/JuniorOS Apps/Video Prompter.app` missing. The previous app is put back, and an unverified new copy is removed first. SIGKILL and power loss still cannot be caught; the previous app then stays in `.Video Prompter previous.*` beside it.
- `install.sh`: a failed rollback now says so and names where the previous app is kept, instead of always printing "the previous app was restored". A first install that fails no longer claims a previous app was restored. A failed step still exits 1; an interrupted run now exits 130 instead of dying on the signal.

## [3.2.0] - 2026-11-27

Maturity α. Brings the installed Alpha (`alpha/morning-safe`, 03ee9e3) and the tested iPad Control parity line (`alpha/3.1-speed-parity`, 15ac56f) into main on top of 3.1.0. Voice follow is unchanged from 3.0.0 (the passage recovery tried on the Alpha branches was rejected and is not included).

### Added

- iPad Control: Channel choice (Left, Right, Both) for a multi-channel Mac mic, and Microphone volume for the Mac mic, applied to a listening relay at once.
- iPad Control Guides menu: centre cross or dot, guide colour, guide strength and darken outside frame. An older iPad that does not report them keeps the old menu.
- Text panel: Weight, Alignment, Text colour and Stage directions on the Mac presenter, iPad Control and the iPad.
- Library editor: uses the presenter's font and spacing, full width by default, with keyboard-focusable handles on each column edge to narrow or widen the text (Text column menu in Writing settings).
- App icons: orange, blue and white by release channel.
- CLI/MCP `status`: `invisibleWindows: true` for an `--agent-screen` copy; `camera` status adds `selectedDevicePresent` and `backAfterDriverRestart`.

### Changed

- Presenter edit box: the camera shows through at reading darkness, with a reading halo and a scrim that keeps editable text readable over a bright frame; no zebras or false colour while editing; Cancel and Save always fit at 200%.
- "Editor font" defaults to "Same as presenter"; a saved Lexend Deca default migrates once.
- Build: conflicting channel and alpha or beta flags are refused.
- Packaged check finds the hidden launcher under `~/JuniorOS` and accepts Alpha, Beta and development bundles.

### Fixed

- Camera: a camera input that disappears (for example after a capture driver restart) is released and reattached when macOS returns it, also after a take lets go; a failed reattach is retried; only the shared recorder holds the shared session's inputs.
- Editor: blank lines add and remove exactly one line break; Select All then Delete empties the file; no edit drops a code fence; Windows (CRLF) files keep their line endings; typing after an empty code block starts a paragraph; an edit from a paragraph into a `~~~` block no longer crashes.

## [3.1.0] - 2026-11-27

Maturity α.

### Added

- MCP: 2026-07-28 served per request beside `initialize`, with `server/discover`, `resultType`, server info in `_meta`, `ttlMs: 0` and `cacheScope: "private"`. A request is modern when it is `server/discover` or its `_meta` names the protocol version or client capabilities; both are then required (-32602 otherwise, -32022 for an unsupported version). Existing clients see no change.
- MCP: modern `tools/list` gives every one of the 47 tools a title, the four behaviour hints and an `outputSchema`; modern calls return `structuredContent` matching the JSON text. Unknown tools and non-object `arguments` (including `null`) are -32602, and invalid fields are an `isError` result naming the field, all before the CLI runs.
- MCP: `initialize` echoes 2025-11-25 when a client asks for it; every other offer still gets 2025-06-18.
- CLI: `videoprompter --version` prints `videoprompter 3.1.0`, offline; with `--json` it prints `{"ok":true,"data":{"name":"videoprompter","version":"3.1.0"}}`. Existing help text is unchanged.
- CLI: `mcp-manifest` adds an `about` object with each tool's title and hints. The `tools` entries are unchanged.
- `checks/agent-conformance.sh`, the shared conformance harness run against a fake control socket, with a baseline captured from 3.0.0.
