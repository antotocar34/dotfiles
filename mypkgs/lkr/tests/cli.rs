use std::{
    fs,
    os::unix::fs::{symlink, PermissionsExt},
    path::Path,
    process::{Command, Output},
};
use tempfile::{tempdir, TempDir};

struct Test(TempDir);

impl Test {
    fn new() -> Self {
        let t = Test(tempdir().unwrap());
        t.keys("key", "pub");
        t
    }
    fn keys(&self, secret: &str, public: &str) {
        let gen = Command::new("age-keygen")
            .current_dir(self.0.path())
            .args(["-o", secret])
            .output()
            .unwrap();
        assert!(gen.status.success());
        let output = Command::new("age-keygen")
            .current_dir(self.0.path())
            .args(["-y", secret])
            .output()
            .unwrap();
        assert!(output.status.success());
        fs::write(self.path(public), output.stdout).unwrap();
    }
    fn path(&self, name: &str) -> std::path::PathBuf {
        self.0.path().join(name)
    }
    fn run(&self, args: &[&str], success: bool) -> Output {
        let out = Command::new(env!("CARGO_BIN_EXE_lkr"))
            .current_dir(self.0.path())
            .env("HOME", self.0.path())
            .args(args)
            .output()
            .unwrap();
        assert_eq!(
            out.status.success(),
            success,
            "{args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert!(!fs::read_dir(self.0.path()).unwrap().any(|p| p
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".lkr-")));
        out
    }
}

#[test]
fn incomplete_profile_fails_closed_but_explicit_keys_still_work() {
    let t = Test::new();
    let profile = t.path(".config/lkr/touchid");
    fs::create_dir_all(&profile).unwrap();
    fs::copy(t.path("key"), profile.join("identity")).unwrap();
    fs::copy(t.path("pub"), profile.join("recipients")).unwrap();
    fs::write(t.path("doc"), "fixture").unwrap();
    t.run(&["lock", "doc"], false);
    assert!(!t.path("doc.locked").exists());
    t.run(&["lock", "doc", "-R", "pub"], true);
    t.run(&["verify", "doc.locked"], true);
    t.keys("other", "other.pub");
    t.run(&["verify", "doc.locked", "-i", "other"], false);
}

#[test]
fn project_links_round_trip_without_touching_targets() {
    let t = Test::new();
    let root = t.path("project.private");
    fs::create_dir_all(root.join(".venv/bin")).unwrap();
    fs::write(root.join("AGENTS.md"), "guide").unwrap();
    let python = t.path(&"x".repeat(120));
    fs::write(&python, "external").unwrap();
    let redundant = format!("a{}b", "/".repeat(120));
    let links = [
        ("long", Path::new(&redundant)),
        ("CLAUDE.md", Path::new("./AGENTS.md")),
        (".venv/bin/python", python.as_path()),
        ("dangling", Path::new("../missing")),
        ("cycle", Path::new(".")),
    ];
    for (name, target) in links {
        symlink(target, root.join(name)).unwrap();
    }
    t.run(
        &["l", "-r", "project.private", "-R", "pub", "-i", "key"],
        true,
    );
    assert!(!root.exists());
    assert_eq!(fs::read(&python).unwrap(), b"external");
    t.run(&["u", "project.locked", "-i", "key"], true);
    for (name, target) in links {
        assert_eq!(
            root.join(name).read_link().unwrap().as_os_str(),
            target.as_os_str()
        );
    }
    let verify = [
        "verify",
        "project.locked",
        "-i",
        "key",
        "--against",
        "project.private",
    ];
    t.run(&verify, true);
    fs::remove_file(root.join("CLAUDE.md")).unwrap();
    symlink("AGENTS.md", root.join("CLAUDE.md")).unwrap();
    t.run(&verify, false);
}

