#!/bin/zsh
# Publishes one Video Prompter Beta (β pre-release). Run only on Junior's explicit instruction to publish a Beta.
#
# Usage: zsh release-beta.sh --zip "<Video Prompter Beta x.y.z.zip from VIDEOPROMPTER_BETA=1 build.sh>" --notes <notes.md> --tag vX.Y.Z-beta.N
#   1. checks: clean HEAD on the beta branch; the zipped app is a notarised, stapled Developer ID build of this HEAD with the
#      Beta bundle id, this version and build, and the Beta feed
#   2. sign_update the zip with the EdDSA key in the login keychain (as release.sh), and verify it
#   3. push the beta branch and the tag, create the GitHub pre-release with VideoPrompterBeta_<version>.zip, download it back
#      and compare its sha256
#   4. only then add the item to appcast-beta.xml on the beta branch (the feed build.sh names) and push it
# Stable users are never offered it: the stable feed, main and release.sh are untouched.
set -euo pipefail
ROOT="${0:A:h}"
source "$ROOT/env.sh"
git() { "$GIT" -C "$ROOT" "$@"; }
die() { print -u2 "release-beta: $*"; exit 1; }
REPO=github.com/juniornkanabassi/videoprompter
ACCOUNT="${VIDEOPROMPTER_BETA_SPARKLE_ACCOUNT:-videoprompter-beta}"   # the Beta's own key, not the stable one
ZIP= NOTES= TAG=
while (( $# )); do case $1 in --zip) ZIP=$2; shift 2;; --notes) NOTES=$2; shift 2;; --tag) TAG=$2; shift 2;; *) die "unknown argument $1";; esac; done
[[ -f $ZIP && -f $NOTES && $TAG =~ '^v[0-9]+\.[0-9]+\.[0-9]+-beta\.[0-9]+$' ]] || die "usage: --zip <zip> --notes <notes.md> --tag vX.Y.Z-beta.N"
src() { /usr/libexec/PlistBuddy -c "Print $1" "$ROOT/Resources/Info.plist"; }
VERSION=$(src CFBundleShortVersionString) BUILD=$(src CFBundleVersion) BETA_ID="$(src CFBundleIdentifier).beta"
[[ $TAG == v$VERSION-beta.* ]] || die "tag $TAG does not match version $VERSION"
[[ $(git branch --show-current) == beta ]] || die "not on the beta branch"
[[ -z $(git status --porcelain --untracked-files=all) ]] || die "the checkout is not clean"
# Fetch and every push URL (a separate pushurl would otherwise send the branch and tag elsewhere).
for u in $(git remote get-url origin) $(git remote get-url --push --all origin); do
  [[ $u == https://github.com/juniornkanabassi/videoprompter.git ]] || die "origin points at $u, not juniornkanabassi/videoprompter"
done
HEAD=$(git rev-parse HEAD)
WORK=$(mktemp -d /private/tmp/videoprompter-beta-release.XXXXXX); trap 'rm -rf "$WORK"' EXIT

print "1. Checks"
cp "$ZIP" "$WORK/input.zip"; ZIP="$WORK/input.zip"
# Only the app may be published: anything else in the archive refuses the run.
# ditto --sequesterRsrc adds __MACOSX/ metadata for the app; nothing may climb out with "..".
EXTRA=$(/usr/bin/zipinfo -1 "$ZIP" | grep -v -E '^__MACOSX/$|^(__MACOSX/)?(\._)?Video Prompter Beta\.app(/|$)' || true)
DOTS=$(/usr/bin/zipinfo -1 "$ZIP" | grep -E '(^|/)\.\.(/|$)' || true)
[[ -z $DOTS ]] || die "the zip holds a path with ..: ${DOTS//$'\n'/, }"
[[ -z $EXTRA ]] || die "the zip holds more than the app: ${EXTRA//$'\n'/, }"
/usr/bin/ditto -x -k "$ZIP" "$WORK/app"
APP="$WORK/app/Video Prompter Beta.app"; [[ -d $APP ]] || die "no Video Prompter Beta.app in the zip"
plist() { /usr/libexec/PlistBuddy -c "Print $1" "$APP/Contents/Info.plist"; }
[[ $(plist CFBundleIdentifier) == $BETA_ID ]] || die "bundle id is $(plist CFBundleIdentifier), not $BETA_ID"
[[ $(plist CFBundleShortVersionString) == $VERSION && $(plist CFBundleVersion) == $BUILD ]] || die "version or build differs from the source"
[[ $(plist VPSourceCommit) == $HEAD ]] || die "the app was built from $(plist VPSourceCommit), not HEAD $HEAD"
[[ $(plist SUPublicEDKey) == V/MxAbzupo639UA4k5zYURorLHvTVszPFyYcabWhizU= ]] || die "the app does not carry the Beta's public key"
FEED=$(plist SUFeedURL); [[ $FEED == https://raw.githubusercontent.com/juniornkanabassi/videoprompter/beta/appcast-beta.xml ]] || die "unexpected feed $FEED"
/usr/bin/codesign --verify --deep --strict "$APP" && xcrun stapler validate "$APP" >/dev/null && /usr/sbin/spctl -a -t exec "$APP" || die "signature, staple or Gatekeeper check failed"
MIN_MACOS=$(plist LSMinimumSystemVersion)

print "2. EdDSA signature"
"$SWIFT" package resolve --disable-automatic-resolution --package-path "$ROOT" --scratch-path "$WORK/tools" >/dev/null || die "could not resolve Sparkle"
SIGN_UPDATE="$WORK/tools/artifacts/sparkle/Sparkle/bin/sign_update"
SIG=$("$SIGN_UPDATE" --account "$ACCOUNT" -p "$ZIP") || die "sign_update failed"
"$SIGN_UPDATE" --account "$ACCOUNT" --verify "$ZIP" "$SIG" || die "the signature did not verify"
# What every installed Beta checks: the app's own SUPublicEDKey accepts the signature.
KEY=$(plist SUPublicEDKey)
"$SWIFT" - "$KEY" "$SIG" "$ZIP" <<'SWIFT' || die "the signature does not match the app's SUPublicEDKey (wrong keychain account?)"
import CryptoKit
import Foundation
let a = CommandLine.arguments
guard let key = Data(base64Encoded: a[1]), let sig = Data(base64Encoded: a[2]),
      let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
      pk.isValidSignature(sig, for: try Data(contentsOf: URL(fileURLWithPath: a[3]), options: .alwaysMapped)) else { exit(1) }
SWIFT
ASSET="VideoPrompterBeta_$VERSION.zip"; cp "$ZIP" "$WORK/$ASSET"
BYTES=$(stat -f %z "$WORK/$ASSET") SHA=$(shasum -a 256 "$WORK/$ASSET" | cut -d' ' -f1)

print "3. Feed (prepared and parsed before anything is public)"
URL="https://$REPO/releases/download/$TAG/$ASSET"
/usr/bin/python3 -I - "$ROOT/appcast-beta.xml" "$WORK/appcast-beta.xml" "$VERSION" "$BUILD" "$URL" "$BYTES" "$SIG" "$MIN_MACOS" "$NOTES" <<'PY'
import email.utils, html, os, sys
path, out, version, build, url, length, sig, min_macos, notes = sys.argv[1:]
e = lambda s: html.escape(s, quote=True)
text = open(notes, encoding="utf-8").read().replace("]]>", "]]]]><![CDATA[>")
text = "".join(c for c in text if c in "\n\t" or ord(c) >= 32)  # XML forbids other control characters
item = f"""    <item>
      <title>Video Prompter Beta {e(version)}</title>
      <pubDate>{email.utils.formatdate(usegmt=True)}</pubDate>
      <sparkle:version>{e(build)}</sparkle:version>
      <sparkle:shortVersionString>{e(version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{e(min_macos)}</sparkle:minimumSystemVersion>
      <description sparkle:format="markdown"><![CDATA[{text}]]></description>
      <enclosure url="{e(url)}" length="{e(length)}" type="application/octet-stream" sparkle:edSignature="{e(sig)}"/>
    </item>
"""
if os.path.exists(path):
    feed = open(path, encoding="utf-8").read()
    if f"<sparkle:version>{build}</sparkle:version>" in feed: sys.exit(f"build {build} is already in the Beta feed")
    at = feed.index("    <item>") if "    <item>" in feed else feed.index("  </channel>")
    feed = feed[:at] + item + feed[at:]
else:
    feed = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Video Prompter Beta</title>
{item}  </channel>
</rss>
"""
import xml.etree.ElementTree as ET
ET.fromstring(feed.encode())  # the whole feed must parse before anything is published
open(out, "w", encoding="utf-8").write(feed)
PY


print "4. Pre-release $TAG (draft first, checked, then published)"
git tag -a "$TAG" -m "Video Prompter Beta $VERSION (build $BUILD)" "$HEAD"
git push origin beta "refs/tags/$TAG"
gh release create "$TAG" --repo "$REPO" --verify-tag --draft --prerelease --title "Video Prompter Beta $VERSION (β, build $BUILD)" --notes-file "$NOTES" "$WORK/$ASSET"
gh release download "$TAG" --repo "$REPO" --pattern "$ASSET" --dir "$WORK/check"
[[ $(shasum -a 256 "$WORK/check/$ASSET" | cut -d' ' -f1) == $SHA ]] || die "the uploaded zip differs from the signed one; the draft stays unpublished"
gh release edit "$TAG" --repo "$REPO" --draft=false --prerelease

print "5. Beta feed"
cp "$WORK/appcast-beta.xml" "$ROOT/appcast-beta.xml"
git add appcast-beta.xml
git commit -q -m "Beta feed: $VERSION (build $BUILD)"
git push origin beta || die "the pre-release is public but the feed push failed: run git -C ${(q)ROOT} push origin beta"
print "Published $TAG: $URL"
print "Feed: https://raw.githubusercontent.com/juniornkanabassi/videoprompter/beta/appcast-beta.xml"
