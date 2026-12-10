use std::fs;

use crate::{Ctx, Res, now};

pub fn forget(ctx: &Ctx, name: &str, source: &str) -> Res<()> {
    let Ok(vault) = fs::canonicalize(ctx.state.join("vault")) else {
        return Ok(());
    };
    let pasted = vault.join(name);
    if source.strip_prefix("file:") == Some(&*pasted.to_string_lossy()) {
        match fs::remove_file(&pasted) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
                return Err(format!("{}: {e}", pasted.display()));
            }
            _ => {}
        }
    }
    Ok(())
}

pub fn saved(ctx: &Ctx, name: &str) -> Res<()> {
    let now = now();
    if ctx
        .grants()?
        .iter()
        .any(|g| g.secret == name && g.active(now))
    {
        ctx.apply(true)?;
    }
    Ok(())
}