#[test]
fn verified_removal_then_restore_and_edit() {
    let t = Test::new();
    fs::create_dir_all(t.path("my docs.private/empty")).unwrap();
    let path = t.path("my docs.private/.data");
    let bytes = vec![17; 210_001];
    fs::write(&path, &bytes).unwrap();
    t.run(
        &["l", "my docs.private", "-R", "pub", "-i", "key", "-r"],
        true,
    );
    assert!(!t.path("my docs.private").exists());
    assert_eq!(
        t.path("my docs.locked")
            .metadata()
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    t.run(&["peek", "my docs.locked", "-i", "key"], false);
    t.run(&["u", "my docs.locked", "-i", "key"], true);
    assert_eq!(fs::read(&path).unwrap(), bytes);
    assert!(t.path("my docs.private/empty").is_dir());
    assert!(t.path("my docs.locked").is_file());
    let compare = [
        "verify",
        "my docs.locked",
        "-i",
        "key",
        "--against",
        "my docs.private",
    ];
    t.run(&compare, true);
    fs::write(&path, vec![18; 210_001]).unwrap();
    t.run(&compare, false);
    t.run(&["unlock", "my docs.locked", "-i", "key"], false);
    t.run(
        &[
            "lock",
            "my docs.private",
            "-R",
            "pub",
            "-i",
            "key",
            "--remove",
        ],
        false,
    );
    assert_eq!(fs::read(path).unwrap(), vec![18; 210_001]);
}

#[test]
fn wrong_identity_and_bad_final_tag_never_publish() {
    let t = Test::new();
    t.keys("other", "other.pub");
    let data = vec![42; 210_001];
    fs::write(t.path("notes"), &data).unwrap();
    t.run(
        &["lock", "notes", "-R", "pub", "--remove", "-i", "other"],
        false,
    );
    assert!(!t.path("notes.locked").exists());
    t.run(&["lock", "notes", "-R", "pub"], true);
    assert_eq!(fs::read(t.path("notes")).unwrap(), data);
    let peek = ["peek", "notes.locked", "-i", "key"];
    assert_eq!(t.run(&peek, true).stdout, data);
    let mut enc = fs::read(t.path("notes.locked")).unwrap();
    *enc.last_mut().unwrap() ^= 1;
    fs::write(t.path("notes.locked"), enc).unwrap();
    assert!(t.run(&peek, false).stdout.is_empty());
    t.run(&["unlock", "notes.locked", "-i", "key"], false);
    assert!(!t.path("notes.private").exists());
    assert!(t.path("notes.locked").is_file());
}

#[test]
fn links_and_nested_output_are_refused() {
    let t = Test::new();
    fs::create_dir(t.path("docs")).unwrap();
    symlink("docs", t.path("alias")).unwrap();
    for name in ["alias", "alias/", "alias/."] {
        t.run(&["lock", name, "-R", "pub", "-o", "new"], false);
    }
    t.run(&["lock", "docs", "-R", "pub", "-o", "alias/archive"], false);
    symlink("missing", t.path("docs.locked")).unwrap();
    t.run(&["lock", "docs", "-R", "pub"], false);
    assert_eq!(
        t.path("docs.locked").read_link().unwrap(),
        Path::new("missing")
    );
    assert!(!t.path("missing").exists());
}

#[test]
fn configured_suffixes_and_identity() {
    let t = Test::new();
    t.run(&["generate-config"], true);
    let config = t.path(".config/lkr/config.json");
    fs::write(&config,r#"{"LOCKED_EXTENSION":"lkr","UNLOCKED_EXTENSION":"priv","PUBLIC_KEY":"pub","PRIVATE_KEY_ENCRYPTED":"key"}"#).unwrap();
    t.run(&["generate-config"], false);
    fs::write(t.path("a.priv"), "test").unwrap();
    t.run(&["lock", "--configured", "--remove", "a.priv"], true);
    t.run(&["verify", "--configured", "a.lkr"], true);
    t.run(&["unlock", "--configured", "a.lkr"], true);
    assert_eq!(fs::read(t.path("a.priv")).unwrap(), b"test");
}
