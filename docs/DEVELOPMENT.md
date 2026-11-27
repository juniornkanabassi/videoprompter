# Developing Video Prompter

This is the technical reference for building Video Prompter from source, checking a build and controlling the app from scripts and AI tools. The public overview is in the [README](../README.md).

Video Prompter is a native Swift app for macOS 26. Markdown scripts are the source of truth, with a library/editor and a separate floating presenter. The only package dependency is Sparkle 2.10.0, for updates.

## Build and test

Requires macOS 26 or later, full Xcode with Swift 6.2 or later, and its command-line tools. `env.sh` selects the Xcode toolchain and SDK explicitly; the Command Line Tools alone cannot build the SwiftUI app. Accept Xcode's licence and finish its first-launch setup before building. MCP also needs Node 18 or later on PATH; the app and CLI do not need Node.

From the repository root (on my Mac, the `Source/` folder):

```sh
source env.sh
zsh test.sh
zsh mcp/check-mcp.sh
zsh build.sh
```

The build produces `../Outputs/Video Prompter <version>.zip`. Builds are staged outside file-provider folders, signed with the hardened runtime, and both the app and its helper are verified. With the Developer ID certificate in the keychain, `build.sh` signs with it (hardened runtime, secure timestamp), submits the app to Apple's notary service through the `JuniorOS` keychain profile, staples the ticket and checks the result with `spctl`. Set `VIDEOPROMPTER_LOCAL_SIGNING=1` for a quick local build signed with my optional local signing identity (ReadAlong Dev) if present, otherwise ad hoc, and not notarised.

To make a download disk image from an app bundle that has already been verified, run `checks/package-dmg.sh "/path/to/Video Prompter.app" /path/to/output-folder`. It stages in `/private/tmp`, adds the standard Applications shortcut and the install note, and reports the bundle's minimum macOS version and executable architectures. It requires arm64 in both the app and the CLI helper. It writes `Video Prompter <version>.dmg` and refuses to replace an existing DMG; a release upload must be named `VideoPrompter.dmg`. For a Developer ID build it also signs, notarises and staples the disk image.

Optional overrides: `VIDEOPROMPTER_BUILD_ROOT`, `VIDEOPROMPTER_TEST_SCRATCH` and `VIDEOPROMPTER_OUTPUT_ROOT` choose disposable cache and output paths. Use a short path you own outside Documents, such as `/private/tmp/vp-build`. Never test against a personal library.

`test.sh` also runs the grid checker over every Mac and iPad Swift source file and
captures the light/dark snapshot suite in separate, invisible XCTest processes.
Set `VIDEOPROMPTER_SNAPSHOTS` to keep the images in a chosen evidence folder;
otherwise the script prints a temporary output folder and removes it on exit.
An explicit XCTest filter runs only those tests; the normal unfiltered command
always includes both snapshot passes, reusing the test bundle. A failed grid or snapshot
check fails the normal test command. The standalone `checks/check-snapshots.sh`
remains available. Off-grid layout literals need an inline `// grid: ok <reason>`.

The library deliberately supports multiple windows (File > New Library Window,
Shift-Command-L), and keeps an explicit Format menu for the two script editors.
Open Second monitor window uses Control-Command-C, leaving Shift-Command-C to
Show Colors. Text size uses Shift-Command-period/comma; interface size keeps
Command-plus/minus/zero. Camera Only keeps Option-Command-C.

The formatted editor's source-patching model is in `FormattedMarkdownEditModel.swift`;
`PresenterView.swift` holds the presenter's views separately from its controller;
`CameraModel.swift` owns the camera state separately from its window controls.

`test.sh` records each disposable defaults suite and removes its plist after XCTest exits. Use the same runner for a Release test bundle, with testable imports enabled and a separate cache:

```sh
source env.sh
release_tests=/private/tmp/vp-release-tests
"$SWIFT" build --configuration release --build-tests -Xswiftc -enable-testing --scratch-path "$release_tests"
test_bin=$("$SWIFT" build --configuration release --build-tests -Xswiftc -enable-testing --scratch-path "$release_tests" --show-bin-path)
zsh checks/run-xctest.sh "$XCTEST" "$test_bin/PrompterCoreTests.xctest"
```

Run built XCTest bundles through `checks/run-xctest.sh`, which preserves failures and cleans recorded suites on cancellation too. The snapshot and iPad-link checks already use it.

## Install from source

From a source checkout, install with `zsh install.sh`. The guarded installer refuses to run while the app is open, verifies the archive and keeps the previous installation if anything fails. It also links `~/.local/bin/videoprompter`. Keep the previous archive so you can roll back.

