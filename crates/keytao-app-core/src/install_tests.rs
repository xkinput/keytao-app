use crate::install::prepare_protected_file_install;

#[test]
fn protected_user_file_matcher_only_matches_top_level_user_files() {
    for name in [
        "keytao.user.dict.yaml",
        "keytao.user.yaml",
        "user.yaml",
        "user_dict.txt",
        "keytao.user.remove.txt",
        "xmjd6_user.txt",
        ".keytao-sync-base-42.json",
    ] {
        assert!(crate::install::is_protected_user_file(name), "{name}");
        assert!(crate::packages::excluded_from_manifest(name), "{name}");
    }
    for name in [
        "default.custom.yaml",
        "default-custom.yaml",
        "xmjd6.custom.yaml",
        "lua/x.custom.yaml",
        "lua/keytao.user.dict.yaml",
        "User.yaml",
        "xmjd6_USER.txt",
        "keytao.dict.yaml",
        "lua/.keytao-sync-base-42.json",
        ".keytao-sync-base-42.yaml",
    ] {
        assert!(!crate::install::is_protected_user_file(name), "{name}");
    }
}

#[test]
fn sync_base_and_markers_are_never_written_by_package_install() {
    for relative in [".keytao-sync-base-42.json", "keytao.user.remove.txt"] {
        for existing in [
            Some(b"[\"saved\"]".as_slice()),
            Some(b"\xff\xfe".as_slice()),
            None,
        ] {
            let decision = prepare_protected_file_install(relative, existing);
            assert!(decision.protected);
            assert!(!decision.write);
            assert_eq!(decision.backup_name, None);
        }
    }
}

fn assert_kept(relative: &str, user: &[u8]) {
    let decision = prepare_protected_file_install(relative, Some(user));
    assert!(!decision.write);
    assert_eq!(decision.backup_name, None);
    assert_eq!(decision.log, Some(format!("[KEPT] {relative}")));
}

#[test]
fn protected_file_install_keeps_utf8_bom_dictionary() {
    assert_kept(
        "keytao.user.dict.yaml",
        b"\xef\xbb\xbf---\nname: k\n...\nword\tabcd\n",
    );
}

#[test]
fn protected_file_install_keeps_duplicate_key_settings() {
    assert_kept("x.user.yaml", b"patch:\n  a: 1\n  a: 2\n");
}

#[test]
fn protected_file_install_keeps_utf8_bom_settings() {
    assert_kept(
        "x.user.yaml",
        b"\xef\xbb\xbfcustomization:\n  v: 1\npatch:\n  a: 1\n",
    );
}

#[test]
fn protected_file_install_decides_missing_valid_and_broken_with_backup() {
    let relative = "keytao.user.dict.yaml";
    let missing = prepare_protected_file_install(relative, None);
    assert!(missing.protected && missing.write);
    assert_eq!(missing.backup_name, None);

    assert_kept(
        relative,
        b"---\nname: keytao.user\nversion: \"1\"\n...\nuser_word\tabcd\t1\n",
    );

    for broken in [b"entries: [\n".as_slice(), b"\xff\xfe".as_slice()] {
        let decision = prepare_protected_file_install(relative, Some(broken));
        assert!(decision.write);
        let backup_name = decision
            .backup_name
            .expect("Broken content must be backed up");
        assert!(
            backup_name
                .strip_prefix("keytao.user.dict.yaml.broken-")
                .unwrap()
                .parse::<u64>()
                .is_ok()
        );
        let log = decision.log.unwrap();
        assert!(log.starts_with("[BROKEN] keytao.user.dict.yaml: "));
        assert!(log.ends_with(&format!("(backup: {backup_name})")));
    }
}

#[test]
fn package_custom_yaml_replaces_the_installed_copy() {
    let decision = prepare_protected_file_install(
        "xmjd6.custom.yaml",
        Some(b"patch:\n  switches/@4/reset: 1\n"),
    );
    assert!(!decision.protected);
    assert!(decision.write);
}
