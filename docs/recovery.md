# Macbonk recovery checks

Build the app, then run `bash tests/recovery.sh` from the repository root on Apple silicon with Python 3 available. The suite extracts the local ZIP, launches disposable test bundles and uses synthetic accounts. Run it from a graphical macOS session. It requires no Steam sign-in.

## Release evidence for v0.3.0

Tested ZIP SHA-256 `d3edce59f941d181b5edb48efb47e6c99450a21af7116ce8d5ea13d386ae07e6`.

| Check | Evidence |
| --- | --- |
| Steam and Cloud | Fixture cases passed using the sync routine with an in-memory service. Covered account switching, an empty Cloud, explicit adoption, deleted and incomplete saves, stale confirmations, conflicting writes, partial upload, full-pair verification, transfer lengths and login results. |
| Recovery | Local replacement swaps the prior directory into a backup. Failed or unverified uploads leave a pending marker and require confirmation when the two saves differ. Stop playing on other devices and compare both saves before choosing. |
| Steam network | The packaged helper emitted `cloud:connection` with network access blocked for just that process. QR rotation, rejection, missing ownership, Keychain denial and a helper shutdown after successful login used synthetic events. |
| Installer | Simulated copy failure, permission denial, missing files, stale and concurrent locks, cancellation, manifest changes, bad archive checksum and extraction failure. Tested successful replacement and preservation of the previous game after failed attempts. The session fixture substitutes local directories and commands for the private volume and network. |
| Runtime | Five invalid runtime checks passed using a disposable Wine bundle. Missing game files, a broken prefix and invalid display options failed safely. |
| Launcher update | Tested malformed metadata, bad digest, tampered signed bundle, startup acknowledgement, missing replacement, immediate exit and startup timeout. The last three cases reopened a disposable prior app. |
| UI and reporting | Verified the fixed launcher size, QR replacement, diagnostic opt-in and sentinel exclusion. Checked the draft URL without posting an issue. |
| Published update | Both previous launcher updaters found v0.3.0 on GitHub. The first check immediately after replacing the ZIP rejected an archive mismatch. On retry, both downloaded the release and verified its size, SHA-256 digest, extraction and code signature against isolated installs. These checks stopped before relaunch. |

## Earlier live checks

Earlier builds downloaded the owned Windows depot using a saved Steam sign-in without a second QR code. The manifest matched Steam. In an isolated prefix, the game showed Exit in full at full display size and in a 1280 × 720 window. These live checks were not repeated for the revised v0.3.0 ZIP.

## Limits

The Cloud fixtures use disposable data. They do not verify production Steam writes between two real accounts or devices. Storage failures use injected errors instead of filling a disk. Signing tests cover the ad-hoc distribution, with no Developer ID certificate rotation. Other monitor arrangements and third-party service changes can still require reproduction. If a hard kill leaves staging files, keep the working install and retry. Macbonk reports interrupted staging and avoids deleting untrusted paths. A legacy `.installing` directory has no owner record. Confirm no installer is running before moving that directory aside.