A drag-installed app does not need this source tree, Xcode or `install.sh`. It includes the CLI at `Contents/Helpers/videoprompter` and the MCP adapter at `Contents/Resources/mcp/videoprompter-mcp.mjs`, but does not create a PATH link or configure an AI host.

App details: bundle ID `com.juniornkanabassi.VidPrompt` (kept from the earlier name so permissions and settings survive), data folder `~/Library/Application Support/Video Prompter`, default recordings folder `~/Movies/Video Prompter`.

## Checking a built app in a disposable location

```sh
work=$(mktemp -d /private/tmp/vp-check.XXXXXX)
ditto -x -k '../Outputs/Video Prompter <version>.zip' "$work"
source env.sh
python3 checks/check-built-app.py "$work/Video Prompter.app"
```

The checker creates its own `--data-directory`, runs the packaged CLI and MCP, and reads the app's accessibility state without sending input or changing focus. The terminal needs Accessibility permission for the GUI checks; if it is denied, the check fails rather than passes. Only the checker's own disposable process is stopped. Evidence is kept in the temporary folder it prints. `test.sh` separately builds and runs the XCTest bundle; external, simulator and audio acceptance tests are opt-in and reported as skipped unless configured.

Agent checks must never launch the executable directly or open the installed app. Use the packaged checkers: they re-identify and ad-hoc sign a copy, set a disposable home and data folder, and invoke the council's `launch-hidden.sh` through `checks/agent_launch.py`. `--agent-screen` keeps all windows invisible, click-through and non-activating. No visible check mode exists. If the hidden app exposes no accessibility windows, report that limit without revealing it.

Only the real bundle ID installed in `/Applications` (including `JuniorOS Apps`) or the user’s `Applications` folder may request capture permission, and only while interactive. Headless launches and agent copies never ask. Opening any device requires existing authorization. Local/ad-hoc build packages use the `.development` bundle ID and the production installer refuses them.

## Command line and AI control

Automatic scroll `resume` honours the saved Start delay (3 seconds by default). During it, navigation and status replies include `state: "starting"` and integer `countdown` seconds remaining. Once running, `countdown` is 0. Repeating `resume` during the countdown does not reset it. CLI help and the MCP tool description share this contract.

Video Prompter exposes its existing app actions through a private Unix socket, a bundled CLI and an MCP shim. It requires macOS 26; MCP requires Node 18 or later. The MCP shim answers `initialize` for protocol versions 2025-06-18 and 2025-11-25 (any other offer gets 2025-06-18, as before), and serves MCP 2026-07-28 per request beside it (3.1.0, α): a request is modern when it is `server/discover` or its `params._meta` names `io.modelcontextprotocol/protocolVersion` or `io.modelcontextprotocol/clientCapabilities`, and then both are required. Modern `tools/list` adds a title, `readOnlyHint`, `destructiveHint`, `idempotentHint` and `openWorldHint` (destructive unless the tool only reads or adds; open world for the iPad, anything that may download speech assets, and library or file writes that iCloud Drive may sync) and an `outputSchema`; modern calls return `structuredContent` equal to the JSON text, refuse unknown tools and non-object `arguments` with -32602, and report invalid fields as `isError` before the CLI runs. Legacy replies are unchanged. `videoprompter --version` prints `videoprompter <version>` from the app bundle, offline (with `--json`: `{"ok":true,"data":{"name":"videoprompter","version":"..."}}`). The source installer links `~/.local/bin/videoprompter` after a verified local install. A downloaded app does not create that link.

For a standard drag installation, set the real app path and use the bundled helper directly:

```sh
VIDEOPROMPTER_APP="/Applications/Video Prompter.app"
"$VIDEOPROMPTER_APP/Contents/Helpers/videoprompter" --help
"$VIDEOPROMPTER_APP/Contents/Helpers/videoprompter" status --json
```

The short `videoprompter` examples below assume the optional command link exists and `~/.local/bin` is on PATH. Otherwise, replace `videoprompter` with the full helper path. These CLI commands do not need Node.

