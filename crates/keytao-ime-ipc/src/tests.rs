use std::io::{self, Cursor, Read, Write};

use keytao_core::{Candidate, RIME_RELEASE_MASK};
use serde::{de::DeserializeOwned, Serialize};
use serde_json::Value;

use super::*;

fn state() -> ImeState {
    ImeState {
        preedit: "键🐱tao".into(),
        commit_preview: String::new(),
        cursor: 2,
        sel_start: 0,
        sel_end: 2,
        candidates: vec![
            Candidate {
                text: "键道".into(),
                comment: Some("输入法 🐱".into()),
                ..Candidate::default()
            },
            Candidate {
                text: "键盘".into(),
                comment: None,
                ..Candidate::default()
            },
        ],
        highlighted_candidate_index: 1,
        page_size: 5,
        page: 2,
        is_last_page: false,
        committed: Some("提交🐱".into()),
        delete_before: 0,
        replace_original: None,
        select_keys: Some("12345".into()),
        ascii_mode: false,
        switch_hint: Some("等号上屏".into()),
        chord_composer: true,
        schema_shortcuts: serde_json::from_value(serde_json::json!([{
            "key": 0x60,
            "modifiers": keytao_core::RIME_MOD_CONTROL,
            "condition": "Switcher",
        }]))
        .unwrap(),
        ai_shortcuts: serde_json::from_value(serde_json::json!([{
            "key": b'a' as u32,
            "modifiers": keytao_core::RIME_MOD_CONTROL | keytao_core::RIME_MOD_ALT,
            "condition": "Always",
        }]))
        .unwrap(),
        ai_bindings: vec![keytao_core::ai_shortcuts::ActiveAiBinding {
            action: keytao_core::ai_shortcuts::AiShortcutAction::Assistant,
            shortcut: serde_json::from_value(serde_json::json!({
                "key": b'a' as u32,
                "modifiers": keytao_core::RIME_MOD_CONTROL | keytao_core::RIME_MOD_ALT,
                "condition": "Always",
            }))
            .unwrap(),
        }],
        ai_action: Some(keytao_core::ai_shortcuts::AiShortcutAction::Assistant),
        voice_shortcut: Some(
            serde_json::from_value(serde_json::json!({
                "key": b'r' as u32,
                "modifiers": keytao_core::RIME_MOD_CONTROL | keytao_core::RIME_MOD_ALT,
                "condition": "Always",
            }))
            .unwrap(),
        ),
        voice_toggle: false,
        modifier_taps: vec![0xffe3],
        schema_id: "xmjd6".into(),
        schema_name: "星猫键道".into(),
        prediction: false,
        prediction_source: None,
        prediction_loading: false,
        cloud_start: None,
        cloud_focused: false,
    }
}

fn key_result() -> KeyProcessResult {
    KeyProcessResult {
        state: state(),
        accepted: true,
    }
}

fn assert_round_trip<T: Serialize + DeserializeOwned>(value: &T) {
    let mut bytes = Vec::new();
    write_frame(&mut bytes, value).unwrap();
    let decoded: T = read_frame(&mut Cursor::new(bytes)).unwrap();
    assert_eq!(
        serde_json::to_value(decoded).unwrap(),
        serde_json::to_value(value).unwrap()
    );
}

fn responses() -> Vec<Response> {
    vec![
        Response::HelloOk {
            protocol: PROTOCOL_VERSION,
            server_build: "server-build".into(),
        },
        Response::HelloErr("unsupported protocol".into()),
        Response::Handle {
            schema_id: "xmjd6".into(),
        },
        Response::Ok,
        Response::Key(Some(key_result())),
        Response::State(Some(state())),
        Response::CandidateWordAction(Some(keytao_core::lua_action::LuaActionRequest {
            action: "edit_code_order".into(),
            package_key: Some("local-test".into()),
            schema: Some("custom".into()),
            word: Some("键🐱".into()),
            code: Some("fy".into()),
        })),
        Response::English(Ok(state())),
        Response::Generation(u64::MAX),
        Response::DeployProgress(DeployProgress::flat(
            "keytao",
            "KeyTao",
            keytao_core::DeployStep::Compile,
            "Deploying",
        )),
        Response::Deployed(Ok(())),
        Response::Voice(VoiceView {
            epoch: 3,
            dictation: 2,
            phase: VoicePhase::Listening,
            text: "我这边大概七点".into(),
            level: 0.5,
            finished_id: Some(1),
            finished: Some("我这边大概七点到。".into()),
        }),
        Response::Err(EngineError::Busy),
    ]
}

