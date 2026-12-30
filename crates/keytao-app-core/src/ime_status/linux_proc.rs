//! Inspects Linux `/proc` to detect whether an outdated `keytao-ime` daemon
//! belonging to the current user is still running after a package upgrade.

use std::{
    ffi::OsStr,
    fs,
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::{Path, PathBuf},
};

pub(crate) fn is_upgrade_deploy_command_line(args: &[u8]) -> bool {
    #[cfg(target_os = "linux")]
    let upgrade_subcommand = keytao_core::LINUX_UPGRADE_DEPLOY_SUBCOMMAND.as_bytes();
    #[cfg(not(target_os = "linux"))]
    let upgrade_subcommand = b"--deploy-librime-upgrade";
    args.split(|byte| *byte == 0).any(|arg| {
        arg == upgrade_subcommand
            || arg == keytao_core::deploy_child::DEPLOY_SUBCOMMAND.as_bytes()
    })
}

fn canonical_with_parent(path: &Path) -> PathBuf {
    if let Ok(canon) = fs::canonicalize(path) {
        return canon;
    }
    if let (Some(parent), Some(name)) = (path.parent(), path.file_name())
        && let Ok(canon_parent) = fs::canonicalize(parent)
    {
        return canon_parent.join(name);
    }
    path.to_path_buf()
}

fn proc_stat_state(stat_bytes: &[u8]) -> Option<u8> {
    let rparen = stat_bytes.iter().rposition(|&b| b == b')')?;
    stat_bytes[rparen + 1..]
        .iter()
        .copied()
        .find(|b| !b.is_ascii_whitespace())
}

/// Returns `true` when `proc_root` contains at least one non-zombie process
/// owned by `uid` whose executable path (stripping trailing ` (deleted)`)
/// matches `sibling_exe` and is outdated (deleted or replaced inode), AND no
/// up-to-date daemon of `uid` for `sibling_exe` is currently running.
pub(crate) fn outdated_ime_running_in(
    proc_root: &Path,
    sibling_exe: &Path,
    uid: u32,
    self_pid: u32,
) -> bool {
    let Ok(current_meta) = fs::metadata(sibling_exe) else {
        return false;
    };
    let current_id = (current_meta.dev(), current_meta.ino());
    let canonical_sibling = canonical_with_parent(sibling_exe);
    let self_mnt_ns = fs::read_link(proc_root.join("self/ns/mnt")).ok();

    let Ok(entries) = fs::read_dir(proc_root) else {
        return false;
    };
    let mut saw_outdated = false;
    for entry in entries.flatten() {
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|name| name.parse::<u32>().ok())
        else {
            continue;
        };
        if pid == self_pid {
            continue;
        }
        let pid_dir = entry.path();
        let Ok(dir_meta) = fs::metadata(&pid_dir) else {
            continue;
        };
        if !dir_meta.is_dir() || dir_meta.uid() != uid {
            continue;
        }
        if let Some(ref own_ns) = self_mnt_ns
            && let Ok(proc_ns) = fs::read_link(pid_dir.join("ns/mnt"))
            && proc_ns != *own_ns
        {
            continue;
        }
        let Ok(stat_bytes) = fs::read(pid_dir.join("stat")) else {
            continue;
        };
        let Some(state) = proc_stat_state(&stat_bytes) else {
            continue;
        };
        if matches!(state, b'Z' | b'X' | b'x') {
            continue;
        }
        if fs::read(pid_dir.join("cmdline"))
            .is_ok_and(|args| is_upgrade_deploy_command_line(&args))
        {
            continue;
        }
        let exe_link = pid_dir.join("exe");
        let Ok(raw_target) = fs::read_link(&exe_link) else {
            continue;
        };
        let raw_bytes = raw_target.as_os_str().as_bytes();
        let (stripped_bytes, marked_deleted) = match raw_bytes.strip_suffix(b" (deleted)") {
            Some(prefix) => (prefix, true),
            None => (raw_bytes, false),
        };
        let target_path = Path::new(OsStr::from_bytes(stripped_bytes));
        let same_path = target_path == sibling_exe
            || target_path == canonical_sibling
            || canonical_with_parent(target_path) == canonical_sibling;
        if !same_path {
            continue;
        }
        if marked_deleted {
            saw_outdated = true;
            continue;
        }
        let Ok(proc_meta) = fs::metadata(&exe_link) else {
            continue;
        };
        let proc_id = (proc_meta.dev(), proc_meta.ino());
        if proc_id == current_id {
            // An up-to-date daemon of this user is already running -> no hold-back.
            return false;
        }
        saw_outdated = true;
    }
    saw_outdated
}

