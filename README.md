<p align="center"><img src="Icon/icon.png" width="160" alt="Widefield icon: three glowing panels"></p>
<h1 align="center">Widefield V1.0</h1>
<p align="center">One to three real Mac screens floating around you in XREAL glasses.<br>They stay where you put them when you turn your head.</p>

- **Real screens.** macOS treats them as monitors, so every app works and you drag windows onto them as usual.
- **Made for reading.** Turn a screen upright like a page, then press ⌃⌥F for a close, still view with every letter exactly as macOS drew it.
- **Little neck movement.** ⌃⌥1, 2 and 3 bring a screen to where you're already looking.
- **Move them with your eyes.** Look at a screen, press ⌃⌥G, look where you want it, press ⌃⌥G again.
- **A pointer that finds you.** Start moving the mouse and it comes to the screen you're looking at.
- **Your room behind them.** With the XREAL Eye, look around once and your room is painted behind the screens. It stays in memory and is never saved.
- **Your layout comes back.** Stop, quit or unplug, and macOS puts your own screens back as they were.

## What you need
- An Apple silicon Mac with macOS 27
- XREAL One series glasses. **Only tested on one pair of XREAL 1 Pro+ with the Eye.** Reports about other models are welcome.

## Install
1. Download `Widefield-1.0.zip` from the [V1.0 release](https://github.com/arjunpogaku/Widefield/releases/tag/v1.0), open it and move `Widefield.app` to Applications.
2. Open it. Apple hasn't checked this app, so macOS blocks it the first time. Go to System Settings, Privacy & Security, and choose **Open Anyway**.
3. Allow **Screen Recording** and **Local Network** when asked, then open it again.
4. On the glasses choose **Follow** and turn **Stabilizer** off. Plug them in.
5. Do the **mirror check** (Fit tab) once, because the sensor sits a little differently in each pair.

Or build it yourself with Xcode or its command line tools: `./build.sh`

All keys and tips are in the [user guide](User%20guide.md), which is also in the app under Help.

## Help make it better
Widefield is young: so far one person has worn it, with one pair of glasses. **Your feedback decides what comes next.** Please [open an issue](https://github.com/arjunpogaku/Widefield/issues) and tell us what works, what doesn't and what you miss. It helps to say:
- which glasses, Mac and macOS version you have
- what you did, and what happened
- what the log says around that time: `~/Library/Application Support/Widefield/log.txt`. It holds times, speed and connection notes, never what is on your screens.

## Coming in later updates
- **Hand tracking (under testing).** Pinch, grab and resize your screens with your hands, seen by the XREAL Eye and the Mac's camera together. It isn't in V1.0: it works, but it isn't accurate enough yet.

## Good to know
- The extra screens use an undocumented part of macOS (`CGVirtualDisplay`). A macOS update could break it, and it can't go in the Mac App Store.
- A VPN can take over the connection to the glasses, and head tracking then stays off. Turn the VPN off, replug the glasses, and turn it on again.
- Films with copy protection show black, because macOS doesn't let apps capture them.
- The app reads head movement from the glasses. The only orders it can send them are "camera on" and "camera off". It never changes their software.
- Nothing leaves your Mac. The log (`~/Library/Application Support/Widefield/log.txt`) holds speed and connection notes only.

## Tests
```
Widefield.app/Contents/MacOS/Widefield --test room <folder>
```
`room`, `draw` and `window` draw off screen and are safe at any time. `count`, `upright`, `text`, `scene`, `soak`, `power`, or no part at all, use a pretend pair of glasses and rearrange the Mac's screens for about a minute. They wait until the Mac has been left alone for 45 seconds, and stop if you come back. **Save your work first, and don't run them again and again:** a Mac hung once after many runs in a row.

What changed is in the [changelog](CHANGELOG.md), and thanks are in the [credits](CREDITS.md). Widefield is free software under the [GPL-3.0 licence](LICENSE).

Not made or supported by XREAL. XREAL is a trademark of its owner.
