# Upkeep 1.9.14

## Fixes

- **Agent skills.** The skills CLI stops at the first skill whose new version has a critical finding in the skills.sh security audit. The skills after it were never updated, and topgrade ended in an error. Upkeep now runs that CLI itself. A blocked skill keeps its installed version and is listed under "Needs a manual update" with a link to the findings, and the others are updated. Upkeep never bypasses the audit.
- **Store apps held by their own service.** Codex could not update while its background service was running, even with the app closed. Upkeep now stops such a service for the update and starts it again afterwards. If the app itself is open, nothing is stopped.
- **Skill folder permissions.** After each graphify update, the next run reported that it had given your account back access to a folder. Your account already had access, and Upkeep no longer changes that folder.
- **Log.** Characters from topgrade no longer appear as `??`. The lists of skills without a source are now one line each.

## Shorter runs

- Windows Update and the agent skills step run next to topgrade when nothing left in topgrade uses Windows Installer. Otherwise they start after it, as before.
- MiKTeX, VS Code, Antigravity IDE and OpenCode extensions are checked while winget works.
- Portable apps installed for your account, such as uv, update as your normal user next to the other updates. Before, Upkeep first tried them as administrator, which was usually refused.
- Chocolatey's step is skipped when winget already updates everything Chocolatey lists as outdated.
- JDownloader is closed about 10 seconds after its update check ends. It used to stay open for 90 seconds.
- G HUB gets 20 seconds instead of 2 minutes for a version an earlier run already waited for.

## Validation

- A full update run on a Windows 11 build 26300 PC with topgrade 17.17 took 1 min 31 s and ended with no errors. No app had an update it could install. The last run with 1.9.13 on the same PC took 3 min 35 s, but it also installed updates.
- An earlier run of this version updated Codex from the Store with its service running.
- Not covered by a full run: portable apps updated as the normal user, because none had an update. Tests with stand-in programs cover that part.
- PowerShell tests pass in Windows PowerShell 5.1 and PowerShell 7; Rust tests pass.
