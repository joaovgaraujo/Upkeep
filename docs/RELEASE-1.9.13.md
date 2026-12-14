# Upkeep 1.9.13

- **topgrade 18.** topgrade 18.0 (December 6) removed two settings Upkeep gave it. It then ignored all of Upkeep's settings and ran its own winget and Chocolatey updates too, so an app winget had already listed for a manual update failed a second time. Upkeep now uses the new names, which topgrade 17 reads as well. Before each run it checks that topgrade can read its settings; if not, it skips topgrade and says why.
- **RustDesk updates again.** RustDesk has a new code-signing certificate since 1.5.4, and Upkeep refused it as another company's. It now compares the company's registration number, country and name. An installer signed by any other company is still refused.
- **A GitHub lookup can't hold up the run.** One lookup in the agent skills step never returned, and the run waited 30 minutes for it. Lookups now stop after 60 seconds and are tried again on the next run.
- **Updates this PC can't fix are no longer winget errors.** These are listed under "Needs a manual update" with the reason:
  - The publisher replaced the installer after winget recorded its hash. Upkeep never skips the hash check, and installs the update once winget's record matches.
  - A portable app, such as uv, is running. The programs using it are named.
  - OBS is running, or another program has its camera or capture files open.
- **Starting an update.** Windows sometimes cancels the check for another update in progress. Upkeep now tries up to 5 times before it refuses to start.
- **NVIDIA message.** It still said Upkeep doesn't install graphics drivers. It now points to the **NVIDIA driver** box on the Update page, which is off by default.
- **uv log.** Blank lines no longer appear as `System.Management.Automation.RemoteException`.

## Validation

- Two full update runs on a Windows 11 build 26300 virtual machine with topgrade 18.0. In the first, RustDesk 1.5.3 was updated to 1.5.5, and Thorium, whose installer no longer matched winget's record, was listed for a manual update instead of failing winget. That run still ended in an error because of the topgrade settings problem above. The second run, with that fixed, ended with no errors, and Thorium updated once winget had corrected its record.
- The topgrade settings check was run with topgrade 17.17 against settings it can and can't read.
- PowerShell tests pass in Windows PowerShell 5.1 and PowerShell 7; Rust tests pass.
