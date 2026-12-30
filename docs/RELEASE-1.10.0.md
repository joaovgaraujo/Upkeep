# Upkeep 1.10.0

## New

- **Update monitor.** Turn on "Tell me when there are updates" and a small icon next to the clock looks for updates every 6 hours: apps in winget, Windows updates from Windows' own last scan, and new Upkeep releases. It notifies you once per version, runs without administrator rights and never installs anything. It is off by default.

- **Blocked updates finish at the next start.** When a program has an app's files open, Upkeep now saves the update and installs it when Windows next starts, before that program opens. The run no longer ends in an error. This covers apps installed for all users; it needs the version of Upkeep with administrator rights.

## Fixes

- **OBS Studio in use.** OBS 33.1.0 returns a different exit code when one of its files is in use, and Upkeep reported an error. It now names the program that has the file open and is installed at the next start. The same goes for other apps that winget reports as in use.
- **Epic Games Launcher.** winget offers the older launcher as an update of Epic's new one, which updates itself. Upkeep no longer lists it.
- **OpenCode.** When Windows has reserved the network port OpenCode uses, the whole topgrade step was marked as failed. If nothing else failed, OpenCode is now listed at the end of the run with the command that fixes it.
- **Hidden failures.** Errors in AI CLIs, agent skills, G HUB and RustDesk now count in the final result, and the summary in Upkeep shows them and the NVIDIA driver.
- **Store or Steam only.** A run with only these selected could finish before its updates did and mark them as errors.
- **Steam and Epic** are restarted without administrator rights after they are updated.
- **Pins.** Your saved list of pinned apps is kept when Upkeep updates itself. Before, each update brought back the default list. Changes made in earlier versions have to be saved once more.
- **AI CLI switch.** Changing how a CLI is installed did nothing when no other category was selected.
- **Windows version upgrade.** A 26H2 upgrade that ran out of time could be reported as installed.
- **JDownloader.** A check that did not finish was reported as "already current".
- **Driver Store.** The page kept loading forever when Windows could not list the drivers.
- **Discord.** Its startup setting is left alone when apps are not part of the run.
- **Launchers.** Windows opened by Battle.net are now sent to the taskbar.

## Validation

- The monitor was run on Windows 11: a check took 7 seconds, and between checks it used about 2 MB of private memory and no measurable CPU time.
- A blocked OBS Studio update was saved for the next start on a real PC. Tests with a stand-in installer cover the install itself.
- A full update run finished without errors on that PC.
- Not covered yet: a restart with a saved update, and updating an installed copy while the monitor is running.
- PowerShell tests pass in Windows PowerShell 5.1 and PowerShell 7; Rust tests pass.
