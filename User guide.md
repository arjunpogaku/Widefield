# Widefield V1.0 guide

One to three real Mac screens, floating around you. Drag any window onto them.

## Start
1. Open **Widefield** from Applications. The first time, allow **Screen Recording** and **Local Network**, then open it again.
2. Quit any other app that uses the glasses, such as XREAL's own. Set the glasses to **Follow**, with **Stabilizer** off.
3. Plug in the glasses. Your screens appear by themselves.
4. Look at where you want the main screen and hold still for a second. **⌃⌥R** moves it again.
5. **Once:** do the **mirror check** in the Fit tab.

The main screen has the menu bar and Dock. The laptop's own screen still works, unless you turn it dark in the Screens tab. Stop, unplug or quit, and your screens go back to how they were.

## Keys
They work in any app.

| Keys | What they do |
|---|---|
| ⌃⌥R | Put the main screen where you're looking |
| ⌃⌥1, ⌃⌥2, ⌃⌥3 | Bring that screen to you, counted from the left |
| ⌃⌥← and ⌃⌥→ | Bring the next screen to you |
| ⌃⌥F | Read: a close, still view of the screen you look at. Again: the whole screen. Again: back |
| ⌃⌥O | Turn the screen you're looking at upright, like a page, or back |
| ⌃⌥D | Swap light and dark on this screen |
| ⌃⌥G | Pick up the screen you're looking at. Look where you want it and press again |
| ⌃⌥= and ⌃⌥− | Bigger, smaller. While you hold a screen, only that one |
| ⌃⌥P | Bring the pointer to you |
| ⌃⌥B | Your room behind the screens, on or off |
| ⌃⌥W | Start or stop |

## Reading a paper
1. Look at the screen with the paper and press **⌃⌥O**. It stands upright, like a page.
2. Press **⌃⌥F** for the close view. The full width of the page fits, and every letter is exactly as macOS drew it.
3. Scroll as usual, or move the pointer up or down to see the rest of the page.
4. **⌃⌥F** twice more takes you back.

The glasses have far fewer dots than your laptop, so small floating screens can't show small letters clearly, whatever the settings. Use them to see everything at once, and the close view to read.

- **Reading size** is sharpest at 2×. For bigger letters, choose a larger **Text** size in the Screens tab and stay at 2×.
- **⌃⌥D** makes white pages dark, so thin letters aren't washed out.
- **Sharpening** works best around 35%. More draws halos around letters.
- **Hold the picture still** (Reading tab) stops letters shimmering from tiny head movements.
- Keep **Size** at 48° or less to see a whole screen at once. Leave **Viewing angle** at 57°. Raising it makes everything smaller, and screens no longer stay put when you turn.

If text is still soft in the close view, open the **Clarity check** in the Reading tab. If the middle box looks brighter than the band around it, or you see waves, the glasses are resizing the picture: in their own menu, under Spatial Screen, turn Stabilizer off, use Follow rather than Anchor, and set Screen Size to its largest.

## Your room
In the Room tab choose **My room**. Set the lenses to their darkest, then look slowly left, right, up and down. The very first time takes longer, because the app learns how the Eye sits in your glasses. When the room is ready, the camera switches off.

**My room, live** keeps the camera on, so you see things move. It uses more battery.

The room is kept in memory only, until you unplug the glasses. It is never saved or sent anywhere. The camera waits 20 seconds between uses, because switching it quickly seems to upset the glasses.

## Battery
- When your head is still and nothing changes, the app stops redrawing.
- **Turn the laptop's own screen dark** (Screens tab) saves more. Brightness comes back when you stop. While it's dark, the pointer can't go there.
- **Low Power Mode** makes films and scrolling less smooth, about 30 updates a second.

## If something looks off
- **Screens slide or tilt when you turn:** do the mirror check, then use the Fit tab.
- **Screens slowly wander to one side:** press ⌃⌥R.
- **The view jumps to whichever screen the pointer is on:** head tracking isn't connected. Check Local Network, or replug the glasses.
- **Head tracking stays off while a VPN is on:** turn the VPN off, replug the glasses, then turn it on again.
- **You see the room twice:** make the lenses darker, or turn the room off with ⌃⌥B.
- **Netflix and similar show black:** they block screen capture.

The app keeps a small log of speed and connection only, at `~/Library/Application Support/Widefield/log.txt`. It never records what is on your screens.

Still stuck, or have an idea? Tell us at **github.com/arjunpogaku/Widefield**, under Issues.
