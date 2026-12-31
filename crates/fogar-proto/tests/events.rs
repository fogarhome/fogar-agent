//! `GET /events` (gateway 5.0, `client-protocol.md` §16 at 290efa0): the SSE reader and the event
//! vocabulary, plus the REST bodies of §16 (conversation state, post a message) and §20
//! (approvals, at v5.17.0).

use fogar_proto::approvals::{APPROVALS_MAX, AnswerApproval, ApprovalAnswered, decode_approvals};
use fogar_proto::conversations::{
    Accepted, CANCEL_TURN_ID_MAX, CancelTurn, Conversation, ConversationState, GroupName, Groups,
    HistoryMessage, PostMessage, SetGroup,
};
use fogar_proto::events::{
    ApprovalDecision, ApprovalEv, ApprovalKind, ApprovalResolvedEv, ApprovalRisk, Event, MsgState,
    STEPS_MAX, StepState, decode_event,
};
use fogar_proto::server::{TurnEndReason, TurnOrigin};
use fogar_proto::sse::{MAX_EVENT_BYTES, SseItem, SseReader};
use std::borrow::Cow;

#[derive(Debug, Clone, PartialEq, Eq)]
enum Item {
    Event { id: Option<String>, data: String },
    Comment,
    Oversize(Option<String>),
}

fn feed_all(r: &mut SseReader, chunk: &[u8], out: &mut Vec<Item>) {
    r.feed(chunk, &mut |it| {
        out.push(match it {
            SseItem::Event { id, data } => Item::Event {
                id: id.map(String::from),
                data: String::from(data),
            },
            SseItem::Comment => Item::Comment,
            SseItem::Oversize { id } => Item::Oversize(id.map(String::from)),
        })
    });
}

fn items(chunks: &[&[u8]]) -> Vec<Item> {
    let mut r = SseReader::new();
    let mut out = Vec::new();
    for c in chunks {
        feed_all(&mut r, c, &mut out);
    }
    out
}

fn ev(id: Option<&str>, data: &str) -> Item {
    Item::Event {
        id: id.map(String::from),
        data: String::from(data),
    }
}

/// §16, verbatim (with the doc's `…` placeholders, a 3-byte UTF-8 character).
const DOC_STREAM: &str = "retry: 1000\n\
\n\
id: 1795689600000001\n\
data: {\"type\":\"ready\",\"protocol\":5,\"device_id\":\"…\"}\n\
\n\
id: 1795689600000002\n\
data: {\"type\":\"message\",\"id\":\"run-1\",\"conversation\":\"c1\",\"text\":\"hola\",\"from\":{\"source\":\"device\",\"device_id\":\"…\",\"name\":\"Mac\",\"self\":true},\"state\":\"pending\"}\n\
\n\
id: 1795689600000003\n\
data: {\"type\":\"turn_start\",\"turn_id\":\"9f3c…\",\"conversation\":\"c1\",\"origin\":\"user\",\"by\":{\"device_id\":\"…\",\"name\":\"Mac\",\"self\":true}}\n\
\n";

#[test]
fn doc_example_stream_decodes() {
    let got = items(&[DOC_STREAM.as_bytes()]);
    assert_eq!(got.len(), 3, "{got:?}");
    let ids: Vec<_> = got
        .iter()
        .map(|i| match i {
            Item::Event { id, .. } => id.clone(),
            other => panic!("{other:?}"),
        })
        .collect();
    assert_eq!(
        ids,
        [
            Some("1795689600000001".into()),
            Some("1795689600000002".into()),
            Some("1795689600000003".into())
        ]
    );
    let evs: Vec<Event> = got
        .iter()
        .map(|i| match i {
            Item::Event { data, .. } => decode_event(data),
            _ => unreachable!(),
        })
        .collect();
    match &evs[0] {
        Event::Ready {
            protocol,
            device_id,
        } => {
            assert_eq!(*protocol, Some(5));
            assert_eq!(device_id.as_deref(), Some("…"));
        }
        other => panic!("{other:?}"),
    }
    match &evs[1] {
        Event::Message(m) => {
            assert_eq!(m.id, "run-1");
            assert_eq!(m.conversation.as_deref(), Some("c1"));
            assert_eq!(m.text, "hola");
            assert_eq!(m.from.source, "device");
            assert_eq!(m.from.device_id.as_deref(), Some("…"));
            assert_eq!(m.from.name.as_deref(), Some("Mac"));
            assert!(m.from.self_);
            assert_eq!(m.state, MsgState::Pending);
        }
        other => panic!("{other:?}"),
    }
    match &evs[2] {
        Event::TurnStart(t) => {
            assert_eq!(t.turn_id, "9f3c…");
            assert_eq!(t.conversation.as_deref(), Some("c1"));
            assert_eq!(t.origin, Some(TurnOrigin::User));
            let by = t.by.as_ref().unwrap();
            assert_eq!(
                (by.device_id.as_str(), by.name.as_str(), by.self_),
                ("…", "Mac", true)
            );
            assert_eq!(t.text, None);
        }
        other => panic!("{other:?}"),
    }
}

