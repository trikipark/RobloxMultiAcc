# Multi Roblox Manager

A small Windows GUI (PowerShell) for running more than one Roblox client at once, each in its own browser profile / Roblox account.

- Holds Roblox's singleton mutex so extra clients can start.
- Lists running clients (RAM, uptime, priority) and lets you close or tile them.
- Accounts = a browser profile signed in to Roblox + a game to join. **Launch** opens the game in that profile.
- **Launch all** checks the first window for 8 seconds on a normal cold start, then waits 2 seconds after identifying each client before launching the next. An installer or replacement first window keeps the longer startup checks. Account delays still apply.
- Auto-rejoin when a client closes, disconnects or freezes.
- **Pause** (the icon in the title bar) stops every macro at once, so you can use the mouse.
- **Editable timers**: set when each account's next Boss Rush or feed is due.
- Closes each account's browser window once its game has opened (switch next to the auto-rejoin setting), so your desktop stays tidy.
- If the game page opens but Roblox doesn't start, it refreshes the page (F5) after 12 s, up to twice.
- **Auto Boss Rush (1h)** checks each selected account separately and starts a ready rush with AutoHotkey v2.
- **Pixelmas** (limited event) has its own tab on the **Anime Pixel Legend** page and solos the Krampus raid on Blizzard for the accounts you choose.
- **Misc > Elemental Rush** watches accounts you start in Elemental Rush and clicks **Try Again** on Victory or Defeated popups until out of keys or a win limit is reached.
- **Raid Rewards** tab on the **Anime Pixel Legend** page tracks what your accounts won in raids right inside the manager (with `Last hour` / `Last 24h` / `Last 7d`, account filter, and **Kept** / **Kept log** views).
- **Raid rewards on Telegram**: optional. Links your PC to the Pixel Prices bot, which shows what your accounts won in raids.
- **Auto Feed** keeps each account on the food you choose, topping it up or replacing a different one.
- **Max FPS** gives each account its own frame rate cap.
- **Mute** starts the accounts you choose with Roblox's volume at 0.
- **One-click updates**: checks GitHub `main` for new versions and shows an **Install new update** button in the title bar when an update is ready (preserves `config.json`).