fn raw_frame(payload: &[u8]) -> Vec<u8> {
    let mut bytes = (payload.len() as u32).to_le_bytes().to_vec();
    bytes.extend_from_slice(payload);
    bytes
}

#[test]
fn every_request_variant_round_trips() {
    let requests = vec![
        Request::Hello {
            protocol: PROTOCOL_VERSION,
            client_build: "client-build".into(),
            role: ClientRole::Ime,
            is_appcontainer: false,
        },
        Request::CreateSession,
        Request::ProcessKeys {
            keys: vec![
                (0xffe1, 0),
                (0xffe1, RIME_RELEASE_MASK),
                ('a' as u32, 0),
                ('s' as u32, 0),
                ('a' as u32, RIME_RELEASE_MASK),
                ('s' as u32, RIME_RELEASE_MASK),
            ],
        },
        Request::ProcessEnter,
        Request::SelectCandidate { index: 1 },
        Request::ChangePage { backward: true },
        Request::Reset,
        Request::GetState,
        Request::CandidateWordAction { index: 2 },
        Request::SetInputPolicy {
            policy: InputContextPolicy::sensitive(),
        },
        Request::SetEnglishMode { enabled: true },
        Request::Generation,
        Request::Deploy,
        Request::DeployPackages { plan: "[]".into() },
        Request::Shutdown,
        Request::SetContextAsciiMode {
            enabled: Some(true),
        },
        Request::SetContextAsciiMode { enabled: None },
        Request::KeyLeftToApplication {
            keysym: 0xff08,
            mask: 0x04,
        },
        Request::MarkPredictionInUse,
        Request::ForgetHabitSuggestion {
            text: "下午".into(),
        },
        Request::VoiceToggle,
        Request::VoiceCancel,
        Request::VoicePoll { ack: 9 },
    ];
    assert_eq!(requests.len(), 23);
    for (seq, message) in requests.into_iter().enumerate() {
        assert_round_trip(&Envelope {
            seq: seq as u64,
            message,
        });
    }
}

#[test]
fn every_response_variant_round_trips() {
    let responses = responses();
    assert_eq!(responses.len(), 13);
    for (seq, message) in responses.into_iter().enumerate() {
        assert_round_trip(&Envelope {
            seq: seq as u64,
            message,
        });
    }
}

#[test]
fn older_engine_states_default_to_no_chord_composer_or_shortcuts() {
    let mut value = serde_json::to_value(state()).unwrap();
    let fields = value.as_object_mut().unwrap();
    fields.remove("chord_composer");
    fields.remove("schema_shortcuts");
    fields.remove("ai_shortcuts");
    fields.remove("ai_action");
    fields.remove("voice_shortcut");
    fields.remove("voice_toggle");
    fields.remove("modifier_taps");
    fields.remove("switch_hint");
    let decoded: ImeState = serde_json::from_value(value).unwrap();
    assert!(!decoded.chord_composer);
    assert!(decoded.schema_shortcuts.is_empty());
    assert!(decoded.ai_shortcuts.is_empty());
    assert!(decoded.ai_action.is_none());
    assert!(decoded.voice_shortcut.is_none());
    assert!(!decoded.voice_toggle);
    assert!(decoded.modifier_taps.is_empty());
    assert!(decoded.switch_hint.is_none());
}

#[test]
fn hello_preserves_both_roles_and_appcontainer_flags() {
    for role in [ClientRole::Ime, ClientRole::App] {
        for is_appcontainer in [false, true] {
            assert_round_trip(&Request::Hello {
                protocol: PROTOCOL_VERSION,
                client_build: "build-🐱".into(),
                role,
                is_appcontainer,
            });
        }
    }
}

#[test]
fn frame_prefix_is_payload_byte_length_in_little_endian() {
    let message = "键🐱";
    let payload = serde_json::to_vec(message).unwrap();
    let mut bytes = Vec::new();
    write_frame(&mut bytes, &message).unwrap();
    assert_eq!(&bytes[..4], &(payload.len() as u32).to_le_bytes());
    assert_eq!(&bytes[4..], payload);
}

