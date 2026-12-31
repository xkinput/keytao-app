//! End-to-end deployment, Lua filter, and leveldb user dictionary verification
//! below a directory containing characters outside both CP1252 and CP936 (`用户 𠮷`).

use keytao_core::ImeRuntime;
use std::path::PathBuf;

const SCHEMA_ID: &str = "keytao_non_ansi";

fn scratch_root() -> PathBuf {
    let unique = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_nanos())
        .unwrap_or_default();
    std::env::temp_dir().join(format!(
        "keytao-non-ansi-{}-{unique}",
        std::process::id()
    ))
}

fn type_keys(session: &keytao_core::ImeRuntimeSession, code: &str) -> keytao_core::ImeState {
    session.reset().unwrap();
    let mut state = keytao_core::ImeState::empty();
    for ch in code.chars() {
        state = session.process_key_result(ch as u32, 0).unwrap().state;
    }
    state
}

#[test]
fn deploy_lua_filter_and_user_dictionary_work_under_non_ansi_path() {
    let root = scratch_root();
    let base = root.join("用户 𠮷");
    let user_dir = base.join("user");
    let shared_dir = base.join("shared");
    std::fs::create_dir_all(&user_dir).unwrap();
    std::fs::create_dir_all(&shared_dir).unwrap();

    std::fs::write(
        shared_dir.join("default.yaml"),
        format!("config_version: \"1\"\nschema_list:\n  - schema: {SCHEMA_ID}\n"),
    )
    .unwrap();
    std::fs::write(
        user_dir.join(format!("{SCHEMA_ID}.schema.yaml")),
        format!(
            "schema:\n  \
               schema_id: {SCHEMA_ID}\n  \
               name: Non-ANSI Path Fixture\n  \
               version: \"1\"\n\
             switches:\n  \
             - name: ascii_mode\n    \
               reset: 0\n    \
               states: [ 中文, 西文 ]\n\
             engine:\n  \
               processors:\n    \
               - ascii_composer\n    \
               - speller\n    \
               - selector\n    \
               - express_editor\n  \
               segmentors:\n    \
               - ascii_segmentor\n    \
               - abc_segmentor\n    \
               - fallback_segmentor\n  \
               translators:\n    \
               - table_translator\n  \
               filters:\n    \
               - lua_filter@non_ansi_tag_filter\n    \
               - uniquifier\n\
             ascii_composer:\n  \
               good_old_caps_lock: false\n  \
               switch_key:\n    \
                 Caps_Lock: noop\n    \
                 Shift_L: noop\n    \
                 Shift_R: noop\n    \
                 Control_L: noop\n    \
                 Control_R: noop\n\
             speller:\n  \
               alphabet: 'abcdefghijklmnopqrstuvwxyz'\n  \
               initials: 'abcdefghijklmnopqrstuvwxyz'\n\
             translator:\n  \
               dictionary: {SCHEMA_ID}\n  \
               enable_completion: false\n  \
               enable_encoder: true\n  \
               enable_sentence: true\n  \
               enable_user_dict: true\n\
             menu:\n  \
               page_size: 5\n"
        ),
    )
    .unwrap();
    std::fs::write(
        user_dir.join(format!("{SCHEMA_ID}.dict.yaml")),
        format!(
            "---\n\
             name: {SCHEMA_ID}\n\
             version: \"1\"\n\
             sort: original\n\
             use_preset_vocabulary: false\n\
             ...\n\
             甲\taa\n\
             乙\taa\n"
        ),
    )
    .unwrap();
    std::fs::write(
        user_dir.join("default.custom.yaml"),
        format!("patch:\n  schema_list:\n    - schema: {SCHEMA_ID}\n"),
    )
    .unwrap();
    std::fs::write(user_dir.join("lua_marker.txt"), "non-ansi-ok\n").unwrap();
    std::fs::write(
        user_dir.join("rime.lua"),
        concat!(
            "function non_ansi_tag_filter(input, env)\n",
            "  local f = io.open(rime_api.get_user_data_dir() .. '/lua_marker.txt', 'r')\n",
            "  local tag = f and f:read('*l') or 'missing'\n",
            "  if f then f:close() end\n",
            "  for cand in input:iter() do\n",
            "    cand.comment = tag\n",
            "    yield(cand)\n",
            "  end\n",
            "end\n",
        ),
    )
    .unwrap();

    keytao_core::deploy(
        user_dir.to_string_lossy().into_owned(),
        shared_dir.to_string_lossy().into_owned(),
    )
    .unwrap();
    #[cfg(target_os = "windows")]
    keytao_core::mark_windows_rime_build_repair_complete(&user_dir).unwrap();

    let runtime = ImeRuntime::with_dirs(&user_dir, shared_dir.to_string_lossy().into_owned());
    runtime.init_without_deploy().unwrap();

    let session = runtime.create_session().unwrap();
    let initial = type_keys(&session, "aa");
    assert_eq!(
        initial
            .candidates
            .iter()
            .map(|c| c.text.as_str())
            .collect::<Vec<_>>(),
        vec!["甲", "乙"]
    );
    assert_eq!(
        initial.candidates[0].comment.as_deref(),
        Some("non-ansi-ok"),
        "Lua filter must load and read from rime_api.get_user_data_dir()"
    );

    // Select the second candidate so librime records it in the leveldb user dictionary.
    let committed = session.select_candidate_on_page(1).unwrap();
    assert_eq!(committed.committed.as_deref(), Some("乙"));
    drop(session);

    // Reopen librime and confirm the leveldb user dictionary exists and promotes the learned word.
    runtime.shutdown().unwrap();
    let userdb = user_dir.join(format!("{SCHEMA_ID}.userdb"));
    assert!(
        userdb.is_dir() && userdb.join("CURRENT").is_file(),
        "expected leveldb user dictionary at {}",
        userdb.display()
    );

    runtime.init_without_deploy().unwrap();
    let session = runtime.create_session().unwrap();
    let reopened = type_keys(&session, "aa");
    assert_eq!(reopened.candidates[0].text, "乙");
    assert_eq!(
        reopened.candidates[0].comment.as_deref(),
        Some("non-ansi-ok")
    );
    assert_eq!(
        keytao_core::list_schema_switches(&user_dir).unwrap().len(),
        1
    );

    drop(session);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(root).unwrap();
}
