//! What the monitor knows and what it says. No Windows calls, so it is tested
//! without a desktop.

use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "PascalCase")]
pub struct Item {
    /// Identifies the update including its version, so a newer version of the
    /// same app is announced again and the same one is not.
    pub key: String,
    pub name: String,
}

/// The one line of JSON `steps\Check-Updates.ps1` prints.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "PascalCase")]
pub struct CheckResult {
    /// "ok", "partial" (one source did not answer) or "busy" (an update runs).
    pub status: String,
    #[serde(default)]
    pub items: Vec<Item>,
}

/// `%LOCALAPPDATA%\Upkeep\monitor.json`, written by Upkeep.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "PascalCase", default)]
pub struct Config {
    pub exe: String,
    pub user_mode: bool,
    pub language: String,
    pub hours: u64,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            exe: String::new(),
            user_mode: false,
            language: "system".into(),
            hours: 6,
        }
    }
}

/// `%LOCALAPPDATA%\Upkeep\monitor-state.json`.
#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "PascalCase", default)]
pub struct State {
    /// Unix seconds.
    pub last_check: u64,
    pub announced: Vec<String>,
    pub pending: Vec<Item>,
}

pub fn read_json<T: serde::de::DeserializeOwned + Default>(path: &Path) -> T {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|t| serde_json::from_str(t.trim_start_matches('\u{feff}')).ok())
        .unwrap_or_default()
}

pub fn parse(output: &str) -> Result<CheckResult, String> {
    let line = output
        .lines()
        .map(|l| l.trim_start_matches('\u{feff}').trim())
        .rfind(|l| l.starts_with('{'))
        .ok_or("no result")?;
    serde_json::from_str(line).map_err(|e| e.to_string())
}

impl State {
    pub fn save(&self, path: &Path) {
        // Written next to it, then renamed: never half a file after a crash.
        let tmp = path.with_extension("tmp");
        let Ok(json) = serde_json::to_vec(self) else {
            return;
        };
        if std::fs::write(&tmp, json).is_ok() {
            let _ = std::fs::rename(&tmp, path);
        }
    }

    /// A clock set back counts as due.
    pub fn is_due(&self, now: u64, hours: u64) -> bool {
        now < self.last_check || now - self.last_check >= hours.clamp(1, 168) * 3600
    }

    /// Takes a finished check over and returns what was not announced before.
    pub fn apply(&mut self, result: CheckResult, now: u64) -> Vec<Item> {
        let fresh: Vec<Item> = result
            .items
            .iter()
            .filter(|i| !self.announced.contains(&i.key))
            .cloned()
            .collect();
        self.last_check = now;
        if result.status == "ok" {
            self.announced = result.items.iter().map(|i| i.key.clone()).collect();
            self.pending = result.items;
        } else {
            // One source did not answer: keep what it said last time.
            self.announced.extend(fresh.iter().map(|i| i.key.clone()));
            for item in result.items {
                if !self.pending.contains(&item) {
                    self.pending.push(item);
                }
            }
        }
        fresh
    }
}

pub struct Text {
    pub up_to_date: &'static str,
    pub one: &'static str,
    pub many: &'static str,
    pub more: &'static str,
    pub checking: &'static str,
    pub never: &'static str,
    pub open: &'static str,
    pub check: &'static str,
    pub off: &'static str,
}

const EN: Text = Text {
    up_to_date: "No updates found",
    one: "1 update available",
    many: "{} updates available",
    more: "and {} more",
    checking: "Checking for updates...",
    never: "Not checked yet",
    open: "Open Upkeep",
    check: "Check now",
    off: "Turn off this monitor",
};

const PT: Text = Text {
    up_to_date: "Nenhuma atualiza\u{e7}\u{e3}o encontrada",
    one: "1 atualiza\u{e7}\u{e3}o dispon\u{ed}vel",
    many: "{} atualiza\u{e7}\u{f5}es dispon\u{ed}veis",
    more: "e mais {}",
    checking: "Procurando atualiza\u{e7}\u{f5}es...",
    never: "Ainda n\u{e3}o verificado",
    open: "Abrir o Upkeep",
    check: "Verificar agora",
    off: "Desligar este monitor",
};