#[test]
fn frame_size_limit_is_inclusive() {
    let message = "x".repeat(MAX_FRAME_SIZE - 2);
    let mut bytes = Vec::new();
    write_frame(&mut bytes, &message).unwrap();
    assert_eq!(bytes.len(), MAX_FRAME_SIZE + 4);
    assert_eq!(&bytes[..4], &(MAX_FRAME_SIZE as u32).to_le_bytes());
    let decoded: String = read_frame(&mut Cursor::new(bytes)).unwrap();
    assert_eq!(decoded, message);
}

#[test]
fn oversized_read_is_rejected_before_reading_payload() {
    for length in [MAX_FRAME_SIZE as u32 + 1, u32::MAX] {
        let mut bytes = length.to_le_bytes().to_vec();
        bytes.extend_from_slice(b"leave this unread");
        let mut reader = Cursor::new(bytes);
        let error = read_frame::<_, Value>(&mut reader).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert_eq!(reader.position(), 4);
    }
}

#[test]
fn oversized_write_is_rejected_without_writing_any_bytes() {
    let message = "x".repeat(MAX_FRAME_SIZE - 1);
    let mut output = b"existing bytes".to_vec();
    let original = output.clone();
    let error = write_frame(&mut output, &message).unwrap_err();
    assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    assert_eq!(output, original);
}

#[test]
fn eof_and_partial_frames_report_unexpected_eof() {
    let mut partial_payload = 5_u32.to_le_bytes().to_vec();
    partial_payload.extend_from_slice(b"ab");
    for bytes in [vec![], vec![1], vec![1, 0, 0], partial_payload] {
        let error = read_frame::<_, Value>(&mut Cursor::new(bytes)).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof);
    }
}

#[test]
fn malformed_json_reports_invalid_data() {
    for payload in [b"".as_slice(), b"{", b"invalid", &[0xff]] {
        let error = read_frame::<_, Value>(&mut Cursor::new(raw_frame(payload))).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    }
}

#[test]
fn consecutive_frames_are_read_independently() {
    let first = Envelope {
        seq: 17,
        message: Request::ProcessEnter,
    };
    let second = first.reply(Response::Key(Some(key_result())));
    let mut bytes = Vec::new();
    write_frame(&mut bytes, &first).unwrap();
    let first_length = bytes.len();
    write_frame(&mut bytes, &second).unwrap();
    let mut reader = Cursor::new(bytes);
    let request: RequestEnvelope = read_frame(&mut reader).unwrap();
    assert!(matches!(request.message, Request::ProcessEnter));
    assert_eq!(request.seq, 17);
    assert_eq!(reader.position(), first_length as u64);
    let response = read_response(&mut reader, request.seq).unwrap();
    assert_eq!(
        serde_json::to_value(response).unwrap(),
        serde_json::to_value(second.message).unwrap()
    );
    assert_eq!(reader.position(), reader.get_ref().len() as u64);
}

#[test]
fn matching_response_sequence_returns_the_message() {
    for seq in [0, 42, u64::MAX] {
        let envelope = Envelope {
            seq,
            message: Response::Generation(123),
        };
        let mut bytes = Vec::new();
        write_frame(&mut bytes, &envelope).unwrap();
        assert!(matches!(
            read_response(&mut Cursor::new(bytes), seq).unwrap(),
            Response::Generation(123)
        ));
    }
}

#[test]
fn sequence_mismatch_is_rejected_without_scanning_later_responses() {
    let mut bytes = Vec::new();
    write_frame(
        &mut bytes,
        &Envelope {
            seq: 3,
            message: Response::Ok,
        },
    )
    .unwrap();
    let first_length = bytes.len();
    write_frame(
        &mut bytes,
        &Envelope {
            seq: 4,
            message: Response::Ok,
        },
    )
    .unwrap();
    let mut reader = Cursor::new(bytes);
    let error = read_response(&mut reader, 4).unwrap_err();
    assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    assert_eq!(reader.position(), first_length as u64);
}

