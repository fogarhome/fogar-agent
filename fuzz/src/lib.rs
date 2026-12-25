//! Fuzz target bodies. Each one asserts "no panic" plus a cheap invariant; the libFuzzer binaries
//! in `fuzz_targets/` and the stable smoke test in `tests/` call the same functions.

use fogar_host::ipc_wire::{decode_request, decode_response, encode_request, frame, take_frame};
use fogar_ports::gateway::GatewayAddr;
use fogar_ports::ipc::{IpcError, IpcRequest, MAX_FRAME_BYTES};
use fogar_proto::{
    AudioFrameError, CloseAction, classify_close, encode_tts_frame, parse_tts_frame,
};

/// Gateway text frame -> `ServerMsg`. The transport only hands over valid UTF-8. (The 1 MiB
/// `TooLarge` cut-off is out of libFuzzer's input sizes; only "no panic" is checked here.)
pub fn decode_server(data: &[u8]) {
    use fogar_proto::{ServerMsg, server::dictation_id_ok};
    if let Ok(text) = core::str::from_utf8(data)
        && let Ok(ServerMsg::Transcription(t) | ServerMsg::TranscriptionPartial(t)) =
            fogar_proto::decode_server(text)
    {
        // Whatever the gateway says, only a well-formed id is kept.
        assert!(t.dictation_id.as_deref().is_none_or(dictation_id_ok));
    }
}

/// `/events` body bytes -> SSE items. Feeding the input whole or split at its midpoint gives the
/// same items, and every dispatched event fits the cap.
pub fn sse_reader(data: &[u8]) {
    use fogar_proto::sse::{MAX_EVENT_BYTES, SseItem, SseReader};
    fn run(chunks: &[&[u8]]) -> Vec<(Option<String>, Option<String>)> {
        let mut r = SseReader::new();
        let mut out = Vec::new();
        for c in chunks {
            r.feed(c, &mut |it| {
                out.push(match it {
                    SseItem::Event { id, data } => {
                        assert!(data.len() <= MAX_EVENT_BYTES, "strict UTF-8: never grows");
                        (id.map(String::from), Some(String::from(data)))
                    }
                    SseItem::Comment => (None, None),
                    SseItem::Oversize { id } => {
                        (Some(format!("<oversize {}>", id.unwrap_or("-"))), None)
                    }
                })
            });
        }
        out
    }
    let (a, b) = data.split_at(data.len() / 2);
    assert_eq!(run(&[data]), run(&[a, b]));
}

/// One `/events` event's `data` -> `Event`. Never panics; `Debug` works on every result.
pub fn decode_event(data: &[u8]) {
    if let Ok(text) = core::str::from_utf8(data)
        && let ev = fogar_proto::events::decode_event(text)
    {
        // A `vocabulary_learned` is bounded whatever it says.
        if let fogar_proto::events::Event::VocabularyLearned(l) = &ev {
            use fogar_proto::vocabulary::{LEARNED_MAX, Learned, RULE_MAX_BYTES, TERM_MAX_BYTES};
            assert!(l.learned.len() <= LEARNED_MAX);
            for e in &l.learned {
                match e {
                    Learned::Term { id, term } => {
                        assert!(*id > 0 && term.len() <= TERM_MAX_BYTES);
                    }
                    Learned::Rule { id, from, to } => {
                        assert!(
                            *id > 0 && from.len() <= RULE_MAX_BYTES && to.len() <= RULE_MAX_BYTES
                        );
                    }
                }
            }
        }
        let _ = format!("{ev:?}");
    }
}

/// A reply of `/me/vocabulary[/replacements]` (a list or one row) -> rows. Never panics; what
/// is kept is bounded (count, ids, text lengths) and `Debug` works on every row.
pub fn vocabulary_rows(data: &[u8]) {
    use fogar_proto::vocabulary::{
        LIST_MAX, RULE_MAX_BYTES, TERM_MAX_BYTES, decode_rule, decode_rules, decode_term,
        decode_terms,
    };
    if let Some(rows) = decode_terms(data) {
        assert!(rows.len() <= LIST_MAX);
        for r in &rows {
            assert!(r.id > 0 && r.term.len() <= TERM_MAX_BYTES);
            let _ = format!("{r:?}");
        }
    }
    if let Some(rows) = decode_rules(data) {
        assert!(rows.len() <= LIST_MAX);
        for r in &rows {
            assert!(r.id > 0 && r.from.len() <= RULE_MAX_BYTES && r.to.len() <= RULE_MAX_BYTES);
        }
    }
    let _ = decode_term(data);
    let _ = decode_rule(data);
}

