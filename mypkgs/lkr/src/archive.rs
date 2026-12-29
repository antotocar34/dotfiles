//! Streaming, single-tree tar archives. The caller owns the private staging
//! directory and must discard it on any error, including a late reader error.
use anyhow::{bail, ensure, Context, Result};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString, OsStr, OsString};
use std::fs::{DirBuilder, File, Metadata, OpenOptions, Permissions};
use std::io::{self, Read, Write};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::io::{AsRawFd, FromRawFd};
use std::path::{Path, PathBuf};
use std::time::{Duration, UNIX_EPOCH};
use tar::{Archive, Builder, EntryType, Header};

// Resolve the caller's parent once. Every component *within* the source
// tree is opened relative to a pinned directory, never via a symlink.
struct Source {
    parent: File,
    name: PathBuf,
    device: u64,
    #[cfg(target_os = "linux")]
    mount: u64,
}

#[cfg(target_os = "linux")]
fn mount_id(file: &File) -> Result<u64> {
    // st_dev alone doesn't distinguish a bind mount.
    let info = std::fs::read_to_string(format!("/proc/self/fdinfo/{}", file.as_raw_fd()))?;
    Ok(info
        .lines()
        .find_map(|s| s.strip_prefix("mnt_id:"))
        .context("cannot identify source mount")?
        .trim()
        .parse()?)
}

#[cfg(target_os = "macos")]
fn check_fork(file: &File) -> Result<()> {
    // SAFETY: querying length only; no output buffer is passed.
    let len = unsafe {
        libc::fgetxattr(
            file.as_raw_fd(),
            c"com.apple.ResourceFork".as_ptr(),
            std::ptr::null_mut(),
            0,
            0,
            0,
        )
    };
    if len < 0 {
        let err = io::Error::last_os_error();
        if !matches!(err.raw_os_error(), Some(libc::ENOATTR | libc::ENOTSUP)) {
            return Err(err.into());
        }
    }
    ensure!(len <= 0, "cannot archive a nonempty macOS resource fork");
    Ok(())
}

enum Node {
    File(File),
    Link(OsString),
}

fn read_link(parent: &File, name: &CStr) -> Result<OsString> {
    let mut bytes = vec![0u8; 256];
    loop {
        // SAFETY: the descriptor and name are live, and the buffer has len writable bytes.
        let n = unsafe {
            libc::readlinkat(
                parent.as_raw_fd(),
                name.as_ptr(),
                bytes.as_mut_ptr().cast(),
                bytes.len(),
            )
        };
        if n < 0 {
            return Err(io::Error::last_os_error().into());
        }
        if (n as usize) < bytes.len() {
            bytes.truncate(n as usize);
            return Ok(OsString::from_vec(bytes));
        }
        ensure!(bytes.len() < 65536, "symlink target too long");
        bytes.resize(bytes.len() * 2, 0);
    }
}

impl Source {
    fn new(root: &Path) -> Result<Self> {
        let name = PathBuf::from(root.file_name().context("missing source name")?);
        let parent = root
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        let parent = File::open(parent)?;
        Ok(Self {
            device: parent.metadata()?.dev(),
            #[cfg(target_os = "linux")]
            mount: mount_id(&parent)?,
            parent,
            name,
        })
    }

    fn open(&self, relative: &Path) -> Result<Node> {
        let mut file = self.parent.try_clone()?;
        let mut parts = self.name.iter().chain(relative.iter()).peekable();
        while let Some(component) = parts.next() {
            let name = CString::new(component.as_bytes())?;
            // Reject devices before opening them. Recheck the opened file
            // below in case the directory changed after fstatat.
            let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
            // SAFETY: the name and descriptor are live, and fstatat initializes
            // the entire stat structure on success.
            let mode = unsafe {
                if libc::fstatat(
                    file.as_raw_fd(),
                    name.as_ptr(),
                    st.as_mut_ptr(),
                    libc::AT_SYMLINK_NOFOLLOW,
                ) != 0
                {
                    return Err(io::Error::last_os_error().into());
                }
                st.assume_init().st_mode & libc::S_IFMT
            };
            if mode == libc::S_IFLNK && parts.peek().is_none() && !relative.as_os_str().is_empty() {
                return Ok(Node::Link(read_link(&file, &name)?));
            }
            ensure!(
                matches!(mode, libc::S_IFREG | libc::S_IFDIR),
                "unsupported link or special file"
            );
            let flags = libc::O_RDONLY
                | libc::O_NOFOLLOW
                | libc::O_CLOEXEC
                | libc::O_NONBLOCK
                | libc::O_NOCTTY;
            // SAFETY: live directory fd, one NUL-terminated name, no O_CREAT.
            let fd = unsafe { libc::openat(file.as_raw_fd(), name.as_ptr(), flags) };
            if fd < 0 {
                return Err(io::Error::last_os_error().into());
            }
            // SAFETY: openat returned a new owned descriptor.
            file = unsafe { File::from_raw_fd(fd) };
            ensure!(
                file.metadata()?.dev() == self.device,
                "source crosses a mount"
            );
            #[cfg(target_os = "linux")]
            ensure!(mount_id(&file)? == self.mount, "source crosses a mount");
        }
        let meta = file.metadata()?;
        ensure!(meta.is_dir() || meta.is_file(), "unsupported special file");
        ensure!(meta.is_dir() || meta.nlink() == 1, "hard-linked file");
        #[cfg(target_os = "macos")]
        check_fork(&file)?;
        Ok(Node::File(file))
    }
}

