# Upkeep 1.9.15

## Fixes

- **topgrade 18.** The first time topgrade 18 runs on a PC that used version 17, it lists its breaking changes and asks "Continue?". Upkeep runs it in a hidden window, so nobody could answer. Each topgrade run waited until its time limit, a full update took over an hour, and topgrade ended in an error. Upkeep now turns that question off.
- **Leftover topgrade.** When the topgrade steps that run alongside winget took too long, Upkeep ended only the script that had started topgrade, and topgrade kept running. Upkeep now ends both.
- **Updates started over SSH.** The SSH command could keep waiting after the summary if a program started during the update was still running. It now ends when the update ends.
- **Store apps.** Apps the Store had finished installing at the same version were reported as "still queued in the Store". The log now says that the Store finished and the version is the same.
- **Blocked downloads.** When Windows can't find the address of a download server, the log now names the server and suggests what to check. Before, it showed only winget's "InternetOpenUrl() failed".

## Validation

- In a dry run of one step, topgrade 18.0.0 stopped at the question without the fix and finished with it.
- The SSH wait was reproduced with a stand-in program left running, and a new test covers it.
- Not covered yet: a full update run with this version.
- PowerShell tests pass in Windows PowerShell 5.1 and PowerShell 7; Rust tests pass.