#[cfg(target_os = "linux")]
pub(crate) fn outdated_ime_running() -> bool {
    let Ok(current_exe) = std::env::current_exe() else {
        return false;
    };
    let sibling = current_exe.with_file_name("keytao-ime");
    let uid = unsafe { libc::geteuid() };
    outdated_ime_running_in(Path::new("/proc"), &sibling, uid, std::process::id())
}

#[cfg(test)]
mod tests {
    use super::outdated_ime_running_in;
    use std::{
        fs,
        os::unix::{
            ffi::OsStrExt,
            fs::{MetadataExt, PermissionsExt, symlink},
        },
        path::{Path, PathBuf},
    };

    fn add_proc_entry(
        proc_root: &Path,
        pid: u32,
        comm: &str,
        state: char,
        exe_target: &Path,
        cmdline: &[u8],
        mnt_ns: Option<&str>,
    ) -> PathBuf {
        let dir = proc_root.join(pid.to_string());
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            dir.join("stat"),
            format!("{pid} ({comm}) {state} 1 1 1 0 -1 0 0 0 0 0\n"),
        )
        .unwrap();
        fs::write(dir.join("cmdline"), cmdline).unwrap();
        symlink(exe_target, dir.join("exe")).unwrap();
        if let Some(ns) = mnt_ns {
            fs::create_dir_all(dir.join("ns")).unwrap();
            symlink(ns, dir.join("ns/mnt")).unwrap();
        }
        dir
    }

    fn deleted_path(path: &Path) -> PathBuf {
        let mut bytes = path.as_os_str().as_bytes().to_vec();
        bytes.extend_from_slice(b" (deleted)");
        PathBuf::from(std::ffi::OsStr::from_bytes(&bytes))
    }

    #[test]
    fn outdated_ime_running_in_fake_proc_covers_all_isolation_and_daemon_cases() {
        let dir = tempfile::tempdir().unwrap();
        let bin_dir = dir.path().join("usr/lib/KeyTao");
        fs::create_dir_all(&bin_dir).unwrap();
        let sibling = bin_dir.join("keytao-ime");
        fs::write(&sibling, b"new-binary").unwrap();
        let my_uid = fs::metadata(&sibling).unwrap().uid();

        let new_proc = || {
            let p = tempfile::tempdir().unwrap();
            fs::create_dir_all(p.path().join("self/ns")).unwrap();
            symlink("mnt:[4026531840]", p.path().join("self/ns/mnt")).unwrap();
            p
        };

        // 1. Deleted binary of the same path (same user, live) -> hold back!
        {
            let proc = new_proc();
            add_proc_entry(
                proc.path(),
                1001,
                "keytao-ime",
                'S',
                &deleted_path(&sibling),
                b"/usr/lib/KeyTao/keytao-ime\0",
                Some("mnt:[4026531840]"),
            );
            assert!(outdated_ime_running_in(proc.path(), &sibling, my_uid, 9999));
        }

        // 2. Other user's outdated daemon -> must NOT hold back!
        {
            let proc = new_proc();
            add_proc_entry(
                proc.path(),
                1002,
                "keytao-ime",
                'S',
                &deleted_path(&sibling),
                b"/usr/lib/KeyTao/keytao-ime\0",
                Some("mnt:[4026531840]"),
            );
            let other_uid = my_uid.wrapping_add(1);
            assert!(!outdated_ime_running_in(proc.path(), &sibling, other_uid, 9999));
        }

        // 3. Zombie process of the same path (including parens in comm) -> must NOT hold back!
        {
            let proc = new_proc();
            add_proc_entry(
                proc.path(),
                1003,
                "keytao-ime (old)",
                'Z',
                &deleted_path(&sibling),
                b"/usr/lib/KeyTao/keytao-ime\0",
                Some("mnt:[4026531840]"),
            );
            assert!(!outdated_ime_running_in(proc.path(), &sibling, my_uid, 9999));
        }

        // 4. Other path (dev build / alternate install) -> must NOT hold back!
        {
            let proc = new_proc();
            let other_bin = dir.path().join("opt/dev/keytao-ime");
            fs::create_dir_all(other_bin.parent().unwrap()).unwrap();
            fs::write(&other_bin, b"other-binary").unwrap();
            add_proc_entry(
                proc.path(),
                1004,
                "keytao-ime",
                'S',
                &other_bin,
                b"/opt/dev/keytao-ime\0",
                Some("mnt:[4026531840]"),
            );
            add_proc_entry(
                proc.path(),
                1005,
                "keytao-ime",
                'S',
                &deleted_path(&other_bin),
                b"/opt/dev/keytao-ime\0",
                Some("mnt:[4026531840]"),
            );
            assert!(!outdated_ime_running_in(proc.path(), &sibling, my_uid, 9999));
        }

        // 5. Container paths: Flatpak/AppImage path AND different mount namespace at same path -> must NOT hold back!
        {
            let proc = new_proc();
            add_proc_entry(
                proc.path(),
                1006,
                "keytao-ime",
                'S',
                Path::new("/app/bin/keytao-ime (deleted)"),
                b"/app/bin/keytao-ime\0",
                Some("mnt:[4026531840]"),
            );
            add_proc_entry(
                proc.path(),
                1007,
                "keytao-ime",
                'S',
                &deleted_path(&sibling),
                b"/usr/lib/KeyTao/keytao-ime\0",
                Some("mnt:[4026539999]"),
            );
            assert!(!outdated_ime_running_in(proc.path(), &sibling, my_uid, 9999));
        }

        // 6. Old and new daemon together -> up-to-date daemon of this user running => NO hold-back!
        {
            let proc = new_proc();
            add_proc_entry(
                proc.path(),
                1008,
                "keytao-ime",
                'S',
                &deleted_path(&sibling),
                b"/usr/lib/KeyTao/keytao-ime\0",
                Some("mnt:[4026531840]"),
            );
            add_proc_entry(
                proc.path(),
                1009,
                "keytao-ime",
                'S',
                &sibling,
                b"/usr/lib/KeyTao/keytao-ime\0",
                Some("mnt:[4026531840]"),
            );
            assert!(!outdated_ime_running_in(proc.path(), &sibling, my_uid, 9999));
        }

        // 7. Unreadable entries (chmod 000 pid dir, missing stat, missing exe) -> skipped cleanly.
        {
            let proc = new_proc();
            let locked = proc.path().join("1010");
            fs::create_dir_all(&locked).unwrap();
            fs::write(locked.join("stat"), "1010 (keytao-ime) S 1\n").unwrap();
            symlink(deleted_path(&sibling), locked.join("exe")).unwrap();
            fs::set_permissions(&locked, fs::Permissions::from_mode(0o000)).unwrap();

            let no_stat = proc.path().join("1011");
            fs::create_dir_all(&no_stat).unwrap();
            symlink(deleted_path(&sibling), no_stat.join("exe")).unwrap();

            let no_exe = proc.path().join("1012");
            fs::create_dir_all(&no_exe).unwrap();
            fs::write(no_exe.join("stat"), "1012 (keytao-ime) S 1\n").unwrap();

            assert!(!outdated_ime_running_in(proc.path(), &sibling, my_uid, 9999));

            // Still detects a readable outdated daemon alongside unreadable entries.
            add_proc_entry(
                proc.path(),
                1013,
                "keytao-ime",
                'S',
                &deleted_path(&sibling),
                b"/usr/lib/KeyTao/keytao-ime\0",
                Some("mnt:[4026531840]"),
            );
            assert!(outdated_ime_running_in(proc.path(), &sibling, my_uid, 9999));

            // Restore permissions so tempdir cleanup succeeds.
            fs::set_permissions(&locked, fs::Permissions::from_mode(0o700)).unwrap();
        }
    }
}
