# Multi Roblox Manager

A small Windows GUI (PowerShell) for running more than one Roblox client at once, each in its own browser profile / Roblox account.

- Holds Roblox's singleton mutex so extra clients can start.
- Lists running clients (RAM, uptime, priority) and lets you close or tile them.
- Accounts = a browser profile signed in to Roblox + a game to join. **Launch** opens the game in that profile.
- Auto-rejoin when a client closes or disconnects.
- Closes each account's browser window once its game has opened (checkbox next to the auto-rejoin row), so your desktop stays tidy.
- If the game page opens but Roblox doesn't start, it refreshes the page (F5) after 12 s, up to twice.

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
1. **Add** an account: pick the browser, the profile signed in to that Roblox account, and the game (a place ID or a roblox.com game / private-server link).
2. Make sure **Multi-instance** (top left) is ON (green). If it's red, Roblox is already running - click it to close Roblox and turn it on.
3. **Launch** or **Launch all**.
4. The first time per browser profile, the browser asks "Open Roblox?" - click Open and tick "Always allow".

## Settings file
`config.json` is created next to the script after you add an account (it is git-ignored). Optional keys:
- `RefreshSec` (default 12) and `RefreshTries` (default 2): the page-refresh fix. `RefreshTries: 0` turns it off.
- `CloseBrowser` (default `true`): close the account's browser window after its game opens. Same as the checkbox.

## Notes
- Antivirus / SmartScreen may warn about an unsigned script; that is expected.
- Closing the manager turns the multi-instance lock off (running clients keep running).
- Use at your own risk; check Roblox's Terms of Use for your situation.
