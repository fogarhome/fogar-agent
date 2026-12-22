#!/bin/sh
# Builds Fogar Desktop into build/Fogar Desktop.app and signs it. DEVELOPMENT ONLY: Apple Development
# identity, no secure timestamp, no notarization; not for distribution (Developer ID and
# notarization are S8). To update the installed app without compiling: scripts/update-app.sh.
#   scripts/build-app.sh            release build, with the Rust agent inside (S2 PR 6):
#                                   Contents/MacOS/fogar-agentd + its LaunchAgent plist in
#                                   Contents/Library/LaunchAgents/com.fogar.agent.plist (BundleProgram),
#                                   registered by the app with SMAppService.agent
#   scripts/build-app.sh --debug    debug build (honours FOGAR_AGENT_SOCKET and FOGAR_AGENT_UNSIGNED,
#                                   for the stand-in agent): "Fogar Desktop (debug).app", bundle id
#                                   com.fogar.desktop.debug, so it is never mistaken for the real app.
#                                   No agent inside: it talks to the stand-in or to an agent run by hand
# Signing: the first "Apple Development" identity in the keychain (free Personal Team), with the
# hardened runtime the peer checks require, inside out and without --deep: first the agent (identifier
# com.fogar.agent, microphone entitlement, never get-task-allow), then the app (microphone
# entitlement + NSMicrophoneUsageDescription: macOS attributes the agent's microphone to the app).
# Ad hoc ("-") when there is no identity: then neither side trusts the other beyond the uid
# (the agent refuses login/logout, the app refuses the conversation; ADR-0002 amendment).
# FOGAR_SIGN_IDENTITY overrides the identity. CARGO_TARGET_DIR is honoured for the agent build.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
cd "$here"
config=release
[ "${1:-}" = "--debug" ] && config=debug
repo=$(cd "$here/../.." && pwd)

swift build -c "$config" --product FogarDesktop
bin=$(swift build -c "$config" --show-bin-path)/FogarDesktop

if [ "$config" = debug ]; then
  app="$here/build/Fogar Desktop (debug).app"
else
  app="$here/build/Fogar Desktop.app"
fi
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/Fonts"
cp "$bin" "$app/Contents/MacOS/FogarDesktop"
cp Sources/FogarDesktop/Info.plist "$app/Contents/Info.plist"
# The app shows the project's version (the release bumps only [workspace.package] in Cargo.toml).
version=$(sed -n '/^\[workspace\.package\]/,/^\[/ s/^version = "\([^"]*\)"/\1/p' "$repo/Cargo.toml")
[ -n "$version" ] || { echo "error: no version in [workspace.package] of Cargo.toml" >&2; exit 1; }
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $version" \
  "$app/Contents/Info.plist"
if [ "$config" = debug ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.fogar.desktop.debug" \
    -c "Set :CFBundleName Fogar Desktop (debug)" -c "Set :CFBundleDisplayName Fogar Desktop (debug)" \
    "$app/Contents/Info.plist"
fi
cp Resources/Fonts/* "$app/Contents/Resources/Fonts/"
# The accent colour (Info.plist NSAccentColorName) lives in an asset catalog: actool, from Xcode.
xcrun actool Resources/Assets.xcassets --compile "$app/Contents/Resources" --platform macosx \
  --minimum-deployment-target 14.0 --output-format human-readable-text --errors --warnings
# actool exits 0 on a broken catalog: check the colour is there.
xcrun assetutil --info "$app/Contents/Resources/Assets.car" 2>/dev/null | grep -q '"AccentColor"' \
  || { echo "error: Assets.car without AccentColor" >&2; exit 1; }

# The agent (release only). Its Info.plist (identifier, microphone purpose string) is linked into
# the binary's __TEXT,__info_plist section: a bare executable has no bundle of its own. The linker
# argument cannot hold spaces, so the plist goes through a temporary path without them.
if [ "$config" = release ]; then
  agent_plist_dir=$(mktemp -d)
  cp Packaging/Agent/Info.plist "$agent_plist_dir/Info.plist"
  target_dir=${CARGO_TARGET_DIR:-$repo/target}
  (cd "$repo" && cargo rustc --locked --release -p fogar-agentd --bin fogar-agentd -- \
    -C "link-arg=-Wl,-sectcreate,__TEXT,__info_plist,$agent_plist_dir/Info.plist")
  rm -rf "$agent_plist_dir"
  cp "$target_dir/release/fogar-agentd" "$app/Contents/MacOS/fogar-agentd"
  mkdir -p "$app/Contents/Library/LaunchAgents"
  cp Packaging/Agent/com.fogar.agent.plist "$app/Contents/Library/LaunchAgents/com.fogar.agent.plist"
  plutil -lint "$app/Contents/Library/LaunchAgents/com.fogar.agent.plist" >/dev/null
fi

# Icon: Resources/AppIcon.png (scripts/make-icon.swift) -> .icns.
iconset=$(mktemp -d)/AppIcon.iconset
mkdir -p "$iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s Resources/AppIcon.png --out "$iconset/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z $d $d Resources/AppIcon.png --out "$iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$iconset")"

# Nothing in Contents/MacOS but the app's own binary and, in release, the agent: anything else
# there would be signed and run as part of the app.
expected="FogarDesktop"
[ "$config" = release ] && expected="FogarDesktop fogar-agentd"
actual=$(ls -A "$app/Contents/MacOS" | sort | tr '\n' ' ' | sed 's/ $//')
if [ "$actual" != "$(echo "$expected" | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ $//')" ]; then
  echo "error: Contents/MacOS has [$actual], expected [$expected]" >&2
  exit 1
fi

identity=${FOGAR_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')}
if [ -z "$identity" ]; then
  identity=-
  echo "warning: no Apple Development identity: signing ad hoc; agent and app will trust each other only by uid" >&2
fi

# Inside out, never --deep: the agent first, then the app seals it.
if [ "$config" = release ]; then
  codesign --force --options runtime --timestamp=none --identifier com.fogar.agent \
    --entitlements Packaging/Agent/fogar-agentd.entitlements --sign "$identity" "$app/Contents/MacOS/fogar-agentd"
fi
codesign --force --options runtime --timestamp=none \
  --entitlements Packaging/FogarDesktop.entitlements --sign "$identity" "$app"

scripts/check-app.sh "$app" "$config"
echo "built $app ($config, signed: $identity)"
