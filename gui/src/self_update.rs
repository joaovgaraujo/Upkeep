//! Checks published stable GitHub releases and, on the user's click, installs
//! one through `steps/Update-Upkeep.ps1`, which verifies its SHA-256 first.
use std::{cmp::Ordering, path::Path, process::Command, time::Duration};

pub const RELEASES_URL: &str = "https://github.com/joaovgaraujo/Upkeep/releases";

const CHECK_SCRIPT: &str = r#"
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
try {
    $response = Invoke-WebRequest -UseBasicParsing -Uri 'https://api.github.com/repos/joaovgaraujo/Upkeep/releases/latest' -Headers @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' } -UserAgent 'Upkeep-release-checker' -TimeoutSec 20
    $release = $response.Content | ConvertFrom-Json
    @{ release = @{ tag_name = $release.tag_name; draft = $release.draft; prerelease = $release.prerelease } } | ConvertTo-Json -Compress
} catch {
    $status = 0
    if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
    if ($status -eq 404) { '{"release":null}' }
    elseif ($status -eq 403 -or $status -eq 429) { @{ error = "GitHub HTTP $status (request limit or access denied). Retry later." } | ConvertTo-Json -Compress }
    else { @{ error = "GitHub check failed (HTTP $status): $($_.Exception.Message)" } | ConvertTo-Json -Compress }
}
"#;

#[derive(Debug, Clone)]
pub struct ReleaseCheck {
    pub version: String,
    /// The published release compared with this executable.
    pub relation: Ordering,
    pub url: String,
}

#[derive(serde::Deserialize)]
struct Response {
    release: Option<Release>,
    error: Option<String>,
}

#[derive(serde::Deserialize)]
struct Release {
    tag_name: String,
    draft: bool,
    prerelease: bool,
}

fn version(value: &str) -> Result<[u64; 3], String> {
    let value = value.strip_prefix('v').unwrap_or(value);
    let parts: Vec<_> = value.split('.').collect();
    if parts.len() != 3
        || parts
            .iter()
            .any(|p| p.is_empty() || !p.bytes().all(|b| b.is_ascii_digit()))
    {
        return Err(format!("Unrecognized stable version: {value}"));
    }
    let mut parsed = [0; 3];
    for (index, part) in parts.iter().enumerate() {
        parsed[index] = part
            .parse()
            .map_err(|_| format!("Invalid version: {value}"))?;
    }
    Ok(parsed)
}

fn parse_response(text: &str, current: &str) -> Result<Option<ReleaseCheck>, String> {
    let value: serde_json::Value = serde_json::from_str(text.trim_start_matches('\u{feff}'))
        .map_err(|e| format!("Invalid GitHub response: {e}"))?;
    if value.get("release").is_none() && value.get("error").is_none() {
        return Err("GitHub response is missing release information".into());
    }
    let response: Response = serde_json::from_str(text.trim_start_matches('\u{feff}'))
        .map_err(|e| format!("Invalid GitHub response: {e}"))?;
    if let Some(error) = response.error {
        return Err(error);
    }
    let Some(release) = response.release else {
        return Ok(None);
    };
    if release.draft || release.prerelease {
        return Err("GitHub returned a non-stable release".into());
    }
    let relation = version(&release.tag_name)?.cmp(&version(current)?);
    Ok(Some(ReleaseCheck {
        version: release.tag_name.trim_start_matches('v').into(),
        relation,
        // Construct only a trusted repository URL using the validated numeric tag.
        url: format!("{RELEASES_URL}/tag/{}", release.tag_name),
    }))
}

pub fn check() -> Result<Option<ReleaseCheck>, String> {
    let text = crate::system::run_hidden(
        "powershell.exe",
        &["-NoProfile", "-NonInteractive", "-Command", CHECK_SCRIPT],
        Duration::from_secs(25),
    )?;
    parse_response(&text, env!("CARGO_PKG_VERSION"))
}

