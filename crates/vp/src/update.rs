use crate::Ctx;
use std::collections::HashMap;

pub struct Status(HashMap<String, String>);

impl Status {
    pub fn read(ctx: &Ctx) -> Status {
        Status(
            std::fs::read_to_string(ctx.state.join("update.status"))
                .unwrap_or_default()
                .lines()
                .filter_map(|l| {
                    l.split_once('\t')
                        .map(|(k, v)| (k.to_string(), v.to_string()))
                })
                .collect(),
        )
    }

    fn get(&self, k: &str) -> &str {
        self.0.get(k).map_or("", String::as_str)
    }

    pub fn auto(&self) -> bool {
        self.get("auto") == "on"
    }

    pub fn newer(&self) -> Option<String> {
        (self.get("newer") == "1").then(|| {
            let v = self.get("version");
            if v.is_empty() {
                format!("broker-{}", self.get("latest"))
            } else {
                format!("{v} (broker-{})", self.get("latest"))
            }
        })
    }

    pub fn reminder(&self) -> Option<String> {
        let v = self.newer()?;
        Some(if self.auto() {
            format!(
                "vp {v} is out; automatic updates install it within a day (vp update now installs it now)"
            )
        } else {
            format!(
                "vp {v} is out; run the install line again to upgrade, or turn on automatic updates with: vp update on"
            )
        })
    }

    pub fn summary(&self) -> String {
        let mut out = vec![];
        out.push(match (self.get("pinned"), self.auto()) {
            ("1", true) => "automatic updates: on (vp update off turns them off)".to_string(),
            ("1", false) => "automatic updates: off (vp update on turns them on)".to_string(),
            _ if self.0.is_empty() => "automatic updates: not set up on this install (run the install line again)".to_string(),
            _ => "automatic updates: not available (installed from a clone, with no pinned release key)".to_string(),
        });
        if self.get("reminders") == "off" && !self.auto() {
            out.push("version checks: off (vp update reminders on)".into());
        } else if let Some(r) = self.reminder() {
            out.push(r);
        } else if !self.get("error").is_empty() {
            out.push(format!("last version check failed: {}", self.get("error")));
        } else if self.get("checked").parse::<u64>().is_ok_and(|t| t > 0) {
            out.push(format!(
                "up to date as of {}",
                crate::fmt_utc(self.get("checked").parse().unwrap_or(0))
            ));
        }
        if !self.get("result").is_empty() {
            let at = self
                .get("at")
                .parse()
                .map(crate::fmt_utc)
                .unwrap_or_default();
            out.push(format!(
                "last update: {}{}",
                self.get("result"),
                if at.is_empty() {
                    String::new()
                } else {
                    format!(" ({at})")
                }
            ));
        }
        out.join("\n")
    }

    pub fn json(&self) -> String {
        let js = crate::ui::js;
        format!(
            "{{\"auto\":{},\"available\":{},\"newer\":{},\"version\":{},\"latest\":{},\"installed\":{},\"checked\":{},\"error\":{},\"result\":{},\"at\":{}}}",
            self.auto(),
            self.get("pinned") == "1",
            self.get("newer") == "1",
            js(self.get("version")),
            js(self.get("latest")),
            js(self.get("installed")),
            self.get("checked").parse::<u64>().unwrap_or(0),
            js(self.get("error")),
            js(self.get("result")),
            self.get("at").parse::<u64>().unwrap_or(0),
        )
    }
}
