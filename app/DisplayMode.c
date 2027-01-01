// Megabonk stores an index into the display sizes exposed by Wine. Refresh
// rates and alternate color depths do not introduce additional sizes.
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    DEVMODEW mode = {0};
    mode.dmSize = sizeof(mode);
    if (!EnumDisplaySettingsW(NULL, ENUM_CURRENT_SETTINGS, &mode)) return 1;
    DWORD width = mode.dmPelsWidth, height = mode.dmPelsHeight;
    if (argc == 3) {
        width = (DWORD)atoi(argv[1]);
        height = (DWORD)atoi(argv[2]);
    }
    SIZE sizes[512];
    int count = 0;
    for (DWORD i = 0; EnumDisplaySettingsW(NULL, i, &mode); ++i) {
        if (mode.dmBitsPerPel != 32) continue;
        if (mode.dmPelsWidth == width && mode.dmPelsHeight == height) {
            printf("%d\n", count);
            return 0;
        }
        int j = 0;
        while (j < count && (sizes[j].cx != (LONG)mode.dmPelsWidth ||
                             sizes[j].cy != (LONG)mode.dmPelsHeight)) ++j;
        if (j == count) {
            if (count == 512) return 1;
            sizes[count++] = (SIZE){(LONG)mode.dmPelsWidth, (LONG)mode.dmPelsHeight};
        }
    }
    return 1;
}
