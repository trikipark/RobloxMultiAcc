# Multi Roblox Manager

A small Windows GUI (PowerShell) for running more than one Roblox client at once, each in its own browser profile / Roblox account.

- Holds Roblox's singleton mutex so extra clients can start.
- Lists running clients (RAM, uptime, priority) and lets you close or tile them.
- Accounts = a browser profile signed in to Roblox + a game to join. **Launch** opens the game in that profile.
- **Launch all** checks the first window for 8 seconds on a normal cold start, then waits 2 seconds after identifying each client before launching the next. An installer or replacement first window keeps the longer startup checks. Account delays still apply.
- Auto-rejoin when a client closes or disconnects.
- Closes each account's browser window once its game has opened (switch next to the auto-rejoin setting), so your desktop stays tidy.
- If the game page opens but Roblox doesn't start, it refreshes the page (F5) after 12 s, up to twice.
- **Auto Boss Rush (1h)** checks each client separately and starts a ready rush with AutoHotkey v2.

It does not inject into or modify Roblox, and it does not touch Roblox's human-verification prompts.

## Requirements
- Windows 10 or 11 (PowerShell 5.1, built in)
- Chrome, Edge or Brave with a profile signed in to each Roblox account
- The Roblox player

## Start
1. Download this repo (Code -> Download ZIP) and extract it.
2. If the `.bat` does nothing, Windows blocked the downloaded files. In the folder, run:
   ```powershell
   Get-ChildItem -Recurse | Unblock-File
   ```
3. Double-click `Multi Roblox Manager.bat`.

## Use
Buttons show symbols; hover one to see its name.

1. **Add** an account: pick the browser, the profile signed in to that Roblox account, and the game (a place ID or a roblox.com game / private-server link).
2. Make sure **Multi-instance** (top left) shows a green dot and **Active**. If it shows **Off**, Roblox is already running - click it to close Roblox and turn it on.
3. **Launch** or **Launch all**.
4. The first time per browser profile, the browser asks "Open Roblox?" - click Open and tick "Always allow".

For a normal cold start, the first window must remain open for 8 seconds. An installer or replacement window extends the check to 20 seconds. Normal launches have a 2-second gap, extended to 10 seconds after an installer or replacement. Dismiss any installer error dialog so the queue can resume.

Select a screen and click **Tile windows** to arrange clients in launch order. With four windows, the bottom two overlap the upper pair so each game has more height. Click an upper window to see its covered controls. Click **Tile windows** again to bring the lower pair back in front. Other window counts use the regular grid.

To tile existing games on the primary screen without restarting the manager, double-click **Tile Now.bat**. It runs once and exits.

## Boss Rush

**Required before enabling Auto Boss Rush:** Start every account in **Infinite** mode, including accounts set to raid after Boss Rush. Close the menus and check that the gold **WAVE** heading and **Play** button are visible in each window. Any wave works, including Wave 1 after a loss.