/// A reply of `/automations` or `/notices` -> rows. Never panics; what is kept is bounded and
/// `Debug` works on every row.
pub fn automations_rows(data: &[u8]) {
    use fogar_proto::automations::{
        AUTOMATIONS_MAX, NOTICES_MAX, TEXT_MAX_CHARS, decode_automations, decode_notices,
    };
    let text_ok = |t: &Option<String>| {
        t.as_ref()
            .is_none_or(|t| t.chars().count() <= TEXT_MAX_CHARS)
    };
    if let Some(l) = decode_automations(data) {
        assert!(l.rows.len() <= AUTOMATIONS_MAX);
        assert!(l.rows.iter().all(|r| !r.id.is_empty() && text_ok(&r.text)));
        let _ = format!("{l:?}");
    }
    if let Some(l) = decode_notices(data) {
        assert!(l.rows.len() <= NOTICES_MAX);
        assert!(l.rows.iter().all(|r| r.conversation.as_ref().is_none_or(|c| c.len() <= 128)));
        assert!(l.rows.iter().all(|r| !r.id.is_empty() && text_ok(&r.text)));
        let _ = format!("{l:?}");
    }
}

/// Gateway binary frame -> TTS frame. Round-trips through the encoder when the PCM is even.
pub fn tts_frame(data: &[u8]) {
    match parse_tts_frame(data) {
        Ok(f) => {
            assert_eq!(f.pcm_s16le.len(), data.len() - 3);
            if !f.has_odd_tail() {
                let pcm: Vec<i16> = f.samples().collect();
                let mut out = Vec::new();
                encode_tts_frame(f.turn_seq, &pcm, &mut out);
                assert_eq!(out, data);
            }
        }
        Err(AudioFrameError::TooShort) => assert!(data.len() < 3),
        Err(AudioFrameError::BadMagic(m)) => assert_eq!(Some(&m), data.first()),
    }
}

/// Close code (first two bytes, big-endian) + reason text (the rest). The reason may only
/// matter for the legacy 1008 code: for every other code the code alone is the contract.
pub fn close_code(data: &[u8]) {
    let [hi, lo, rest @ ..] = data else {
        return;
    };
    let code = u16::from_be_bytes([*hi, *lo]);
    let reason = String::from_utf8_lossy(rest);
    let action = classify_close(code, &reason);
    if code != 1008 {
        assert_eq!(action, classify_close(code, ""));
    }
    if (4000..=4999).contains(&code) {
        assert_ne!(action, CloseAction::Unknown);
    }
}

/// A byte stream from a local UI peer: split into frames, decode each body as a request (the
/// daemon side) and as a response (the client side). A decoded request survives a
/// re-encode/decode unchanged, and a `Pair` address the core accepts (`GatewayAddr::parse`)
/// round-trips through its `Display` form.
pub fn ipc_frames(data: &[u8]) {
    let mut buf = data.to_vec();
    loop {
        let before = buf.clone();
        match take_frame(&mut buf) {
            Ok(None) => {
                assert_eq!(buf, before);
                break;
            }
            Err(IpcError::TooLarge { len, max }) => {
                assert!(len > max && max == MAX_FRAME_BYTES);
                break;
            }
            Err(e) => panic!("take_frame: unexpected error {e:?}"),
            Ok(Some(body)) => {
                let used = 4 + body.len();
                assert!(body.len() <= MAX_FRAME_BYTES);
                assert_eq!(buf[..], before[used..]);
                assert_eq!(
                    frame(&body).ok().as_deref().map(|v| &v[..]),
                    Some(&before[..used])
                );
                if let Ok(req) = decode_request(&body) {
                    if let IpcRequest::Login(form) = &req
                        && let Ok(addr) = GatewayAddr::parse(&form.address)
                    {
                        assert_eq!(GatewayAddr::parse(&addr.to_string()).ok(), Some(addr));
                    }
                    let again = encode_request(&req)
                        .ok()
                        .and_then(|b| decode_request(&b).ok());
                    assert_eq!(again, Some(req));
                }
                let _ = decode_response(&body);
            }
        }
    }
}

/// A gateway address as typed by the person (it reaches the core inside an IPC `Login`). An
/// accepted address must round-trip through `Display`: that is how the account is stored and read
/// back.
pub fn gateway_addr(data: &[u8]) {
    let input = String::from_utf8_lossy(data);
    if let Ok(addr) = GatewayAddr::parse(&input) {
        assert_eq!(GatewayAddr::parse(&addr.to_string()).ok(), Some(addr));
    }
}
