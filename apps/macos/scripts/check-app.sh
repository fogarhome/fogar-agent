#!/bin/sh
# Checks a signed Fogar Desktop.app: layout, signatures, entitlements. Shared by build-app.sh and
# update-app.sh.   scripts/check-app.sh <app> [release|debug]
set -eu
app=$1
config=${2:-release}
codesign --verify --deep --strict "$app" # --deep only to verify, never to sign

# What the app's peer check and TCC need, checked on what was just signed.
fail() { echo "error: $*" >&2; exit 1; }
sig_field() { codesign -dvvv "$1" 2>&1 | sed -n "s/^$2=//p" | head -1; }
has_entitlement() { codesign -d --entitlements - --xml "$1" 2>/dev/null | grep -q "<key>$2</key>"; }
for forbidden in com.apple.security.get-task-allow com.apple.security.cs.disable-library-validation \
  com.apple.security.cs.allow-dyld-environment-variables; do
  ! has_entitlement "$app" "$forbidden" || fail "the app is signed with $forbidden"
done
has_entitlement "$app" com.apple.security.device.audio-input || fail "the app lacks the microphone entitlement"
/usr/libexec/PlistBuddy -c "Print :NSMicrophoneUsageDescription" "$app/Contents/Info.plist" >/dev/null \
  || fail "the app's Info.plist lacks NSMicrophoneUsageDescription"
if [ "$config" = release ]; then
  agent="$app/Contents/MacOS/fogar-agentd"
  [ "$(sig_field "$agent" Identifier)" = com.fogar.agent ] || fail "the agent is not signed as com.fogar.agent"
  [ "$(sig_field "$agent" TeamIdentifier)" = "$(sig_field "$app" TeamIdentifier)" ] \
    || fail "the agent and the app are signed by different Teams"
  # Same signing certificate, byte for byte (a self-signed certificate has no Team to compare).
  # Ad hoc has none on either side.
  certs=$(mktemp -d)
  codesign -d --extract-certificates="$certs/agent." "$agent" 2>/dev/null
  codesign -d --extract-certificates="$certs/app." "$app" 2>/dev/null
  touch "$certs/agent.0" "$certs/app.0"
  same=yes
  cmp -s "$certs/agent.0" "$certs/app.0" || same=no
  rm -rf "$certs"
  [ $same = yes ] || fail "the agent and the app are signed with different certificates"
  codesign -dvvv "$agent" 2>&1 | grep -Eq '^CodeDirectory .*flags=.*runtime' || fail "the agent lacks the hardened runtime"
  for forbidden in com.apple.security.get-task-allow com.apple.security.cs.disable-library-validation \
    com.apple.security.cs.allow-dyld-environment-variables; do
    ! has_entitlement "$agent" "$forbidden" || fail "the agent is signed with $forbidden"
  done
  has_entitlement "$agent" com.apple.security.device.audio-input || fail "the agent lacks the microphone entitlement"
  # The embedded Info.plist made it into the signature (codesign reads it from __info_plist).
  codesign -dvvv "$agent" 2>&1 | grep -Eq '^Info.plist entries=[1-9]' || fail "the agent has no embedded Info.plist"
  launchagent="$app/Contents/Library/LaunchAgents/com.fogar.agent.plist"
  [ "$(/usr/libexec/PlistBuddy -c "Print :BundleProgram" "$launchagent")" = Contents/MacOS/fogar-agentd ] \
    || fail "the LaunchAgent's BundleProgram does not point at the agent"
  [ "$(/usr/libexec/PlistBuddy -c "Print :Label" "$launchagent")" = com.fogar.agent ] || fail "LaunchAgent label"
fi