| Command | Example |
|---|---|
| Report state, including speed, camera and recording (never launches) | `videoprompter status --json` |
| List scripts | `videoprompter script list` |
| Read a script's Markdown, folder and tags | `videoprompter script read 'My Script'` |
| Create a script from text, with retry protection | `videoprompter script create --title Intro --text '# Intro' --request-id intro1` |
| Create a script from standard input | `cat intro.md \| videoprompter script create --title Intro --text -` |
| Import, with retry protection | `videoprompter script import ./script.md --request-id take1` |
| Select by ID or exact title | `videoprompter script open 'My Script'` |
| Rename a script | `videoprompter script rename 'My Script' --title 'Launch video'` |
| Replace a script's tags (`none` clears them) | `videoprompter script tag 'My Script' --tags 'launch, draft'` |
| Move a script to a folder (`none` for All Scripts) | `videoprompter script move 'My Script' --folder Drafts` |
| Duplicate a script, with retry protection | `videoprompter script duplicate 'My Script' --request-id copy1` |
| Save a script's Markdown to a file (`--replace --yes` to overwrite) | `videoprompter script export 'My Script' --path ./my-script.md` |
| Move a script to Recently Deleted | `videoprompter script delete 'My Script' --yes` |
| List Recently Deleted | `videoprompter script trash` |
| Restore from Recently Deleted | `videoprompter script restore 'My Script'` |
| List, create and rename folders | `videoprompter folder list`, `folder create Drafts --request-id drafts1`, `folder rename Drafts --name 'In progress'` |
| Present the selection or a named script | `videoprompter present 'My Script'` |
| Close the presenter | `videoprompter presenter close` |
| Pause | `videoprompter pause` |
| Resume | `videoprompter resume` |
| Reset reading position | `videoprompter back-to-start` |
| Next or previous passage | `videoprompter next-passage`, `videoprompter previous-passage` |
| Move to a word number, as `status` counts them | `videoprompter seek 120` |
| Set tracking (`voice` or `manual`) | `videoprompter set-mode manual` |
| Set interface zoom (100, 110, 125, 150, 175 or 200) | `videoprompter set-zoom 150` |
| Report or change presenter settings: speed, text size, font, mirroring, reading line, colours, spacing, stage directions, language, Voice microphone and more | `videoprompter settings get`, `videoprompter settings set --speed 150 --text-size 60 --mirror on` |
| List, apply and save saved settings | `videoprompter preset list`, `preset apply Studio`, `preset save Studio --request-id studio1` |
| List cameras, with view, mirroring, rotation and framing guides | `videoprompter camera list` |
| Choose a camera | `videoprompter camera select 'FaceTime HD Camera'` |
| Show the camera behind the script (`on`), alone (`only`) or not (`off`); mirror or rotate it | `videoprompter camera set on --rotation auto` |
| Framing guides and frame marker for the selected camera | `videoprompter camera guides --thirds on --marker 9:16` |
| List microphones for Voice and for recording | `videoprompter microphone list` |
| Start recording the shown camera, with retry protection | `videoprompter record start --yes --request-id take1` |
| Stop recording and report the saved file | `videoprompter record stop --recording <id>` |
| Recording quality, microphone and audio format | `videoprompter record set --quality high --float-audio off` |
| Drive Video Prompter on a linked iPad, or report what it shows | `videoprompter ipad --present 'My Script' --mode manual --speed 150 --run on` |
| MCP tools manifest | `videoprompter mcp-manifest` |
| Full help, with every option and its valid values | `videoprompter --help` |

Options can go before or after the command words, and flags can be written `--text-size 60`, `--text-size=60` or `--textSize=60`. `--json` prints one response line. `--show` brings the library or presenter forward, and only works with `script open` or `present`; no other command changes focus. If Video Prompter is closed, commands using its normal library start it headless and wait up to 10 seconds, checking the socket every 20 ms. With `--data-directory`, the CLI never launches an app: start the re-identified copy with the authorised hidden launcher first. This prevents a startup race from opening a second copy. A headless copy has no library window on screen, no Dock icon, no menu bar and no update prompt; `present` still puts the presenter up. It becomes the ordinary app when a command passes `--show`, when you open Video Prompter from the Dock, Spotlight or Finder, or when you click into it, and it quits by itself after 10 minutes without a command while nothing is on screen and nothing is recording. `status` reports `headless`. A headless copy never makes its library window, and the installed app bundle starts as an agent (`LSUIElement`) and becomes the ordinary app on an interactive launch, so not even a frame of a window or a Dock tile appears. `python3 checks/check-headless.py <app>` checks this on a re-identified copy, sampling the screen every 5 ms through `checks/watch-headless.swift`; all launches go through the authorised hidden launcher; the check has no visible mode. Exit codes: 0 success, 1 action or connection error, 2 usage error. With `--json`, stdout is exactly one line: `{"ok":true,"result":{...}}` on success, or `{"ok":false,"error":{"code":"...","message":"..."}}` on failure, including usage errors (`code: "usage"`, exit 2) and a closed app (`agent_not_running` or `connection`, exit 1). `status` is the exception that never fails for a closed app: it answers `{"ok":true,"result":{"running":false,...}}`. `zsh checks/agent-conformance.sh` runs the shared JuniorOS agent conformance harness on the real CLI and MCP shim against a fake control socket, never launching the app. A bundled helper uses its own app's identity. `--data-directory /private/tmp/vpc-test` isolates app data and preferences (keep the socket path under 104 UTF-8 bytes). On its own it does not isolate the whole account or window restoration; the packaged checker also uses an isolated home folder and restoration arguments.

