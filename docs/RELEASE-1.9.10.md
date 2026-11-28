# Upkeep 1.9.10

New-PC setup now updates everything at the end and turns more on by default. The rest are fixes found by running Upkeep on fresh Windows 11 virtual machines, with and without administrator rights.

## New-PC setup

- The last phase runs a full update: winget, Windows Update, the Store, Steam and developer tools. It is on by default. Untick it on the New PC page or pass `-SkipUpdate` to leave it out.
- On by default now: telemetry and activity history off, preinstalled apps removed, no Store ads in search, quieter Edge and Brave, no sharing updates with other PCs, fewer background services, End task on the taskbar, faster folders, manufacturer (WPBT) and Razer auto-installs blocked, dark mode, file extensions and hidden files shown, mouse acceleration off, the sticky keys prompt off and long paths. Each one can be unticked.
- Removing Windows AI, blocking Adobe's telemetry and stopping Store apps in the background are optional and start unticked.
- Unattended setup uses the same defaults as the page, and a test keeps the two equal.
- "Faster folders" failed on a fresh profile. It works now.
- The services tweak no longer warns when it only found services that were already set.
- After the restart, the continuation does not run the full update again, and it mentions Docker and Linux only when they were part of the setup.

## Update runs

- An update run that stopped early could report success to whatever started it. It now returns the failure.
- A temporary file still in use could make a good run show Store, Steam, JDownloader, G HUB and RustDesk as errors. Cleaning it up no longer affects the results.
- A missing or broken topgrade skips only the language tools and extensions. Before, the whole run stopped.
- Windows Update prints a line every minute saying whether Windows is installing or downloading. It also starts its service before the first pass, and says so when the service is disabled.
- topgrade's divider lines no longer show up garbled in New-PC setup.

## Without administrator rights

On a fresh PC, the no-admin version stopped after 15 seconds with nothing updated, because topgrade needs the Microsoft Visual C++ runtime and only an administrator can install it. It now skips topgrade, says why, and updates the rest. Its Update page no longer says it updates Windows.

## Smart App Control

Upkeep is not signed. With Smart App Control on, Windows can block `Upkeep-Setup.exe`. Use `Upkeep-Portable.zip` in that case; the README explains what to do if Windows blocks that too.

## Validation

- 87 Rust tests and 299 PowerShell tests pass.
- New-PC setup ran from start to finish on a fresh Windows 11 build 26300 virtual machine, including the restart and the continuation, and the settings were then checked on the machine.
- The no-admin version finished a full update on a fresh virtual machine: exit code 0, no UAC prompt, 29 Store apps updated.
- With Smart App Control on, the installer was blocked and the portable versions started. New-PC setup then ran from the Portable zip with exit code 0: all six apps, winget, topgrade, Windows Update and the Store reported ok. The checks after its restart were still running at release.
- Not tested on a virtual machine: clicking through the dashboard itself. The runs used the same scripts the dashboard starts.