It does not inject into Roblox or change its program files (Max FPS and Mute each edit one value in Roblox's settings file), and it does not touch Roblox's human-verification prompts.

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
Buttons show symbols; hover one to see its name. You can also right-click rows in the **Accounts** or **Clients** list for quick actions.

1. **Add** an account: pick the browser, the profile signed in to that Roblox account, and the game (a place ID or a roblox.com game / private-server link). You can also toggle **Include in Auto Boss Rush (1h)** and choose an optional post-rush raid per account.
2. Make sure **Multi-instance** (top left) shows a green dot and **Active**. If it shows **Off**, Roblox is already running - click it to close Roblox and turn it on.
3. **Launch** or **Launch all** (the green `>>` icon).
4. The first time per browser profile, the browser asks "Open Roblox?" - click Open and tick "Always allow".

For a normal cold start, the first window must remain open for 8 seconds. An installer or replacement window extends the check to 20 seconds. Normal launches have a 2-second gap, extended to 10 seconds after an installer or replacement. Dismiss any installer error dialog so the queue can resume.

Select a screen and click **Tile windows** to arrange clients in launch order. With four windows, the bottom two overlap the upper pair so each game has more height. For 3 or 5–8 windows, tiles enforce a `944×620` minimum size and clamp inside the monitor work area so game menus stay readable and never go off-screen. Click an upper window to see its covered controls, or click **Tile windows** again to bring the lower pair back in front.

To tile existing games on the primary screen without restarting the manager, double-click **Tile Now.bat**. It runs once and exits.

## Pause macros

Click the pause icon in the title bar (**Pause all macros**), on any page, to stop Boss Rush, raids, Auto Feed, Pixelmas, Elemental Rush and Anti-AFK. A macro that is clicking stops right away. The icon turns into a play icon (**Unpause all macros**); click it to continue.

- Timers keep counting, so anything that came due starts soon after you resume.
- Launching, auto-rejoin and Multi-instance carry on. Automatic tiling waits until you resume.
- Anti-AFK is paused too, so a long pause can get idle accounts disconnected.
- The pause is remembered when you close the manager.

## Editing a timer

On the **Boss Rush** and **Auto Feed** tabs, click an account's pencil icon or double-click its row to set when it is due next. Type minutes (`45`), `2:30`, `2h 30m` or `0` for **Due now**, up to 24 hours, or use a preset. After that check the usual timer takes over again.

- A time you set while that account is being checked is kept.
- Postponing a Boss Rush does not start the account's raid early. Raids still wait for a Rush.
- Macros wait while an edit window is open, for two minutes at most.

## Frozen games

A game whose window stops answering Windows shows **Not responding** in red, and macros skip it. After about a minute the manager closes it and auto-rejoin brings it back. If it answers before that, nothing happens.

This needs a game launched from the manager, with **Rejoin after disconnect** and the account's own rejoin on. Otherwise the game stays open and only its status changes.

## Boss Rush

**Required before enabling Auto Boss Rush:** Start every account in **Infinite** mode, including accounts set to raid after Boss Rush. Close the menus and check that the gold **WAVE** heading and **Play** button are visible in each window. Any wave works, including Wave 1 after a loss.

Automatic checks require [AutoHotkey v2](https://www.autohotkey.com/) (64-bit) in its default location. Keep all the top-level scripts and the `fonts` folder together. The manager itself runs without AutoHotkey.

**Upgrading from older versions?** Automatic mode recognizes specific game menus and uses a separate timer for each selected account. Legacy configurations start with Auto Boss Rush off until you enable it.

1. If a game opens in another mode, choose **Play > Infinite > Play Infinite**. Select a monitor in the manager's tiling dropdown if needed.
2. In each account's Edit dialog, enable **Include in Auto Boss Rush (1h)** for the accounts you want automated (unchecked accounts are skipped).
3. Turn on the Boss Rush **Auto 1h** switch. The manager automatically tiles on the selected screen after four seconds with the same windows. It retiles when clients join, leave, reconnect or the selected screen changes. Boss Rush waits for the launch queue and initial resize to settle. The manager brings one client at a time to the foreground and uses your mouse. Leave the mouse alone while it clicks.
4. The worker looks for **Play**, **Start a Rush**, then the **Boss Rush** heading and orange **Start Rush** button. For an inactive window, the manager brings it forward and clicks the title bar if Windows confirms it is a draggable caption. The cursor glides onto the crossed swords, moves a few pixels within the icon, pauses, and clicks. Keep the mouse free during this sequence. Play and Start a Rush each get one retry if the same label remains visible. A gray **Resting** result skips that client and tries to close the menu.
5. Turn the switch off to stop automation. This keeps the deadlines. The manager must stay open for checks to run.

The log is color-coded (green for successes, red for errors, amber for waits/retries, blue for actions) and shows each next check in local time. A Start Rush click followed by the menu disappearing schedules another check in **65 minutes** (1h cooldown + 5-minute buffer). Resting or an unconfirmed start retries after 5 minutes. An unknown screen or focus loss stops that attempt and retries in 2 minutes. The game returns to Infinite automatically. The macro recognizes the gold **WAVE** label independently of the number beside it.

### Optional raids after Boss Rush

Double-click each account, enable **Include in Auto Boss Rush (1h)**, and set **After Boss Rush** to Infinite (default), Arsenal Horror, Siege Golem or Owl Empress. Save each choice. Launch through the manager so each window is linked to its account. Leave **Auto 1h** enabled.

After a Rush start or Resting result, the manager checks for waves after 30 seconds. It opens Play > Raids > View Bosses, selects the account's tab, advances right up to twice and requires Abyss and Auto Raid ON before clicking Play Solo. The game handles repeat runs. If the boss or difficulty cannot be verified, it retries without changing the Rush deadline. A raid already in progress is left running until the next Rush check. Changing the selection takes effect on the next raid entry.

When a Rush is due, the macro leaves any active raid (clicking **Leave Raid** twice to confirm, or clicking **LEAVE** directly if the **RAID CLEARED!** popup is covering the HUD) and waits for waves before opening Play. If **Boss Rush** opens over a hidden raid and **Start Rush** is blocked, it closes the modal, leaves the raid underneath, and retries automatically. Disable automation to leave a manual raid undisturbed.

Named accounts retain their deadlines across rejoins and restarts. Windows without an account binding are tracked by process and start time and cannot be assigned a raid until bound. Different UI scales can prevent recognition. The worker skips unknown labels. To inspect a screenshot without clicking, run AutoHotkey64.exe with arguments `BossRush.ahk --inspect path-to-screenshot.png` from this folder.

## Pixelmas (limited event)

Needs AutoHotkey v2, like Boss Rush, and works with Boss Rush on or off.

1. Open **Anime Pixel Legend** in the sidebar, then the **Pixelmas** tab. Keep **Include** on for the accounts that should join. Every account is on at first.
2. Get each game to the Infinite wave screen, or leave it in a raid, with its menus closed.
3. Turn on **Auto raid**. This checks every client right away. A green dot on the tab shows that it is on. Turn it off to stop. The page also has to show **Active** at the top right. **Inactive** pauses Boss Rush, Auto Feed and Pixelmas together.

The worker opens **Pixelmas > Raid**, presses the right arrow until **Blizzard** is showing, and presses **Play Solo**. It starts nothing unless the Raid tab is selected and the difficulty is Blizzard. The game remembers the last tab and difficulty, so it only clicks what is needed. If something can't be confirmed, it closes the menu and tries again after 2 minutes.

- The game's own Auto Raid repeats the fight. Each client is checked again after 30 minutes, and the raid is started again if it is back on waves.
- An account that is in any other raid, or fighting Krampus on another difficulty, leaves it and starts Krampus on Blizzard. Leaving in the middle of a fight gives no drop for that fight. This includes a raid you start yourself, so turn the account off on the tab first if you want to do another raid.
- It only leaves a raid when it can read the difficulty under **RAID BOSS** and sees the **Pixelmas** button. Otherwise the raid keeps running.
- With **Auto 1h** on, a due Boss Rush goes first: it leaves the Krampus raid, starts the Rush, and Krampus starts again once the waves are back. While Pixelmas is on, it replaces the **After Boss Rush** raid of the accounts that join.
- Windows that are not linked to an account join too. They show up in the log, not on the tab.

When the event ends, turn **Auto raid** off.

## Elemental Rush (Misc)

Open **Anime Pixel Legend > Misc** to auto-retry Elemental Rush runs you start yourself. Needs AutoHotkey v2, like Boss Rush.

1. Start Elemental Rush inside Roblox on each account you want to farm.
2. In the **Misc** tab, optionally set **Stop after** (`Until out of keys`, `5`/`10`/`25`/`50`/`100 wins`, or `Custom...`).
3. Turn on **Auto-retry** for those accounts.

The manager watches only those accounts passively and clicks **Try Again** whenever a **VICTORY!** or **DEFEATED...** popup appears.

- Because the retry popup closes automatically after a short countdown, **all other macros pause** (Boss Rush, raids, Auto Feed, Pixelmas, and Anti-AFK) while any account has Elemental Rush enabled, and resume once every active account stops.
- When an account runs out of keys or reaches its win limit, **Auto-retry** turns off for that account and leaves the **VICTORY!** popup open.
- **Auto-retry** always starts off when the manager opens so keys are never spent by accident. The **Stop after** limit is saved per account.

## Raid Rewards (in the manager)

Open **Anime Pixel Legend > Raid Rewards** to track drops directly inside Multi Roblox Manager without running a separate bot window.

- Turn on **Track raids** to watch open Roblox windows passively (it never clicks or moves the mouse). Keep game windows **un-minimized** (covered is fine). If the tab says **Can't see** a game, Windows gives no picture of it at that moment, and its raids are not counted meanwhile. Windows 10 may draw a yellow border around the games while they are watched.
- Filter by **Last hour / Last 24h / Last 7d** and by account (using the dropdown or clicking a row in the **Accounts** column), and switch between **Kept** (raids won, gems, kept items with owning account(s), salvaged, and scrolls/loot) and paginated **Kept log** (always showing owning account, rarity, grade, stats, boss, and time).
- Click the bell icon to cycle **Alerts** (**the best**, **all Mythics**, or **off**) for matching desktop tray notifications and Log entries on rare drops or unreadable popups. Clicking an unreadable row in **Kept log** opens its saved popup screenshot.
- The manager and Raid Link (below) share one list, `raid-rewards.txt`, so the tab and `/raids` show the same raids and nothing is recorded twice. While Raid Link is open it watches the games and the tab follows along (**Watching via Raid Link**). When Raid Link closes, the manager takes over within a few seconds if **Track raids** is on. When the manager closes, Raid Link goes on. `Raid Bot.bat` works the same way.

## Raid rewards on Telegram

Shows on your phone what your accounts won in raids, in the Telegram bot [@myPixelPricesBot](https://t.me/myPixelPricesBot). It is optional, you do not make a bot yourself, and it runs in its own window (Raid Link) next to the manager.

1. Click the faint **?** next to **Active** on the **Anime Pixel Legend** page and then **Start bot**, or double-click `Raid Link.bat`.
2. Telegram opens the bot. Press **Start**. That links your PC to your Telegram account.
3. Send `/raids`.

You only link once. After that, a Telegram icon appears in the title bar to the left of the Pause/Resume icon, with a green dot while Raid Link runs. Click it to start or stop Raid Link.

- No Telegram on the PC? Open the bot on your phone and send it `/link` and the code from the Raid Link window.
- **PCs** in the bot shows your linked PCs and removes them.
- The bot takes 10 linked PCs in all.

What gets sent: your PC's name, the names of your accounts in the manager, what the raids gave, and small pictures of the rewards. No passwords, cookies or browser data. It goes through an online mailbox to the PC of the bot's owner, where it is saved for eight days. Other users do not see your raids, but the bot's owner can.

What it does:

- `/raids` shows raids won, gems, scrolls, and what was kept and salvaged, for the last hour, 24 hours or 7 days, for all accounts or one.
- **Kept items** lists every item that was not salvaged, with its grade and stats.
- The bot sends a message when an item rarer than Mythic drops, or a Mythic of grade S. The **Alerts** button changes that to every Mythic, or off.
- Raids are sent about every 30 seconds while the Raid Link window is open, and kept for eight days. Without internet they wait on your PC.
- It uses the same list as the **Raid Rewards** tab. What the manager counted while Raid Link was closed is sent the next time Raid Link starts, up to seven days back. That includes raids from before you linked the PC. It does not need **Track raids**, but with that on the manager keeps counting while Raid Link is closed.
- `/raids` can be up to a minute behind the tab. With more than one linked PC it adds them all up, while the tab shows only its own PC.
- It only looks at the game windows and never clicks. Windows may be covered by others, but **not minimized**.
- Account names come from the manager, so launch the games from there. Any other game shows as "Game without an account".

Rather have a bot that only you can see? `Raid Bot.bat` sets one up with a token from [@BotFather](https://t.me/BotFather), and its window says what to do. While it waits for the token, it looks at what you copy, and only for a token.

## Auto Feed

Each food lasts one hour, the same food stacks to five, and only one kind runs at a time. Auto Feed needs AutoHotkey v2, like Boss Rush, and works with Boss Rush on or off.

1. Double-click an account and set **Auto Feed**: the food, and how many hours to fill up to (1-5, or Off).
2. Launch through the manager so the window is linked to its account. Unlinked windows are not fed.
3. Turn on the **Feed** switch in the Boss Rush card. This checks every account right away. Turn it off to stop.

When an account is due, the worker opens **Bag > Kitchen > Food Bag** and looks at what is running:

- **Nothing:** it eats up to the hours you set.
- **The right food, but short of the hours:** it eats until the timer reaches them. With 3 hours set and 0:49 left it eats three, for 3:49. The game stops at 5:00.
- **A different food:** it eats yours and clicks **Replace it**. The time left on the other food is lost.

It checks that the timer grew after each food, closes the Bag, and comes back when the timer ends. It works on the wave screen and during a raid. A due Boss Rush goes first, then food, then raid entry.

No food left, or an **EAT** click that could not be confirmed, is checked again after 30 minutes. If the Food Bag can't be opened or read, it tries again after 5. Timers are saved by account name.

## Max FPS

Double-click an account and pick **Max FPS**: 15, 30, 45, 60, 120, 144 or 240, or **Roblox setting** for no cap of its own. It is used the next time that account launches, including auto-rejoins. To check it, press **Shift+F5** in the game.

Roblox keeps one frame rate setting for all clients, in `%LOCALAPPDATA%\Roblox\GlobalBasicSettings_13.xml`, and reads it when a client starts. The manager holds an account's cap there while its client starts, then puts your own setting back.

- Accounts have to be launched from the manager. A Roblox window you open yourself during a launch can pick up that account's cap.
- Changing **Maximum Frame Rate** in a client's own menu overrides the cap until that client restarts. While any account has a cap, the manager puts your saved setting back, so a change made there does not last.

## Mute

Select one or more accounts, right-click and pick **Mute** (or **Unmute**). You can also double-click an account and use **Mute the game**. The right-click menu says **Unmute** when everything you selected is already muted. Mute is used the next time that account launches, including auto-rejoins; a game that is already open does not change.

It works like Max FPS: the manager holds Roblox's master volume at 0 while a muted account's client starts, then puts your own volume back.

- To hear a muted account for now, raise the volume in its Roblox menu. A volume you set in any game becomes your own volume, used for the accounts with sound.
- While any account is muted, setting the volume to 0 in a game does not last. Mute that account here instead.
- Closing a muted game after the manager is closed can leave Roblox's saved volume at 0. Opening the manager puts it back.

## Updates
The manager checks GitHub `main` on startup and every 5 minutes. When a newer commit is available, an **Install new update** button appears in the title bar to the left of the minimize icon. Clicking it downloads the latest version, preserves `config.json`, and restarts the manager.

## Testing

Run these commands from the extracted repository in Windows PowerShell. All tests run offline without reading your account settings, launching Roblox or moving the mouse.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-BossSchedule.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Raids.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Pixelmas.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-ElementalRush.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Food.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-FpsCap.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Mute.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-AutoUpdate.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Frozen.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-RaidRewards.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-RaidView.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-RaidCamera.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-RaidLink.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-RaidTakeover.ps1
```

The scheduler test simulates four clients across three hourly cycles, including restarts and retries. The raid test requires AutoHotkey v2 and builds synthetic frames from the bundled label samples. It checks all three tabs, Normal through Nightmare to Abyss, the Auto Raid guard and the two Leave Raid clicks. It cannot check actual game rendering or timing. The Pixelmas test plays through a pretend event menu at three window sizes, with ignored clicks and an unknown difficulty.

For a live check, start with one account in Infinite, set its raid and enable automatic checks. Watch the log for a Rush start or Resting, then verify the selected boss and Abyss in the game. At the next scheduled check, confirm the client leaves the raid and returns to waves before opening Boss Rush. Uncheck **Auto Boss Rush** to stop.

## Settings file
`config.json` is created next to the script after you add an account (it is git-ignored). Optional keys:
- `RefreshSec` (default 12) and `RefreshTries` (default 2): the page-refresh fix. `RefreshTries: 0` turns it off.
- `CloseBrowser` (default `true`): close the account's browser window after its game opens. Same as the switch.
- `BossRush` (default `false`) enables automatic checks. `BossNext` holds UTC deadlines in ticks by account and by process ID plus start time. This preserves cooldowns across rejoins and manager restarts while the same client stays open. Each account entry also stores `BossRush` (`true`/`false`) to opt in or out of automatic Boss Rush and Raid checks.
- `AutoFeed` (default `false`) is the Feed switch. Each account stores `Food` (hours, 0 = off) and `FoodType` (1-10, in Food Bag order).
- `MacrosPaused` (default `false`) is the pause icon in the title bar.
- `ClientLinks` remembers which open game belongs to which account (process ID plus start time), so a restarted manager links them again.
- `Pixelmas` (default `false`) is the Auto raid switch on the Pixelmas tab. Each account's own `Pixelmas` (default `true`) says whether it joins.
- Each account's `ElementalLimit` is its **Misc > Elemental Rush** win limit (0 = until out of keys). Auto-retry itself always starts off when the manager opens.
- `RaidWatch` (default `false`) is the **Track raids** switch on the **Raid Rewards** tab. `RaidAlerts` (`best`, `mythic` or `off`, default `best`) controls its desktop notifications and rare-drop log entries.
- Each account's `Fps` is its Max FPS (0 = Roblox setting). `FpsOriginal` is your own Roblox setting, saved so it can be put back.
- Each account's `Mute` (`true`/`false`) starts it silent. `VolumeOriginal` is your own Roblox volume, saved so it can be put back.

`raid-link.json` says which bot **Start bot** links to. The folder `raid-link` (git-ignored) has what Raid Link saves: the key of your PC, raids that wait to be sent, and which raid was sent last. Keep the key secret.

`config.raidbot.json` (git-ignored) belongs to a raid bot of your own: `Token`, `Admin` (your Telegram account, linked by the Start button) and `RaidAlerts` (`best`, `mythic` or `off`).

To let a second copy of the manager use the same settings, put a `config.path.json` (git-ignored) next to its script: `{"Path": "C:/path/to/config.json"}`. Write `/` or `\\` in the path, not a single `\`. A relative path starts at the script's folder. If the file cannot be used, the log says so.

## Notes
- The window uses the Inter font from the `fonts` folder (its license is in there too). Without it the manager falls back to Segoe UI. Names with letters Inter lacks, such as Thai, Korean or emoji, use a matching Windows font.
- Antivirus / SmartScreen may warn about an unsigned script; that is expected.
- Closing the manager turns the multi-instance lock off (running clients keep running). When you open it again, games it launched that are still open are linked to their accounts again, so macros and auto-rejoin carry on.
- Opening the manager while it is already open brings the open window forward.
- If `config.json` is ever damaged, it is kept as `config.damaged-<date>.json` and the log says so.
- Use at your own risk; check Roblox's Terms of Use for your situation.
