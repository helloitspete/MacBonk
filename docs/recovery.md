# Macbonk recovery checks

Build the app, then run `bash tests/recovery.sh` from the repository root on Apple silicon with Python 3 available. The suite extracts the local ZIP, launches disposable test bundles and uses synthetic accounts. Run it from a graphical macOS session. It requires no Steam sign-in.

## Release evidence for v0.2.6

Tested ZIP SHA-256 `1ce905223b4340d5b5f775918681f105fee97058e58d727160c138ef4d217f70`.

| Check | Evidence |
| --- | --- |
| Steam and Cloud | 29 fixture cases passed using the sync routine with an in-memory service. Covered account switching, an empty Cloud, explicit adoption, deleted and incomplete saves, stale confirmations, conflicting writes, partial upload, full-pair verification, transfer lengths and login results. |
| Recovery | Local replacement swaps the prior directory into a backup. Failed or unverified uploads leave a pending marker and require confirmation when the two saves differ. Stop playing on other devices and compare both saves before choosing. |
| Steam network | The packaged helper emitted `cloud:connection` with network access blocked for just that process. QR rotation, rejection, missing ownership, Keychain denial and a helper shutdown after successful login used synthetic events. |
| Installer | Simulated copy failure, permission denial, missing files, stale and concurrent locks, cancellation, manifest changes, bad archive checksum and extraction failure. Tested successful replacement and preservation of the previous game after failed attempts. The session fixture substitutes local directories and commands for the private volume and network. |
| Runtime | Downloaded and validated the pinned runtime in a disposable folder. Five invalid runtime checks passed. Missing game files, a broken prefix and invalid display options failed safely. |
| Launcher update | Tested malformed metadata, bad digest, tampered signed bundle, startup acknowledgement, missing replacement, immediate exit and startup timeout. The last three cases reopened a disposable prior app. |
| UI and reporting | Verified the fixed launcher size, QR replacement, diagnostic opt-in and sentinel exclusion. Checked the draft URL without posting an issue. |
| Live smoke tests | Saved Steam sign-in downloaded the owned Windows depot without a second QR during candidate testing. The manifest matched Steam. The final package launched the game in an isolated prefix at full display size and in a 1280 × 720 window. Both menus showed Exit in full. |

## Limits

The Cloud fixtures use disposable data. They do not verify production Steam writes between two real accounts or devices. Storage failures use injected errors instead of filling a disk. Signing tests cover the ad-hoc distribution, with no Developer ID certificate rotation. Other monitor arrangements and third-party service changes can still require reproduction. If a hard kill leaves staging files, keep the working install and retry. Macbonk reports interrupted staging and avoids deleting untrusted paths. A legacy `.installing` directory has no owner record. Confirm no installer is running before moving that directory aside.