fn unchanged(before: &Metadata, after: &Metadata) -> Result<()> {
    ensure!(
        before.dev() == after.dev()
            && before.ino() == after.ino()
            && before.len() == after.len()
            && before.mtime() == after.mtime()
            && before.mtime_nsec() == after.mtime_nsec()
            && before.ctime() == after.ctime()
            && before.ctime_nsec() == after.ctime_nsec(),
        "source changed while reading"
    );
    Ok(())
}

fn children(file: &File, relative: &Path) -> Result<Vec<PathBuf>> {
    // read_dir(path) would resolve every ancestor again, following symlinks.
    struct Dir(*mut libc::DIR);
    impl Drop for Dir {
        fn drop(&mut self) {
            // SAFETY: Dir owns a successful fdopendir result.
            unsafe {
                libc::closedir(self.0);
            }
        }
    }
    let fd = file.try_clone()?;
    // SAFETY: fdopendir takes ownership of this descriptor on success only.
    let dir = unsafe { libc::fdopendir(fd.as_raw_fd()) };
    if dir.is_null() {
        return Err(io::Error::last_os_error().into());
    }
    std::mem::forget(fd);
    let dir = Dir(dir);
    let mut entries = Vec::new();
    loop {
        // SAFETY: readdir's pointer stays valid until the next call on this
        // private stream. Copy each name before advancing.
        let name = unsafe {
            #[cfg(target_os = "linux")]
            let errno = libc::__errno_location();
            #[cfg(target_os = "macos")]
            let errno = libc::__error();
            *errno = 0;
            let item = libc::readdir(dir.0);
            if item.is_null() {
                if *errno != 0 {
                    return Err(io::Error::last_os_error().into());
                }
                break;
            }
            CStr::from_ptr(std::ptr::addr_of!((*item).d_name).cast()).to_bytes()
        };
        if name != b"." && name != b".." {
            entries.push(relative.join(OsStr::from_bytes(name)));
        }
    }
    Ok(entries)
}

pub fn pack(root: &Path, out: impl Write) -> Result<()> {
    let source = Source::new(root)?;
    let mut tar = Builder::new(out);
    let mut pending = vec![PathBuf::new()];
    while let Some(path) = pending.pop() {
        let node = source
            .open(&path)
            .with_context(|| format!("cannot archive {}", root.join(&path).display()))?;
        let mut header = Header::new_gnu();
        let mut name = source.name.clone();
        if !path.as_os_str().is_empty() {
            name.push(&path);
        }
        let mut file = match node {
            Node::Link(target) => {
                header.set_entry_type(EntryType::Symlink);
                header.set_size(0);
                header.set_mode(0o777);
                header.set_mtime(0);
                let mut bytes = target.into_vec();
                if bytes.len() > header.as_old().linkname.len() {
                    // append_link can normalize redundant slashes before checking length.
                    // Emit the literal bytes in a GNU long-link record instead.
                    bytes.push(0);
                    let mut long = Header::new_gnu();
                    long.set_entry_type(EntryType::GNULongLink);
                    long.set_size(bytes.len() as u64);
                    long.set_mode(0o644);
                    long.set_mtime(0);
                    tar.append_data(&mut long, "@LongLink", bytes.as_slice())?;
                } else {
                    header.set_link_name_literal(bytes)?;
                }
                tar.append_data(&mut header, name, io::empty())?;
                continue;
            }
            Node::File(file) => file,
        };
        let meta = file.metadata()?;
        header.set_mode(meta.mode() & 0o777);
        header.set_mtime(meta.mtime().max(0) as u64);
        if meta.is_dir() {
            header.set_entry_type(EntryType::Directory);
            header.set_size(0);
            tar.append_data(&mut header, name, io::empty())?;
            pending.extend(children(&file, &path)?);
        } else {
            header.set_entry_type(EntryType::Regular);
            header.set_size(meta.len());
            let mut bytes = (&mut file).take(meta.len());
            tar.append_data(&mut header, name, &mut bytes)?;
            ensure!(bytes.limit() == 0, "source file shrank");
        }
        unchanged(&meta, &file.metadata()?)?;
    }
    tar.finish()?;
    Ok(())
}

