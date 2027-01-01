#!/bin/bash
# Run from the repository root on macOS after packaging. The updater opens
# disposable apps. No test contacts Steam or uses a real Keychain account.
set -euo pipefail
work=$(mktemp -d /private/tmp/macbonk-tests.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
(cd dist && shasum -a 256 -c Macbonk.zip.sha256)
ditto -xk dist/Macbonk.zip "$work"
app="$work/Macbonk.app"
codesign --verify --deep --strict "$app"
for f in macbonk app/session; do cmp "$f" "$app/Contents/Resources/${f##*/}"; done
python3 tests/cloud.py
bash tests/runtime.sh "$app"
bash tests/install.sh "$app"
bash tests/launcher.sh "$app"
bash tests/updater.sh "$app/Contents/MacOS/MacbonkUpdater"
mkdir "$work/offline"
if HOME="$work/offline" sandbox-exec -p '(version 1)(allow default)(deny network*)' \
  "$app/Contents/Resources/MacbonkCloud" game-version "$work/offline" > "$work/result"; then exit 1; fi
grep -x cloud:connection "$work/result"
echo "Package recovery checks passed"