pub fn text(portuguese: bool) -> &'static Text {
    if portuguese {
        &PT
    } else {
        &EN
    }
}

impl Text {
    pub fn count(&self, n: usize) -> String {
        match n {
            0 => self.up_to_date.into(),
            1 => self.one.into(),
            n => self.many.replace("{}", &n.to_string()),
        }
    }

    /// Up to `max` names, one per line, then how many are left out.
    pub fn names(&self, items: &[Item], max: usize) -> String {
        let mut lines: Vec<String> = items.iter().take(max).map(|i| i.name.clone()).collect();
        if items.len() > max {
            lines.push(self.more.replace("{}", &(items.len() - max).to_string()));
        }
        lines.join("\n")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn result(status: &str, keys: &[&str]) -> CheckResult {
        CheckResult {
            status: status.into(),
            items: keys
                .iter()
                .map(|k| Item {
                    key: k.to_string(),
                    name: k.to_string(),
                })
                .collect(),
        }
    }

    #[test]
    fn announces_each_version_once() {
        let mut s = State::default();
        assert_eq!(s.apply(result("ok", &["a@1", "b@1"]), 10).len(), 2);
        assert!(s.apply(result("ok", &["a@1", "b@1"]), 20).is_empty());
        let fresh = s.apply(result("ok", &["a@2", "b@1"]), 30);
        assert_eq!(fresh.len(), 1);
        assert_eq!(fresh[0].key, "a@2");
        assert_eq!(s.last_check, 30);
    }

    #[test]
    fn a_source_that_did_not_answer_forgets_nothing() {
        let mut s = State::default();
        s.apply(result("ok", &["a@1", "win:x"]), 10);
        assert_eq!(s.apply(result("partial", &["win:y"]), 20).len(), 1);
        assert_eq!(s.pending.len(), 3);
        // Back again: a@1 was announced already.
        assert!(s
            .apply(result("ok", &["a@1", "win:x", "win:y"]), 30)
            .is_empty());
        // Installed meanwhile: gone from the list.
        s.apply(result("ok", &["win:y"]), 40);
        assert_eq!(s.pending.len(), 1);
    }

    #[test]
    fn due_after_the_interval_or_a_clock_change() {
        let s = State {
            last_check: 10_000,
            ..Default::default()
        };
        assert!(!s.is_due(10_000 + 5 * 3600, 6));
        assert!(s.is_due(10_000 + 6 * 3600, 6));
        assert!(s.is_due(9_000, 6));
        // 0 in the file must not mean "all the time".
        assert!(!s.is_due(10_060, 0));
    }

    #[test]
    fn reads_the_last_json_line_and_refuses_anything_else() {
        let r = parse(
            "noise\r\n\u{feff}{\"Status\":\"ok\",\"Items\":[{\"Key\":\"k\",\"Name\":\"n\"}]}\r\n",
        )
        .unwrap();
        assert_eq!((r.status.as_str(), r.items.len()), ("ok", 1));
        assert!(parse("winget failed").is_err());
        assert!(parse("{broken").is_err());
    }

    #[test]
    fn counts_and_names_in_both_languages() {
        for pt in [false, true] {
            let t = text(pt);
            assert!(t.count(1).starts_with("1 "));
            assert!(t.count(12).starts_with("12 "));
            let items = result("ok", &["a", "b", "c", "d"]).items;
            assert_eq!(t.names(&items, 4), "a\nb\nc\nd");
            assert!(t.names(&items, 2).ends_with(&t.more.replace("{}", "2")));
        }
    }

    #[test]
    fn state_survives_a_round_trip_and_a_broken_file() {
        let path = std::env::temp_dir().join(format!("upkeep-monitor-{}.json", std::process::id()));
        let mut s = State::default();
        s.apply(result("ok", &["a@1"]), 5);
        s.save(&path);
        let back: State = read_json(&path);
        assert_eq!((back.last_check, back.pending.len()), (5, 1));
        std::fs::write(&path, "{").unwrap();
        assert_eq!(read_json::<State>(&path).last_check, 0);
        let _ = std::fs::remove_file(&path);
    }
}
