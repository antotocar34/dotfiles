mod archive;
mod crypto;
mod storage;

use anyhow::{bail, ensure, Context, Result};
use clap::{Args, Parser, Subcommand};
use serde_json::{json, Value};
use std::{
    env, fs,
    io::{self, Write},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
};

#[derive(Parser)]
#[command(
    version,
    about = "Protect one file or directory with age. Never overwrite a destination."
)]
struct Cli {
    #[command(subcommand)]
    command: Action,
}

#[derive(Subcommand)]
enum Action {
    /// Use the Touch ID + recovery profile if installed, otherwise a passphrase.
    #[command(visible_alias = "l")]
    Lock {
        path: PathBuf,
        /// New archive path (default: replace .private with .locked, otherwise append).
        #[arg(short, long)]
        output: Option<PathBuf>,
        /// Remove plaintext only after decrypting and comparing the new archive.
        #[arg(short, long)]
        remove: bool,
        /// Use only a passphrase, bypassing the Touch ID profile.
        #[arg(long, conflicts_with_all = ["configured", "recipients"])]
        passphrase: bool,
        /// Encrypt to an age recipients file instead of a passphrase.
        #[arg(short = 'R', long, conflicts_with = "configured")]
        recipients: Option<PathBuf>,
        /// Use PUBLIC_KEY and, for verification, PRIVATE_KEY_ENCRYPTED from config.
        #[arg(long)]
        configured: bool,
        /// Identity for verification with --recipients and --remove.
        #[arg(short, long, requires_all = ["recipients", "remove"])]
        identity: Option<PathBuf>,
    },
    /// Restore beside the archive, retaining the encrypted backup.
    #[command(visible_alias = "u")]
    Unlock {
        #[command(flatten)]
        source: Source,
        /// Restore to this new file or directory instead of the configured suffix.
        #[arg(short, long)]
        output: Option<PathBuf>,
    },
    /// Authenticate and validate an archive, optionally comparing a plaintext tree.
    Verify {
        #[command(flatten)]
        source: Source,
        #[arg(long)]
        against: Option<PathBuf>,
    },
    /// Write one authenticated file (up to 16 MiB) to stdout, without extracting it.
    Peek(Source),
    /// Create a config with default suffixes; never replace an existing config.
    GenerateConfig,
}

#[derive(Args)]
struct Source {
    path: PathBuf,
    /// Read a passphrase-only archive, bypassing the Touch ID profile.
    #[arg(long, conflicts_with_all = ["configured", "rbw", "identity"])]
    passphrase: bool,
    /// age identity (may itself be passphrase encrypted).
    #[arg(short, long, conflicts_with_all = ["configured", "rbw"])]
    identity: Option<PathBuf>,
    /// Use PRIVATE_KEY_ENCRYPTED from the original config.
    #[arg(long, conflicts_with = "rbw")]
    configured: bool,
    /// Explicitly request the original rbw identity via a private pipe.
    #[arg(long)]
    rbw: bool,
}

fn apply_profile(cmd: &mut Action, dir: &Path) -> Result<()> {
    if !dir.try_exists()? {
        return Ok(());
    }
    let key = dir.join("identity");
    match cmd {
        Action::Lock {
            recipients,
            identity,
            configured: false,
            passphrase: false,
            ..
        } if recipients.is_none() => {
            let list = dir.join("recipients");
            let data = fs::read_to_string(&list)
                .context("incomplete Touch ID profile: need both public recipients")?;
            let keys: Vec<_> = data.lines().collect();
            ensure!(
                keys.len() == 2
                    && keys[0].starts_with("age1se1")
                    && keys[1].starts_with("age1")
                    && keys[1].len() == 62
                    && keys[0] != keys[1]
                    && key.is_file(),
                "expected Touch ID identity and two recipients (Secure Enclave and recovery)"
            );
            *recipients = Some(list);
            *identity = Some(key);
        }
        Action::Unlock { source, .. } | Action::Verify { source, .. } | Action::Peek(source)
            if !source.passphrase
                && !source.configured
                && !source.rbw
                && source.identity.is_none() =>
        {
            source.identity = Some(key);
        }
        _ => {}
    }
    Ok(())
}

fn setting<'a>(config: &'a Value, key: &str) -> Result<&'a str> {
    config[key]
        .as_str()
        .filter(|s| !s.is_empty())
        .with_context(|| format!("missing {key} in config"))
}