#[test]
fn key_left_to_application_round_trips_and_unknown_messages_preserve_stream_sync() {
    assert_round_trip(&Request::KeyLeftToApplication {
        keysym: 0xff08,
        mask: 0x04,
    });
    assert_round_trip(&Response::Err(EngineError::Unsupported));

    // Unknown request variant (both object and unit forms) decodes to Request::Unknown
    // without breaking the subsequent known request on the same pipe.
    let mut req_bytes = Vec::new();
    write_frame(
        &mut req_bytes,
        &serde_json::json!({"seq": 10, "message": {"FutureRequest": {"flag": true}}}),
    )
    .unwrap();
    write_frame(
        &mut req_bytes,
        &serde_json::json!({"seq": 11, "message": "FutureUnitRequest"}),
    )
    .unwrap();
    write_frame(
        &mut req_bytes,
        &RequestEnvelope {
            seq: 12,
            message: Request::KeyLeftToApplication {
                keysym: 0xff51,
                mask: 0,
            },
        },
    )
    .unwrap();
    let mut req_reader = Cursor::new(req_bytes);
    let r1 = read_request(&mut req_reader).unwrap();
    assert_eq!(r1.seq, 10);
    assert!(matches!(r1.message, Request::Unknown));
    let r2 = read_request(&mut req_reader).unwrap();
    assert_eq!(r2.seq, 11);
    assert!(matches!(r2.message, Request::Unknown));
    let r3 = read_request(&mut req_reader).unwrap();
    assert_eq!(r3.seq, 12);
    assert!(matches!(
        r3.message,
        Request::KeyLeftToApplication {
            keysym: 0xff51,
            mask: 0
        }
    ));

    // Unknown response variant decodes to Response::Unknown without breaking the next response.
    let mut resp_bytes = Vec::new();
    write_frame(
        &mut resp_bytes,
        &serde_json::json!({"seq": 20, "message": {"FutureResponse": {"ok": 1}}}),
    )
    .unwrap();
    write_frame(
        &mut resp_bytes,
        &Envelope {
            seq: 21,
            message: Response::Ok,
        },
    )
    .unwrap();
    let mut resp_reader = Cursor::new(resp_bytes);
    assert!(matches!(
        read_response(&mut resp_reader, 20).unwrap(),
        Response::Unknown
    ));
    assert!(matches!(
        read_response(&mut resp_reader, 21).unwrap(),
        Response::Ok
    ));

    // Sequence mismatch on an unknown response is still rejected.
    let mut mismatch = Vec::new();
    write_frame(
        &mut mismatch,
        &serde_json::json!({"seq": 30, "message": "FutureUnitResponse"}),
    )
    .unwrap();
    assert_eq!(
        read_response(&mut Cursor::new(mismatch), 31)
            .unwrap_err()
            .kind(),
        io::ErrorKind::InvalidData
    );
}

#[test]
fn reply_echoes_the_request_sequence() {
    for seq in [0, 42, u64::MAX] {
        let request = Envelope {
            seq,
            message: Request::CreateSession,
        };
        let response = request.reply(Response::Handle {
            schema_id: "xmjd6".into(),
        });
        assert_eq!(response.seq, seq);
        assert!(
            matches!(response.message, Response::Handle { ref schema_id } if schema_id == "xmjd6")
        );
    }
}

#[test]
fn negotiation_accepts_current_and_previous_versions_without_upgrading() {
    for protocol in [PROTOCOL_VERSION, PROTOCOL_VERSION - 1] {
        match negotiate_protocol(protocol, "server-build") {
            Response::HelloOk {
                protocol: accepted,
                server_build,
            } => {
                assert_eq!(accepted, protocol);
                assert_eq!(server_build, "server-build");
            }
            other => panic!("expected a successful handshake, got {other:?}"),
        }
    }
}

#[test]
fn negotiation_rejects_n_minus_two_future_and_maximum_versions() {
    assert!(PROTOCOL_VERSION >= 2);
    for protocol in [PROTOCOL_VERSION - 2, PROTOCOL_VERSION + 1, u32::MAX] {
        match negotiate_protocol(protocol, "server-build") {
            Response::HelloErr(message) => assert!(!message.is_empty()),
            other => panic!("expected handshake rejection, got {other:?}"),
        }
    }
}

#[test]
fn optional_key_and_state_payloads_round_trip() {
    for response in [
        Response::Key(Some(key_result())),
        Response::Key(None),
        Response::State(Some(state())),
        Response::State(Some(ImeState::empty())),
        Response::State(None),
        Response::CandidateWordAction(None),
    ] {
        assert_round_trip(&response);
    }
}

#[test]
fn english_and_deployment_results_preserve_success_and_failure() {
    for response in [
        Response::English(Ok(state())),
        Response::English(Err("切换失败 🐱".into())),
        Response::Deployed(Ok(())),
        Response::Deployed(Err("deployment failed".into())),
    ] {
        assert_round_trip(&response);
    }
}