/// A downloaded release whose SHA-256 was checked, waiting to be installed.
#[derive(Debug, Clone, serde::Deserialize)]
pub struct Prepared {
    staging: String,
    sha256: String,
    #[serde(skip)]
    version: String,
}

fn parse_prepared(text: &str, wanted: &str) -> Result<Prepared, String> {
    let line = text
        .lines()
        .map(|l| l.trim_start_matches('\u{feff}').trim())
        .rfind(|l| l.starts_with('{'))
        .ok_or("The update could not be downloaded.")?;
    let value: serde_json::Value = serde_json::from_str(line).map_err(|e| e.to_string())?;
    if let Some(error) = value.get("error").and_then(|e| e.as_str()) {
        return Err(error.into());
    }
    let mut ready: Prepared = serde_json::from_value(value).map_err(|e| e.to_string())?;
    ready.version = wanted.into();
    Ok(ready)
}

/// Downloads and checks the release for this copy. Changes nothing.
pub fn prepare(root: &Path, wanted: &str) -> Result<Prepared, String> {
    version(wanted)?;
    let script = root.join("steps/Update-Upkeep.ps1");
    let script = script.to_string_lossy();
    let root = root.to_string_lossy();
    let root = root.trim_end_matches('\\');
    let mut args = vec![
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        &script,
        "-Stage",
        "Prepare",
        "-Version",
        wanted,
        "-Root",
        root,
    ];
    if crate::USER_MODE {
        args.push("-UserMode");
    }
    let text = crate::system::run_hidden("powershell.exe", &args, Duration::from_secs(720))?;
    parse_prepared(&text, wanted)
}

/// Starts the install step. It waits for this process to exit, so the caller
/// closes the window right after.
pub fn apply(root: &Path, ready: &Prepared) -> Result<(), String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let staging = Path::new(&ready.staging);
    let mut cmd = Command::new("powershell.exe");
    cmd.args([
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
    ])
    .arg(staging.join("Update-Upkeep.ps1"))
    .args(["-Stage", "Apply", "-Version", &ready.version, "-Root"])
    .arg(root.to_string_lossy().trim_end_matches('\\'))
    .arg("-Exe")
    .arg(exe)
    .arg("-Staging")
    .arg(staging)
    .args(["-Sha256", &ready.sha256, "-WaitPid"])
    .arg(std::process::id().to_string());
    if crate::USER_MODE {
        cmd.arg("-UserMode");
    }
    // Not inside the program folder: it is about to be replaced.
    cmd.current_dir(std::env::temp_dir());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd.spawn()
        .map(|_| ())
        .map_err(|e| format!("Could not start the update: {e}"))
}

/// Removes a download that will not be installed.
pub fn discard(ready: &Prepared) {
    let dir = Path::new(&ready.staging);
    let ours = dir
        .file_name()
        .is_some_and(|n| n.to_string_lossy().starts_with("Upkeep-Update-"));
    if ours {
        let _ = std::fs::remove_dir_all(dir);
    }
}

fn failure_line(log: &str) -> Option<String> {
    log.lines()
        .find_map(|l| l.split_once("FAILED: "))
        .map(|(_, why)| why.trim().to_string())
}

