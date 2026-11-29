# Tuck

A tiny macOS menu bar icon hider. One Swift file, no dependencies.

```
[ icons you hide ]  |  [ icons you keep ]  <
                 divider                 arrow
```

Tuck adds two items to your menu bar: a thin **divider** and an **arrow**.
Anything you ⌘-drag to the left of the divider gets tucked away when you click
the arrow, and comes back when you click it again.

## How it works

Clicking the arrow stretches the divider to 10,000 points wide. That pushes
everything to its left off the edge of the screen. Clicking again shrinks it
back. It's the same trick other menu bar hiders use, built on plain AppKit
status items.

## Features

- **Click to hide or show.** Left-click the arrow to toggle. Right-click it for
  options.
- **Hides itself again.** When your icons are showing, Tuck hides them again
  after 10 seconds. It waits while your pointer is on the menu bar or a menu is
  open. You can switch this off in the right-click menu.
- **Doesn't swallow new icons.** macOS puts a newly added icon at the far left,
  behind the divider. Tuck notices when more icons end up behind the divider
  than you put there:
  - **With Accessibility permission**, Tuck ⌘-drags the newcomer back to the
    visible side by itself. If an app like Outlook removed its icon and added
    it again, Tuck puts it back in the same spot.
  - **Without it**, Tuck shows everything and waits for you to click the arrow,
    so nothing disappears without you choosing it.
- **Safe to use.** If the divider ends up on the wrong side of the arrow,
  hiding would push the arrow off screen too. Tuck refuses and explains how to
  fix it.
- **Works with several displays**, including a notched laptop screen next to a
  wider monitor.
- **Open at Login**, from the right-click menu.
- **No Screen Recording permission.** Tuck looks at icon positions only, never
  their contents.

## Requirements

- macOS 13 or later on Apple Silicon
- Xcode Command Line Tools (`xcode-select --install`) for `swiftc` and
  `codesign`
- OpenSSL (`brew install openssl`), used once to create the signing
  certificate

## Build and install

```bash
./build.sh            # builds build/Tuck.app
./build.sh --install  # also copies it to /Applications and quits the old copy
open /Applications/Tuck.app
```

The first build creates a self-signed certificate called **Tuck Local
Signing** in your login keychain, then signs every build with it. This matters
for Accessibility. macOS ties that permission to the app's signature, and an
ad-hoc signature changes with every build. With the fixed certificate, you
grant Accessibility once and it survives rebuilds.

## First run

1. Find the thin divider line just left of the arrow.
2. Hold ⌘ and drag the icons you want hidden to the **left** of the divider.
3. Click the arrow to hide them. Click it again to show them.

To let Tuck move new icons by itself, turn it on in **System Settings →
Privacy & Security → Accessibility**. Tuck asks once. Without it, Tuck still
works, but you move new icons yourself.

## Troubleshooting

Tuck writes a line to `~/Library/Logs/Tuck.log` each time it reacts to a new
icon:

```bash
tail -f ~/Library/Logs/Tuck.log
```

- **"no Accessibility permission to move it"**: switch Tuck on in the
  Accessibility settings. If it's already listed, remove it and add
  `/Applications/Tuck.app` again.
- **"dropped right of the arrow"**: Tuck didn't see where the icon came from,
  so it put it next to the arrow. ⌘-drag it to where you want it; Tuck
  remembers the spot next time.
- **The arrow is gone**: quit Tuck from Activity Monitor and reopen it. It
  starts with everything showing, so you can ⌘-drag the divider back to the
  left of the arrow.

## Project layout

```
Sources/main.swift         starts the app
Sources/AppDelegate.swift  everything else
Info.plist                 menu bar only app (no Dock icon)
build.sh                   build, sign, install
```
