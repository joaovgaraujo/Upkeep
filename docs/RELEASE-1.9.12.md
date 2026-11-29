# Upkeep 1.9.12

- **Update Upkeep with one click.** When a new version is out, **Update now** appears at the top of the window and in the About menu. Upkeep downloads the file for your kind of copy (installed, portable or no-admin), checks it against the release's SHA256SUMS.txt, closes, installs and opens again. Settings and logs stay. If a file of a portable or no-admin copy can't be replaced, the old files are put back. When an update fails, the window says why. The button starts with this version, so updating to 1.9.12 is still manual.
- **NVIDIA driver in New PC setup.** On a PC with an NVIDIA card, setup installs the newest driver and its audio from NVIDIA, without the NVIDIA App or telemetry. It is ticked by default. If you prepared an NVCleanstall package (`NVCleanPackagePath` in settings.json), that is used. NVCleanstall has no command line for choosing a driver, so Upkeep can't build the package for you. A card with no driver yet is found, notebooks get the notebook package, and a package that doesn't cover the card is refused.
- **NVIDIA driver as an update option.** Off by default on the Update page. It runs last and never installs an older driver.
- **Optimize only optimizes.** Since 1.9.10, **Apply** on the Optimize page also ran the full update.
- **winget missing from PATH.** Checking for updates failed with "Could not read update inventory" when winget's folder was not on PATH. Upkeep now looks in that folder itself.
- **Codex and Claude Code stay available.** When you move one to npm or to its own installer, the old copy is removed only if the new one's folder is on PATH. Otherwise it is kept and listed at the end of the run.

## Validation

- **Update now** was clicked on a Windows 11 build 26300 virtual machine with Upkeep installed and Smart App Control off. The code of this version, built as 1.9.10, updated itself to the published 1.9.11 and opened again; a file added to its folder was still there. With GitHub blocked, the window showed the error and nothing was installed. The next click worked.
- The install step was run on 1.9.10 portable and no-admin copies, which ended up identical to the published 1.9.11.
- NVIDIA: the query, download, signature check and extraction ran on a PC with an RTX 4090. On the virtual machine, which has no NVIDIA card, both steps skipped. **The driver installation itself has not been tested.**
- With Smart App Control on, Windows can block the installer because it isn't signed. Updating an installed copy has not been tested with it on.