/// Why the last self-update failed, once: the log is removed after reading.
pub fn last_failure() -> Option<String> {
    if cfg!(test) {
        return None;
    }
    let path =
        Path::new(&std::env::var_os("LOCALAPPDATA")?).join("Upkeep/Reports/update-upkeep.log");
    let why = failure_line(&std::fs::read_to_string(&path).ok()?)?;
    let _ = std::fs::rename(&path, path.with_extension("last.log"));
    Some(why)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn response(tag: &str) -> String {
        serde_json::json!({"release":{"tag_name":tag,"draft":false,"prerelease":false}}).to_string()
    }
    #[test]
    fn compares_versions_numerically_and_never_offers_a_downgrade() {
        for (published, current, expected) in [
            ("v1.10.0", "1.9.9", Ordering::Greater),
            ("v1.9.10", "1.9.9", Ordering::Greater),
            ("v1.9.11", "1.9.10", Ordering::Greater),
            ("v1.9.12", "1.9.11", Ordering::Greater),
            ("v1.5.8", "1.5.8", Ordering::Equal),
            ("v1.5.3", "1.5.8", Ordering::Less),
        ] {
            let check = parse_response(&response(published), current)
                .unwrap()
                .unwrap();
            assert_eq!(check.relation, expected);
            assert_eq!(check.url, format!("{RELEASES_URL}/tag/{published}"));
        }
    }
    #[test]
    fn a_prepared_update_is_read_from_the_json_line_only() {
        let ok = parse_prepared(
            "noise\n{\"staging\":\"C:\\\\x\",\"sha256\":\"ab\"}\n",
            "1.2.3",
        )
        .unwrap();
        assert_eq!(
            (ok.staging.as_str(), ok.sha256.as_str(), ok.version.as_str()),
            ("C:\\x", "ab", "1.2.3")
        );
        assert_eq!(
            parse_prepared("{\"error\":\"no match\"}", "1.2.3").unwrap_err(),
            "no match"
        );
        assert!(parse_prepared("", "1.2.3").is_err());
        assert!(parse_prepared("{\"staging\":\"x\"}", "1.2.3").is_err());
    }
    #[test]
    fn prepare_refuses_anything_but_a_plain_version() {
        for bad in ["../1", "1.2", "1.2.3; calc", ""] {
            assert!(prepare(Path::new("C:/none"), bad).is_err());
        }
    }
    #[test]
    fn only_a_failed_update_leaves_a_message() {
        assert_eq!(
            failure_line("2026-11-29 10:00:00 Installing\n2026-11-29 10:00:01 FAILED: no space\n"),
            Some("no space".into())
        );
        assert_eq!(failure_line("2026-11-29 10:00:00 Done.\n"), None);
    }
    #[test]
    fn discard_only_removes_its_own_staging_folder() {
        let base = std::env::temp_dir().join(format!("upkeep-discard-{}", std::process::id()));
        for (name, stays) in [("other", true), ("Upkeep-Update-abc", false)] {
            let dir = base.join(name);
            std::fs::create_dir_all(&dir).unwrap();
            discard(&Prepared {
                staging: dir.to_string_lossy().into_owned(),
                sha256: String::new(),
                version: String::new(),
            });
            assert_eq!(dir.exists(), stays);
        }
        let _ = std::fs::remove_dir_all(base);
    }
    #[test]
    fn rejects_unstable_invalid_or_untrusted_tags() {
        for tag in [
            "v1.6.0-beta.1",
            "../other",
            "https://example.com",
            "1.5",
            "1.5.8/extra",
            "1.5.-8",
        ] {
            assert!(parse_response(&response(tag), "1.5.8").is_err());
        }
        for flag in ["draft", "prerelease"] {
            let mut data: serde_json::Value = serde_json::from_str(&response("v9.0.0")).unwrap();
            data["release"][flag] = true.into();
            assert!(parse_response(&data.to_string(), "1.5.8").is_err());
        }
    }
    #[test]
    fn distinguishes_no_release_from_connection_and_response_failures() {
        assert!(parse_response(r#"{"release":null}"#, "1.5.8")
            .unwrap()
            .is_none());
        assert!(parse_response(r#"{"error":"HTTP 403"}"#, "1.5.8")
            .unwrap_err()
            .contains("403"));
        assert!(parse_response("", "1.5.8").is_err());
        assert!(parse_response("{}", "1.5.8").is_err());
        assert!(parse_response("<html>offline</html>", "1.5.8").is_err());
    }
    #[test]
    #[ignore = "Explicit live GitHub integration check"]
    fn live_github_release_check() {
        println!("{:?}", check().expect("GitHub release check failed"));
    }
}
