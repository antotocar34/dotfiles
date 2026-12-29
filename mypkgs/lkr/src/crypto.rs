use crate::{archive, setting, Source};
use anyhow::{ensure, Context, Result};
use serde_json::Value;
use std::{
    fs::File,
    io::{BufReader, BufWriter, Read, Write},
    os::unix::fs::OpenOptionsExt,
    path::Path,
    process::{Command, Stdio},
};

pub fn identity<'a>(source: &'a Source, cfg: &'a Value) -> Result<Option<&'a Path>> {
    if source.configured {
        Ok(Some(Path::new(setting(cfg, "PRIVATE_KEY_ENCRYPTED")?)))
    } else {
        Ok(source.identity.as_deref())
    }
}

fn age() -> Command {
    let mut cmd = Command::new(option_env!("LKR_AGE").unwrap_or("age"));
    if let Some(bin) = option_env!("LKR_SE_BIN").filter(|s| !s.is_empty()) {
        let path = std::env::var_os("PATH").unwrap_or_default();
        let mut pinned = std::ffi::OsString::from(bin);
        pinned.push(":");
        pinned.push(path);
        cmd.env("PATH", pinned);
    }
    cmd
}

pub fn encrypt(root: &Path, recipients: Option<&Path>, output: File) -> Result<()> {
    let mut cmd = age();
    cmd.arg("-e");
    if let Some(path) = recipients {
        cmd.arg("-R")
            .arg(path.canonicalize().context("cannot open recipients file")?);
    } else {
        cmd.arg("-p");
    }
    let mut child = cmd
        .stdin(Stdio::piped())
        .stdout(output)
        .spawn()
        .context("starting age")?;
    let mut pipe = BufWriter::with_capacity(128 * 1024, child.stdin.take().unwrap());
    let packed = archive::pack(root, &mut pipe).and_then(|_| Ok(pipe.flush()?));
    drop(pipe);
    let status = child.wait()?;
    packed.context("packing plaintext")?;
    ensure!(status.success(), "age encryption failed");
    Ok(())
}

pub fn decrypt(
    source: &Source,
    cfg: &Value,
    read: impl FnOnce(&mut dyn Read) -> Result<()>,
) -> Result<()> {
    let file = File::options()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&source.path)
        .context("opening encrypted file")?;
    ensure!(
        file.metadata()?.is_file(),
        "expected a regular encrypted file"
    );
    let mut cmd = age();
    cmd.arg("-d").stdout(Stdio::piped());
    let mut key = if source.rbw {
        let path = source.path.canonicalize()?;
        let entry = setting(cfg, "RBW_PRIVATE_KEY_ENTRY")?;
        ensure!(!entry.starts_with('-'), "invalid rbw entry");
        let mut rbw = Command::new(option_env!("LKR_RBW").unwrap_or("rbw"))
            .args(["get", entry])
            .stdout(Stdio::piped())
            .spawn()
            .context("starting rbw")?;
        cmd.args(["-i", "-"])
            .arg(path)
            .stdin(rbw.stdout.take().unwrap());
        Some(rbw)
    } else {
        if let Some(id) = identity(source, cfg)? {
            cmd.arg("-i")
                .arg(id.canonicalize().context("cannot open identity")?);
        }
        cmd.stdin(file);
        None
    };
    let spawned = cmd.spawn();
    drop(cmd);
    if spawned.is_err() {
        if let Some(k) = &mut key {
            let _ = k.kill();
            let _ = k.wait();
        }
    }
    let mut child = spawned.context("starting age")?;
    let mut pipe = BufReader::with_capacity(128 * 1024, child.stdout.take().unwrap());
    let result = read(&mut pipe);
    drop(pipe);
    let status = child.wait();
    if let Some(mut k) = key {
        ensure!(k.wait()?.success(), "rbw failed");
    }
    // age can output authenticated chunks before it sees a missing or invalid final tag.
    let status = status?;
    if !status.success() {
        result.context("decryption or archive validation failed")?;
        anyhow::bail!("age decryption failed; no plaintext published");
    }
    result
}