/// Every SSE rule the reader honours, in one stream: a leading BOM, LF / CR / CRLF line ends,
/// `retry:`/`event:`/unknown fields ignored, several `data:` lines joined with `\n`, a bare
/// `data` (no colon), `data:` with no space, an `id` holding NUL ignored, an event with no `data`
/// never dispatched, a comment, an event cut by the end of the stream never dispatched.
const EDGE_STREAM: &[u8] = b"\xEF\xBB\xBFretry: 1000\r\n\r\n\
: ping\n\n\
id: 7\revent: x\rdata: a\rdata:b\rdata\rfoo: bar\r\r\
id: 8\r\nid: \x00bad\r\ndata:  two spaces \xE2\x80\xA6\r\n\r\n\
id: 9\n\n\
data: no id\n\n\
data: cut at EOF";

fn edge_expected() -> Vec<Item> {
    vec![
        Item::Comment,
        ev(Some("7"), "a\nb\n"),
        ev(Some("8"), " two spaces …"),
        ev(None, "no id"),
    ]
}

#[test]
fn any_chunking_gives_the_same_items() {
    assert_eq!(items(&[EDGE_STREAM]), edge_expected());
    for at in 0..=EDGE_STREAM.len() {
        let (a, b) = EDGE_STREAM.split_at(at);
        assert_eq!(items(&[a, b]), edge_expected(), "split at {at}");
    }
    let bytes: Vec<&[u8]> = EDGE_STREAM.chunks(1).collect();
    assert_eq!(items(&bytes), edge_expected(), "byte by byte");
    // The §16 sample too (its `…` is split mid-character at some offsets).
    let doc = DOC_STREAM.as_bytes();
    let whole = items(&[doc]);
    for at in 0..=doc.len() {
        let (a, b) = doc.split_at(at);
        assert_eq!(items(&[a, b]), whole, "split at {at}");
    }
    // A CR at the end of one chunk and its LF at the start of the next is ONE line end.
    assert_eq!(
        items(&[b"data: x\r", b"\n", b"\r", b"\ndata: y\n\n"]),
        vec![ev(None, "x"), ev(None, "y")]
    );
    // A BOM only counts at the very start of the stream.
    assert_eq!(
        items(&[b"\xEF", b"\xBB\xBFdata: x\n\n\xEF\xBB\xBFdata: y\n\n"]),
        vec![ev(None, "x")]
    );
}

#[test]
fn oversize_event_is_skipped_and_next_parses() {
    let mut stream = Vec::new();
    stream.extend_from_slice(b"id: 1\ndata: ");
    stream.extend(std::iter::repeat_n(b'x', MAX_EVENT_BYTES));
    stream.extend_from_slice(b"\ndata: more\n\nid: 2\ndata: {\"type\":\"resync\"}\n\n");
    // One big line, and the same size spread over many short `data:` lines.
    let mut many = Vec::new();
    many.extend_from_slice(b"id: 3\n");
    for _ in 0..MAX_EVENT_BYTES / 2 {
        many.extend_from_slice(b"data: xx\n");
    }
    many.extend_from_slice(b"\nid: 4\ndata: ok\n\n");
    for (s, id, next) in [
        (&stream, "1", ev(Some("2"), "{\"type\":\"resync\"}")),
        (&many, "3", ev(Some("4"), "ok")),
    ] {
        let dropped = Item::Oversize(Some(id.into()));
        let chunks: Vec<&[u8]> = s.chunks(1000).collect();
        assert_eq!(items(&chunks), vec![dropped.clone(), next.clone()]);
        assert_eq!(items(&[s]), vec![dropped, next]);
    }
    // Just under the cap still parses.
    let mut fits = b"data: ".to_vec();
    fits.extend(std::iter::repeat_n(b'y', MAX_EVENT_BYTES - 64));
    fits.extend_from_slice(b"\n\n");
    let got = items(&[&fits]);
    assert!(matches!(&got[..], [Item::Event { data, .. }] if data.len() == MAX_EVENT_BYTES - 64));
}

#[test]
fn comment_is_comment() {
    assert_eq!(items(&[b": ping\n\n"]), vec![Item::Comment]);
    assert_eq!(items(&[b":\n"]), vec![Item::Comment]);
}