#[test]
fn deployment_and_shutdown_requests_preserve_reply_sequences() {
    for (seq, message, response) in [
        (41, Request::Deploy, Response::Deployed(Ok(()))),
        (42, Request::Shutdown, Response::Ok),
    ] {
        let request = RequestEnvelope { seq, message };
        assert_round_trip(&request);
        let mut bytes = Vec::new();
        write_frame(&mut bytes, &request.reply(response.clone())).unwrap();
        let decoded = read_response(&mut Cursor::new(bytes), seq).unwrap();
        assert_eq!(
            serde_json::to_value(decoded).unwrap(),
            serde_json::to_value(response).unwrap()
        );
    }
}

#[test]
fn every_engine_error_variant_round_trips() {
    for error in [
        EngineError::Busy,
        EngineError::NotReady,
        EngineError::Failed("engine failed 🐱".into()),
    ] {
        assert_round_trip(&Response::Err(error));
    }
}

#[test]
fn busy_and_not_ready_map_to_absent_key_and_state_results() {
    for error in [EngineError::Busy, EngineError::NotReady] {
        assert!(matches!(
            Response::Err(error.clone()).into_key_result(),
            Ok(None)
        ));
        assert!(matches!(Response::Err(error).into_state(), Ok(None)));
    }
}

#[test]
fn fatal_engine_errors_preserve_the_failure_message() {
    let message = "engine failed 🐱";
    assert_eq!(
        Response::Err(EngineError::Failed(message.into()))
            .into_key_result()
            .unwrap_err(),
        message
    );
    assert_eq!(
        Response::Err(EngineError::Failed(message.into()))
            .into_state()
            .unwrap_err(),
        message
    );
}

#[test]
fn unrelated_response_variants_are_type_errors() {
    for response in responses() {
        if !matches!(&response, Response::Key(_) | Response::Err(_)) {
            assert_eq!(
                response.clone().into_key_result().unwrap_err(),
                "expected a key response"
            );
        }
        if !matches!(&response, Response::State(_) | Response::Err(_)) {
            assert_eq!(
                response.into_state().unwrap_err(),
                "expected a state response"
            );
        }
    }
}

#[test]
fn successful_helpers_preserve_nonempty_and_absent_payloads() {
    for accepted in [false, true] {
        let expected = KeyProcessResult {
            state: state(),
            accepted,
        };
        let actual = Response::Key(Some(expected.clone()))
            .into_key_result()
            .unwrap()
            .unwrap();
        assert_eq!(
            serde_json::to_value(actual).unwrap(),
            serde_json::to_value(expected).unwrap()
        );
    }
    let expected = state();
    let actual = Response::State(Some(expected.clone()))
        .into_state()
        .unwrap()
        .unwrap();
    assert_eq!(
        serde_json::to_value(actual).unwrap(),
        serde_json::to_value(expected).unwrap()
    );
    assert!(matches!(Response::Key(None).into_key_result(), Ok(None)));
    assert!(matches!(Response::State(None).into_state(), Ok(None)));
}

#[test]
fn framing_handles_short_reads_and_writes() {
    struct OneByte<T>(T);

    impl<T: Read> Read for OneByte<T> {
        fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
            let length = output.len().min(1);
            self.0.read(&mut output[..length])
        }
    }

    impl<T: Write> Write for OneByte<T> {
        fn write(&mut self, input: &[u8]) -> io::Result<usize> {
            self.0.write(&input[..input.len().min(1)])
        }

        fn flush(&mut self) -> io::Result<()> {
            self.0.flush()
        }
    }

    let expected = Envelope {
        seq: 123,
        message: Response::Key(Some(key_result())),
    };
    let mut writer = OneByte(Vec::new());
    write_frame(&mut writer, &expected).unwrap();
    let mut reader = OneByte(Cursor::new(writer.0));
    let actual: ResponseEnvelope = read_frame(&mut reader).unwrap();
    assert_eq!(
        serde_json::to_value(actual).unwrap(),
        serde_json::to_value(expected).unwrap()
    );
}

