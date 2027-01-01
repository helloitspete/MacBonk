#!/bin/bash
# Launch only disposable bundles. Never touch an installed Macbonk.
set -euo pipefail
tmp=$(mktemp -d /private/tmp/macbonk-updater.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
installer=$1
cat > "$tmp/Fake.swift" <<'SWIFT'
import AppKit
let app = NSApplication.shared
let args = CommandLine.arguments
let folder = Bundle.main.bundleURL.deletingLastPathComponent()
if args.contains("--macbonk-update-failed") {
    try Data().write(to: folder.appending(path:"recovered"))
    exit(0)
}
let behavior = try String(contentsOf: Bundle.main.bundleURL.appending(path:"Contents/Resources/behavior"), encoding:.utf8)
if behavior == "crash" { exit(9) }
if behavior == "hang" {
    RunLoop.current.run(until:Date().addingTimeInterval(32))
    exit(0)
}
guard let id = args.last, UUID(uuidString:id) != nil else { exit(1) }
try Data(String(getpid()).utf8).write(to: FileManager.default.temporaryDirectory.appending(path:id))
RunLoop.current.run(until:Date().addingTimeInterval(1))
SWIFT
swiftc "$tmp/Fake.swift" -o "$tmp/Fake"
bundle() {
  mkdir -p "$1/Contents/MacOS" "$1/Contents/Resources"
  cp "$tmp/Fake" "$1/Contents/MacOS/Fake"
  printf %s "$2" > "$1/Contents/Resources/behavior"
  cat > "$1/Contents/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Fake</string>
<key>CFBundleIdentifier</key><string>local.macbonk.fixture.$(uuidgen)</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
  codesign -s - -f "$1"
}
for mode in ready crash exchange hang; do
  dir="$tmp/$mode"
  app="$dir/Installed.app"
  stage="$dir/.macbonk-update.test"
  bundle "$app" original
  mkdir "$stage"
  if [[ $mode != exchange ]]; then bundle "$stage/Macbonk.app" "$mode"; fi
  sleep 0.1 & pid=$!
  wait "$pid"
  "$installer" "$pid" "$app" "$stage"
  [[ ! -d $stage ]]
  if [[ $mode == ready ]]; then
    [[ $(cat "$app/Contents/Resources/behavior") == ready ]]
  else
    for _ in {1..50}; do [[ -f $dir/recovered ]] && break; sleep .1; done
    [[ -f $dir/recovered && $(cat "$app/Contents/Resources/behavior") == original ]]
  fi
  echo "Updater $mode passed"
done
