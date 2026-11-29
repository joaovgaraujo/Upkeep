# Upkeep 1.9.11

Three New PC setup fixes, found by running it on a Windows 11 virtual machine.

- **Turn off Smart App Control no longer stops setup.** With that option ticked, setup waited at "Turning Smart App Control off" for a hidden "Press Enter to Continue" from Windows' CiTool. Pressing Enter in the window lets a stuck 1.9.10 run continue.
- **The page describes the current defaults.** It said that app removal and service changes were optional, and that only file extensions and long paths were on by default. Since 1.9.10 those changes are ticked when the page opens. The text now says so in English and Portuguese, and asks you to untick what you don't want. The options and their defaults have not changed.
- **An app that fails because a restart is pending is installed after the restart.** When winget could not read its list of installed apps (0x80071130), Upkeep went straight to Chocolatey, which refused because a restart was pending. The app was reported as failed, with advice to check the network, and was not retried. Upkeep now tries winget once more and, if Chocolatey still refuses, continues with that app after the restart.

## Known issue

Windows can reinstall removed apps by itself. On the test machine, Start Experiences and Dev Home returned after the restart, three and eighteen minutes after Windows started. Remove them again from the Optimize page if they come back.

## Validation

Windows 11 build 26300 virtual machine, fresh, with Smart App Control on:

- New PC setup with **Turn off Smart App Control** and automatic O&O ShutUp10++ ticked finished with exit code 0 and nobody pressing anything except the restart prompt, which a script answered. The restart and the continuation ran, and 29 of 29 settings checks passed afterwards.
- In that run Bitwarden's winget install was cut off, and Chocolatey refused because a restart was pending. Upkeep queued the app for after the restart, where it was found already installed. The retry after "Fast Cache data not found" has only been tested with simulated package managers.
- All seven dashboard pages open on a mouse click, and **Check for updates** ends at the review list.
- With Smart App Control on, `Upkeep-Setup.exe` was blocked in an earlier round, because it isn't signed. It installed once Smart App Control was off. The Portable zip started in both cases.
