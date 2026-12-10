use super::Store;
use crate::{Res, write_private};
use std::fs;
use std::path::PathBuf;

pub struct Fake(&'static str, &'static str, &'static str);

pub static A: Fake = Fake("fakea", "Fake store A", "VP_FAKE_STORE_A");
pub static B: Fake = Fake("fakeb", "Fake store B", "VP_FAKE_STORE_B");
pub static FIXTURES: Fake = Fake("fixture", "Test fixtures", "");

impl Fake {
    fn dir(&self) -> Res<PathBuf> {
        if self.2.is_empty() {
            return Ok(crate::Ctx::from_env().state);
        }
        std::env::var(self.2)
            .ok()
            .filter(|d| !d.is_empty())
            .map(PathBuf::from)
            .ok_or(format!("{} is not set", self.2))
    }

    fn path(&self, reference: &str) -> Res<PathBuf> {
        match reference.split_once('/') {
            Some((item, field))
                if !item.is_empty()
                    && !field.is_empty()
                    && !reference.contains("..")
                    && !field.contains('/') =>
            {
                Ok(self.dir()?.join(item).join(field))
            }
            _ => Err(format!(
                "a {} reference looks like ITEM/FIELD, not {reference:?}",
                self.1
            )),
        }
    }

    fn writable(&self) -> Res<()> {
        let f = self.dir()?.join(".fail-writes");
        let n: u32 = fs::read_to_string(&f)
            .ok()
            .and_then(|n| n.trim().parse().ok())
            .unwrap_or(0);
        if n > 0 {
            write_private(&f, &format!("{}\n", n - 1))?;
            return Err(format!("{} is unavailable (fail-writes)", self.1));
        }
        Ok(())
    }

    fn write(&self, item: &str, fields: &[(&str, &str)]) -> Res<()> {
        self.writable()?;
        let dir = self.dir()?.join(item);
        let _ = fs::remove_dir_all(&dir);
        for (k, v) in fields {
            write_private(&dir.join(k), v)?;
        }
        Ok(())
    }
}

impl Store for Fake {
    fn scheme(&self) -> &'static str {
        self.0
    }
    fn name(&self) -> &'static str {
        self.1
    }
    fn configured(&self) -> Option<String> {
        if self.2.is_empty() {
            return None;
        }
        let dir = self.dir().ok()?;
        Some(
            dir.file_name()
                .map_or(String::new(), |n| n.to_string_lossy().into_owned()),
        )
    }
    fn check(&self) -> Res<()> {
        let d = self.dir()?;
        fs::read_dir(&d)
            .map(drop)
            .map_err(|e| format!("{}: {e}", d.display()))
    }
    fn list(&self) -> Res<Vec<(String, String)>> {
        let (dir, label) = (self.dir()?, self.configured().unwrap_or_default());
        let names = |d: &PathBuf| -> Res<Vec<String>> {
            let mut v: Vec<String> = fs::read_dir(d)
                .map_err(|e| format!("{}: {e}", d.display()))?
                .flatten()
                .map(|e| e.file_name().to_string_lossy().into_owned())
                .filter(|n| !n.starts_with('.'))
                .collect();
            v.sort();
            Ok(v)
        };
        let mut out = vec![];
        for item in names(&dir)?
            .into_iter()
            .filter(|i| !i.starts_with("vp-oauth-") && dir.join(i).is_dir())
        {
            for field in names(&dir.join(&item))? {
                out.push((
                    format!("{item}/{field}"),
                    format!("{label} › {item} › {field}"),
                ));
            }
        }
        Ok(out)
    }
    fn check_reference(&self, reference: &str) -> Res<()> {
        self.path(reference).map(drop)
    }
    fn switchable(&self) -> bool {
        !self.2.is_empty()
    }
    fn source_yaml(&self, reference: &str, indent: &str) -> Res<String> {
        Ok(format!(
            "type: file\n{indent}path: {}",
            crate::q(&self.path(reference)?.to_string_lossy())
        ))
    }
    fn read(&self, reference: &str) -> Res<String> {
        let p = self.path(reference)?;
        fs::read_to_string(&p).map_err(|_| format!("no such item or field: {reference}"))
    }
    fn create_owned(
        &self,
        _container: Option<&str>,
        conn: &str,
        fields: &[(&str, &str)],
    ) -> Res<String> {
        let item = format!("vp-oauth-{conn}-{}", crate::random_hex(3)?);
        self.write(&item, fields)?;
        Ok(item)
    }
    fn update_owned(
        &self,
        item: &str,
        _conn: &str,
        fields: &[(&str, &str)],
        previous: Option<&str>,
    ) -> Res<()> {
        if let Some(p) = previous
            && self
                .read(&self.owned_ref(item, "refresh_token"))
                .ok()
                .as_deref()
                != Some(p)
        {
            return Err(format!(
                "{item} holds another refresh token (check-and-set)"
            ));
        }
        self.write(item, fields)
    }
    fn item<'a>(&self, reference: &'a str) -> &'a str {
        reference
            .split_once('/')
            .map_or(reference, |(item, _)| item)
    }
    fn website(&self, item: &str) -> Res<Option<String>> {
        Ok(fs::read_to_string(self.dir()?.join(item).join(".website")).ok())
    }
    fn delete_owned(&self, item: &str) -> Res<()> {
        self.writable()?;
        let d = self.dir()?.join(item);
        fs::remove_dir_all(&d).map_err(|e| format!("{}: {e}", d.display()))
    }
}