struct Member {
    relative: PathBuf,
    link: Option<OsString>,
    dir: bool,
    size: u64,
    executable: bool,
    mtime: u64,
}

// tar accepts EOF in lieu of an end marker, and stops on the first zero
// block. Track its exact stopping point and read through the outer EOF.
struct Count<R> {
    input: R,
    read: u64,
}

impl<R: Read> Read for Count<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.input.read(buf)?;
        self.read += n as u64;
        Ok(n)
    }
}

fn visit(
    input: impl Read,
    mut handle: impl FnMut(&Member, &mut dyn Read) -> Result<()>,
) -> Result<()> {
    let mut archive = Archive::new(Count { input, read: 0 });
    let mut base = None;
    let mut seen = HashMap::new();
    let mut end = 0;
    for item in archive.entries()? {
        let mut entry = item?;
        let header = entry.header();
        let dir = match header.entry_type() {
            EntryType::Directory => true,
            EntryType::Regular | EntryType::Symlink => false,
            _ => bail!("unsupported tar entry (hard links and special files are forbidden)"),
        };
        let size = entry.size();
        let link = if header.entry_type() == EntryType::Symlink {
            ensure!(base.is_some() && size == 0, "invalid symlink entry");
            let target = entry.link_name_bytes().context("missing symlink target")?;
            ensure!(
                !target.is_empty() && !target.contains(&0),
                "invalid symlink target"
            );
            Some(OsString::from_vec(target.into_owned()))
        } else {
            ensure!(entry.link_name_bytes().is_none(), "unexpected link target");
            None
        };
        ensure!(!dir || size == 0, "directory has data");
        end = entry
            .raw_file_position()
            .checked_add(
                size.div_ceil(512)
                    .checked_mul(512)
                    .context("archive too large")?,
            )
            .and_then(|n| n.checked_add(1024))
            .context("archive too large")?;
        let path = entry.path()?;
        let bytes = path.as_os_str().as_bytes();
        let components = bytes.strip_prefix(b"/").unwrap_or(bytes);
        let components = if dir {
            components.strip_suffix(b"/").unwrap_or(components)
        } else {
            components
        };
        ensure!(
            !bytes.contains(&0)
                && components
                    .split(|&b| b == b'/')
                    .all(|s| !s.is_empty() && s != b"." && s != b".."),
            "invalid tar path"
        );
        if base.is_none() {
            ensure!(
                path.is_absolute() || path.components().count() == 1,
                "missing archive root"
            );
        }
        let base = base.get_or_insert_with(|| path.to_path_buf());
        let relative = path
            .strip_prefix(base.as_path())
            .context("multiple archive roots")?
            .to_path_buf();
        if let Some(parent) = relative.parent() {
            ensure!(
                seen.get(parent) == Some(&true),
                "missing directory in archive"
            );
        }
        ensure!(
            seen.insert(relative.clone(), dir).is_none(),
            "duplicate archive path"
        );
        let member = Member {
            relative,
            link,
            dir,
            size,
            executable: header.mode()? & 0o111 != 0,
            mtime: header.mtime()?,
        };
        handle(&member, &mut entry)?;
    }
    ensure!(base.is_some(), "empty archive");
    let mut stream = archive.into_inner();
    ensure!(stream.read == end - 512, "missing tar end marker");
    let mut buf = [0; 8192];
    loop {
        let n = stream.read(&mut buf)?;
        if n == 0 {
            break;
        }
        ensure!(buf[..n].iter().all(|&b| b == 0), "data after archive");
    }
    ensure!(
        stream.read >= end && stream.read % 512 == 0,
        "incomplete tar padding"
    );
    Ok(())
}

fn copy(input: &mut dyn Read, out: &mut impl Write, size: u64) -> Result<()> {
    ensure!(io::copy(input, out)? == size, "truncated archive member");
    Ok(())
}

