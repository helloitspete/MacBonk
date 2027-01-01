#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d /private/tmp/macbonk-launcher.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
# Keep the production session, layout and event parser. Substitute an in-memory Keychain.
sed '/^private enum SteamCloudKeychain {/,/^}/d; /^@main$/,/^}/d; s/updater.checkOnLaunch()/\/\/ offline fixture/; s/session.discover()/\/\/ fixture/; s/@State private var showSettings = false/@State private var showSettings = fixtureSettings/' app/MacBonk.swift > "$tmp/Test.swift"
cat tests/LauncherFixture.swift >> "$tmp/Test.swift"
sed 's/private static func verifyBundle/static func verifyBundle/' app/ReleaseUpdater.swift > "$tmp/ReleaseUpdater.swift"
swiftc -parse-as-library -swift-version 6 "$tmp/"*.swift app/LauncherDiagnostics.swift -o "$tmp/check"
"$tmp/check" "$tmp" "$1"
