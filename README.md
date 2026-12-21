# Helium Profile Switcher

Arc/Dia-style profile switching for the [Helium](https://github.com/imputnet/helium) browser.

Helium, like every Chromium browser, opens **a separate window for each profile**. This small helper
keeps **one window on screen**: when you switch profiles, that profile's window takes the exact
position and size of the current one, and the current one is tucked away. It feels like switching
spaces in Arc instead of juggling windows.

- **Never touches Helium.** It doesn't modify Helium's files or settings, and doesn't inject anything.
  It only finds which profile each window belongs to and moves/hides windows. Helium updates can't
  break it.
- **Hotkeys only while Helium is focused.** In every other app, the same keys work as usual.
- **Helium's own profile menu works too.** If Helium opens another profile's window, it's folded into
  the same spot.
- **Nothing gets lost.** Quitting the switcher brings every tucked-away window back, and closing your
  last visible window brings back the most recent tucked-away profile instead of leaving it hidden.

> Unofficial. Not affiliated with imput or the Helium project.

## Install

### Windows 10 / 11

In PowerShell:

```powershell
irm https://raw.githubusercontent.com/imvincz/helium-profile-switcher/main/windows/install.ps1 | iex
```

The installer:
- builds the app from source with the C# compiler built into Windows (no downloads of binaries, no admin rights);
- installs it to `%LOCALAPPDATA%\HeliumProfileSwitcher`;
- starts it, and makes it start with Windows.

Run the same command again to update.

Uninstall:

```powershell
irm https://raw.githubusercontent.com/imvincz/helium-profile-switcher/main/windows/uninstall.ps1 | iex
```

### macOS 13 or newer

In Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/imvincz/helium-profile-switcher/main/macos/install.sh | bash
```

The installer:
- builds the app from source with `swiftc` (if the Xcode Command Line Tools are missing, it tells you
  to run `xcode-select --install`; no binaries are downloaded, no admin rights);
- installs it to `~/Applications/HeliumProfileSwitcher.app`;
- starts it, and makes it start at login (a LaunchAgent, which also restarts it if it ever crashes).

Then allow it to move windows: **System Settings → Privacy & Security → Accessibility**, turn on
**Helium Profile Switcher**. macOS shows a prompt for this on first start; the switcher starts working as
soon as the switch is on.

The app is signed with your "Apple Development" certificate if your keychain has one (any free Apple ID
gets one in Xcode), otherwise ad-hoc. **With ad-hoc signing, macOS asks for the Accessibility permission
again after each update**, because the permission is tied to the app's signature.

Run the same command again to update.

Uninstall (also removes the Accessibility entry):

```bash
curl -fsSL https://raw.githubusercontent.com/imvincz/helium-profile-switcher/main/macos/uninstall.sh | bash
```

## Use

While a Helium window is focused:

| Windows | macOS | Action |
| --- | --- | --- |
| `Ctrl+Alt+→` / `Ctrl+Alt+←` | `⌃⌥→` / `⌃⌥←` (Control+Option) | Next / previous profile |
| `Ctrl+Alt+1` … `Ctrl+Alt+9` | `⌃⌥1` … `⌃⌥9` | Jump to profile 1–9 |

- Profiles are in the same order as in Helium's profile menu.
- If a profile has no window yet, the switcher opens one in place.
- The tray icon (Windows) or menu bar icon (macOS) lists your profiles, and has the start-at-login
  switch, the settings file and Quit.

**Trackpad swipe (Windows):** go to Settings → Bluetooth & devices → Touchpad → Advanced gestures,
and set a three- or four-finger swipe left/right to *Custom shortcut* `Ctrl+Alt+←` / `Ctrl+Alt+→`.

**Trackpad swipe (macOS):** macOS can't map gestures to shortcuts by itself. With
[BetterTouchTool](https://folivora.ai), add a three-finger swipe left/right for Helium that sends
`⌃⌥←` / `⌃⌥→`, or runs `~/Applications/HeliumProfileSwitcher.app/Contents/MacOS/HeliumProfileSwitcher --send next`
(also `previous`, `jump 2`). Two-finger swipes are left to Helium, which uses them for back/forward.

## Settings

### Windows

`%LOCALAPPDATA%\HeliumProfileSwitcher\settings.ini`. Open it from the tray menu; after editing, use *Reload settings*.

| Setting | Default | Meaning |
| --- | --- | --- |
| `NextProfile` / `PreviousProfile` | `Ctrl+Alt+Right` / `Ctrl+Alt+Left` | Hotkeys. Modifiers: Ctrl, Alt, Shift, Win. `Alt` is the left Alt key, so AltGr characters keep working. |
| `JumpToProfile` | `Ctrl+Alt` | Modifiers for jumping to profile 1–9. Empty turns it off. |
| `ShowName` | `true` | Briefly show the profile's name when switching. |
| `CloseHiddenWithLast` | `false` | When you close the last visible Helium window: `false` brings the most recent tucked-away profile back in the same spot; `true` closes the tucked-away windows too, so Helium quits. Their tabs are lost unless the profile uses "Continue where you left off". |
| `HeliumExe` | *(empty)* | Path to Helium's `chrome.exe`, if it's not in the default location. |

### macOS

`~/Library/Application Support/HeliumProfileSwitcher/config.json`. Open it from the menu bar icon
(*Edit Config…*); changes apply as soon as the file is saved.

| Setting | Default | Meaning |
| --- | --- | --- |
| `nextProfile` / `previousProfile` | `ctrl+option+right` / `ctrl+option+left` | Hotkeys. Modifiers: `ctrl`, `option`, `cmd`, `shift`. Keys: `left`, `right`, `up`, `down`, `a`–`z`, `0`–`9`, `f1`–`f12`, `space`, `tab` and punctuation. `""` turns a hotkey off. |
| `jumpToProfileModifiers` | `ctrl+option` | Modifiers for jumping to profile 1–9. `""` turns it off. |
| `showName` | `true` | Briefly show the profile's name when switching. |
| `pillSeconds` | `0.9` | How long the name stays on screen. |
| `foldNewWindows` | `true` | Move a window that Helium opens for another profile into the current spot. |
| `closeHiddenWithLast` | `false` | Same as `CloseHiddenWithLast` on Windows. On macOS, Helium quits when its last window closes. |

## How it works

Chromium tags every browser window with a relaunch command that contains `--profile-directory=…`.
On Windows, the switcher reads that from the window's shell properties to know which profile owns
which window. It then:
- copies the current window's placement (maximized or not, same monitor, snapped size) to the target window;
- brings the target window forward;
- hides the old one, which also removes it from the taskbar.

The windows it hid are remembered in `hidden-windows.txt`, so a restarted switcher picks them back up.

On macOS there is no such tag, and macOS has no way to hide a single window of an app (minimizing
animates into the Dock). Instead:
- Helium titles each window `… - Helium - <profile name>` when you have more than one profile; the switcher
  maps that name to the profile folder using Helium's `Local State` file;
- the target window gets the current window's exact frame (also when maximized/zoomed; a full-screen
  window hands its full screen over to the target);
- the old window is moved into a corner of the screen, with only a sliver left inside (the approach of the
  AeroSpace window manager), and its real position is remembered in `state.json`. Quitting, or stopping
  the switcher with a signal, puts those windows back; after a forced kill, launchd restarts the switcher
  and it picks them back up.

## Limitations

- Each Helium profile has its own taskbar button, so the button changes when you switch.
- A window that Helium opens by itself shows up at its own position for a split second before it moves into place.
- If the switcher is killed forcefully (e.g. from Task Manager), the hidden windows stay hidden until it runs again. It re-adopts them on start.
- macOS: a tucked-away window leaves a thin sliver in the bottom corner of the screen, and still shows up in
  Mission Control and `⌘` + `` ` ``. Picking it there switches to its profile.
- macOS: windows on another desktop (Space) are only handled once you go to that desktop.
- macOS: switching from a full-screen window takes a moment, because macOS animates leaving and
  entering full screen.
- macOS: two profiles with the same name can't be told apart; give them different names.
- macOS: `⌃⌥` is VoiceOver's modifier. If you use VoiceOver, change the hotkeys.
- Incognito windows are left alone.

## Build from source

Windows:

```powershell
git clone https://github.com/imvincz/helium-profile-switcher
cd helium-profile-switcher
powershell -ExecutionPolicy Bypass -File windows\install.ps1
```

`windows/HeliumProfileSwitcher.cs` is the whole app: a single file with no dependencies beyond .NET Framework 4.x.

macOS:

```bash
git clone https://github.com/imvincz/helium-profile-switcher
cd helium-profile-switcher
bash macos/install.sh
```

`macos/src/` is the whole app: a few Swift files using only AppKit and the Accessibility API.
`macos/uninstall.sh` removes it again.

## License

[MIT](LICENSE)
