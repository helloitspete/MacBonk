#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d /private/tmp/macbonk-launcher.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
# Keep the production session, layout and event parser. Substitute an in-memory Keychain.
# Redirect uninstall operations to the fixture, including the Trash and preferences.
sed '
s|files.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/MacBonk")|URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath().appending(path: "Support")|
s/try files.trashItem(at: reset ? support : target, resultingItemURL: nil)/try files.moveItem(at: reset ? support : target, to: support.deletingLastPathComponent().appending(path: "Trash-" + (reset ? support : target).lastPathComponent))/
s/UserDefaults.standard.removeObject(forKey: key)/_ = key/
s/if runtime == nil { runtime = candidates.first(where: isRuntime) }/_ = candidates/
 /^private enum SteamCloudKeychain {/,/^}/d; /^@main$/,/^}/d; s/updater.checkOnLaunch()/\/\/ offline fixture/; s/if action == "download" || !failed { discover() }/if action == "download", phase == "downloaded", !failed, game == nil { game = Bundle.main.bundleURL }/; s/session.syncOnStartup()/\/\/ fixture/; s/session.discover()/\/\/ fixture/; s/@State private var showSettings = false/@State private var showSettings = fixtureSettings/' app/MacBonk.swift > "$tmp/Test.swift"
cat tests/LauncherFixture.swift >> "$tmp/Test.swift"
sed 's/private static func verifyBundle/static func verifyBundle/' app/ReleaseUpdater.swift > "$tmp/ReleaseUpdater.swift"
# Exercise the login-to-download handoff without making Steam requests.
cat > "$tmp/session" <<'HELPER'
#!/bin/bash
set -eu
root=$(dirname "$0")
case $1 in
  cloud-login)
    case $(cat "$root/scenario") in
      failed) echo cloud:login-failed; exit 1 ;;
      cancelled) echo cancelled > "$2/phase"; exit 1 ;;
      approved)
        echo "cloud:account:$(cat "$root/account")"
        echo cloud:signed-in
        echo finished > "$2/phase" ;;
    esac ;;
  cloud-sync)
    grep -q fixture
    echo sync >> "$root/syncs"
    case $(cat "$root/scenario") in
      offline) echo cloud:connection; exit 1 ;;
      empty) echo cloud:no-save ;;
      *) echo cloud:snapshot:InRlc3Qi; echo cloud:up-to-date ;;
    esac
    echo finished > "$2/phase" ;;
  download)
    [[ $5 == saved-session ]]
    grep -q fixture
    touch "$root/downloaded"
    echo downloaded > "$2/phase" ;;
  *) exit 1 ;;
esac
HELPER
chmod +x "$tmp/session"
swiftc -parse-as-library -swift-version 6 "$tmp/"*.swift app/LauncherDiagnostics.swift -o "$tmp/check"
"$tmp/check" "$tmp" "$1"
