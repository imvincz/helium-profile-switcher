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
- **Nothing gets lost.** Quitting the switcher brings every tucked-away window back.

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

### macOS

Coming soon.

## Use

While a Helium window is focused:

| Keys (Windows)          | Action                        |
| ----------------------- | ----------------------------- |
| `Ctrl+Alt+→` / `Ctrl+Alt+←` | Next / previous profile   |
| `Ctrl+Alt+1` … `Ctrl+Alt+9` | Jump to profile 1–9       |

- Profiles are in the same order as in Helium's profile menu.
- If a profile has no window yet, the switcher opens one in place.
- The tray icon lists your profiles, and has "Start with Windows", the settings file and Quit.

**Trackpad swipe (Windows):** go to Settings → Bluetooth & devices → Touchpad → Advanced gestures,
and set a three- or four-finger swipe left/right to *Custom shortcut* `Ctrl+Alt+←` / `Ctrl+Alt+→`.

## Settings

`%LOCALAPPDATA%\HeliumProfileSwitcher\settings.ini`. Open it from the tray menu; after editing, use *Reload settings*.

| Setting | Default | Meaning |
| --- | --- | --- |
| `NextProfile` / `PreviousProfile` | `Ctrl+Alt+Right` / `Ctrl+Alt+Left` | Hotkeys. Modifiers: Ctrl, Alt, Shift, Win. `Alt` is the left Alt key, so AltGr characters keep working. |
| `JumpToProfile` | `Ctrl+Alt` | Modifiers for jumping to profile 1–9. Empty turns it off. |
| `ShowName` | `true` | Briefly show the profile's name when switching. |
| `CloseHiddenWithLast` | `false` | When you close the last visible Helium window: `false` brings the most recent tucked-away profile back in the same spot; `true` closes the tucked-away windows too, so Helium quits. Their tabs are lost unless the profile uses "Continue where you left off". |
| `HeliumExe` | *(empty)* | Path to Helium's `chrome.exe`, if it's not in the default location. |

## How it works

Chromium tags every browser window with a relaunch command that contains `--profile-directory=…`.
On Windows, the switcher reads that from the window's shell properties to know which profile owns
which window. It then:
- copies the current window's placement (maximized or not, same monitor, snapped size) to the target window;
- brings the target window forward;
- hides the old one, which also removes it from the taskbar.

The windows it hid are remembered in `hidden-windows.txt`, so a restarted switcher picks them back up.

## Limitations

- Each Helium profile has its own taskbar button, so the button changes when you switch.
- A window that Helium opens by itself shows up at its own position for a split second before it moves into place.
- If the switcher is killed forcefully (e.g. from Task Manager), the hidden windows stay hidden until it runs again. It re-adopts them on start.

## Build from source

```powershell
git clone https://github.com/imvincz/helium-profile-switcher
cd helium-profile-switcher
powershell -ExecutionPolicy Bypass -File windows\install.ps1
```

`windows/HeliumProfileSwitcher.cs` is the whole app: a single file with no dependencies beyond .NET Framework 4.x.

## License

[MIT](LICENSE)
