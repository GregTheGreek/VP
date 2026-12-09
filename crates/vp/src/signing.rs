use crate::store::Store;
use crate::{Res, Secret};

pub struct Signing(pub &'static str);

pub static GCP: Signing = Signing("gcp");
pub static AZURE: Signing = Signing("azure");
pub static GITHUB_APP: Signing = Signing("github-app");

pub fn is_source(source: &str) -> bool {
    source
        .split_once(':')
        .is_some_and(|(s, _)| matches!(s, "gcp" | "azure" | "github-app"))
}

pub fn credential_source(source: &str) -> &str {
    if is_source(source) {
        source.split_once(':').expect("signing source").1
    } else {
        source
    }
}

impl Store for Signing {
    fn scheme(&self) -> &'static str {
        self.0
    }
    fn name(&self) -> &'static str {
        self.0
    }
    fn configured(&self) -> Option<String> {
        None
    }
    fn check(&self) -> Res<()> {
        Ok(())
    }
    fn list(&self) -> Res<Vec<(String, String)>> {
        Ok(vec![])
    }
    fn check_reference(&self, reference: &str) -> Res<()> {
        if is_source(reference) {
            return Err("signing sources cannot wrap another signing source".into());
        }
        match reference.split_once(':') {
            Some(("file" | "env", r)) if !r.is_empty() => Ok(()),
            _ => {
                let (store, reference) = crate::store::of_source(reference)
                    .ok_or("signing source needs file:PATH, env:VAR or a store reference")?;
                store.check_reference(reference)
            }
        }
    }
    fn source_yaml(&self, reference: &str, indent: &str) -> Res<String> {
        self.check_reference(reference)?;
        let nested = format!("{indent}  ");
        let source = crate::source_yaml(
            &Secret {
                name: self.0.into(),
                source: reference.into(),
            },
            &nested,
        )?;
        let source = format!("{source}\n{nested}ttl: 30s\n{nested}failure_ttl: 1s");
        Ok(format!(
            "type: signing\n{indent}scheme: {}\n{indent}credential:\n{nested}{source}",
            crate::q(self.0)
        ))
    }
    fn read(&self, _reference: &str) -> Res<String> {
        Err("signing credentials are broker-only and cannot be released".into())
    }
}