#[test]
fn unknown_type_is_unknown() {
    assert_eq!(
        decode_event(r#"{"type":"shiny_new","x":1}"#),
        Event::Unknown
    );
    assert_eq!(decode_event(r#"{"no_type":1}"#), Event::Unknown);
    assert_eq!(decode_event("not json"), Event::Unknown);
    assert_eq!(decode_event(r#"["type","ready"]"#), Event::Unknown);
    assert_eq!(decode_event(r#"{"type":"resync"}"#), Event::Resync);
    // Push audio is recognised and its payload never decoded.
    assert_eq!(
        decode_event(r#"{"type":"audio","turn_id":"t","conversation":"c1","data":"AAAA"}"#),
        Event::Audio
    );
}

#[test]
fn unknown_field_is_dropped() {
    let e = decode_event(
        r#"{"type":"token","turn_id":"t","conversation":"c1","text":"hi","new":{"a":[1,2]}}"#,
    );
    match e {
        Event::Token(t) => {
            assert_eq!((t.turn_id.as_str(), t.text.as_str()), ("t", "hi"));
            assert_eq!(t.conversation.as_deref(), Some("c1"));
        }
        other => panic!("{other:?}"),
    }
    // A known type with oddly typed fields still decodes (lenient): never lost as `Unknown`.
    let e = decode_event(
        r#"{"type":"message","id":"m","conversation":7,"text":"x","from":"nope","state":7}"#,
    );
    match e {
        Event::Message(m) => {
            assert_eq!(m.id, "m");
            assert_eq!(m.conversation, None);
            assert_eq!(m.from.name, None);
            assert!(!m.from.self_);
            assert_eq!(m.state, MsgState::Other);
        }
        other => panic!("{other:?}"),
    }
    let e = decode_event(
        r#"{"type":"message","id":"m","text":"x","from":{"source":"ha","name":null,"self":"x"},"state":"withdrawn"}"#,
    );
    match e {
        Event::Message(m) => {
            assert_eq!(m.from.source, "ha");
            assert_eq!(m.from.name, None);
            assert!(!m.from.self_);
            assert_eq!(m.state, MsgState::Withdrawn);
        }
        other => panic!("{other:?}"),
    }
    // A push: `by` is null.
    match decode_event(
        r#"{"type":"turn_start","turn_id":"t","conversation":null,"origin":"push","by":null}"#,
    ) {
        Event::TurnStart(t) => {
            assert_eq!(t.by, None);
            assert_eq!(t.conversation, None);
            assert_eq!(t.origin, Some(TurnOrigin::Push));
        }
        other => panic!("{other:?}"),
    }
    match decode_event(r#"{"type":"turn_end","turn_id":"t","conversation":"c1","reason":"new"}"#) {
        Event::TurnEnd(t) => {
            assert_eq!(t.reason, Some(TurnEndReason::Error));
            assert_eq!(t.conversation.as_deref(), Some("c1"));
            assert_eq!(t.message_id, None);
        }
        other => panic!("{other:?}"),
    }
    // Gateway 5.1.2: the reply's history id; null or not a string is absent.
    match decode_event(r#"{"type":"turn_end","turn_id":"t","message_id":"m-1"}"#) {
        Event::TurnEnd(t) => assert_eq!(t.message_id.as_deref(), Some("m-1")),
        other => panic!("{other:?}"),
    }
    match decode_event(r#"{"type":"turn_end","turn_id":"t","message_id":7}"#) {
        Event::TurnEnd(t) => assert_eq!(t.message_id, None),
        other => panic!("{other:?}"),
    }
    match decode_event(
        r#"{"type":"error","code":"TURN_ERROR","message":"orchestrator_error","fatal":false,"turn_id":"t","conversation":"c1"}"#,
    ) {
        Event::Error(e) => {
            assert_eq!(e.code, "TURN_ERROR");
            assert_eq!(e.message, "orchestrator_error");
            assert_eq!(e.turn_id.as_deref(), Some("t"));
            assert_eq!(e.conversation.as_deref(), Some("c1"));
        }
        other => panic!("{other:?}"),
    }
    match decode_event(
        r#"{"type":"turn_progress","turn_id":"t","phase":"tool","tool":"ha_call_service","conversation":"c1"}"#,
    ) {
        Event::TurnProgress(p) => {
            assert_eq!(p.tool.as_deref(), Some("ha_call_service"));
            assert_eq!(p.conversation.as_deref(), Some("c1"));
        }
        other => panic!("{other:?}"),
    }
    assert_eq!(
        decode_event(
            r#"{"type":"tool_call","turn_id":"t","args":{"secret":1},"conversation":"c1"}"#
        ),
        Event::ToolCall
    );
    // 5.3 §19: a device's tool call (`call_id`, no `turn_id`), vector from the gateway spec.
    // This client offers no tools: same tag, same «ignore».
    assert_eq!(
        decode_event(
            r#"{"type": "tool_call", "call_id": "9f3c…", "tool": "tv_netflix", "args": {"action": "watching"}, "audience": {"kind": "person", "user_id": "u1", "profile": "netflix:carmen", "role": "member"}, "conversation": "c1", "deadline_ms": 1796312345678}"#
        ),
        Event::ToolCall
    );
    assert_eq!(
        decode_event(r#"{"type":"ready","protocol":"5"}"#),
        Event::Ready {
            protocol: None,
            device_id: None
        }
    );
}

#[test]
fn event_debug_hides_text() {
    let evs = [
        decode_event(
            r#"{"type":"message","id":"m","text":"secreto1","from":{"source":"device","device_id":"d","name":"Ana secreta","self":false},"state":"delivered"}"#,
        ),
        decode_event(
            r#"{"type":"turn_start","turn_id":"t","origin":"user","by":{"device_id":"d","name":"Ana secreta","self":false}}"#,
        ),
        decode_event(r#"{"type":"token","turn_id":"t","text":"secreto1"}"#),
    ];
    for e in &evs {
        let dbg = format!("{e:?}");
        assert!(!dbg.contains("secreto") && !dbg.contains("Ana"), "{dbg}");
    }
    let s: ConversationState = serde_json::from_str(
        r#"{"id":"c1","agent":"main","created_at":"x","title":"secreto","turn":{"type":"turn_start","turn_id":"t","text":"secreto"},"pending":[],"as_of":1}"#,
    )
    .unwrap();
    let dbg = format!("{s:?}");
    assert!(!dbg.contains("secreto"), "{dbg}");
}

#[test]
fn conversation_state_decodes() {
    // §16's example with the list fields filled in (the doc elides them as `"...": "..."`;
    // the gateway sends `base.model_dump()`, i.e. a list item). Its `pending` item is as sparse
    // as in the doc.
    let s: ConversationState = serde_json::from_str(
        r#"{"id":"c1","client_id":"c-1","client_name":"Mac","agent":"main","kind":"created","day":null,"created_at":"2026-11-26T08:00:00Z","last_turn_at":null,"turn_count":2,"title":null,"owner_user_id":"u-1",
            "turn":{"type":"turn_start","turn_id":"9f3c…","conversation":"c1","origin":"push","by":null,"text":"Lo que lleva"},
            "pending":[{"type":"message","id":"run-2","state":"pending"}],
            "as_of":1795689600000003}"#,
    )
    .unwrap();
    assert_eq!(s.conversation.id, "c1");
    assert_eq!(s.conversation.agent, "main");
    assert!(
        !format!("{:?}", s.conversation).contains("Mac"),
        "client_name redacted"
    );
    assert_eq!(s.as_of, 1_795_689_600_000_003);
    let t = s.turn.unwrap();
    assert_eq!(t.turn_id, "9f3c…");
    assert_eq!(t.origin, Some(TurnOrigin::Push));
    assert_eq!(t.by, None);
    assert_eq!(t.text.as_deref(), Some("Lo que lleva"));
    assert_eq!(s.pending.len(), 1);
    assert_eq!(s.pending[0].id, "run-2");
    assert_eq!(s.pending[0].state, MsgState::Pending);
    // No turn, nothing pending.
    let s: ConversationState = serde_json::from_str(
        r#"{"id":"c2","agent":"main","created_at":"x","turn":null,"pending":[],"as_of":5}"#,
    )
    .unwrap();
    assert!(s.turn.is_none() && s.pending.is_empty());
    assert_eq!(s.as_of, 5);
    // `as_of` is what makes the state usable: without it, it is an error.
    assert!(
        serde_json::from_str::<ConversationState>(
            r#"{"id":"c2","agent":"main","created_at":"x","turn":null,"pending":[]}"#
        )
        .is_err()
    );
}

#[test]
fn post_message_shape() {
    let p = PostMessage {
        text: Cow::Borrowed("hola"),
        interrupt: None,
        dictation_id: None,
    };
    assert_eq!(serde_json::to_string(&p).unwrap(), r#"{"text":"hola"}"#);
    assert!(!format!("{p:?}").contains("hola"));
    let p = PostMessage {
        text: Cow::Borrowed("ya"),
        interrupt: Some(true),
        dictation_id: None,
    };
    assert_eq!(
        serde_json::to_string(&p).unwrap(),
        r#"{"text":"ya","interrupt":true}"#
    );
    // G2: the id of the dictation the text came from goes only when there is one, and never
    // shows in `Debug`.
    let p = PostMessage {
        text: Cow::Borrowed("hola"),
        interrupt: None,
        dictation_id: Some(Cow::Borrowed("d-sentinel-9")),
    };
    assert_eq!(
        serde_json::to_string(&p).unwrap(),
        r#"{"text":"hola","dictation_id":"d-sentinel-9"}"#
    );
    assert!(!format!("{p:?}").contains("sentinel"));
    let a: Accepted = serde_json::from_str(r#"{"message_id":"run-9","x":1}"#).unwrap();
    assert_eq!(a.message_id, "run-9");
}

/// 5.18/5.19 §14: the conversation groups. The name travels exactly as sent (it is the group's
/// identity) and never shows in `Debug`; `null` is sent, not skipped (`group` is required).
#[test]
fn conversation_groups_shapes() {
    assert_eq!(
        decode_event(r#"{"type":"conversation_groups","conversation":null}"#),
        Event::ConversationGroups
    );
    for ty in ["conversation_archived", "conversation_unarchived"] {
        assert_eq!(
            decode_event(&format!(r#"{{"type":"{ty}","conversation":"c-1"}}"#)),
            Event::ConversationsChanged
        );
    }
    assert_eq!(
        decode_event(r#"{"type":"conversation_deleted","conversation":"c-1"}"#),
        Event::ConversationDeleted { id: "c-1".into() }
    );
    assert_eq!(
        decode_event(r#"{"type":"conversation_deleted"}"#),
        Event::ConversationsChanged
    );
    let g: Groups =
        serde_json::from_str(r#"{"groups":["Trabajo","Casa sentinel"],"x":1}"#).unwrap();
    assert_eq!(g.groups, ["Trabajo", "Casa sentinel"]);
    assert!(!format!("{g:?}").contains("sentinel"));
    let c: Conversation = serde_json::from_str(
        r#"{"id":"c1","agent":"main","created_at":"t","group":" Ünïcode/sentinel "}"#,
    )
    .unwrap();
    assert_eq!(c.group.as_deref(), Some(" Ünïcode/sentinel "));
    assert!(!format!("{c:?}").contains("sentinel"));
    let c: Conversation =
        serde_json::from_str(r#"{"id":"c1","agent":"main","created_at":"t"}"#).unwrap();
    assert_eq!(c.group, None);
    let n = GroupName {
        name: Cow::Borrowed("sentinel"),
    };
    assert_eq!(serde_json::to_string(&n).unwrap(), r#"{"name":"sentinel"}"#);
    assert!(!format!("{n:?}").contains("sentinel"));
    let s = SetGroup { group: None };
    assert_eq!(serde_json::to_string(&s).unwrap(), r#"{"group":null}"#);
    let s = SetGroup {
        group: Some(Cow::Borrowed("sentinel")),
    };
    assert_eq!(
        serde_json::to_string(&s).unwrap(),
        r#"{"group":"sentinel"}"#
    );
    assert!(!format!("{s:?}").contains("sentinel"));
}

/// 5.1 §16: `{"turn_id"}` only, 1..=64 chars (`CancelTurn` in `admin_schemas.py` at 3f88571).
#[test]
fn cancel_turn_shape() {
    let c = CancelTurn::new("9f3c-turn").unwrap();
    assert_eq!(
        serde_json::to_string(&c).unwrap(),
        r#"{"turn_id":"9f3c-turn"}"#
    );
    assert!(CancelTurn::new("").is_none());
    assert!(CancelTurn::new(&"ñ".repeat(CANCEL_TURN_ID_MAX)).is_some());
    assert!(CancelTurn::new(&"a".repeat(CANCEL_TURN_ID_MAX + 1)).is_none());
}

#[test]
fn turn_steps_decode() {
    // §5 examples at v5.17.0 (plus `/events`' `conversation`).
    let Event::TurnStep(s) = decode_event(
        r#"{ "type": "turn_step", "turn_id": "t-1", "step": 1, "name": "web_search", "state": "running", "ms": null, "detail": "tiempo en Madrid", "input": "{\n  \"query\": \"tiempo en Madrid\"\n}", "output": null, "conversation": "c1" }"#,
    ) else {
        panic!("not a step");
    };
    assert_eq!(s.turn_id, "t-1");
    assert_eq!(s.conversation.as_deref(), Some("c1"));
    assert_eq!((s.step, s.state, s.ms), (Some(1), StepState::Running, None));
    assert_eq!(s.name.as_deref(), Some("web_search"));
    assert_eq!(s.detail.as_deref(), Some("tiempo en Madrid"));
    assert_eq!(
        s.input.as_deref(),
        Some("{\n  \"query\": \"tiempo en Madrid\"\n}")
    );
    assert_eq!(s.output, None);
    let Event::TurnStep(s) = decode_event(
        r#"{ "type": "turn_step", "turn_id": "t-1", "step": 2, "name": "exec", "state": "failed", "ms": 2310, "detail": "ls -la", "input": "ls -la", "output": "ls: no such file or directory" }"#,
    ) else {
        panic!("not a step");
    };
    assert_eq!(
        (s.step, s.state, s.ms),
        (Some(2), StepState::Failed, Some(2310))
    );
    assert_eq!(s.output.as_deref(), Some("ls: no such file or directory"));
    // Tolerant: a name that is not an identifier, an unknown state, a negative step, odd types.
    let Event::TurnStep(s) = decode_event(
        r#"{"type":"turn_step","turn_id":"t","step":-1,"name":"rm -rf /","state":"paused","ms":"9","detail":3,"input":[],"output":{}}"#,
    ) else {
        panic!("not a step");
    };
    assert_eq!(
        (s.step, s.name, s.state, s.ms),
        (None, None, StepState::Other, None)
    );
    assert_eq!((s.detail, s.input, s.output), (None, None, None));
}

#[test]
fn turn_step_debug_hides_text() {
    let e = decode_event(
        r#"{"type":"turn_step","turn_id":"t","step":1,"name":"exec","state":"done","detail":"secreto1","input":"secreto2","output":"secreto3"}"#,
    );
    let dbg = format!("{e:?}");
    assert!(!dbg.contains("secreto"), "{dbg}");
    assert!(dbg.contains("exec"), "{dbg}");
}

/// §20 at v5.17.0, the example of `GET /approvals`.
const APPROVALS_DOC: &str = r#"[{"type":"approval_requested","id":"9f2c…","conversation":"c-1","kind":"exec","title":"Ejecutar un comando","summary":"ls -la /tmp","risk":"high","expires_at":"2026-12-15T18:02:00+00:00"},
   {"type":"approval_requested","id":"41ab…","conversation":"c-7","kind":"plugin","title":"Enviar el correo","summary":"","risk":"normal","expires_at":"2026-12-15T18:05:00+00:00"}]"#;

fn approval(
    id: &str,
    conversation: &str,
    kind: ApprovalKind,
    title: &str,
    summary: &str,
    risk: ApprovalRisk,
    expires_at: Option<&str>,
) -> ApprovalEv {
    ApprovalEv {
        id: id.into(),
        conversation: conversation.into(),
        kind,
        title: title.into(),
        summary: summary.into(),
        risk,
        expires_at: expires_at.map(String::from),
    }
}

#[test]
fn approval_events_decode() {
    assert_eq!(
        decode_event(
            r#"{"type":"approval_requested","id":"9f2c…","conversation":"c-1","kind":"exec","title":"Ejecutar un comando","summary":"ls -la /tmp","risk":"high","expires_at":"2026-12-15T18:02:00+00:00"}"#
        ),
        Event::ApprovalRequested(approval(
            "9f2c…",
            "c-1",
            ApprovalKind::Exec,
            "Ejecutar un comando",
            "ls -la /tmp",
            ApprovalRisk::High,
            Some("2026-12-15T18:02:00+00:00"),
        ))
    );
    // Unknown kind is `Other`; unknown, missing or odd risk is `High` (the safe side); missing
    // fields take their defaults.
    for (data, kind, risk) in [
        (
            r#"{"type":"approval_requested","id":"a","kind":"browser","risk":"medium"}"#,
            ApprovalKind::Other,
            ApprovalRisk::High,
        ),
        (
            r#"{"type":"approval_requested","id":"a","kind":7,"risk":null}"#,
            ApprovalKind::Other,
            ApprovalRisk::High,
        ),
        (
            r#"{"type":"approval_requested","id":"a"}"#,
            ApprovalKind::Other,
            ApprovalRisk::High,
        ),
        (
            r#"{"type":"approval_requested","id":"a","kind":"plugin","risk":"normal","extra":{"x":1}}"#,
            ApprovalKind::Plugin,
            ApprovalRisk::Normal,
        ),
    ] {
        assert_eq!(
            decode_event(data),
            Event::ApprovalRequested(approval("a", "", kind, "", "", risk, None)),
            "{data}"
        );
    }
    assert_eq!(
        decode_event(
            r#"{"type":"approval_resolved","id":"a1","conversation":"c1","decision":"approved","by":null}"#
        ),
        Event::ApprovalResolved(ApprovalResolvedEv {
            id: "a1".into(),
            conversation: "c1".into(),
            decision: ApprovalDecision::Approved,
            by: None,
        })
    );
    for (d, want) in [
        ("\"denied\"", ApprovalDecision::Denied),
        ("\"expired\"", ApprovalDecision::Expired),
        ("\"resolved\"", ApprovalDecision::Resolved),
        ("\"withdrawn\"", ApprovalDecision::Resolved),
        ("3", ApprovalDecision::Resolved),
    ] {
        let data = format!(
            r#"{{"type":"approval_resolved","id":"a1","conversation":"c1","decision":{d},"by":"Sito"}}"#
        );
        let Event::ApprovalResolved(r) = decode_event(&data) else {
            panic!("{data}")
        };
        assert_eq!(
            (r.decision, r.by.as_deref()),
            (want, Some("Sito")),
            "{data}"
        );
    }
    let Event::ApprovalResolved(r) = decode_event(r#"{"type":"approval_resolved","id":"a1"}"#)
    else {
        panic!()
    };
    assert_eq!((r.decision, r.by), (ApprovalDecision::Resolved, None));
}

#[test]
fn approval_debug_hides_text() {
    let evs = [
        decode_event(
            r#"{"type":"approval_requested","id":"a","conversation":"c","kind":"exec","title":"secreto1","summary":"rm secreto2","risk":"high"}"#,
        ),
        decode_event(
            r#"{"type":"approval_resolved","id":"a","conversation":"c","decision":"approved","by":"Ana secreta"}"#,
        ),
    ];
    for e in &evs {
        let dbg = format!("{e:?}");
        assert!(!dbg.contains("secreto") && !dbg.contains("Ana"), "{dbg}");
    }
}

#[test]
fn approval_list_decodes_leniently() {
    let l = decode_approvals(APPROVALS_DOC.as_bytes()).unwrap();
    assert_eq!(
        l,
        vec![
            approval(
                "9f2c…",
                "c-1",
                ApprovalKind::Exec,
                "Ejecutar un comando",
                "ls -la /tmp",
                ApprovalRisk::High,
                Some("2026-12-15T18:02:00+00:00"),
            ),
            approval(
                "41ab…",
                "c-7",
                ApprovalKind::Plugin,
                "Enviar el correo",
                "",
                ApprovalRisk::Normal,
                Some("2026-12-15T18:05:00+00:00"),
            ),
        ]
    );
    assert_eq!(decode_approvals(b"[]"), Some(vec![]));
    // Non-objects and items without an id are skipped, not a failure.
    let l = decode_approvals(
        br#"[1, "x", null, [], {"conversation":"c"}, {"id":""}, {"id":"a","risk":"odd"}, true]"#,
    )
    .unwrap();
    assert_eq!(
        l,
        vec![approval(
            "a",
            "",
            ApprovalKind::Other,
            "",
            "",
            ApprovalRisk::High,
            None
        )]
    );
    // Not a list (an error body, garbage): `None`.
    for bad in [
        &br#"{"detail":"Not Found"}"#[..],
        b"\"x\"",
        b"null",
        b"7",
        b"",
        b"[",
        b"not json",
    ] {
        assert_eq!(
            decode_approvals(bad),
            None,
            "{}",
            String::from_utf8_lossy(bad)
        );
    }
    // At most 64 kept (the gateway's limit), the oldest; the rest read past.
    let many = format!(
        "[{}]",
        (0..100)
            .map(|i| format!(r#"{{"id":"a{i}"}}"#))
            .collect::<Vec<_>>()
            .join(",")
    );
    let l = decode_approvals(many.as_bytes()).unwrap();
    assert_eq!(l.len(), APPROVALS_MAX);
    assert_eq!((l[0].id.as_str(), l[63].id.as_str()), ("a0", "a63"));
}

#[test]
fn answer_approval_shapes() {
    assert_eq!(
        serde_json::to_string(&AnswerApproval::new(true)).unwrap(),
        r#"{"decision":"approve"}"#
    );
    assert_eq!(
        serde_json::to_string(&AnswerApproval::new(false)).unwrap(),
        r#"{"decision":"deny"}"#
    );
    let a: ApprovalAnswered =
        serde_json::from_str(r#"{"id":"9f2c…","decision":"approved"}"#).unwrap();
    assert_eq!(
        (a.id.as_str(), a.decision),
        ("9f2c…", ApprovalDecision::Approved)
    );
    let a: ApprovalAnswered = serde_json::from_str(r#"{"id":"x","decision":"denied"}"#).unwrap();
    assert_eq!(a.decision, ApprovalDecision::Denied);
    let a: ApprovalAnswered = serde_json::from_str(r#"{"id":"x","decision":"later"}"#).unwrap();
    assert_eq!(a.decision, ApprovalDecision::Resolved);
}

proptest::proptest! {
    #![proptest_config(proptest::prelude::ProptestConfig { cases: 256, ..Default::default() })]

    /// Any text: never a panic; any approval built from arbitrary strings decodes to them.
    #[test]
    fn approvals_never_panic_and_round_trip(
        junk in "\\PC{0,300}",
        id in "\\PC{1,64}",
        conv in "\\PC{0,64}",
        title in "\\PC{0,120}",
        summary in "\\PC{0,500}",
        by in proptest::option::of("\\PC{0,64}"),
        high in proptest::bool::ANY,
    ) {
        let _ = decode_event(&junk);
        let _ = decode_approvals(junk.as_bytes());
        let risk = if high { "high" } else { "normal" };
        let v = serde_json::json!({
            "type": "approval_requested", "id": id, "conversation": conv, "kind": "exec",
            "title": title, "summary": summary, "risk": risk, "expires_at": null,
        });
        let want = approval(
            &id,
            &conv,
            ApprovalKind::Exec,
            &title,
            &summary,
            if high { ApprovalRisk::High } else { ApprovalRisk::Normal },
            None,
        );
        proptest::prop_assert_eq!(decode_event(&v.to_string()), Event::ApprovalRequested(want.clone()));
        let list = serde_json::Value::Array(vec![v, serde_json::json!(1)]);
        proptest::prop_assert_eq!(decode_approvals(list.to_string().as_bytes()), Some(vec![want]));
        let r = serde_json::json!({
            "type": "approval_resolved", "id": id, "conversation": conv, "decision": "denied", "by": by,
        });
        proptest::prop_assert_eq!(
            decode_event(&r.to_string()),
            Event::ApprovalResolved(ApprovalResolvedEv {
                id: id.clone(),
                conversation: conv.clone(),
                decision: ApprovalDecision::Denied,
                by: by.clone(),
            })
        );
    }
}

#[test]
fn conversation_state_with_steps_decodes() {
    // 5.9: `turn.steps` carries the turn's `turn_step`s as they are (§16 example).
    let s: ConversationState = serde_json::from_str(
        r#"{"id":"c1","agent":"main","created_at":"x",
            "turn":{"type":"turn_start","turn_id":"9f3c…","conversation":"c1","origin":"push","by":null,"text":"Lo que lleva","steps":[{"type":"turn_step","turn_id":"9f3c…","step":1,"name":"web_search","state":"done","ms":1800}]},
            "pending":[],"as_of":7}"#,
    )
    .unwrap();
    let t = s.turn.unwrap();
    assert_eq!(t.text.as_deref(), Some("Lo que lleva"));
    assert_eq!(s.as_of, 7);
    assert_eq!(t.steps.len(), 1);
    assert_eq!(t.steps[0].step, Some(1));
    assert_eq!(t.steps[0].state, StepState::Done);
    assert_eq!(t.steps[0].ms, Some(1800));
    assert_eq!(t.steps[0].name.as_deref(), Some("web_search"));
}

#[test]
fn snapshot_steps_are_lenient_and_capped() {
    // `null`, a non-array and non-object items read as nothing; past STEPS_MAX the rest is skipped.
    for steps in ["null", "7", "{}", "\"x\"", "[1,null,\"s\"]"] {
        let s: ConversationState = serde_json::from_str(&format!(
            r#"{{"id":"c1","agent":"main","created_at":"x","turn":{{"turn_id":"t","steps":{steps}}},"as_of":1}}"#
        ))
        .unwrap();
        assert!(s.turn.unwrap().steps.is_empty(), "{steps}");
    }
    let many = vec![r#"{"step":1,"state":"done"}"#; STEPS_MAX + 5].join(",");
    let s: ConversationState = serde_json::from_str(&format!(
        r#"{{"id":"c1","agent":"main","created_at":"x","turn":{{"turn_id":"t","steps":[{many}]}},"as_of":1}}"#
    ))
    .unwrap();
    assert_eq!(s.turn.unwrap().steps.len(), STEPS_MAX);
}

/// `reply_attachments`: a reply's files, in `turn_end` and in the history; a pending one has no
/// index, an unknown `error` stays as sent, and an odd one never loses the event.
#[test]
fn reply_files_decode() {
    let Event::TurnEnd(e) = decode_event(
        r#"{"type":"turn_end","turn_id":"t","reason":"done","attachments":[
            {"message_id":"a7","index":0,"name":"informe.pdf","mime":"application/pdf","size":193},
            {"message_id":"a8","index":null,"name":"g.png","mime":"application/octet-stream","size":0,"error":"attachment_pending"},
            {"index":null,"name":"x","error":"del_futuro","nuevo":{"a":1}},
            {"message_id":7,"index":"0","name":null,"error":[]},
            5]}"#,
    ) else {
        panic!("not a turn_end")
    };
    let files: Vec<_> = e
        .attachments
        .iter()
        .map(|a| (a.message_id.as_deref(), a.index, a.error.as_deref()))
        .collect();
    assert_eq!(
        files,
        [
            (Some("a7"), Some(0), None),
            (Some("a8"), None, Some("attachment_pending")),
            (None, None, Some("del_futuro")),
            (None, None, None),
        ]
    );
    let printed = format!("{e:?}");
    assert!(!printed.contains("informe") && !printed.contains("del_futuro"));
    // An older gateway, or no files.
    for more in ["", r#","attachments":null"#, r#","attachments":"no""#] {
        let json = format!(r#"{{"type":"turn_end","turn_id":"t"{more}}}"#);
        assert!(
            matches!(decode_event(&json), Event::TurnEnd(e) if e.attachments.is_empty()),
            "{json}"
        );
    }
    // The contract's own example (§16).
    let h: HistoryMessage = serde_json::from_str(
        r#"{"id": "a7", "role": "assistant", "text": "Aquí lo tienes.", "steps": null, "attachments": [
  {"index": 0, "name": "gastos.png", "mime": "image/png", "size": 83211, "width": 1280, "height": 720},
  {"index": 1, "name": "plano.svg", "mime": "application/octet-stream", "size": 0, "error": "attachment_not_allowed"}]}"#,
    )
    .unwrap();
    let [png, svg] = &h.attachments[..] else {
        panic!("{h:?}")
    };
    assert_eq!(
        (png.index, png.width, &png.error),
        (Some(0), Some(1280), &None)
    );
    assert_eq!(svg.index, Some(1));
    assert_eq!(svg.error.as_deref(), Some("attachment_not_allowed"));
}

/// 5.42: a message's attachments, live and in the history; an odd one never loses the message.
#[test]
fn attachments_decode() {
    let Event::Message(m) = decode_event(
        r#"{"type":"message","id":"m","conversation":"c-1","text":"","attachments":[
            {"index":0,"name":"foto.jpg","mime":"image/jpeg","size":1200,"width":4,"height":3},
            {"index":"x","name":7,"size":-1},null]}"#,
    ) else {
        panic!("not a message")
    };
    assert_eq!(m.attachments.len(), 2);
    let a = &m.attachments[0];
    assert_eq!(
        (a.index, a.name.as_str(), a.mime.as_str(), a.size, a.width),
        (Some(0), "foto.jpg", "image/jpeg", Some(1200), Some(4))
    );
    assert_eq!(
        (m.attachments[1].index, m.attachments[1].size),
        (None, None)
    );
    assert!(!format!("{m:?}").contains("foto"), "{m:?}");
    for (files, n) in [("null", 0), (r#"[{"index":1}]"#, 1)] {
        let h: HistoryMessage = serde_json::from_str(&format!(
            r#"{{"id":"h","role":"user","text":"","attachments":{files}}}"#
        ))
        .unwrap();
        assert_eq!(h.attachments.len(), n);
    }
}
