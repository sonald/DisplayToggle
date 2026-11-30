# DisplayToggle

Status-bar app that turns the MacBook built-in display off and on **without closing the lid**.
Useful when docked to an external monitor and you want the laptop panel dark but the lid open
(keyboard, Touch ID, cooling).

## How it works

Uses the private CoreGraphics call `CGSConfigureDisplayEnabled` inside a
`CGBeginDisplayConfiguration` / `CGCompleteDisplayConfiguration(.forSession)` transaction.
This is the same "disconnect display" mechanism used by Lunar and BetterDisplay. It is private
API: it can stop working after a macOS update.

## Build and run

```bash
make run
make test   # self-test of the switch planner and the Built-in Only / Restore button logic
```

Produces `DisplayToggle.app` (menu-bar only, no Dock icon). Drag it into
System Settings → General → Login Items to start it at login.

## Usage

Click the laptop icon in the menu bar. A popover draws every display at its real position and
relative size, as arranged in System Settings → Displays. Each tile has a switch inside it:
flip it to disconnect or reconnect that display. A display that is off stays in place as a
dimmed, dashed tile so you can bring it back. The main display shows a menu-bar strip on top.
The menu-bar icon shows `laptopcomputer` when the panel is on and `laptopcomputer.slash` when off.

**Built-in Only / Restore Layout.** The button in the popover header, or a right-click on the menu-bar
icon, turns on the built-in panel and turns off every external display in one step. It remembers which
displays were on, and the same button (now "Restore Layout") turns exactly those back on, including turning
the panel off again if it was off before. Each switch is a single display transaction, so it either happens
completely or not at all, and the screens reconfigure once. The button state comes from the real displays:
once sleep/wake or a tile switch brings an external back, it offers Built-in Only again. The remembered set
is kept in UserDefaults (`savedLayout`), so Restore still works after the app is relaunched.
Verified on macOS 27.2 with two externals (one portrait) and the panel off: Built-in Only and Restore both
land in one transaction, and macOS puts every display back at its old position and resolution by itself.

## Caveats

- Needs at least one other display connected. The app refuses to turn off the built-in panel if it
  is the only display, so you can't lock yourself out.
- If you unplug every external while the panel is off, the app turns the panel back on within about
  2 seconds, then turns it off again when an external returns. Switching the panel by hand in between
  cancels that. Quitting the app while undocked also cancels it, leaving the panel on. Detection
  ignores the invisible placeholder display macOS adds at that moment (vendor `unkn`, model `virt`),
  so an OS update that changes those values would break it. Verified on macOS 27.2 by unplugging.
  For 8 seconds after the app switches displays itself, this rescue waits: externals coming back retrain
  their links and the display list can be empty for a moment, which would otherwise flash the panel on.
- The change is per-session: log out, reboot, sleep/wake or close-and-reopen the lid brings the
  panel back on its own. The menu label follows the real state.
- Every display's last known name and position is cached in UserDefaults, since a disconnected
  display disappears from the display list. If the built-in panel was already off when the app
  first launched, a placeholder tile is drawn under the main display until the panel is seen once.
- Externals can be switched off too, through the same call. An external that you unplug (rather
  than switch off) drops from the layout.
- Requires macOS 13+ (where the disconnect call works on Apple Silicon). Off and on both
  verified on macOS 27.0.1 (Swift 6.4) with two external displays attached.
