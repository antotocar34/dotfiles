use crate::{archive, crypto, Source};
use anyhow::{ensure, Context, Result};
use serde_json::Value;
use std::{
    env,
    ffi::CString,
    fs::{self, File, Metadata},
    io,
    os::unix::{
        ffi::OsStrExt,
        fs::{MetadataExt, PermissionsExt},
    },
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, Ordering},
};
use walkdir::WalkDir;

static INTERRUPTED: AtomicBool = AtomicBool::new(false);

extern "C" fn interrupt(_: libc::c_int) {
    INTERRUPTED.store(true, Ordering::Relaxed);
}

fn check_interrupt() -> Result<()> {
    ensure!(
        !INTERRUPTED.load(Ordering::Relaxed),
        "operation interrupted"
    );
    Ok(())
}

fn target(dest: &Path) -> Result<PathBuf> {
    let name = dest.file_name().context("expected a named destination")?;
    let parent = dest.parent().unwrap();
    let parent = if parent.as_os_str().is_empty() {
        Path::new(".")
    } else {
        parent
    };
    let path = parent
        .canonicalize()
        .context("destination parent must exist")?
        .join(name);
    ensure!(
        matches!(path.symlink_metadata(),Err(e) if e.kind()==io::ErrorKind::NotFound),
        "destination exists or is inaccessible: {path:?}; choose a new path with -o"
    );
    Ok(path)
}

fn publish(from: &Path, to: &Path) -> Result<()> {
    check_interrupt()?;
    let a = CString::new(from.as_os_str().as_bytes())?;
    let b = CString::new(to.as_os_str().as_bytes())?;
    // Both strings live through the syscall. Never fall back to check-then-rename.
    #[cfg(target_os = "macos")]
    let rc = unsafe { libc::renamex_np(a.as_ptr(), b.as_ptr(), libc::RENAME_EXCL) };
    #[cfg(target_os = "linux")]
    let rc = unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            libc::AT_FDCWD,
            a.as_ptr(),
            libc::AT_FDCWD,
            b.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    if rc != 0 {
        return Err(io::Error::last_os_error()).context("publishing without overwrite");
    }
    File::open(to.parent().unwrap())?
        .sync_all()
        .context("output published but parent sync failed")?;
    Ok(())
}

fn stage(dest: &Path) -> Result<tempfile::TempDir> {
    // Let TempDir clean up even when the terminal interrupts age mid-stream.
    for sig in [libc::SIGINT, libc::SIGHUP, libc::SIGTERM] {
        // SAFETY: the handler only sets a lock-free flag; exec resets it in age.
        if unsafe { libc::signal(sig, interrupt as *const () as libc::sighandler_t) }
            == libc::SIG_ERR
        {
            return Err(io::Error::last_os_error().into());
        }
    }
    Ok(tempfile::Builder::new()
        .prefix(".lkr-")
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in(dest.parent().unwrap())?)
}

#[derive(PartialEq, Eq)]
struct Stamp {
    dev: u64,
    ino: u64,
    directory: bool,
    size: u64,
    changed: (i64, i64),
    modified: (i64, i64),
}

impl From<Metadata> for Stamp {
    fn from(m: Metadata) -> Self {
        Self {
            dev: m.dev(),
            ino: m.ino(),
            directory: m.is_dir(),
            size: m.len(),
            changed: (m.ctime(), m.ctime_nsec()),
            modified: (m.mtime(), m.mtime_nsec()),
        }
    }
}

fn snapshot(root: &Path) -> Result<Vec<(PathBuf, Stamp)>> {
    let mut result = Vec::new();
    let dev = root.symlink_metadata()?.dev();
    for entry in WalkDir::new(root)
        .follow_root_links(false)
        .contents_first(true)
        .sort_by_file_name()
    {
        let entry = entry?;
        let meta = entry.path().symlink_metadata()?;
        ensure!(
            meta.dev() == dev
                && (meta.is_dir() || (meta.is_file() || meta.is_symlink()) && meta.nlink() == 1),
            "refusing hard link, mount or special file: {:?}",
            entry.path()
        );
        result.push((entry.into_path(), meta.into()));
    }
    Ok(result)
}

fn remove_verified(entries: Vec<(PathBuf, Stamp)>) -> Result<()> {
    // Unlink only compared entries, leaves first. Never recursively sweep up new files.
    for (path, old) in entries {
        check_interrupt()?;
        let now = Stamp::from(path.symlink_metadata()?);
        if old.directory {
            ensure!(
                now.directory && (old.dev, old.ino) == (now.dev, now.ino),
                "directory changed: {path:?}"
            );
            fs::remove_dir(path)?;
        } else {
            ensure!(now == old, "file changed: {path:?}");
            fs::remove_file(path)?;
        }
    }
    Ok(())
}

pub fn lock(
    path: &Path,
    source: &Source,
    recipients: Option<&Path>,
    remove: bool,
    cfg: &Value,
) -> Result<()> {
    // lstat("link/") follows the link. Resolve only its parent, then check the leaf.
    let name = path
        .file_name()
        .context("expected a named file or directory")?;
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let root = parent.canonicalize()?.join(name);
    ensure!(!root.symlink_metadata()?.is_symlink(), "refusing a symlink");
    let root = root.canonicalize()?;
    let dest = target(&source.path)?;
    ensure!(!dest.starts_with(&root), "output cannot be inside input");
    if remove {
        let home = PathBuf::from(env::var_os("HOME").context("missing HOME")?).canonicalize()?;
        ensure!(
            !home.starts_with(&root) && !env::current_dir()?.canonicalize()?.starts_with(&root),
            "refusing to remove home, current directory or an ancestor"
        );
        if let Some(id) = crypto::identity(source, cfg)? {
            let id = id
                .canonicalize()
                .context("cannot open verification identity")?;
            ensure!(!id.starts_with(&root), "identity must be outside plaintext");
        }
    }
    let before = snapshot(&root)?;
    let tmp = stage(&dest)?;
    let staged = tmp.path().join("ciphertext");
    let file = File::create_new(&staged)?;
    file.set_permissions(fs::Permissions::from_mode(0o600))?;
    crypto::encrypt(&root, recipients, file.try_clone()?)?;
    file.sync_all()?;
    check_interrupt()?;
    let encrypted = Stamp::from(file.metadata()?);
    if remove {
        eprintln!("Decrypting for verification before removing plaintext...");
        let check = Source {
            path: staged.clone(),
            identity: source.identity.clone(),
            configured: source.configured,
            rbw: false,
            passphrase: source.passphrase,
        };
        crypto::decrypt(&check, cfg, |input| archive::compare(input, &root))
            .context("verification failed; original retained")?;
    }
    ensure!(
        snapshot(&root)? == before,
        "input changed; original retained"
    );
    ensure!(
        Stamp::from(staged.symlink_metadata()?) == encrypted,
        "staged archive changed"
    );
    publish(&staged, &dest)?;
    if remove {
        ensure!(
            Stamp::from(file.metadata()?) == Stamp::from(dest.symlink_metadata()?),
            "archive changed; plaintext retained"
        );
        remove_verified(before).with_context(|| {
            format!("verified archive at {dest:?}; plaintext cleanup incomplete")
        })?;
    }
    Ok(())
}

pub fn unlock(source: &Source, output: &Path, cfg: &Value) -> Result<()> {
    let dest = target(output)?;
    let tmp = stage(&dest)?;
    let staged = tmp.path().join("plaintext");
    crypto::decrypt(source, cfg, |input| archive::restore(input, &staged))?;
    publish(&staged, &dest)
}