Automatic checks require [AutoHotkey v2](https://www.autohotkey.com/) (64-bit) in its default location. Keep all the top-level scripts together. The manager itself runs without AutoHotkey.

**Upgrading from recorded hourly clicks?** The automatic mode now recognizes specific game menus and uses a separate timer for each account. It starts disabled when importing a legacy configuration. Existing recorded steps remain available for manual replay. The old hourly offset no longer applies.

1. If a game opens in another mode, choose **Play > Infinite > Play Infinite**. Select a monitor in the manager's tiling dropdown if needed.
2. Turn on the Boss Rush **Auto 1h** switch. The manager automatically tiles on the selected screen after four seconds with the same windows. It retiles when clients join, leave, reconnect or the selected screen changes. Boss Rush waits for the launch queue and initial resize to settle. The manager brings one client at a time to the foreground and uses your mouse. Leave the mouse alone while it clicks.
3. The worker looks for **Play**, **Start a Rush**, then the **Boss Rush** heading and orange **Start Rush** button. For an inactive window, the manager brings it forward and clicks the title bar if Windows confirms it is a draggable caption. The cursor glides onto the crossed swords, moves a few pixels within the icon, pauses, and clicks. Keep the mouse free during this sequence. Play and Start a Rush each get one retry if the same label remains visible. The final Start Rush gets one click per check. A gray **Resting** result skips that client and tries to close the menu.
4. Turn the switch off to stop automation. This keeps the deadlines. The manager must stay open for checks to run.

The log shows each next check in local time. A Start Rush click followed by the menu disappearing schedules another check in 60 minutes. Resting or an unconfirmed start retries after 5 minutes. An unknown screen or focus loss stops that attempt and retries in 2 minutes. The game returns to Infinite automatically. The macro recognizes the gold **WAVE** label independently of the number beside it.

### Optional raids after Boss Rush

Double-click each account and set **After Boss Rush** to Infinite (default), Arsenal Horror, Siege Golem or Twin Devils. Save each choice. Launch through the manager so each window is linked to its account. Leave **Auto Boss Rush (1h)** enabled.

After a Rush start or Resting result, the manager checks for waves after 30 seconds. It opens Play > Raids > View Bosses, selects the account's tab, advances right up to twice and requires Abyss and Auto Raid ON before clicking Play Solo. The game handles repeat runs. If the boss or difficulty cannot be verified, it retries without changing the Rush deadline. A raid already in progress is left running until the next Rush check. Changing the selection takes effect on the next raid entry.

When a Rush is due, the macro clicks Leave Raid and confirms in the same spot. It waits for waves before opening Play. This also applies to a manually entered raid while Auto Boss Rush is enabled. Disable automation to leave a manual raid undisturbed.

Named accounts retain their deadlines across rejoins and restarts. Windows without an account binding are tracked by process and start time and cannot be assigned a raid until bound. Different UI scales can prevent recognition. The worker skips unknown labels. To inspect a screenshot without clicking, run AutoHotkey64.exe with arguments `BossRush.ahk --inspect path-to-screenshot.png` from this folder.

The old recorder is available with automation off. **Record steps** captures clicks until F8 or Stop recording. **Replay steps** manually replays the saved coordinates on all clients without visual checks or cooldown tracking.

## Testing

Run these commands from the extracted repository in Windows PowerShell. Both tests run offline without reading your account settings, launching Roblox or moving the mouse.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-BossSchedule.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Raids.ps1
```

The scheduler test simulates four clients across three hourly cycles, including restarts and retries. The raid test requires AutoHotkey v2 and builds synthetic frames from the bundled label samples. It checks all three tabs, Normal through Nightmare to Abyss, the Auto Raid guard and the two Leave Raid clicks. It cannot check actual game rendering or timing.

For a live check, start with one account in Infinite, set its raid and enable automatic checks. Watch the log for a Rush start or Resting, then verify the selected boss and Abyss in the game. At the next scheduled check, confirm the client leaves the raid and returns to waves before opening Boss Rush. Uncheck **Auto Boss Rush** to stop.

## Settings file
`config.json` is created next to the script after you add an account (it is git-ignored). Optional keys:
- `RefreshSec` (default 12) and `RefreshTries` (default 2): the page-refresh fix. `RefreshTries: 0` turns it off.
- `CloseBrowser` (default `true`): close the account's browser window after its game opens. Same as the switch.
- `BossRush` (default `false`) enables automatic checks. `BossNext` holds UTC deadlines in ticks by account and by process ID plus start time. This preserves cooldowns across rejoins and manager restarts while the same client stays open. `BossSteps` holds manual recordings.

## Notes
- Antivirus / SmartScreen may warn about an unsigned script; that is expected.
- Closing the manager turns the multi-instance lock off (running clients keep running).
- Use at your own risk; check Roblox's Terms of Use for your situation.
