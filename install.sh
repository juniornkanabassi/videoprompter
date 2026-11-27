#!/bin/zsh
set -euo pipefail
SOURCE_ROOT="${0:A:h}"
OUTPUT_ROOT="${VIDEOPROMPTER_OUTPUT_ROOT:-$SOURCE_ROOT/../Outputs}"
INSTALL_ROOT="${VIDEOPROMPTER_INSTALL_ROOT:-/Applications/JuniorOS Apps}"
DEST="$INSTALL_ROOT/Video Prompter.app"
BIN_DIR="${VIDEOPROMPTER_BIN_DIR:-$HOME/.local/bin}"
CLI_LINK="$BIN_DIR/videoprompter"
[[ ! -e "$CLI_LINK" || -L "$CLI_LINK" ]] || { print -u2 "Refusing to replace real file $CLI_LINK"; exit 1; }
EXPECTED_VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$SOURCE_ROOT/Resources/Info.plist")
EXPECTED_ID=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$SOURCE_ROOT/Resources/Info.plist")
ARCHIVE="${1:-$OUTPUT_ROOT/Video Prompter $EXPECTED_VERSION.zip}"
if (( $# > 1 )); then print -u2 'Usage: zsh install.sh [Video Prompter <version>.zip]'; exit 2; fi
[[ -f "$ARCHIVE" ]] || { print -u2 "No Video Prompter archive found: $ARCHIVE"; exit 1; }
[[ ! -L "$INSTALL_ROOT" ]] || { print -u2 "Refusing symlink install root $INSTALL_ROOT."; exit 1; }
[[ ! -L "$DEST" ]] || { print -u2 "Refusing to replace symlink $DEST."; exit 1; }
if pgrep -x VideoPrompter >/dev/null 2>&1; then print -u2 'Video Prompter is running. Quit it before installing; this installer will not kill it.'; exit 1; fi
# The pre-2.0 app moves its data folder on first launch of 2.0, so it must not be running either.
if pgrep -x VidPrompt >/dev/null 2>&1; then print -u2 'VidPrompt (the pre-2.0 app) is running. Quit it before installing; this installer will not kill it.'; exit 1; fi
mkdir -p "$INSTALL_ROOT"
WORK=$(mktemp -d "$INSTALL_ROOT/.videoprompter-install.XXXXXX")
STAGE="$WORK/Video Prompter.app"
BACKUP=""  # set only once this run has moved the previous app into a folder it created itself
CLI_STAGE="$BIN_DIR/.videoprompter.$$"
COMMITTED=0  # 1 once the new app is verified and the command link points at it
cleanup() { rm -rf "$WORK"; rm -f "$CLI_STAGE"; }
# Puts the previous app back and says truthfully whether that worked. Callers remove a new app first.
restore_previous() {
  if [[ -z "$BACKUP" ]]; then print -u2 "$1."; return 0; fi
  if [[ ! -e "$DEST" && -e "$BACKUP" ]] && /bin/mv "$BACKUP" "$DEST"; then
    /bin/rmdir "$BACKUP_DIR" 2>/dev/null || true
    print -u2 "$1; the previous app was restored."
  else
    print -u2 "$1, and the previous app could not be restored. It is kept at $BACKUP; move it back to $DEST."
  fi
}
# Ctrl-C, a closed terminal or a TERM between the two renames must not leave the app path empty.
# shortcut: SIGKILL or power loss cannot be caught; the previous app then stays in .Video Prompter previous.*
on_signal() {
  trap '' INT TERM HUP
  if (( ! COMMITTED )) && [[ -n "$BACKUP" && -e "$BACKUP" ]]; then
    # The staged bundle has gone only once it was moved into place, so this removes the new, unverified copy, never the old one.
    [[ -e "$STAGE" || ! -e "$DEST" ]] || /bin/rm -rf "$DEST" || true
    restore_previous 'Install interrupted'
  elif [[ -n "$BACKUP" && -e "$BACKUP" ]]; then
    print -u2 "Install interrupted after Video Prompter $ACTUAL_VERSION was installed. Remnants of the previous app may remain at $BACKUP."
  fi
  exit 130
}
trap cleanup EXIT
trap on_signal INT TERM HUP
/usr/bin/ditto -x -k --sequesterRsrc "$ARCHIVE" "$WORK"
[[ ! -L "$STAGE" && -d "$STAGE" ]] || { print -u2 'Archive does not contain a real Video Prompter.app bundle at its root.'; exit 1; }
ACTUAL_ID=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$STAGE/Contents/Info.plist")
ACTUAL_VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$STAGE/Contents/Info.plist")
ACTUAL_EXECUTABLE=$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$STAGE/Contents/Info.plist")
[[ "$ACTUAL_ID" == "$EXPECTED_ID" ]] || { print -u2 "Bundle identifier mismatch: $ACTUAL_ID"; exit 1; }
[[ "$ACTUAL_VERSION" == "$EXPECTED_VERSION" ]] || { print -u2 "Archive version $ACTUAL_VERSION does not match source version $EXPECTED_VERSION."; exit 1; }
[[ -n "$ACTUAL_EXECUTABLE" && -f "$STAGE/Contents/MacOS/$ACTUAL_EXECUTABLE" && ! -L "$STAGE/Contents/MacOS/$ACTUAL_EXECUTABLE" ]] || { print -u2 'Archive bundle executable is missing or is a symlink.'; exit 1; }
/usr/bin/codesign --verify --strict "$STAGE"
if pgrep -x VideoPrompter >/dev/null 2>&1; then print -u2 'Video Prompter started during verification. Install aborted; this installer will not kill it.'; exit 1; fi
mkdir -p "$BIN_DIR"
[[ ! -e "$CLI_LINK" || -L "$CLI_LINK" ]] || { print -u2 "Refusing to replace real file $CLI_LINK"; exit 1; }
ln -s "$DEST/Contents/Helpers/videoprompter" "$CLI_STAGE"
if [[ -e "$DEST" ]]; then
  # An exclusive folder made by this run, so the deletion below can only ever remove the bundle it moved.
  BACKUP_DIR=$(/usr/bin/mktemp -d "$INSTALL_ROOT/.Video Prompter previous.XXXXXX") || { print -u2 'Could not prepare a backup folder; nothing changed.'; exit 1; }
  BACKUP="$BACKUP_DIR/Video Prompter.app"
  /bin/mv "$DEST" "$BACKUP" || { /bin/rmdir "$BACKUP_DIR"; print -u2 'Could not move the previous app aside; nothing changed.'; exit 1; }
fi
if ! /bin/mv "$STAGE" "$DEST"; then
  restore_previous 'Install failed'
  exit 1
fi
if ! /usr/bin/codesign --verify --strict "$DEST"; then
  /bin/rm -rf "$DEST" || true
  restore_previous 'Installed signature verification failed'
  exit 1
fi
if ! /bin/mv -f "$CLI_STAGE" "$CLI_LINK"; then
  /bin/rm -rf "$DEST" || true
  restore_previous 'CLI setup failed'
  exit 1
fi
COMMITTED=1
# The new app is installed and verified, so the previous copy is deleted outright (Junior's rule, 6 Nov 2026).
# Moving it to the Bin made AppCleaner offer to remove the app's real settings after every update.
if [[ -n "$BACKUP" && -e "$BACKUP" ]] && ! { /bin/rm -rf "$BACKUP" && /bin/rmdir "$BACKUP_DIR"; }; then
  print -u2 "Installed Video Prompter $ACTUAL_VERSION, but the previous app could not be fully removed. Remnants may remain at $BACKUP."
fi
# Retire the pre-2.0 command link, only if it is a symlink.
[[ ! -L "$BIN_DIR/vidprompt" ]] || /bin/rm -f "$BIN_DIR/vidprompt"
print "Installed Video Prompter $ACTUAL_VERSION at $DEST"
NODE_PATH=$(command -v node || true)
[[ -n "$NODE_PATH" ]] || NODE_PATH="node"
SHIM_PATH="$DEST/Contents/Resources/mcp/videoprompter-mcp.mjs"
print -r -- "claude mcp add videoprompter -- ${(q)NODE_PATH} ${(q)SHIM_PATH}"
toml_string() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  value="${value//$'\n'/\\n}"
  value="${value//$'\r'/\\r}"
  value="${value//$'\t'/\\t}"
  print -r -- "\"$value\""
}
print '# ~/.codex/config.toml'
print '[mcp_servers.videoprompter]'
print -r -- "command = $(toml_string "$NODE_PATH")"
print -r -- "args = [$(toml_string "$SHIM_PATH")]"