#[test]
fn voice_phase_round_trips_and_unknown_decodes_as_hidden() {
    for phase in [
        VoicePhase::Hidden,
        VoicePhase::Listening,
        VoicePhase::Converting,
        VoicePhase::NoPermission,
        VoicePhase::NoMicrophone,
        VoicePhase::NoModel,
        VoicePhase::Failed,
    ] {
        let view = VoiceView {
            epoch: 11,
            dictation: 4,
            phase,
            text: "测试语音".into(),
            level: 0.75,
            finished_id: None,
            finished: None,
        };
        let json = serde_json::to_value(&view).unwrap();
        assert!(json.get("finished_id").is_none());
        assert!(json.get("finished").is_none());
        let decoded: VoiceView = serde_json::from_value(json).unwrap();
        assert_eq!(decoded, view);
    }

    let queued = VoiceView {
        epoch: 12,
        dictation: 5,
        phase: VoicePhase::Listening,
        text: "第二句".into(),
        level: 0.3,
        finished_id: Some(4),
        finished: Some("第一句".into()),
    };
    let queued_json = serde_json::to_value(&queued).unwrap();
    assert_eq!(queued_json["dictation"], 5);
    assert_eq!(queued_json["finished_id"], 4);
    assert_eq!(queued_json["finished"], "第一句");
    assert_eq!(
        serde_json::from_value::<VoiceView>(queued_json).unwrap(),
        queued
    );

    for unknown in ["future_phase", "connecting", ""] {
        let decoded: VoiceView = serde_json::from_value(serde_json::json!({
            "epoch": 5,
            "dictation": 2,
            "phase": unknown,
            "text": "",
            "level": 0.0,
        }))
        .unwrap();
        assert_eq!(decoded.phase, VoicePhase::Hidden);
        assert_eq!(decoded.epoch, 5);
        assert_eq!(decoded.dictation, 2);
        assert_eq!(decoded.finished_id, None);
        assert_eq!(decoded.finished, None);
    }

    assert_eq!(
        Response::Err(EngineError::Unsupported).into_voice().unwrap(),
        None
    );
    assert_eq!(
        Response::Err(EngineError::Busy).into_voice().unwrap(),
        None
    );
    assert_eq!(
        Response::Err(EngineError::Failed("boom".into()))
            .into_voice()
            .unwrap_err(),
        "boom"
    );
    assert_eq!(
        Response::Ok.into_voice().unwrap_err(),
        "expected a voice response"
    );
}