fn set_time(file: &File, seconds: u64) -> Result<()> {
    let time = UNIX_EPOCH
        .checked_add(Duration::from_secs(seconds))
        .context("invalid modification time")?;
    file.set_modified(time)?;
    Ok(())
}

pub fn restore(input: impl Read, dest: &Path) -> Result<()> {
    let mut directories = Vec::new();
    let mut links = Vec::new();
    visit(input, |member, data| {
        let path = if member.relative.as_os_str().is_empty() {
            dest.to_path_buf()
        } else {
            dest.join(&member.relative)
        };
        if let Some(target) = &member.link {
            links.push((target.clone(), path));
        } else if member.dir {
            DirBuilder::new().mode(0o700).create(&path)?;
            directories.push((path, member.mtime));
        } else {
            let mut file = OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .open(path)?;
            copy(data, &mut file, member.size)?;
            if member.executable {
                file.set_permissions(Permissions::from_mode(0o700))?;
            }
            set_time(&file, member.mtime)?;
            file.sync_all()?;
        }
        Ok(())
    })?;
    // No archive file is ever written through a restored link. The visitor
    // requires every parent to be a previously declared real directory.
    for (target, path) in links {
        std::os::unix::fs::symlink(target, path)?;
    }
    for (path, mtime) in directories.into_iter().rev() {
        set_time(&File::open(path)?, mtime)?;
    }
    Ok(())
}

pub fn compare(input: impl Read, root: &Path) -> Result<()> {
    let source = Source::new(root)?;
    let mut pending = HashSet::from([PathBuf::new()]);
    let mut checked = Vec::new();
    visit(input, |member, data| {
        let path = &member.relative;
        ensure!(pending.remove(path), "archive has an unexpected entry");
        let mut file = match (source.open(path)?, &member.link) {
            (Node::Link(actual), Some(expected)) => {
                ensure!(&actual == expected, "symlink target changed");
                return Ok(());
            }
            (Node::File(file), None) => file,
            _ => bail!("source type changed"),
        };
        let meta = file.metadata()?;
        ensure!(meta.is_dir() == member.dir, "source type changed");
        if member.dir {
            pending.extend(children(&file, path)?);
        } else {
            ensure!(meta.len() == member.size, "source size changed");
            ensure!(
                (meta.mode() & 0o111 != 0) == member.executable,
                "executable flag changed"
            );
            let mut a = [0; 16384];
            let mut b = [0; 16384];
            let mut left = member.size;
            while left > 0 {
                let n = left.min(a.len() as u64) as usize;
                file.read_exact(&mut a[..n])?;
                data.read_exact(&mut b[..n])?;
                ensure!(a[..n] == b[..n], "source contents changed");
                left -= n as u64;
            }
        }
        checked.push((path.clone(), meta));
        Ok(())
    })?;
    ensure!(pending.is_empty(), "archive is missing source entries");
    for (path, before) in checked {
        let Node::File(file) = source.open(&path)? else {
            bail!("source type changed")
        };
        unchanged(&before, &file.metadata()?)?;
    }
    Ok(())
}

pub fn validate(input: impl Read) -> Result<()> {
    visit(input, |member, data| {
        copy(data, &mut io::sink(), member.size)
    })
}

