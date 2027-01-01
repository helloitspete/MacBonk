# Macbonk diagnostic codes

Macbonk adds diagnostics to a GitHub draft when **Include diagnostics** is selected and it recorded an issue. The report shows the feature, last stage, stable Macbonk codes, and the helper exit status when available. It excludes usernames, device and network identifiers, paths, credentials, and raw logs.

Helper exit codes are separate from Macbonk diagnostic codes. Exit code 1 means a helper returned failure. Use the Macbonk code and the steps to reproduce to narrow down the cause. **HELPER_EXIT** means Macbonk observed a failure without a more specific reason. Crashes inside Megabonk and problems at Steam or GitHub may require additional evidence.

## Helper and Steam session

| Code | Meaning |
| --- | --- |
| `HELPER_START` | Could not start the helper |
| `HELPER_EXIT` | The helper did not complete the operation |
| `NO_PROGRESS` | No progress for an extended period |
| `STEAM_PRIVATE_CLEANUP` | Could not clean up the private Steam session |
| `STEAM_AUTH` | Steam authentication failed |
| `STEAM_SESSION_REJECTED` | Steam rejected the saved sign-in |
| `STEAM_SESSION_MISSING` | Steam sign-in completed without a usable session result |
| `STEAM_SIGN_IN_SHUTDOWN` | Steam authorized sign-in, but the helper exited before finishing |
| `STEAM_CONNECTION` | Could not reach Steam or the connection was interrupted |
| `STEAM_LICENSE` | Steam did not grant access to Megabonk |
| `KEYCHAIN_WRITE` | Could not update Keychain |
| `STEAM_PRIVATE_SETUP` | Could not create or open the private Steam session |
| `STEAM_TIMEOUT` | The Steam operation timed out or was interrupted |

## Steam Cloud

| Code | Meaning |
| --- | --- |
| `CLOUD_UNAVAILABLE` | Steam Cloud was unavailable |
| `CLOUD_LOCAL_SAVE` | The local save was incomplete or could not be read |
| `CLOUD_REMOTE_SAVE` | The Steam Cloud save was incomplete or unsupported |
| `CLOUD_CHANGED` | The Steam Cloud save changed during transfer |
| `CLOUD_INTEGRITY` | The downloaded save failed integrity checks |
| `CLOUD_UPLOAD` | The Steam Cloud upload failed |
| `CLOUD_UPLOAD_VERIFY` | Could not verify the Steam Cloud upload |

## Megabonk downloads and launch

| Code | Meaning |
| --- | --- |
| `STEAM_DEPOT_LOOKUP` | Could not determine the Steam depot version |
| `GAME_EXIT` | Megabonk did not exit successfully |
| `GAME_FILES_INCOMPLETE` | The Steam download did not include all required game files |
| `GAME_INSTALL_LOCK` | Could not reserve the game installation location |
| `INSTALL_INTERRUPTED` | Macbonk found evidence of interrupted staging and started a fresh installation |
| `GAME_INSTALL_WRITE` | Could not write the staged game files |
| `GAME_MANIFEST_CHANGED` | Steam changed the available build. Check for updates again |
| `WINE_INSTALL` | Could not reserve or write the runtime location |
| `GAME_MANIFEST_MISSING` | The downloaded Steam manifest could not be identified |
| `GAME_UPDATE_REPLACE` | Could not replace the installed game files |

## Macbonk updates

| Code | Meaning |
| --- | --- |
| `GITHUB_RELEASE_METADATA` | Could not verify the GitHub release information |
| `GITHUB_CONNECTION` | The GitHub request could not be completed |
| `APP_UPDATE_INTEGRITY` | The Macbonk update archive failed download or verification |
| `APP_UPDATE_STAGE` | Could not stage the Macbonk update |
| `APP_UPDATE_BUNDLE` | The downloaded Macbonk app failed verification |
| `APP_UPDATE_ROLLBACK` | Macbonk fell back to the previous version |
| `APP_UPDATE_DOWNLOAD` | GitHub did not deliver the Macbonk update archive |

## MetalSharp Wine

| Code | Meaning |
| --- | --- |
| `WINE_VALIDATION` | MetalSharp Wine was missing or failed validation |
| `WINE_EXECUTABLE` | The Wine executable is missing or cannot be executed |
| `WINE_ARCHITECTURE` | The Wine executable is not an arm64 build |
| `WINE_MULLION` | The Mullion Direct3D library is missing |
| `WINE_SIGNATURE` | The MetalSharp Wine code signature did not pass verification |
| `WINE_CROSSARCH` | The CrossArch entitlement is missing |
| `WINE_DOWNLOAD` | The MetalSharp Wine archive could not be downloaded |
| `WINE_ARCHIVE_INTEGRITY` | The MetalSharp Wine archive failed its checksum check |
| `WINE_ARCHIVE_EXTRACT` | The MetalSharp Wine archive could not be extracted |
