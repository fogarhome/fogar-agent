#!/bin/sh
# Tests update-app.sh with real signatures on copies of build/Fogar Desktop.app (scripts/build-app.sh
# first), and stand-ins for gh, launchctl, pgrep, osascript and open: nothing installed is touched.
#   FOGAR_SIGN_IDENTITY=<identity> scripts/test-update-app.sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
built="$here/../build/Fogar Desktop.app"
: "${FOGAR_SIGN_IDENTITY:?}"
export FOGAR_SIGN_IDENTITY
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT

copy() { # destination, version, identity
  ditto "$built" "$1"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $2" "$1/Contents/Info.plist"
  for f in "$1/Contents/MacOS/fogar-agentd" "$1"; do
    codesign --force --options runtime --timestamp=none --preserve-metadata=identifier,entitlements --sign "$3" "$f" 2>/dev/null
  done
}
copy "$t/installed.app" 1.0.0 "$FOGAR_SIGN_IDENTITY"
copy "$t/new/Fogar Desktop.app" 1.1.0 -
ditto -c -k --keepParent "$t/new/Fogar Desktop.app" "$t/release.zip"

mkdir "$t/bin"
# $D is the scenario's folder; files in it are the state (app-open, agent-running) and the log.
cat > "$t/bin/gh" <<'STUB'
#!/bin/sh
case "$1 $2" in
  "release view")
    case "$*" in *assets*)
      case $CASE in
        offline) exit 1 ;;
        local | broken | nofetch) echo checksums.txt ;;
        *) echo fogar-desktop-1.1.0-arm64-macos.zip ;;
      esac
      exit ;;
    esac
    case $CASE in same) echo v1.0.0 ;; older) echo v0.9.0 ;; *) echo v1.1.0 ;; esac ;;
  "release download") while [ "$1" != -D ]; do shift; done; cp "$D/../release.zip" "$2/fogar-desktop-1.1.0-arm64-macos.zip" ;;
  "attestation verify") echo "$*" >> "$D/log"; [ "$CASE" != forged ] ;;
esac
STUB
# Fetching a tag: a build-app.sh that leaves the app; in "broken" it leaves it too, and fails.
cat > "$t/bin/git" <<'STUB'
#!/bin/sh
echo "git $*" >> "$D/log"
case "$1 $3" in
  "init "*) mkdir -p "$3" ;;
  "-C fetch") [ "$CASE" != nofetch ] ;;
  "-C checkout")
    mkdir -p "$2/apps/macos/scripts" "$2/apps/macos/build"
    ditto "$D/../new/Fogar Desktop.app" "$2/apps/macos/build/Fogar Desktop.app"
    printf '#!/bin/sh\necho "build $FOGAR_SIGN_IDENTITY" >> "$D/log"\n[ "$CASE" != broken ]\n' > "$2/apps/macos/scripts/build-app.sh"
    chmod +x "$2/apps/macos/scripts/build-app.sh" ;;
esac
STUB
cat > "$t/bin/launchctl" <<'STUB'
#!/bin/sh
echo "launchctl $1" >> "$D/log"
case $1 in
  print) [ ! -e "$D/agent-running" ] || printf '\tstate = running\n' ;;
  kill)
    (sleep 1; rm "$D/agent-running") &
    [ "$CASE" != interrupted ] || kill -TERM $PPID ;;
  # As the real one: nothing happens while the old process is still there.
  kickstart)
    if [ "$CASE" = dead ] && [ ! -e "$D/tried" ]; then touch "$D/tried"; exit 0; fi
    [ -e "$D/agent-running" ] || touch "$D/agent-running" "$D/started" ;;
esac
STUB
cat > "$t/bin/pgrep" <<'STUB'
#!/bin/sh
[ -e "$D/app-open" ]
STUB
cat > "$t/bin/osascript" <<'STUB'
#!/bin/sh
[ "$CASE" != stays ] || exit 1
rm "$D/app-open"
STUB
cat > "$t/bin/open" <<'STUB'
#!/bin/sh
touch "$D/app-open"
STUB
cat > "$t/bin/mv" <<'STUB'
#!/bin/sh
case "$CASE $1" in "swap "*-new.app) exit 1 ;; esac
exec /bin/mv "$@"
STUB
chmod +x "$t/bin/"*

scenario() { # name, expected exit (0/1), expected version afterwards
  export CASE="$1" D="$t/$1"
  mkdir "$D"
  touch "$D/app-open" "$D/agent-running" "$D/log"
  ditto "$t/installed.app" "$D/Fogar Desktop.app"
  code=0
  [ "$1" != cut ] || mv "$D/Fogar Desktop.app" "$D/.fogar-desktop-old.app"
  PATH="$t/bin:$PATH" FOGAR_APP="$D/Fogar Desktop.app" "$here/update-app.sh" > "$D/out" 2>&1 || code=1
  bad() { echo "FAIL $CASE: $*"; cat "$D/out"; exit 1; }
  [ $code = "$2" ] || bad "exit $code"
  got=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$D/Fogar Desktop.app/Contents/Info.plist") || bad "no app"
  [ "$got" = "$3" ] || bad "version $got"
  codesign --verify --deep --strict "$D/Fogar Desktop.app" || bad "signature"
  sleep 1.5 # a late stop would show now
  [ -e "$D/agent-running" ] || bad "the agent was left stopped"
  [ -e "$D/app-open" ] || bad "the app was left closed"
  [ -z "$(find "$D" -maxdepth 1 -name '.fogar-desktop-*')" ] || bad "leftovers"
  [ "$1" != ok ] || grep -q -- "--source-ref refs/tags/v1.1.0" "$D/log" || bad "the attestation is not tied to the tag"
  case $1 in ok | local)
    /usr/bin/codesign -d -r- "$D/Fogar Desktop.app" 2>/dev/null > "$D/req"
    /usr/bin/codesign -d -r- "$t/installed.app" 2>/dev/null | cmp -s - "$D/req" || bad "another signer: macOS would drop its permissions" ;;
  esac
  if [ "$1" = local ]; then
    grep -q -- "https://github.com/fogarhome/fogar-agent.git refs/tags/v1.1.0$" "$D/log" || bad "not that tag"
    grep -qx "build -" "$D/log" || bad "not built ad hoc"
  else
    [ "$1" = broken ] || [ "$1" = nofetch ] || ! grep -q "^git" "$D/log" || bad "compiled with a zip at hand"
  fi
  case $1 in same | older | forged | stays | broken | nofetch | offline)
    ! grep -q "launchctl kill" "$D/log" || bad "the agent was stopped" ;;
  esac
  echo "ok   $1"
}
pids=
for s in "ok 0 1.1.0" "same 0 1.0.0" "older 0 1.0.0" "forged 1 1.0.0" "stays 1 1.0.0" \
  "swap 1 1.0.0" "interrupted 1 1.0.0" "dead 1 1.0.0" "cut 0 1.1.0" "local 0 1.1.0" "broken 1 1.0.0" "nofetch 1 1.0.0" "offline 1 1.0.0"; do
  # shellcheck disable=SC2086
  (trap - EXIT; scenario $s) & pids="$pids $!"
done
failed=0
for p in $pids; do wait "$p" || failed=1; done
exit $failed