Every command acts through the running app, so its effect shows in the library, Settings panel, presenter or Camera window at once. Commands that would discard work refuse instead: presenter commands answer `presenter_editing` while a presenter edit is open, `script delete` answers `script_presented` for the script on screen, and recording settings and camera choice answer `recording_active` while recording. Errors carry a short `code` and a message naming the next step. Creating, importing or duplicating a script selects it, as the app does, so when several agents share one app, pass a script ID to `present` rather than relying on the selection.

`script delete` needs `--yes` and only moves the script to Recently Deleted, where `script restore` or the app's Restore button brings it back. `record start` needs `--yes`, never raises a permission prompt and needs the camera already showing, in the Camera window or behind the script after `camera set on`; the Camera window shows the timer and Stop button. Recordings go to `Movies/Video Prompter`, and `record start` returns a recording id. Stop with `record stop --recording <id>` (or `--force` to stop any recording); it reports the saved file. Camera view, mirror and rotation changes are refused while recording. Script text can be created, read and exported but not replaced, and folders and saved settings cannot be deleted from the command line, because the app has no undo for those. Window placement, full screen, the microphone test, linking files and the editor's own font remain in the app.

Claude Code:

```sh
claude mcp add videoprompter -- node "/Applications/Video Prompter.app/Contents/Resources/mcp/videoprompter-mcp.mjs"
```

Codex, in `~/.codex/config.toml` (use the absolute path from `command -v node` if the host cannot find Node):

```toml
[mcp_servers.videoprompter]
command = "node"
args = ["/Applications/Video Prompter.app/Contents/Resources/mcp/videoprompter-mcp.mjs"]
```

Change these example paths to match where you installed the app. Any other stdio MCP host needs the command `node` with the matching bundled shim path as its argument; add `--data-directory /private/tmp/vpc-test` to isolate a test connection. The shim finds its own bundled helper. You set up the host yourself; the app does not run any setup command.

The socket is `control.sock` in the app's data folder: folder permissions 0700, socket 0600, and only processes from the same user can connect. Video Prompter data and disposable test data stay separate. Creation request IDs (`script create`, `script import`, `script duplicate`, `folder create`, `preset save` and `record start`) are idempotent within one app session. A repeated ID returns the first result with `"repeated": true`. Text sent with `--text`, including `--text -` from standard input, must fit in a 64 KB JSON request after escaping. Use `script import` for larger files. Replies share a 128 MiB budget across connected clients; oversized replies are rejected during serialisation. A stalled reply is closed after five seconds. Markdown imports are linked to the original both ways, as in the app; converted formats are not linked. Resuming Voice may ask for microphone permission if access has not been decided yet. Token savings have not been measured and are not claimed.

## Release status

Release builds are Developer ID signed, notarised and stapled, and so is the disk image. Gatekeeper acceptance is checked with `spctl` on the build Mac; the full install and removal workflow for a new user on another Mac remains unverified. Updates use Sparkle 2.10.0, as in Talk & Read. The feed is `https://juniornkanabassi.com/apps/videoprompter/appcast.xml` and each update is a zip signed with an EdDSA key kept in the login keychain (account `videoprompter`). `zsh release.sh --website <website checkout> --notes <notes.md>` builds, signs the zip, writes the appcast item, publishes `VideoPrompter_<version>.zip` and `VideoPrompter.dmg` as a release of this repository from a pushed `v<version>` tag, then verifies both downloads; `--dry-run` does everything except publish. Updates stay off in local builds and until `SUPublicEDKey` in `Resources/Info.plist` holds the real public key from Sparkle's `generate_keys --account videoprompter`.

If notarisation times out, the build retains its staged bundle or disk image and submission log in the printed temporary folder. Use the printed submission ID with `xcrun notarytool info` and the printed staple, verification and archive commands after Apple reports Accepted. Do not resubmit the same pending upload.

## Notes kept from the earlier README

Version 2.0.0 was the first release signed with Developer ID and notarised by Apple. The visual quick-start guide uses genuine high-resolution captures of version 1.2.2 with fictional scripts, short on-screen instructions, music and sound effects, and no narration.

Which speech languages and audio formats work is checked while the app runs. Testing of the speech download, failure and retry steps on a brand-new user account is still pending, as is testing recording with real cameras and microphones and confirming that specific recording and screen-sharing apps leave the presenter window out.
