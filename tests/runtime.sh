#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d /private/tmp/macbonk-runtime.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
session="$1/Contents/Resources/session"
runtime="$tmp/MetalSharp-Wine.app"
wine="$runtime/Contents/MacOS/wine"
mkdir -p "$(dirname "$wine")"
invalid() {
  local folder="$tmp/$1"
  mkdir "$folder"
  if "$session" play "$folder" $$ "$tmp/game" "$runtime" reuse "$tmp/prefix" > "$folder/out" 2>/dev/null; then exit 1; fi
  grep -q "session-issue:$1" "$folder/out"
  echo "$1 passed"
}
invalid WINE_EXECUTABLE
echo '#!/bin/bash' > "$wine"
chmod +x "$wine"
invalid WINE_ARCHITECTURE
cp /usr/bin/true "$wine"
invalid WINE_MULLION
mkdir -p "$runtime/Contents/lib/mullion/aarch64-windows"
touch "$runtime/Contents/lib/mullion/aarch64-windows/d3d11.dll"
invalid WINE_SIGNATURE
cat > "$runtime/Contents/Info.plist" <<'EOF'
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>local.macbonk.test</string><key>CFBundleExecutable</key><string>wine</string></dict></plist>
EOF
codesign --force --sign - "$runtime"
invalid WINE_CROSSARCH
export MACBONK_WINE_APP="$runtime" MACBONK_GAME_DIR="$tmp/game" MACBONK_PREFIX="$tmp/prefix"
launcher="$1/Contents/Resources/macbonk"
if "$launcher" play 2>/dev/null; then exit 1; fi
mkdir -p "$tmp/game/Megabonk_Data"
touch "$tmp/game/"{Megabonk.exe,GameAssembly.dll,Megabonk_Data/boot.config}
if MACBONK_DISPLAY=invalid "$launcher" play 2>/dev/null; then exit 1; fi
if MACBONK_RESOLUTION=invalid "$launcher" play 2>/dev/null; then exit 1; fi
touch "$tmp/prefix"
if "$launcher" play 2>/dev/null; then exit 1; fi
echo 'Missing game, invalid display, resolution and prefix passed'

# Stand in for Wine so we can verify Unity arguments without touching a game.
clang -arch arm64 -x c -o "$wine" - <<'C'
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[2], "--native")) puts("1800x1134");
    else if (argc == 4 && strstr(argv[1], "DisplayMode.exe")) puts("7");
    else for (int i = 1; i < argc; ++i) printf("%s ", argv[i]);
    return 0;
}
C
export MACBONK_PREFIX="$tmp/test-prefix"
config="$MACBONK_PREFIX/drive_c/users/$(id -un)/AppData/LocalLow/Ved/Megabonk/Saves/LocalDir/config.json"
mkdir -p "$(dirname "$config")"
touch "$MACBONK_PREFIX/system.reg"
for display in fullscreen windowed; do
  native=y
  [[ $display != fullscreen ]] || native=n
  printf '"UseNotchArea"="y"\n"NativeFullscreen"="%s"\n"Decorated"="%s"\n' "$native" "$native" > "$MACBONK_PREFIX/user.reg"
  echo '{"settingsVersion":2,"cfVideoSettings":{"target_monitor":0,"resolution":1,"fullscreen_mode":1}}' > "$config"
  export MACBONK_DISPLAY=$display
  [[ $(MACBONK_RESOLUTION=1440x900 "$launcher" play) == *'-screen-width 1440 -screen-height 900 '* ]]
  [[ $(plutil -extract cfVideoSettings.resolution raw "$config") == 7 ]]
  [[ $(MACBONK_RESOLUTION=native "$launcher" play) == *'-screen-width 1800 -screen-height 1134 '* ]]
  [[ $(MACBONK_RESOLUTION=game "$launcher" play) != *'-screen-width'* ]]
done
echo 'Fullscreen and windowed game settings, native and explicit sizes passed'
