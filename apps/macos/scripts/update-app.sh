#!/bin/sh
# Updates /Applications/Fogar Desktop.app to a GitHub Release:
#   scripts/update-app.sh            the latest release
#   scripts/update-app.sh v1.2.3     that release (also to go back)
# Downloads the zip of .github/workflows/macos-app.yml, checks that this workflow built it from that
# tag (provenance attestation); if the release has no zip (GitHub often has no Mac to build it on),
# compiles that tag here instead, in a temporary clone. Then signs it with this Mac's Apple
# Development identity (same Team as the installed app, so macOS keeps its permissions and the
# Keychain session) and swaps the app.
# Until the swap nothing installed is touched; if the swap fails or the new agent does not start,
# the old app goes back.
# Needs gh, signed in; to compile, also Xcode 26 and rustup. FOGAR_SIGN_IDENTITY overrides the
# identity; FOGAR_APP the installed app (tests).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=fogarhome/fogar-agent
app=${FOGAR_APP:-/Applications/Fogar Desktop.app}
service=gui/$(id -u)/com.fogar.agent
fail() { echo "error: $*" >&2; exit 1; }
version_of() { /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$1/Contents/Info.plist"; }
requirement_of() { codesign -d -r- "$1" 2>/dev/null; } # what macOS ties permissions and the Keychain to
team_of() { codesign -dvv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'; }
app_running() { pgrep -qf "^$app/Contents/MacOS/FogarDesktop"; }
agent_running() { launchctl print "$service" 2>/dev/null | grep -q '^	state = running'; }
wait_gone() { # function: up to 10 s until it is false
  n=0
  while "$1"; do
    n=$((n + 1))
    [ $n -le 50 ] || return 1
    sleep 0.2
  done
}

command -v gh >/dev/null || fail "gh is not installed (brew install gh)"
old="$(dirname "$app")/.fogar-desktop-old.app"
[ -d "$app" ] || [ ! -d "$old" ] || mv "$old" "$app" # an update was cut between the two renames
[ -d "$app" ] || fail "$app is not installed: the first time, build it with scripts/build-app.sh and copy it there"
tag=${1:-$(gh release view -R "$repo" --json tagName -q .tagName)}
echo "$tag" | grep -Eqx 'v[0-9]+\.[0-9]+\.[0-9]+' || fail "not a release tag: $tag"
version=${tag#v}
installed=$(version_of "$app")
# Only a tag named by hand reinstalls or goes back.
if [ $# = 0 ] && [ "$(printf '%s\n' "$version" "$installed" | sort -V | tail -1)" = "$installed" ]; then
  echo "Fogar Desktop $installed is up to date (latest release: $version)"
  exit 0
fi

identity=${FOGAR_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')}
[ -n "$identity" ] || fail "no valid Apple Development certificate: renew it in Xcode → Settings → Accounts → Manage Certificates"

work=$(mktemp -d)
staged="$(dirname "$app")/.fogar-desktop-new.app"
was_open=no
agent_stopped=no
swapping=no
cleanup() {
  if [ $swapping = yes ] && [ -d "$old" ]; then
    [ ! -d "$app" ] || mv "$app" "$work/rejected.app"
    mv "$old" "$app"
  fi
  if [ $agent_stopped = yes ]; then
    wait_gone agent_running || : # kickstart does nothing while the old process is still closing
    launchctl kickstart "$service" || echo "warning: the agent did not start: see Ajustes → Agente" >&2
  fi
  [ $was_open = no ] || open "$app" || :
  rm -rf "$work" "$staged"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
[ ! -e "$old" ] || fail "$old is left from an interrupted update: check it and delete it"
rm -rf "$staged"

zip=fogar-desktop-$version-arm64-macos.zip
assets=$(gh release view "$tag" -R "$repo" --json assets -q '.assets[].name') || fail "cannot read release $tag"
if echo "$assets" | grep -Fqx "$zip"; then
  gh release download "$tag" -R "$repo" -p "$zip" -D "$work" || fail "cannot download $zip"
  gh attestation verify "$work/$zip" -R "$repo" --source-ref "refs/tags/$tag" --deny-self-hosted-runners \
    --signer-workflow "$repo/.github/workflows/macos-app.yml" >/dev/null || fail "$zip was not built by the release workflow"
  mkdir "$work/app"
  ditto -x -k "$work/$zip" "$work/app"
  new="$work/app/Fogar Desktop.app"
else
  echo "$tag has no app from GitHub: compiling it on this Mac (some minutes)"
  # refs/tags, never the bare name: a branch called like the tag would win.
  { git init -q "$work/src" && git -C "$work/src" fetch -q --depth 1 "https://github.com/$repo.git" "refs/tags/$tag" \
    && git -C "$work/src" checkout -q FETCH_HEAD; } || fail "cannot fetch $tag"
  # Ad hoc, like the zip: the signature below is the one that counts.
  (unset CARGO_TARGET_DIR && FOGAR_SIGN_IDENTITY=- "$work/src/apps/macos/scripts/build-app.sh") >"$work/build.log" 2>&1 \
    || { tail -30 "$work/build.log" >&2; fail "$tag did not compile; nothing was changed"; }
  new="$work/src/apps/macos/build/Fogar Desktop.app"
fi
"$here/check-app.sh" "$new"
[ "$(version_of "$new")" = "$version" ] || fail "the new app is not $version"
# Inside out, never --deep, as in build-app.sh; the entitlements are the ones it was built with.
codesign --force --options runtime --timestamp=none --identifier com.fogar.agent \
  --preserve-metadata=entitlements --sign "$identity" "$new/Contents/MacOS/fogar-agentd"
codesign --force --options runtime --timestamp=none \
  --preserve-metadata=entitlements --sign "$identity" "$new"
"$here/check-app.sh" "$new"
[ "$(team_of "$new")" = "$(team_of "$app")" ] \
  || fail "the installed app is signed by another Team: macOS would drop its permissions and session"
[ "$(requirement_of "$new")" = "$(requirement_of "$app")" ] \
  || echo "warning: the certificate changed: macOS may ask again for permissions and the Keychain" >&2
ditto "$new" "$staged" # same volume as the app: the swap is two renames

plist=Contents/Library/LaunchAgents/com.fogar.agent.plist
plist_changed=no
cmp -s "$app/$plist" "$staged/$plist" || plist_changed=yes

if app_running; then
  osascript -e 'tell application id "com.fogar.desktop" to quit' >/dev/null || fail "quit Fogar Desktop and try again"
  was_open=yes # opened again by cleanup, whatever happens
  wait_gone app_running || fail "Fogar Desktop did not quit: close it and try again"
fi
if agent_running; then
  agent_stopped=yes # started again by cleanup, whatever happens
  launchctl kill SIGTERM "$service"
  wait_gone agent_running || fail "the agent did not stop"
fi
swapping=yes
mv "$app" "$old"
mv "$staged" "$app"
if [ $agent_stopped = yes ]; then
  launchctl kickstart "$service" || fail "launchd refused the new agent: going back to $installed"
  sleep 2 # long enough for launchd to reject it or for it to crash at start
  agent_running || fail "the new agent did not stay running: going back to $installed"
  agent_stopped=no
fi
swapping=no
rm -rf "$old" || echo "warning: delete $old by hand" >&2
echo "Fogar Desktop $version installed"
[ $plist_changed = no ] || echo "The agent's LaunchAgent changed: in Ajustes → Agente, remove the registration and register it again."
