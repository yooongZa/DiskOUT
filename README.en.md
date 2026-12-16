<div align="center">

<img src="DiskOUT-eject-transparent.png" width="140" alt="DiskOUT">

# DiskOUT

[한국어](README.md) · **English** · [日本語](README.ja.md) · [简体中文](README.zh-Hans.md)

## Stop seeing “Disk Not Ejected Properly.”

<img src="DiskOUT-warning-en.png" width="620" alt="Four stacked macOS Disk Not Ejected Properly notifications">

**DiskOUT does not hide the notification.**

It attempts a clean eject when the lid closes or before configured idle sleep, preventing the warning at its source.

[![Download Latest](https://img.shields.io/github/v/release/yooongZa/DiskOUT?style=for-the-badge&label=Download&color=007AFF&logo=apple)](https://github.com/yooongZa/DiskOUT/releases/latest)

Core features are free · macOS 13+ · Apple Silicon · Apple notarized

[Website](https://diskout.lazinessisthemotherof.dev/en/) ·
[External drive guides](https://diskout.lazinessisthemotherof.dev/en/guides/) ·
[Download](https://github.com/yooongZa/DiskOUT/releases/latest) ·
[Changelog](https://github.com/yooongZa/DiskOUT/releases) ·
[Issues / Feedback](https://github.com/yooongZa/DiskOUT/issues) ·
[Terms](TERMS.md) · [Refund Policy](REFUND_POLICY.md) · [Privacy](PRIVACY.md)

</div>

---

## No need to open Finder every time

- With lid-close auto-eject enabled, DiskOUT attempts a clean eject when you close your MacBook.
- It can also eject before configured idle sleep.
- A disk cleanly ejected by DiskOUT is remounted at the next wake if it is still connected.
- Eject one drive, eject all, or use `Eject and Sleep` from the menu or a shortcut.

> Wait for eject to finish before unplugging. Disconnecting before completion or after a failed eject can still trigger the macOS warning.

## Busy drives are handled separately

DiskOUT tries a normal unmount first. Individual eject and `Eject and Sleep` ask before proceeding when a drive is being written to, and explain what blocked an eject when it fails. Time Machine disks and drives you exclude are left out of auto-eject.

Disk operations, numbers, all 13 basic characters are free. The 2026 Halloween and 2026 Christmas packs each include 10 characters for a one-time purchase of USD 3.90 per pack. Both can be used year-round. Select a collection and preview 10 animated characters in Settings → Characters.

---

## Download

<div align="center">

### [Get the latest release →](https://github.com/yooongZa/DiskOUT/releases/latest)

`DiskOUT-X.Y.Z.dmg` · Apple Silicon only

</div>

### Install (30 seconds)

1. Double-click the DMG → drag DiskOUT to **Applications**
2. On first launch, macOS asks once → click **Open**
3. The menu bar shows the default character and the number of mounted external drives.

### Requirements

- macOS 13 (Ventura) or later
- Apple Silicon (M1 / M2 / M3 / M4)

---

## Usage

| Action | How |
|---|---|
| Open in Finder / eject one drive | Click the drive name to open it in Finder. Use the eject button, right-click or Control-click to eject that drive. |
| Eject all | Menu "Eject all" or <kbd>⌥</kbd><kbd>⌘</kbd><kbd>E</kbd> |
| Eject idle drives | Right-click the menu bar icon to skip excluded drives, Time Machine disks and drives in use. |
| Eject + Sleep | Menu "Eject and Sleep" — sleep only starts if all eject succeed |
| Mount unmounted externals | Click the bottom menu section or <kbd>⌃</kbd><kbd>⌘</kbd><kbd>E</kbd> |
| Mount + open in Finder | <kbd>⌘</kbd>+click an unmounted drive |
| Settings | Menu "Settings…" or <kbd>⌘</kbd><kbd>,</kbd> |

### Auto-launch at login

Enable **“Launch at login”** in Settings → General. If macOS asks for additional approval, allow it once in System Settings → General → Login Items.

---

## FAQ

<details>
<summary><b>Why isn't it in the App Store?</b></summary>

Mount/eject operations are heavily restricted in the sandbox environment. Stability would suffer, so we went with direct Developer ID distribution. Apple notarization means Gatekeeper still recognizes it as a trusted app.

</details>

<details>
<summary><b>Is it safe? Any risk of data loss?</b></summary>

Every DiskOUT-managed eject starts with a physical whole-disk normal unmount through Disk Arbitration using `kDADiskUnmountOptionWhole`. With Allow Force Unmount enabled, individual eject, Eject and Sleep, and lid close make one `Whole|Force` attempt after a busy response or 2 seconds without a clean callback. Idle, display, and forced sleep never use Force. A cleanly unmounted exact physical disk is remounted at the next wake if it is still connected.

If even force unmount fails, the disk is left alone — we won't risk data corruption with a hard eject.

</details>

<details>
<summary><b>Is it free?</b></summary>

Disk operations, numbers, all 13 basic characters are free. The 2026 Halloween and 2026 Christmas packs each include 10 characters for a one-time purchase of USD 3.90 per pack. Both can be used year-round. Select a collection and preview 10 animated characters in Settings → Characters.

</details>

<details>
<summary><b>Can I move Premium to a new Mac?</b></summary>

Yes. After purchase, open Settings → Premium, choose `Copy Recovery Code…`, and save that code, then use it to transfer Premium to a new Mac. The old Mac loses access on its next online check. If the server cannot be reached, the last verified access remains available for up to 30 days.

</details>

<details>
<summary><b>Can I download without a GitHub account?</b></summary>

Yes. `yooongZa/DiskOUT` is a public repository, and the DMG on GitHub Releases is anonymously downloadable. No GitHub sign-up or login required.

</details>

<details>
<summary><b>Does it work on Intel Macs?</b></summary>

Current builds are Apple Silicon only. No Intel builds planned.

</details>

<details>
<summary><b>I'm still seeing "improperly ejected" warnings</b></summary>

DiskOUT's sleep eject tries a normal unmount first, so this notification usually doesn't appear. When it does, common causes:

- **The disk is busy or normal completion is late**: when **Allow Force Unmount** is on, individual eject, Eject and Sleep, and lid close make one `Whole|Force` attempt after busy or 2 seconds without a clean callback. Idle, display, and forced sleep never use Force
- **macOS started ejecting first**: another system component beat us to it before sleep

Fix: quit the app holding the external before sleeping, or turn **Allow Force Unmount** off in Settings.

</details>

---

## Known limitations

- In **clamshell mode**, closing the lid while using an external display keeps drives mounted. Reconnected SSDs mount as usual. System sleep still follows your sleep settings.
- **Sleep-origin attribution**: public macOS IOKit notifications do not identify the exact requester. DiskOUT still runs Whole normal for active/unknown classifications; attribution only decides whether Force is authorized.
- **Busy drives**: individual eject, Eject and Sleep, and lid close may try one force unmount after busy or a 2-second clean-callback timeout, so work still in progress can be interrupted. Idle, display, and forced sleep remain normal Whole only.
- **Cable disconnected before clean completion**: unplugging before the clean callback or after an eject failure can still produce the macOS improper-eject warning. Disconnect only after success is confirmed.
- **Remount reliability**: Only the exact physical disks that DiskOUT cleanly unmounted are remounted at the next wake. Physically removed disks can't be remounted by software.

See the [release notes](https://github.com/yooongZa/DiskOUT/releases) for technical details.

---

## All features

<details>
<summary>Expand the feature matrix</summary>

| Feature | Description |
|---|---|
| Menu bar dropdown | Lists connected externals. Stale cache shown immediately, then background-refreshed when complete. On refresh failure, the previous cache stays + a failure row is shown. **DA event-driven inventory is the primary source** → menu stays responsive even when `storagekitd` is blocked (e.g. by SD card insertion) |
| **Menu bar icon = character/⏏ + mount count** | Numbers and 13 basic characters are free. Characters respond automatically to drive activity; the bicycle for count 2 rests with floating Zzz, moves when drives are active, and moves faster with heavier activity. Halloween automatically maps counts 0–9 to numbered character shapes; 10 or more uses the exact number. Basic counts above 12 also use numbers. Eject progress/results take priority. Reduce Motion and sleep stop animation. |
| **13 basic characters** | Counts 0–12 share consistent faces and proportions: 2 is a regular bicycle, 3 is an octopus with three pointed arms, 8 is an eight-armed octopus, and 9 is a nine-tailed fox. Animation timing: 120ms per frame during normal activity and 80ms during heavy activity, with eight frames for bicycles and six for other characters. Idle characters settle into sleep. |
| **Halloween number characters 0–9** | 0 pumpkin · 1 one-shaped staff · 2 Halloween bicycle · 3 Cerberus · 4 walking four-legged desk · 5 star in a witch hat · 6 six-spoke web · 7 seven-shaped scythe · 8 eight-legged spider · 9 nine-tailed fox. The actual drive count selects the character automatically; counts of 10 or more appear as numbers. |
| **Read/write activity indicator** | When read or write I/O is active on an external, a small systemBlue `●` appears next to the menu bar number + a "Reading / Writing — don't disconnect" tooltip (color-distinct from the red update dot). In the menu, the blue `●` appears **only next to the busy disk** — and the tooltip distinguishes reading / writing / both. Polls physical-disk I/O counters (IORegistry) every 1.5 s; volume→physical mapping via parent-walk handles RAID / APFS-synthesized / direct uniformly. Reads use a higher threshold to avoid background-indexing false positives. After an eject, once the updated mounted inventory and physical mapping are resolved, activity for the ejected disk is removed while the state of other mounted disks is preserved. Runs only while externals are present (battery) |
| **Disk capacity / usage** | Free space appears beside the drive name. Hover over the row to see the percentage used. |
| Open in Finder / individual eject | Click the drive name to open it in Finder. Use the eject button, right-click or Control-click to eject that drive. |
| **Confirm eject while writing** | Ejecting one disk or choosing **Eject and Sleep** while a disk is being written shows a warning with Cancel as the default. With the setting enabled, lid close can force once after busy or a 2-second clean-callback timeout; idle/display/forced sleep never forces |
| **Quit blocker & retry** | If ejecting one drive fails, if a *quittable regular app* is holding the disk, the notification offers a "Quit apps and retry" button → graceful quit (never `forceTerminate`) → one eject retry. Excludes Finder, system daemons, and itself |
| Apps Using Drives | See which apps have files open on a drive or in disk images stored on it. Click Refresh or press ⌘R to check again. |
| Eject All | The menu command and shortcut include drives excluded from automatic ejection. They only eject idle drives and never force an unmount. |
| **Eject and Sleep** | Runs DA Whole normal requests per physical disk in parallel. With **Allow Force Unmount** enabled, busy or 2 seconds without a clean callback starts one `Whole|Force` request. All disks must report clean within 10 seconds before `pmset sleepnow`; clean exact media are remounted at the real wake |
| Global hotkey (eject) | Default <kbd>⌥</kbd><kbd>⌘</kbd><kbd>E</kbd> (IME-independent, physical key code comparison). Preset configurable in settings |
| Global hotkey (mount) | Default <kbd>⌃</kbd><kbd>⌘</kbd><kbd>E</kbd> — bulk mount unmounted externals. Configurable |
| Right-click or Control-click the menu bar icon | Eject idle drives without forcing an unmount. Excluded drives and Time Machine disks stay mounted. Turn this off in Settings → Disks to open the menu instead. |
| **Mount unmounted externals** | Auto-shown menu section when candidates exist. Click = mount, <kbd>⌘</kbd>+click = mount + open in Finder |
| **Mount state consistency** | DiskOUT reads mounted and unmounted drives from Disk Arbitration. At startup, it uses `diskutil list -plist external` until the list is ready. |
| **Disk-type icons** | `sdcard` icon when `diskutil info -plist` confirms SD card signals, `externaldrive` family otherwise |
| **Eject on system sleep** | Configure in Settings → Disks. Idle sleep, Apple-menu/power-key sleep, and active/unknown classifications all try whole-disk DA normal. Attribution only selects the Force policy |
| **Eject on display sleep (optional)** | Configure in Settings → Disks, default OFF. Designed for `pmset sleep=0` setups. Whole-disk DA normal only; successful disks remount when the display wakes |
| **Remount on wake / display wake** | Only the exact physical disks cleanly ejected by DiskOUT get remounted. If enumeration fails, treated as user-removed and stays silent |
| **DMG / sparseimage exclusion** | Mounted images filtered via `hdiutil info -plist` (1s timeout) + `diskutil info` fallback. Unmounted candidates excluded by `BusProtocol == "Disk Image"` |
| Eject path | Every DiskOUT eject—manual, lid, idle, display, forced sleep, and Eject and Sleep—starts with DA Whole normal. A policy-authorized path with **Allow Force Unmount** enabled submits at most one Whole Force request per physical disk and episode after busy or 2 seconds without a clean callback. Disconnect and unknown errors do not authorize Force |
| Result notifications | **Silent** banner + menu bar icon ✓ / ! / ✗ (unified circle-family symbols). Only negative outcomes (failures, remount failures, sleep eject failures) or background events are kept in Notification Center; user-triggered successes show a brief banner only |
| Parallel eject | `DispatchGroup` for N drives ejected concurrently |
| **Launch at login** | Configure in Settings → General. Uses `SMAppService.mainApp`; `.requiresApproval` appears as a mixed state with a “needs approval” label and a link to System Settings |
| **Settings window** | <kbd>⌘</kbd><kbd>,</kbd> or menu “Settings…”. The four tabs are General (startup, language, notifications, and diagnostics), Disks (automatic ejection, exclusions, and hotkeys), Characters, and About. |
| **Hotkey conflict auto-fix** | If eject / mount / eject-and-sleep would share the same preset, the conflict is detected + one is auto-moved + alerted |
| **Shortcut and permission hints** | Global shortcuts work without Accessibility permission. The menu reports registration conflicts and links to System Settings when notification permission is blocked |
| **Fine-grained notification toggles** | Separate toggles for all / success / failure notifications. All ON by default. If macOS blocks notifications, Settings shows the status and opens the relevant System Settings page |
| **Localization (ko + en + ja + zh-Hans)** | `Localizable.xcstrings` with 280 keys. The app checks the full system language preference list and picks the first supported language, falling back to English only when none match. Settings → General → Language supports system default or an explicit override |
| **Auto-update (Sparkle 2)** | 24h background check. On new version, no modal — just a small systemRed `●` in the menu bar + an "Update to X.Y.Z…" menu item with the same red-dot prefix (gentle reminder). On click, DiskOUT closes the status menu, starts the Sparkle check, and makes bounded foreground requests for the checking, update-presentation, and no-update/error modal stages. EdDSA(Ed25519) + Apple Code Signing double verification. Appcast on GitHub Pages, DMG on GitHub Releases — free hosting |
| **Per-disk auto-eject exclude** | Select volumes in Settings → Disks. Volume UUID-based (survives cable/port changes). Affects auto path only — explicit eject still works |
| **Time Machine auto-protect** | TM backup disks auto-detected (`Backups.backupdb` / `.com.apple.timemachine.donotpresent`) → excluded from auto-eject on first sighting + 1 notification. Menu shows clock icon + a Time Machine badge (macOS 14+; parenthetical on 13) |
| **External library app handling** | Settings → Disks toggle (default OFF). When ON, Music / Photos quit gracefully before automatic sleep/display eject or **Eject and Sleep**, freeing external-library locks. Only apps that accepted quit are relaunched once in the background after wake; overlapping sleep events do not lose the relaunch record |

</details>

---

## Developer notes

<details>
<summary>Expand build · install · technical notes</summary>

### Tech stack

| Item | Value |
|---|---|
| Bundle ID | `com.yongza.ejectdrives` |
| Hardened Runtime | YES |
| App Sandbox | **NO** (`ENABLE_APP_SANDBOX = NO`) |
| Build system | Xcodegen + xcodebuild |
| Entry point | `main.swift` (explicit `NSApplication.shared.run()`) |
| Disk ops | All ejects use whole-disk Disk Arbitration normal. Authorized paths use one whole-disk Force after busy or a 2-second clean timeout. Clean exact BSD + connection generation + IOMedia identities are remounted at the next wake |

### Files

```
diskOUT/
├── AppDelegate.swift            # Main logic (diskutil exec, menu cache, sleep/wake handling)
├── LanguageRuntime.swift        # language negotiation, stored-value validation, safe relaunch policy
├── Localizable.xcstrings        # ko + en + ja + zh-Hans translations (Xcode String Catalog, 280 keys)
├── main.swift                   # Explicit entry point (NSApp.run)
├── Info.plist                   # bundle metadata (xcodegen generated)
├── DiskOUT.entitlements         # empty plist. Prevents entitlements pitfalls in project.yml
├── project.yml                  # xcodegen config (sandbox OFF)
├── DiskOUT.xcodeproj/           # Xcode project (regeneratable via xcodegen)
├── Tests/LanguageRuntimePolicyTests.swift # language fallback, stored-value, relaunch state tests
├── CHANGELOG.md
└── README.md
```

### Build

**One-time (project generation)**

```bash
cd ~/Projects/diskOUT
xcodegen generate                  # project.yml → DiskOUT.xcodeproj
```

**Each build**

```bash
cd ~/Projects/diskOUT
BUILD_WORK_DIR="/private/tmp/diskout-build.$(uuidgen)"
xcodebuild -project DiskOUT.xcodeproj -scheme DiskOUT -configuration Release \
  -derivedDataPath "$BUILD_WORK_DIR/DerivedData" build
printf 'Built app: %s\n' "$BUILD_WORK_DIR/DerivedData/Build/Products/Release/DiskOUT.app"
```

Use the rollback-capable procedure below to install it, or open `DiskOUT.xcodeproj` in Xcode → <kbd>⌘</kbd><kbd>R</kbd>.

**Safe install (rollback-capable)**

Recommended when a new build hasn't been fully verified. Backs up the existing `.app` before replacement.

```bash
set -euo pipefail

# 1. Build at an explicit temporary path and verify the bundle ID
cd ~/Projects/diskOUT
INSTALL_WORK_DIR="/private/tmp/diskout-install.$(uuidgen)"
SOURCE_APP="$INSTALL_WORK_DIR/DerivedData/Build/Products/Release/DiskOUT.app"
TARGET_APP="$HOME/Applications/DiskOUT.app"
BACKUP_APP="$HOME/Applications/DiskOUT.app.backup.$(uuidgen)"
xcodebuild -project DiskOUT.xcodeproj -scheme DiskOUT -configuration Release \
  -derivedDataPath "$INSTALL_WORK_DIR/DerivedData" build
[ "$(plutil -extract CFBundleIdentifier raw -o - "$SOURCE_APP/Contents/Info.plist")" = \
  "com.yongza.ejectdrives" ]

# 2. Stop only the exact process and preserve the old app at a unique path
mkdir -p "$HOME/Applications"
pkill -x DiskOUT 2>/dev/null || true
if [ -e "$TARGET_APP" ]; then
  mv "$TARGET_APP" "$BACKUP_APP"
  printf 'Rollback backup: %s\n' "$BACKUP_APP"
else
  BACKUP_APP=""
  printf 'Rollback backup: none (no previous install)\n'
fi

# 3. Install only the verified product and launch it
ditto "$SOURCE_APP" "$TARGET_APP"
xattr -cr "$TARGET_APP"
open "$TARGET_APP"

# 4. Verify
log show --predicate 'subsystem == "com.yongza.ejectdrives"' --info --last 1m
```

If there is a problem, put the exact printed backup path in `BACKUP_APP`. Preserve the failed app at a unique path instead of deleting it, then restore:

```bash
set -euo pipefail
TARGET_APP="$HOME/Applications/DiskOUT.app"
BACKUP_APP="<absolute Rollback backup path printed above>"
FAILED_APP="$HOME/Applications/DiskOUT.app.failed.$(uuidgen)"
[ -d "$BACKUP_APP" ]
pkill -x DiskOUT 2>/dev/null || true
mv "$TARGET_APP" "$FAILED_APP"
mv "$BACKUP_APP" "$TARGET_APP"
open "$TARGET_APP"
printf 'Failed build preserved at: %s\n' "$FAILED_APP"
```

After verification, move unneeded backup or failed apps to the Trash in Finder.

### Where to change options

Most things are in the menu's **Settings…**. Code-only items:

| To change | Location |
|---|---|
| Add a hotkey preset | `SettingsHotkeyPreset` in `AppDelegate.swift` |
| Auto-eject default | `SleepEject.enabled` default value |
| Remount backoff intervals | `delays: [0, 1, 3, 7]` in the `tryRemount(target:delays:operationID:shouldContinue:)` call |
| Menu text | The strings inside `populateMenu(_:snapshot:isRefreshing:)` |

Key codes use Carbon `Events.h` `kVK_ANSI_*` constants.

### Diagnostic note — `NSStatusBarWindow` height = 0

Early in development, the status item wouldn't appear in the menu bar. Code was 100% correct (NSLog firing, statusItem / button / image all created normally), but nothing was visible. Diagnosis:

```
DIAG: NSApp.windows.count=1
DIAG window: class=NSStatusBarWindow frame=(0.0, 0.0, 32.0, 0.0) visible=true level=25
                                                            ^^^ height=0
```

`NSStatusBarWindow` was created inside the process but never registered with `WindowServer`, or stuck at height=0. Likely a new macOS 26 policy or subtle status-item-system change.

**Workaround** (in `AppDelegate.swift`'s `setupStatusItem`):

```swift
if let win = button.window {
    let thickness = NSStatusBar.system.thickness
    win.setFrame(NSRect(x: 0, y: 0, width: 32, height: thickness),
                 display: true, animate: false)
    win.orderFrontRegardless()
}
```

Without these two lines, the menu bar item doesn't show.

### Diagnostic note — external drive filter

Original filter:

```swift
guard !isInternal, isBrowsable, (isEjectable || isRemovable) else { continue }
```

On macOS 26, some Thunderbolt external SSDs / certain USB drives report `isEjectable=false, isRemovable=false`. Updated:

```swift
guard !isInternal, isBrowsable, isLocal else { continue }
```

`isLocal` guard excludes network mounts only. All external disks pass.

### Other small bits

- **Notch models**: status items can land on the menu bar's left side (next to app menu) — when the right side fills up, items spill over the notch to the left.
- **`com.apple.provenance` xattr**: macOS fileprovider services (iCloud Drive / OneDrive etc.) auto-attach this to files in `~/Documents/`. codesign rejects with "resource fork, Finder information, or similar detritus not allowed". `xattr -cr` clears it but it comes back. **Build in `/tmp/` or another fileprovider-free location for safety.**
- **CGWindowList limitation**: `kCGWindowOwnerName == "DiskOUT"` may return 0 windows even when the menu bar item is visible. `ControlCenter` can draw the status item's view inside its own window, hiding it from external queries.
- **`ProcessRunner` stdout/stderr drain**: `Process` stdout/stderr drained asynchronously via `readabilityHandler`, with leftover data collected after termination. `lsof` 3s timeout, `pmset sleepnow` 5s timeout.

</details>

---

<div align="center">

**DiskOUT** · © 2026 LIMOD · All rights reserved

[Releases](https://github.com/yooongZa/DiskOUT/releases) ·
[Changelog](https://github.com/yooongZa/DiskOUT/releases) ·
[Issues](https://github.com/yooongZa/DiskOUT/issues) ·
[Terms](TERMS.md) · [Refund Policy](REFUND_POLICY.md) · [Privacy](PRIVACY.md)

</div>