fn suffix<'a>(config: &'a Value, key: &str, default: &'a str) -> Result<&'a str> {
    let s = if config.get(key).is_some() {
        setting(config, key)?
    } else {
        default
    };
    ensure!(
        s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_')),
        "invalid {key}"
    );
    Ok(s)
}

fn destination(path: &Path, from: &str, to: &str, lock: bool) -> Result<PathBuf> {
    if path.extension().is_some_and(|s| s == from) {
        return Ok(path.with_extension(to));
    }
    ensure!(
        lock && !path.extension().is_some_and(|s| s == to),
        "expected .{from} input; use -o to specify a new destination"
    );
    let mut name = path
        .file_name()
        .context("expected a named input")?
        .to_owned();
    name.push(".");
    name.push(to);
    Ok(path.with_file_name(name))
}

fn main() -> Result<()> {
    let mut cmd = Cli::parse().command;
    let cfg =
        PathBuf::from(env::var_os("HOME").context("missing HOME")?).join(".config/lkr/config.json");
    if matches!(cmd, Action::GenerateConfig) {
        fs::create_dir_all(cfg.parent().unwrap())?;
        let mut f = fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&cfg)?;
        writeln!(
            f,
            "{}",
            serde_json::to_string_pretty(&json!({
                "LOCKED_EXTENSION":"locked", "UNLOCKED_EXTENSION":"private",
                "PUBLIC_KEY":"", "PRIVATE_KEY_ENCRYPTED":"", "RBW_PRIVATE_KEY_ENTRY":""
            }))?
        )?;
        return f.sync_all().map_err(Into::into);
    }
    let config: Value = match fs::read(&cfg) {
        Ok(data) => serde_json::from_slice(&data).context("invalid lkr config")?,
        Err(e) if e.kind() == io::ErrorKind::NotFound => json!({}),
        Err(e) => return Err(e.into()),
    };
    let locked = suffix(&config, "LOCKED_EXTENSION", "locked")?;
    let plain = suffix(&config, "UNLOCKED_EXTENSION", "private")?;
    ensure!(locked != plain, "extensions must differ");
    apply_profile(&mut cmd, &cfg.parent().unwrap().join("touchid"))?;
    match cmd {
        Action::Lock {
            path,
            output,
            remove,
            recipients,
            configured,
            identity,
            passphrase,
        } => {
            let output = output.map_or_else(|| destination(&path, plain, locked, true), Ok)?;
            let recipients = if configured {
                Some(setting(&config, "PUBLIC_KEY")?.into())
            } else {
                recipients
            };
            let source = Source {
                path: output,
                identity,
                configured,
                rbw: false,
                passphrase,
            };
            if remove && recipients.is_some() && !configured && source.identity.is_none() {
                bail!("--remove with --recipients requires --identity for verification");
            }
            storage::lock(&path, &source, recipients.as_deref(), remove, &config)?;
            eprintln!(
                "Encrypted {:?}. {}",
                source.path,
                if remove {
                    "Verified and removed plaintext."
                } else {
                    "Plaintext still exists."
                }
            );
        }
        Action::Unlock { source, output } => {
            let dest =
                output.map_or_else(|| destination(&source.path, locked, plain, false), Ok)?;
            storage::unlock(&source, &dest, &config)?;
            eprintln!("Restored {dest:?}. Encrypted archive retained.");
        }
        Action::Verify { source, against } => {
            crypto::decrypt(&source, &config, |input| match against {
                Some(path) => archive::compare(input, &path),
                None => archive::validate(input),
            })?;
            eprintln!("Verified {:?}", source.path);
        }
        Action::Peek(source) => {
            let mut buf = Vec::new();
            crypto::decrypt(&source, &config, |input| {
                archive::peek(input, Limited(&mut buf))
            })?;
            io::stdout().lock().write_all(&buf)?;
        }
        Action::GenerateConfig => unreachable!(),
    }
    Ok(())
}

struct Limited<'a>(&'a mut Vec<u8>);
impl Write for Limited<'_> {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        if self.0.len() + data.len() > 16 * 1024 * 1024 {
            return Err(io::Error::other("peek limit exceeded; use unlock"));
        }
        self.0.write(data)
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
