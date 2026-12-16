//! Vocabulary learning (gateway G1/G2): the optional `dictation_id` of a final `transcription`,
//! the `vocabulary_learned` event and the `/me/vocabulary*` bodies. Tolerant and bounded readers;
//! `Debug` shows sizes, never text.
#![allow(clippy::unwrap_used)]

use fogar_proto::decode_server;
use fogar_proto::events::{Event, decode_event};
use fogar_proto::server::{DICTATION_ID_MAX, ServerMsg, dictation_id_ok};
use fogar_proto::vocabulary::{
    LEARNED_MAX, LIST_MAX, Learned, NewRule, NewTerm, RULE_MAX_BYTES, TERM_MAX_BYTES, decode_rule,
    decode_rules, decode_term, decode_terms,
};
use proptest::prelude::*;
use std::borrow::Cow;

fn final_id(frame: &str) -> Option<String> {
    match decode_server(frame).unwrap() {
        ServerMsg::Transcription(t) => t.dictation_id,
        other => panic!("{other:?}"),
    }
}

#[test]
fn dictation_id_is_kept_only_when_well_formed() {
    let ok =
        |id: &str| format!(r#"{{"type":"transcription","text":"hola","dictation_id":"{id}"}}"#);
    assert_eq!(final_id(&ok("d-7_A")).as_deref(), Some("d-7_A"));
    let longest = "a".repeat(DICTATION_ID_MAX);
    assert_eq!(final_id(&ok(&longest)).as_deref(), Some(longest.as_str()));
    // Dropped (the transcription itself is still read): empty, too long, odd characters.
    for bad in [
        "",
        &"a".repeat(DICTATION_ID_MAX + 1),
        "a b",
        "a/b",
        "ñ",
        "a\\u0000",
    ] {
        assert_eq!(final_id(&ok(bad)), None, "{bad:?}");
    }
    // Absent, null or not a string: no id, no error.
    for frame in [
        r#"{"type":"transcription","text":"hola"}"#,
        r#"{"type":"transcription","text":"hola","dictation_id":null}"#,
        r#"{"type":"transcription","text":"hola","dictation_id":7}"#,
        r#"{"type":"transcription","text":"hola","dictation_id":["a"]}"#,
        r#"{"type":"transcription","text":"hola","dictation_id":{"a":1}}"#,
    ] {
        assert_eq!(final_id(frame), None, "{frame}");
    }
    assert!(dictation_id_ok("x") && !dictation_id_ok("") && !dictation_id_ok("a.b"));
}

proptest! {
    #[test]
    fn any_dictation_id_string_never_panics_and_only_valid_ones_survive(s in ".{0,100}") {
        let frame = serde_json::json!({"type": "transcription", "text": "t", "dictation_id": s});
        let got = final_id(&frame.to_string());
        prop_assert_eq!(got.is_some(), dictation_id_ok(&s));
    }
}

fn learned(data: &str) -> fogar_proto::vocabulary::VocabularyLearnedEv {
    match decode_event(data) {
        Event::VocabularyLearned(l) => l,
        other => panic!("{other:?}"),
    }
}

#[test]
fn the_documented_event_decodes() {
    // §16 «Learning», verbatim.
    let ev = learned(
        r#"{"type":"vocabulary_learned","learned":[{"kind":"term","id":7,"term":"main"},{"kind":"rule","id":9,"from":"mina","to":"main"}],"retired":["r12"]}"#,
    );
    assert_eq!(
        ev.learned,
        vec![
            Learned::Term {
                id: 7,
                term: "main".into()
            },
            Learned::Rule {
                id: 9,
                from: "mina".into(),
                to: "main".into()
            },
        ]
    );
    assert_eq!(ev.retired, ["r12"]);
}

#[test]
fn the_event_is_tolerant_and_bounded() {
    // Entries that are not well formed are dropped one by one; the rest survives.
    let long_term = "t".repeat(TERM_MAX_BYTES + 1);
    let long_rule = "r".repeat(RULE_MAX_BYTES + 1);
    let data = format!(
        r#"{{"type":"vocabulary_learned","learned":[
            {{"kind":"term","id":1,"term":"{long_term}"}},
            {{"kind":"rule","id":2,"from":"{long_rule}","to":"x"}},
            {{"kind":"term","id":0,"term":"zero"}},
            {{"kind":"term","id":-3,"term":"neg"}},
            {{"kind":"term","id":"7","term":"stringid"}},
            {{"kind":"term","id":5,"term":"  "}},
            {{"kind":"term","id":5}},
            {{"kind":"rule","id":6,"from":"a"}},
            {{"kind":"other","id":8,"term":"x"}},
            {{"id":9,"term":"nokind"}},
            "string", 7, null, [1], {{"x":1}},
            {{"kind":"term","id":10,"term":"ok","extra":[1,2,{{"a":null}}]}}
        ],"retired":["r1","12","r","rx","r99999999999999999999999","ok",3,null,"r2"]}}"#
    );
    let ev = learned(&data);
    assert_eq!(
        ev.learned,
        vec![Learned::Term {
            id: 10,
            term: "ok".into()
        }]
    );
    assert_eq!(ev.retired, ["r1", "r2"]);
    // A field of the wrong shape reads as empty, never as `Unknown`.
    for data in [
        r#"{"type":"vocabulary_learned"}"#,
        r#"{"type":"vocabulary_learned","learned":"x","retired":7}"#,
        r#"{"type":"vocabulary_learned","learned":{"a":1},"retired":{"b":2}}"#,
        r#"{"type":"vocabulary_learned","learned":null,"retired":null}"#,
    ] {
        let ev = learned(data);
        assert!(ev.learned.is_empty() && ev.retired.is_empty(), "{data}");
    }
    // At most LEARNED_MAX of each; the rest is skipped.
    let many: Vec<String> = (1..=100)
        .map(|i| format!(r#"{{"kind":"term","id":{i},"term":"w{i}"}}"#))
        .collect();
    let retired: Vec<String> = (1..=100).map(|i| format!(r#""r{i}""#)).collect();
    let ev = learned(&format!(
        r#"{{"type":"vocabulary_learned","learned":[{}],"retired":[{}]}}"#,
        many.join(","),
        retired.join(",")
    ));
    assert_eq!(
        (ev.learned.len(), ev.retired.len()),
        (LEARNED_MAX, LEARNED_MAX)
    );
}

#[test]
fn the_event_debug_hides_the_words() {
    let ev = learned(
        r#"{"type":"vocabulary_learned","learned":[{"kind":"term","id":7,"term":"sentinelword"},{"kind":"rule","id":9,"from":"sentinelfrom","to":"sentinelto"}],"retired":[]}"#,
    );
    let dbg = format!("{ev:?}");
    assert!(!dbg.contains("sentinel"), "{dbg}");
    let whole = format!("{:?}", Event::VocabularyLearned(ev));
    assert!(!whole.contains("sentinel"), "{whole}");
}

#[test]
fn list_replies_keep_the_good_rows_up_to_the_cap() {
    let terms = decode_terms(
        br#"[{"id":1,"term":"main","source":"manual","hits":0,"created_at":"x","last_used_at":null},
             {"id":2,"term":"fogar","source":"learned"},
             {"id":3},
             {"term":"noid"},
             "junk",
             {"id":4,"term":""}]"#,
    )
    .unwrap();
    assert_eq!(terms.len(), 2);
    assert_eq!(
        (terms[0].id, terms[0].term.as_str(), terms[0].learned),
        (1, "main", false)
    );
    assert_eq!((terms[1].id, terms[1].learned), (2, true));
    let rules = decode_rules(
        br#"[{"id":9,"from":"mina","to":"main","source":"learned"},{"id":10,"from":"x"}]"#,
    )
    .unwrap();
    assert_eq!(rules.len(), 1);
    assert_eq!(
        (rules[0].from.as_str(), rules[0].to.as_str()),
        ("mina", "main")
    );
    // Not an array: nothing to read.
    for bad in [&b"{}"[..], b"null", b"7", b"\"x\"", b"[1,", b"[] x"] {
        assert!(decode_terms(bad).is_none(), "{bad:?}");
    }
    // A hostile list costs a bounded number of rows.
    let rows: Vec<String> = (1..=5000)
        .map(|i| format!(r#"{{"id":{i},"term":"w{i}","source":"manual"}}"#))
        .collect();
    let big = format!("[{}]", rows.join(","));
    assert_eq!(decode_terms(big.as_bytes()).unwrap().len(), LIST_MAX);
    // A term over the gateway's own limit, or a rule's `to` over it, is not a row.
    let over = "x".repeat(TERM_MAX_BYTES + 1);
    assert!(
        decode_terms(format!(r#"[{{"id":1,"term":"{over}"}}]"#).as_bytes())
            .unwrap()
            .is_empty()
    );
    let ok_rule = "y".repeat(RULE_MAX_BYTES);
    assert_eq!(
        decode_rules(format!(r#"[{{"id":1,"from":"{ok_rule}","to":"{ok_rule}"}}]"#).as_bytes())
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn the_add_replies_are_one_row() {
    let t = decode_term(br#"{"id":4,"term":"main","source":"manual","hits":0}"#).unwrap();
    assert_eq!((t.id, t.term.as_str(), t.learned), (4, "main", false));
    assert!(decode_term(br#"{"term":"main"}"#).is_none());
    assert!(decode_term(b"[]").is_none());
    let r = decode_rule(br#"{"id":5,"from":"mina","to":"main","source":"manual"}"#).unwrap();
    assert_eq!((r.id, r.from.as_str(), r.to.as_str()), (5, "mina", "main"));
    assert!(decode_rule(br#"{"id":5,"from":"mina"}"#).is_none());
}

#[test]
fn request_bodies_and_debug() {
    let t = NewTerm {
        term: Cow::Borrowed("sentinelword"),
    };
    assert_eq!(
        serde_json::to_string(&t).unwrap(),
        r#"{"term":"sentinelword"}"#
    );
    let r = NewRule {
        from: Cow::Borrowed("sentinelfrom"),
        to: Cow::Borrowed("sentinelto"),
    };
    assert_eq!(
        serde_json::to_string(&r).unwrap(),
        r#"{"from":"sentinelfrom","to":"sentinelto"}"#
    );
    for dbg in [format!("{t:?}"), format!("{r:?}")] {
        assert!(!dbg.contains("sentinel"), "{dbg}");
    }
    for row in decode_terms(br#"[{"id":1,"term":"sentinelword"}]"#).unwrap() {
        assert!(!format!("{row:?}").contains("sentinel"));
    }
    for row in decode_rules(br#"[{"id":1,"from":"sentinelfrom","to":"sentinelto"}]"#).unwrap() {
        assert!(!format!("{row:?}").contains("sentinel"));
    }
}

proptest! {
    /// No input makes any vocabulary reader panic, and what comes out is always within bounds.
    #[test]
    fn readers_never_panic_and_stay_bounded(data in proptest::collection::vec(any::<u8>(), 0..400)) {
        if let Some(t) = decode_terms(&data) {
            prop_assert!(t.len() <= LIST_MAX && t.iter().all(|r| r.term.len() <= TERM_MAX_BYTES && r.id > 0));
        }
        if let Some(r) = decode_rules(&data) {
            prop_assert!(r.len() <= LIST_MAX && r.iter().all(|r| r.from.len() <= RULE_MAX_BYTES && r.to.len() <= RULE_MAX_BYTES));
        }
        let _ = decode_term(&data);
        let _ = decode_rule(&data);
        if let Ok(s) = core::str::from_utf8(&data)
            && let Event::VocabularyLearned(l) = decode_event(&format!(r#"{{"type":"vocabulary_learned","learned":{s},"retired":{s}}}"#)) {
            prop_assert!(l.learned.len() <= LEARNED_MAX && l.retired.len() <= LEARNED_MAX);
        }
    }
}