#[test]
fn alpha2_golden_compatibility_in_both_directions() {
    // Verbatim mirror of v4.0.0-alpha.2 wire types (`git show v4.0.0-alpha.2:crates/keytao-ime-ipc/src/lib.rs`
    // and `git show v4.0.0-alpha.2:crates/keytao-core/src/state.rs`).
    #[derive(Clone, Debug, Deserialize, Serialize)]
    struct Alpha2ImeState {
        preedit: String,
        #[serde(default)]
        commit_preview: String,
        cursor: usize,
        sel_start: usize,
        sel_end: usize,
        candidates: Vec<Candidate>,
        #[serde(default)]
        prediction: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        prediction_loading: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cloud_start: Option<usize>,
        #[serde(default)]
        cloud_focused: bool,
        highlighted_candidate_index: usize,
        page_size: usize,
        page: usize,
        is_last_page: bool,
        committed: Option<String>,
        #[serde(default)]
        delete_before: usize,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        replace_original: Option<String>,
        select_keys: Option<String>,
        ascii_mode: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        switch_hint: Option<String>,
        #[serde(default)]
        chord_composer: bool,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        schema_shortcuts: Vec<keytao_core::SchemaShortcut>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        ai_shortcuts: Vec<keytao_core::SchemaShortcut>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        ai_bindings: Vec<keytao_core::ai_shortcuts::ActiveAiBinding>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        ai_action: Option<keytao_core::ai_shortcuts::AiShortcutAction>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        modifier_taps: Vec<u32>,
        #[serde(default)]
        schema_id: String,
        schema_name: String,
    }

    #[derive(Clone, Debug, Deserialize, Serialize)]
    struct Alpha2KeyProcessResult {
        state: Alpha2ImeState,
        accepted: bool,
    }

    #[derive(Clone, Debug, Deserialize, Serialize)]
    enum Alpha2Request {
        Hello {
            protocol: u32,
            client_build: String,
            role: ClientRole,
            is_appcontainer: bool,
        },
        CreateSession,
        ProcessKeys {
            keys: Vec<(u32, u32)>,
        },
        ProcessEnter,
        SelectCandidate {
            index: usize,
        },
        ChangePage {
            backward: bool,
        },
        Reset,
        GetState,
        CandidateWordAction {
            index: usize,
        },
        SetInputPolicy {
            policy: InputContextPolicy,
        },
        SetEnglishMode {
            enabled: bool,
        },
        Generation,
        Deploy,
        DeployPackages {
            plan: String,
        },
        Shutdown,
        SetContextAsciiMode {
            enabled: Option<bool>,
        },
        KeyLeftToApplication {
            keysym: u32,
            mask: u32,
        },
        Unknown,
    }

    #[derive(Clone, Debug, Deserialize, Serialize)]
    enum Alpha2Response {
        HelloOk {
            protocol: u32,
            server_build: String,
        },
        HelloErr(String),
        Handle {
            schema_id: String,
        },
        Ok,
        Key(Option<Alpha2KeyProcessResult>),
        State(Option<Alpha2ImeState>),
        CandidateWordAction(Option<keytao_core::lua_action::LuaActionRequest>),
        English(Result<Alpha2ImeState, String>),
        Generation(u64),
        DeployProgress(DeployProgress),
        Deployed(Result<(), String>),
        Err(EngineError),
        Unknown,
    }

    // Protocol version must remain unchanged at 6.
    assert_eq!(PROTOCOL_VERSION, 6);

    // Direction 1: New server -> alpha.2 client.
    // Every non-Voice answer the new server can send to an alpha.2 client must
    // decode directly into Alpha2Response (including ImeState with voice fields).
    let mut voice_state = state();
    voice_state.voice_toggle = true;
    let server_answers_for_alpha2 = vec![
        Response::HelloOk {
            protocol: PROTOCOL_VERSION,
            server_build: "4.0.0-alpha.3".into(),
        },
        Response::HelloErr("bad".into()),
        Response::Handle {
            schema_id: "xmjd6".into(),
        },
        Response::Ok,
        Response::Key(Some(KeyProcessResult {
            state: voice_state.clone(),
            accepted: true,
        })),
        Response::State(Some(voice_state.clone())),
        Response::State(Some(ImeState::empty())),
        Response::CandidateWordAction(None),
        Response::English(Ok(voice_state)),
        Response::Generation(42),
        Response::DeployProgress(DeployProgress::flat(
            "keytao",
            "KeyTao",
            keytao_core::DeployStep::Compile,
            "Deploying",
        )),
        Response::Deployed(Ok(())),
        Response::Err(EngineError::Unsupported),
    ];
    for (seq, answer) in server_answers_for_alpha2.into_iter().enumerate() {
        let mut wire = Vec::new();
        write_frame(
            &mut wire,
            &Envelope {
                seq: seq as u64,
                message: answer,
            },
        )
        .unwrap();
        let decoded: Envelope<Alpha2Response> = read_frame(&mut Cursor::new(wire)).unwrap();
        assert_eq!(decoded.seq, seq as u64);
        assert!(
            !matches!(decoded.message, Alpha2Response::Unknown),
            "alpha.2 client must decode server answer seq={seq}"
        );
    }

    // Empty/default voice fields are omitted from JSON on the wire.
    let empty_wire = serde_json::to_value(ImeState::empty()).unwrap();
    assert!(empty_wire.get("voice_shortcut").is_none());
    assert!(empty_wire.get("voice_toggle").is_none());

    // Direction 2: New client -> alpha.2 server, and alpha.2 server -> new client.
    // Golden alpha.2 request frames decode cleanly on the new server.
    let alpha2_requests_json = [
        r#"{"seq":1,"message":{"Hello":{"protocol":6,"client_build":"4.0.0-alpha.2","role":"Ime","is_appcontainer":false}}}"#,
        r#"{"seq":2,"message":"CreateSession"}"#,
        r#"{"seq":3,"message":{"ProcessKeys":{"keys":[[97,0]]}}}"#,
        r#"{"seq":4,"message":"GetState"}"#,
        r#"{"seq":5,"message":{"KeyLeftToApplication":{"keysym":65288,"mask":0}}}"#,
    ];
    for golden in alpha2_requests_json {
        let mut cursor = Cursor::new(raw_frame(golden.as_bytes()));
        let env = read_request(&mut cursor).unwrap();
        assert!(!matches!(env.message, Request::Unknown), "{golden}");
    }

    // New voice requests sent to an alpha.2 server decode as Alpha2Request::Unknown
    // (preserving stream sync), and the alpha.2 server's `Err(Unsupported)` reply
    // is handled gracefully by the new client (`into_voice() == Ok(None)`).
    let mut new_to_old = Vec::new();
    for (seq, req) in [
        (10, Request::VoiceToggle),
        (11, Request::VoiceCancel),
        (12, Request::VoicePoll { ack: 7 }),
        (13, Request::Generation),
    ] {
        write_frame(&mut new_to_old, &RequestEnvelope { seq, message: req }).unwrap();
    }
    let mut reader = Cursor::new(new_to_old);
    for expected_seq in 10..=12 {
        let raw: Envelope<Value> = read_frame(&mut reader).unwrap();
        assert_eq!(raw.seq, expected_seq);
        let parsed = serde_json::from_value::<Alpha2Request>(raw.message.clone())
            .unwrap_or(Alpha2Request::Unknown);
        assert!(matches!(parsed, Alpha2Request::Unknown));

        // Alpha.2 server replies with Unsupported; new client reads it cleanly.
        let mut reply_wire = Vec::new();
        write_frame(
            &mut reply_wire,
            &Envelope {
                seq: expected_seq,
                message: Alpha2Response::Err(EngineError::Unsupported),
            },
        )
        .unwrap();
        let reply = read_response(&mut Cursor::new(reply_wire), expected_seq).unwrap();
        assert!(matches!(reply, Response::Err(EngineError::Unsupported)));
        assert_eq!(reply.into_voice().unwrap(), None);
    }
    // Stream stays synchronized for the following known request.
    let raw_next: Envelope<Value> = read_frame(&mut reader).unwrap();
    assert_eq!(raw_next.seq, 13);
    assert!(matches!(
        serde_json::from_value::<Alpha2Request>(raw_next.message).unwrap(),
        Alpha2Request::Generation
    ));

    // Golden alpha.2 State response (no voice fields) decodes cleanly on the new client.
    let alpha2_state_json = r#"{"seq":99,"message":{"State":{"preedit":"","commit_preview":"","cursor":0,"sel_start":0,"sel_end":0,"candidates":[],"prediction":false,"cloud_focused":false,"highlighted_candidate_index":0,"page_size":5,"page":0,"is_last_page":true,"committed":null,"delete_before":0,"select_keys":null,"ascii_mode":false,"chord_composer":false,"schema_id":"xmjd6","schema_name":"星猫键道"}}}"#;
    let decoded_state = read_response(&mut Cursor::new(raw_frame(alpha2_state_json.as_bytes())), 99)
        .unwrap()
        .into_state()
        .unwrap()
        .unwrap();
    assert_eq!(decoded_state.schema_id, "xmjd6");
    assert_eq!(decoded_state.voice_shortcut, None);
    assert!(!decoded_state.voice_toggle);
    assert_eq!(decoded_state.prediction_source, None);
}

