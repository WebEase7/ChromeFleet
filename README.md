# ChromeFleet

**Run as many independent Chrome instances as you want on one Windows machine.**

One person, one PC — but work you, personal you, and every client or project in
between do not have to share one browser. ChromeFleet gives each of them its own
Chrome: its own window, its own sign-ins, its own tabs, cookies and history.
No window-swapping, no "which account am I in right now?", no signing out to
sign in somewhere else.

Free and open source (MIT). One PowerShell script. No install, no account,
no telemetry, nothing phoning home — read the whole thing yourself, it is a
single readable file.

![ChromeFleet window](docs/screenshot-main.png)
*(Screenshot placeholder — the ChromeFleet window: your profiles, a green
light for each running instance, and Launch / Close buttons per profile.)*

## Why

- **Work and personal, side by side.** Two Chromes, two sets of accounts,
  open at the same time. They never see each other.
- **One Chrome per client or project.** Each client gets a browser that is
  only ever signed into their stuff.
- **Automation-ready.** Any profile can have its own remote-debugging port,
  so tools that drive Chrome (test runners, scrapers you wrote, AI agents)
  can attach to exactly one instance and leave the rest alone.
- **As many as you want.** There is no profile cap. Add one per account,
  per client, per job — whatever your machine's memory can hold.

## Install

1. Download `ChromeFleet.ps1` from this repo.
2. Right-click it → **Run with PowerShell**.
3. Click **Add Profile**, give it a name, click **Launch**. Done — a fresh,
   separate Chrome opens. Add as many as you like.

**If Windows refuses to run the script** (a red message about "execution
policy"), that is Windows being careful with downloaded scripts, which is
fair. Open PowerShell once and run:

```powershell
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
```

Then right-click → Run with PowerShell again. (RemoteSigned means: scripts
you write or keep locally run fine; downloaded ones need a signature. If you
would rather not change the setting, run it one time with
`powershell -ExecutionPolicy Bypass -File .\ChromeFleet.ps1`.)

Requires Windows 10 or 11 and Google Chrome. That is all — PowerShell is
already on your machine.

## Using it

| Button | What it does |
| --- | --- |
| **Launch** | Opens the selected profile's Chrome (creates its folder on first run). |
| **Close** | Closes **only that profile's** Chrome windows. Your other Chromes — including one you had before ChromeFleet — are never touched. |
| **Launch All** | Opens every profile. Your whole set, back the way you left it. |
| **Add Profile** | Name a profile, choose whether it gets a debugging port (auto-assigned), optionally give it start URLs. |
| **Remove Profile** | Removes it from the list. Deleting its folder and data takes a second, separate confirmation — and the default answer is No. |
| **Open Profiles Folder** | Opens the folder where profiles live. |

Profiles and settings live in `%LOCALAPPDATA%\ChromeFleet\`:
`config.json` plus one folder per profile under `profiles\`. To move to a new
PC, copy that folder. To uninstall, delete the script and that folder.

## Command line

The same script is its own automation interface:

```powershell
.\ChromeFleet.ps1 -Action list
.\ChromeFleet.ps1 -Action add -Name Work
.\ChromeFleet.ps1 -Action add -Name Personal -NoDebug
.\ChromeFleet.ps1 -Action add -Name ClientA -Port 9225 -StartUrls "https://mail.google.com"
.\ChromeFleet.ps1 -Action launch -Name Work
.\ChromeFleet.ps1 -Action close -Name Work
.\ChromeFleet.ps1 -Action launchall
.\ChromeFleet.ps1 -Action remove -Name Work            # keeps the profile folder
.\ChromeFleet.ps1 -Action remove -Name Work -DeleteData  # also deletes its data
```

## Security, stated straight

- A profile with debugging on listens on **localhost only**
  (`--remote-debugging-port` binds to 127.0.0.1). Nothing on your network
  can reach it. But any program **already running on your own PC** could —
  so turn debugging on only for profiles you actually automate, and leave it
  off for the rest. That is why it is a per-profile choice.
- ChromeFleet never touches a Chrome whose profile folder is not in its own
  config. Your pre-existing Chrome stays yours unless you deliberately add
  it as a profile.
- It never takes a port that is already in use. If a profile's port is busy,
  it tells you and does not launch, instead of quietly stealing it.
- Closing a profile matches Chrome processes by that profile's exact
  `--user-data-dir`. It never kills `chrome.exe` in general.

## How it works

Nothing clever: Chrome itself supports separate instances — it just needs a
different `--user-data-dir` per instance, and a different
`--remote-debugging-port` when debugging is on. ChromeFleet manages the
folders, the ports and the process matching so you do not have to juggle
shortcuts and command lines. The whole implementation is the one
`ChromeFleet.ps1` file; audit it freely.

One deliberate default: a profile with no start URLs of its own is launched
with Chrome's `--restore-last-session` switch, so a profile you close comes
back with its tabs when you launch it again. (Give a profile start URLs and
those are what opens instead — restore steps aside, so old tabs never pile
on top of the pages you asked for.) ChromeFleet gets there without touching
Chrome's settings: it writes no Preferences file when it creates a profile —
restore is purely a launch-time switch. Every launch also passes
`--no-first-run`, so a brand-new profile opens on its start pages rather
than Chrome's first-run intro. And closing is patient: ChromeFleet asks
Chrome to close and waits gracefully for up to 75 seconds before it ever
forces anything, so a slow shutdown is never mistaken for a crash.

## License

MIT — see [LICENSE](LICENSE). Use it, fork it, ship it.

---

Built by **Leads Reactivator Pro** — we build AI tools for small businesses.
[leadsreactivatorpro.com](https://leadsreactivatorpro.com)