pub fn peek(input: impl Read, mut out: impl Write) -> Result<()> {
    visit(input, |member, data| {
        ensure!(!member.dir, "peek requires a single file");
        copy(data, &mut out, member.size)
    })?;
    out.flush()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::symlink;
    use tempfile::tempdir;

    fn fixture(entries: &[(&str, EntryType)]) -> Vec<u8> {
        let mut tar = Builder::new(Vec::new());
        for &(name, kind) in entries {
            let mut header = Header::new_gnu();
            header.as_mut_bytes()[..name.len()].copy_from_slice(name.as_bytes());
            header.set_entry_type(kind);
            header.set_mtime(42);
            header.set_mode(0o755);
            header.set_size(0);
            header.set_cksum();
            tar.append(&header, io::empty()).unwrap();
        }
        tar.into_inner().unwrap()
    }

    #[test]
    fn nested_tree_roundtrip_and_changes() -> Result<()> {
        let tmp = tempdir()?;
        let root = tmp.path().join("original");
        let dest = tmp.path().join("renamed");
        fs::create_dir_all(root.join("empty"))?;
        let name = "x".repeat(120);
        fs::write(root.join(&name), b"hello")?;
        fs::set_permissions(root.join(&name), Permissions::from_mode(0o755))?;
        let mut tar = Vec::new();
        pack(&root, &mut tar)?;
        validate(&tar[..])?;
        compare(&tar[..], &root)?;
        assert!(peek(&tar[..], io::sink()).is_err());
        restore(&tar[..], &dest)?;
        assert!(restore(&tar[..], &dest).is_err());
        compare(&tar[..], &dest)?;
        assert_eq!(dest.join(&name).metadata()?.mode() & 0o777, 0o700);
        assert_eq!(dest.metadata()?.mtime(), root.metadata()?.mtime());
        fs::write(dest.join("extra"), b"")?;
        assert!(compare(&tar[..], &dest).is_err());
        fs::remove_file(dest.join("extra"))?;
        fs::write(dest.join(&name), b"HELLO")?;
        assert!(compare(&tar[..], &dest).is_err());
        fs::write(dest.join(&name), b"hello")?;
        fs::remove_dir(dest.join("empty"))?;
        assert!(compare(&tar[..], &dest).is_err());
        Ok(())
    }

    #[test]
    fn single_file_requires_complete_stream() -> Result<()> {
        let tmp = tempdir()?;
        let file = tmp.path().join("file");
        fs::write(&file, b"hello")?;
        let mut tar = Vec::new();
        pack(&file, &mut tar)?;
        let mut data = Vec::new();
        peek(&tar[..], &mut data)?;
        assert_eq!(data, b"hello");
        assert!(restore(&tar[..], &file).is_err());
        for n in [0, 514, 1024, 1536, tar.len() - 1] {
            assert!(validate(&tar[..n]).is_err(), "accepted {n} bytes");
        }
        tar.extend_from_slice(&[0; 512]);
        validate(&tar[..])?;
        struct LateError;
        impl Read for LateError {
            fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
                Err(io::Error::other("outer reader failed at EOF"))
            }
        }
        assert!(validate(tar.as_slice().chain(LateError)).is_err());
        tar.push(1);
        assert!(validate(&tar[..]).is_err());
        Ok(())
    }

    #[test]
    fn remaps_legacy_paths_and_rejects_ambiguous_trees() -> Result<()> {
        use EntryType::{Directory, Link, Regular, Symlink};
        let tmp = tempdir()?;
        let dest = tmp.path().join("new");
        let tar = fixture(&[("/old/root/", Directory), ("/old/root/child", Regular)]);
        restore(&tar[..], &dest)?;
        assert_eq!(dest.join("child").metadata()?.mtime(), 42);
        for entry in [
            ("/old/root/../escape", Regular),
            ("/old/root2", Regular),
            ("/old/root", Directory),
            ("relative", Regular),
            ("/old/root/child", Link),
            ("/old/root/child", Symlink),
            ("/old/root/missing/child", Regular),
        ] {
            assert!(validate(&fixture(&[("/old/root/", Directory), entry])[..]).is_err());
        }
        Ok(())
    }

    #[test]
    fn never_restores_a_file_through_a_symlink() -> Result<()> {
        let tmp = tempdir()?;
        let mut tar = Builder::new(Vec::new());
        let mut h = Header::new_gnu();
        h.set_size(0);
        h.set_mode(0o700);
        h.set_mtime(0);
        h.set_entry_type(EntryType::Directory);
        tar.append_data(&mut h, "root", io::empty())?;
        h.set_entry_type(EntryType::Symlink);
        tar.append_link(&mut h, "root/link", tmp.path())?;
        h.set_entry_type(EntryType::Regular);
        h.set_link_name_literal(b"")?;
        tar.append_data(&mut h, "root/link/escaped", io::empty())?;
        let data = tar.into_inner()?;
        assert!(restore(&data[..], &tmp.path().join("restored")).is_err());
        assert!(!tmp.path().join("escaped").exists());
        Ok(())
    }

    #[test]
    fn rejects_root_symlinks_hard_links_and_special_files() -> Result<()> {
        let tmp = tempdir()?;
        let file = tmp.path().join("file");
        let link = tmp.path().join("link");
        fs::write(&file, b"data")?;
        symlink(&file, &link)?;
        assert!(pack(&link, io::sink()).is_err());
        pack(tmp.path(), io::sink())?;
        fs::remove_file(&link)?;
        fs::hard_link(&file, &link)?;
        assert!(pack(&file, io::sink()).is_err());
        let _listener = std::os::unix::net::UnixListener::bind(tmp.path().join("sock"))?;
        assert!(pack(&tmp.path().join("sock"), io::sink()).is_err());
        Ok(())
    }
}
