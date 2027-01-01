#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d /private/tmp/macbonk-installs.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp"/{Resources,MacOS,Megabonk}
cp "$1/Contents/MacOS/MacbonkUpdater" "$tmp/MacOS"
session="$tmp/Resources/session"
# Use an ordinary disposable directory instead of mounting an encrypted volume.
sed -e 's@/usr/bin/hdiutil@true@g' -e "s@/usr/bin/ditto@$tmp/copy@g" -e "s@/usr/bin/curl@$tmp/fetch@g" "$1/Contents/Resources/session" > "$session"
cat > "$tmp/Resources/DepotDownloader" <<'EOF'
#!/bin/bash
set -eu
while [[ $1 != -dir ]]; do shift; done
cd "$2"
case $mode in
  stall) exec sleep 60 ;;
  disconnect) exit 10 ;;
  rejected) if [[ ${3:-} == -macbonk-session-stdin ]]; then exit 77; fi ;;
esac
mkdir -p Megabonk_Data .DepotDownloader
echo dummy > account.config
echo updated > Megabonk.exe
echo payload > GameAssembly.dll
if [[ $mode != missing ]]; then echo boot > Megabonk_Data/boot.config; fi
if [[ $mode != manifest ]]; then touch .DepotDownloader/3405342_123.manifest; fi
EOF
cat > "$tmp/copy" <<'EOF'
#!/bin/bash
case $mode in
  full) exit 28 ;;
  denied) exit 13 ;;
  extract) exit 1 ;;
esac
exec /usr/bin/ditto "$@"
EOF
cat > "$tmp/fetch" <<'EOF'
#!/bin/bash
while [[ $1 != --output ]]; do shift; done
echo damaged > "$2"
EOF
chmod +x "$session" "$tmp"/{copy,fetch,Resources/DepotDownloader}
game="$tmp/Megabonk"
echo old > "$game/Megabonk.exe"
mkdir "$game/Megabonk_Data"
echo old > "$game/GameAssembly.dll"
echo old > "$game/Megabonk_Data/boot.config"
export mode
attempt() {
  local control="$tmp/$mode"
  mkdir "$control"
  "$session" update-game "$control" $$ "$game" saved-session "${1:-123}" > "$control/out"
}
for mode in missing manifest changed full denied disconnect; do
  expected=123
  case $mode in
    missing) code=GAME_FILES_INCOMPLETE ;;
    manifest) code=GAME_MANIFEST_MISSING ;;
    changed) code=GAME_MANIFEST_CHANGED; expected=124 ;;
    full|denied) code=GAME_INSTALL_WRITE ;;
    disconnect) code=download-auth:saved ;;
  esac
  if attempt "$expected"; then exit 1; fi
  grep -q "$code" "$tmp/$mode/out"
  [[ $(cat "$game/Megabonk.exe") == old && ! -e $game.macbonk-lock ]]
  echo "$mode preserved installed game"
done
mode=stall
mkdir "$tmp/stall"
"$session" update-game "$tmp/stall" $$ "$game" > "$tmp/stall/out" &
job=$!
for _ in {1..50}; do grep -qs connecting "$tmp/stall/phase" && break; sleep .1; done
mode=concurrent
if attempt; then exit 1; fi
grep -q GAME_INSTALL_LOCK "$tmp/concurrent/out"
touch "$tmp/stall/stop"
wait "$job" && exit 1
[[ $(cat "$tmp/stall/phase") == cancelled && ! -e $game.macbonk-lock ]]
echo "$job" > "$game.macbonk-lock"
touch "$game.macbonk-lock.stage"
mode=rejected
attempt || { cat "$tmp/rejected/out"; exit 1; }
grep -q INSTALL_INTERRUPTED "$tmp/rejected/out"
grep -q download-auth:rejected "$tmp/rejected/out"
[[ $(cat "$game/Megabonk.exe") == updated && $(cat "$game/.macbonk-steam-manifest") == 123 ]]
[[ ! -e $game/account.config && ! -e $game/.DepotDownloader && ! -e $game.macbonk-lock ]]
echo 'Concurrent install, cancellation, stale lock, QR fallback and replacement passed'
for mode in archive extract; do
  mkdir "$tmp/$mode"
  code=WINE_ARCHIVE_INTEGRITY
  if [[ $mode == extract ]]; then
    hash=$(echo damaged | shasum -a 256 | cut -d' ' -f1)
    sed -i '' -E "s/[a-f0-9]{64}/$hash/" "$session"
    code=WINE_ARCHIVE_EXTRACT
  fi
  if "$session" install-runtime "$tmp/$mode" $$ "$tmp/Test.app" > "$tmp/$mode/out"; then exit 1; fi
  grep -q "$code" "$tmp/$mode/out"
  [[ ! -e $tmp/Test.app ]]
done
echo 'Runtime checksum and extraction failures passed'
