# Evnia KVM (macOS)

A tiny macOS **menu-bar app** that switches the Philips **Evnia 49M2C8900L**
monitor between its inputs over **DDC/CI** — replicating the KVM switching you
currently do with the handheld remote / the Windows-only *Precision Center*
software.

## The setup it's built for

| Device         | Monitor input   | Code |
|----------------|-----------------|------|
| Home MacBook   | DisplayPort     | 15   |
| Work MacBook   | USB-C           | 21   |
| Xbox Series X  | HDMI 1          | 17   |

> These codes were confirmed by probing your actual monitor. Note USB-C is
> **21** on the 49M2C8900L, not the generic `27` that most guides assume.

This Mac (the one the app was built on) is the **Home MacBook** (DisplayPort).
Because **both** computers are Macs, you can run this app on **each** of them
and switch in either direction — no remote needed. The Xbox can't run software,
but either Mac can switch the monitor *to* it; to come back from the Xbox, use
the remote or one of the Macs (see the DDC note at the bottom).

## How it works

The monitor's KVM (Precision Center manual → *System Settings → USB Settings →
KVM Switching*) defaults to **Auto**: the USB peripherals (keyboard / mouse /
webcam) follow whichever **video input** is active. So all we do from a Mac is
change the active input — the USB devices come along for the ride.

On Apple Silicon, DDC/CI rides over the video link via a private I2C API.
Rather than re-implement that, the app shells out to
[`m1ddc`](https://github.com/waydabber/m1ddc), which handles the Apple-Silicon
I2C and display matching.

```
Menu click ─▶ m1ddc set input <code> ─▶ DDC/CI VCP 0x60 ─▶ monitor switches input
                                                             (+ KVM Auto moves USB)
```

### Verified on this machine
- Mac: **M1 Pro**, monitor reports as **49M2C8900L**
- DDC read + write both confirmed working; this Mac is on input **15**
- Live-tested switching to USB-C (21) and HDMI 1 (17) and back
- Confirmed DDC keeps working on an **undisplayed** input → a Mac can pull the
  screen back to itself any time. **Full bidirectional control, no remote.**

## Requirements

- Apple Silicon Mac (M1/M2/M3/…)
- `m1ddc`:  `brew install m1ddc`
- Monitor connected over a DDC-capable link (DisplayPort / HDMI / USB-C)
- Monitor's **KVM Switching set to "Auto"** (default) so USB follows the input

## Build & run

```bash
./build.sh
open "Evnia KVM.app"
```

Menu-bar only (no Dock icon). Click the keyboard icon:

- One row per input, each labelled with the name you gave it (**Switch to …**),
  showing the connector in brackets. The current source reads **“Showing — …”**
  with a checkmark; the input this Mac is on is marked "this Mac".
- **Preferences…** (⌘,) — rename inputs and set roles (see below).

To get bidirectional Mac↔Mac switching, build and run it on the **Work
MacBook** too, then in its Preferences set **This Mac is on → USB-C**.

## Configuring the inputs (Preferences)

Open **Preferences…** from the menu (⌘,). No rebuild needed:

- **Name each input** — type a friendly name for DisplayPort / USB-C / HDMI 1 /
  HDMI 2 (leave blank to fall back to the default). These names appear
  throughout the menu.
- **This Mac is on** — which input this machine is plugged into (marks its row
  "this Mac"). Set this to **USB-C** on the Work MacBook.
- **F13 swaps to** — which input the hotkey jumps to. On the Home Mac that's the
  Work Mac; on the Work Mac, set it back to the Home Mac.

### Advanced: editing via `defaults`

The same settings are plain UserDefaults if you prefer the command line
(restart the app after). Names are keyed by input code — `label_15`,
`label_21`, `label_17`, `label_18`:

```bash
defaults write com.marcjolly.evniakvm label_17 -string "Living Room PC"
```

Roles are separate keys — `selfInput` (this Mac's input) and `toggleTarget`
(F13 destination), each an input code:

```bash
defaults write com.marcjolly.evniakvm selfInput    -int 21   # e.g. the Work Mac
defaults write com.marcjolly.evniakvm toggleTarget -int 15   # F13 -> Home Mac
```

Input codes (VCP 0x60) on this monitor: DisplayPort = 15, USB-C = 21,
HDMI 1 = 17, HDMI 2 = 18.

## Keyboard shortcut (one-press switching)

The app registers one global hotkey (via Carbon `RegisterEventHotKey` — **no
Accessibility permission needed**):

| Hotkey | Action |
|--------|--------|
| **F13** | Toggle to the *other* Mac (Home ⇄ Work) |

Because the keyboard follows the KVM, the **same F13 toggles both ways**: press
it on the Home Mac → go to Work; press it again (now on the Work Mac) → come
back. Run the app on both Macs and one key bounces you between them. (The Xbox
isn't on a hotkey — switch to it from the app menu when needed.)

### Mapping a key on the Keychron B2 Pro
1. Open the **Keychron Launcher** (web app at <https://launcher.keychron.com>)
   with the keyboard connected by cable.
2. Pick a key to repurpose (a spare F-key, or e.g. Right-Ctrl).
3. Assign it the keycode **F13**.
4. Save to the keyboard. Press it — the monitor switches.

(F13 is ideal: nothing else on macOS uses it, so there's zero conflict.)

### Customising the hotkeys
Don't want F13/F14? Override via UserDefaults (key codes are macOS virtual
keycodes; modifiers are the Carbon mask sum: ⌘256 ⇧512 ⌥2048 ⌃4096), then
restart the app:

```bash
# Example: make the toggle ⌃⌥⌘\ (backslash = keycode 42)
defaults write com.marcjolly.evniakvm toggleKeyCode  -int 42
defaults write com.marcjolly.evniakvm toggleModifiers -int 6400   # 256+2048+4096
```

## Start at login

System Settings → General → **Login Items** → **＋** → select `Evnia KVM.app`.

## Command-line equivalent

```bash
m1ddc set input 21   # switch to the Work MacBook (USB-C)
m1ddc set input 17   # switch to the Xbox Series X (HDMI 1)
m1ddc set input 15   # back to the Home MacBook (DisplayPort)
m1ddc get input      # what's showing now
```

## Can a Mac grab the screen *back*?  — Yes (tested)

When a Mac switches the monitor away from itself, its input is no longer
displayed. The worry was that the GPU might drop the DDC link on an undisplayed
input. **Tested on this setup: it doesn't.** From the Home MacBook we switched
to the Xbox (17) and to the Work MacBook (21), and each time the Home MacBook
read DDC and switched the monitor back to itself with no remote.

So either Mac can switch to/from anything at will — including grabbing the
screen back from the Xbox. Full bidirectional control.

## Notes / limitations

- Manufacturer-specific KVM features (forcing USB upstream independently of the
  displayed video) would need a Philips-specific VCP code that `m1ddc` can't
  send. Input-source switching with KVM=Auto covers the everyday "send
  everything to the other machine" use case.