#[test]
fn prediction_source_round_trips_and_unknown_values_degrade_harmlessly() {
    use keytao_core::PredictionSource;

    for source in [
        Some(PredictionSource::Habit),
        Some(PredictionSource::Ai),
        Some(PredictionSource::Mixed),
        None,
    ] {
        let mut s = state();
        s.prediction = source.is_some();
        s.prediction_source = source;
        let json = serde_json::to_value(&s).unwrap();
        match source {
            Some(PredictionSource::Habit) => assert_eq!(json["prediction_source"], "habit"),
            Some(PredictionSource::Ai) => assert_eq!(json["prediction_source"], "ai"),
            Some(PredictionSource::Mixed) => assert_eq!(json["prediction_source"], "mixed"),
            None => assert!(json.get("prediction_source").is_none()),
        }
        assert_round_trip(&Response::State(Some(s)));
    }

    // Future process sends an unknown prediction_source value: older client must
    // decode the whole IPC frame without error and treat it as None.
    let mut future = serde_json::to_value(state()).unwrap();
    future["prediction"] = serde_json::json!(true);
    future["prediction_source"] = serde_json::json!("future_source_v9");
    let frame = Envelope {
        seq: 100,
        message: serde_json::json!({"State": future}),
    };
    let mut wire = Vec::new();
    write_frame(&mut wire, &frame).unwrap();
    let decoded: ResponseEnvelope = read_frame(&mut Cursor::new(wire)).unwrap();
    match decoded.message {
        Response::State(Some(state)) => {
            assert!(state.prediction);
            assert_eq!(state.prediction_source, None);
        }
        other => panic!("expected State response, got {other:?}"),
    }
}
