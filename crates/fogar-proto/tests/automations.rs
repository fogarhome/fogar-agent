use fogar_proto::automations::{
    AUTOMATIONS_MAX, AutomationKind, NOTICES_MAX, Outcome, Snooze, TEXT_MAX_CHARS, Weekday,
    decode_automations, decode_notices, parse_utc_ms,
};
use fogar_proto::events::{Event, decode_event};
use proptest::prelude::*;

const T0: u64 = 1_798_221_600_000; // 2026-12-25T18:00:00Z

#[test]
fn dates() {
    for (s, ms) in [
        ("1970-01-01T00:00:00Z", Some(0)),
        ("2026-12-25T18:00:00Z", Some(T0)),
        ("2026-12-25T18:00:00.5Z", Some(T0 + 500)),
        ("2026-12-25T18:00:00.123456+00:00", Some(T0 + 123)),
        ("2026-12-25T19:00:00+01:00", Some(T0)),
        ("2026-12-25T12:30:00-05:30", Some(T0)),
        ("2024-02-29T00:00:00Z", Some(1_709_164_800_000)),
        ("2000-03-01T00:00:00Z", Some(951_868_800_000)),
        ("9999-12-31T23:59:59Z", Some(253_402_300_799_000)),
        ("2026-02-29T00:00:00Z", None),
        ("2100-02-29T00:00:00Z", None),
        ("2026-13-01T00:00:00Z", None),
        ("2026-12-00T00:00:00Z", None),
        ("2026-12-25T24:00:00Z", None),
        ("2026-12-25T18:00:00", None),
        ("2026-12-25T18:00:00.Z", None),
        ("2026-12-25T18:00:00+0100", None),
        ("2026-12-25T18:00:00Z ", None),
        ("2026-12-25T18:00:0éZ", None),
        ("2026-12-25T18:00:00.é", None),
        ("+026-12-25T18:00:00Z", None),
        ("1969-12-31T23:59:59Z", None),
        ("", None),
    ] {
        assert_eq!(parse_utc_ms(s), ms, "{s}");
    }
}

#[test]
fn automations_reply() {
    let l = decode_automations(
        br#"{"now":"2026-12-25T18:00:00Z","timezone":"Europe/Madrid","automations":[
        {"id":"a1","kind":"timer","text":null,"next_at":"2026-12-25T18:10:00Z","duration_s":600,
         "local_time":null,"days":[],"owner":"person","conversation":"c-1",
         "device":{"id":"d","name":"Mac","self":true},"created_at":"2026-12-25T18:00:00Z"},
        {"id":"a2","kind":"reminder","text":"Sacar la basura","next_at":"2026-12-28T20:00:00Z",
         "duration_s":null,"local_time":"21:00","days":["mon","thu","never",3],"owner":"home",
         "conversation":null,"device":null,"created_at":"2026-12-25T18:00:00Z"}]}"#,
    )
    .unwrap();
    assert_eq!(l.now_ms, Some(T0));
    let (a, b) = (&l.rows[0], &l.rows[1]);
    assert_eq!((a.id.as_str(), a.kind), ("a1", AutomationKind::Timer));
    assert_eq!((a.next_at_ms, a.duration_s), (T0 + 600_000, Some(600)));
    assert!(a.text.is_none() && a.days.is_empty() && !a.home);
    assert_eq!(b.text.as_deref(), Some("Sacar la basura"));
    assert_eq!(b.days, [Weekday::Mon, Weekday::Thu]);
    assert!(b.home);
    assert!(!format!("{l:?}").contains("basura"));
}

#[test]
fn notices_reply() {
    let l = decode_notices(
        br#"{"now":"2026-12-25T18:00:00Z","notices":[
        {"id":"n1","kind":"timer","text":"pasta","due_at":"2026-12-25T17:59:59Z","late":false,
         "ring":true,"ring_until":"2026-12-25T18:09:59Z","owner":"person","conversation":"c-1"},
        {"id":"n2","kind":"reminder","text":"cita","due_at":"2026-12-25T10:00:00Z","late":true,
         "ring":true,"ring_until":null,"owner":"home","conversation":null},
        {"id":"n3","kind":"timer","due_at":"2026-12-25T10:00:00Z","ring":true,"ring_until":"luego"}]}"#,
    )
    .unwrap();
    assert_eq!(l.rows.len(), 3);
    let n = &l.rows[0];
    assert_eq!((n.due_at_ms, n.late, n.ring), (T0 - 1000, false, true));
    assert_eq!(n.ring_until_ms, Some(T0 + 599_000));
    assert_eq!(n.conversation.as_deref(), Some("c-1"));
    assert!(l.rows[1].ring && l.rows[1].ring_until_ms.is_none() && l.rows[1].home);
    assert!(
        !l.rows[2].ring,
        "an unreadable limit does not ring for ever"
    );
    assert!(!format!("{l:?}").contains("pasta"));
}

#[test]
fn an_orders_notice() {
    let row = |id: &str, more: &str| {
        format!(
            r#"{{"id":"{id}","kind":"order","text":"Correo","due_at":"2026-12-25T18:00:00Z",
            "ring":false,"ring_until":"2026-12-25T18:10:00Z","owner":"person",
            "conversation":"c-9","automation_id":"au-1"{more}}}"#
        )
    };
    let rows = [
        row("a", r#","outcome":"waiting","card":"sticky""#),
        row("b", r#","outcome":"exploded","card":"poster""#),
        row("c", ""),
        r#"{"id":"d","kind":"timer","due_at":"2026-12-25T18:00:00Z","outcome":"done","card":"sticky"}"#
            .into(),
    ];
    let body = format!(r#"{{"notices":[{}]}}"#, rows.join(","));
    let l = decode_notices(body.as_bytes()).unwrap();
    let n = &l.rows[0];
    assert_eq!(
        (n.kind, n.outcome),
        (AutomationKind::Order, Some(Outcome::Waiting))
    );
    assert_eq!(n.automation.as_deref(), Some("au-1"));
    assert!(n.sticky && !n.ring);
    for n in &l.rows[1..] {
        assert!(n.outcome.is_none() && !n.sticky, "{n:?}");
    }
    assert_eq!(
        l.rows.len(),
        4,
        "one that ended in a way we do not know still shows"
    );
    for (s, o) in [
        ("done", Outcome::Done),
        ("failed", Outcome::Failed),
        ("unconfirmed", Outcome::Unconfirmed),
        ("paused", Outcome::Paused),
        ("limit", Outcome::Limit),
    ] {
        let body = format!(
            r#"{{"notices":[{}]}}"#,
            row("a", &format!(r#","outcome":"{s}""#))
        );
        assert_eq!(
            decode_notices(body.as_bytes()).unwrap().rows[0].outcome,
            Some(o)
        );
    }
}

/// The list the person cancels from has only timers and reminders.
#[test]
fn orders_are_not_listed_as_automations() {
    let l = decode_automations(
        br#"{"automations":[{"id":"o","kind":"order","name":"Correo","next_at":"2026-12-25T18:00:00Z"},
        {"id":"t","kind":"timer","next_at":"2026-12-25T18:00:00Z"}]}"#,
    )
    .unwrap();
    let ids: Vec<_> = l.rows.iter().map(|a| a.id.as_str()).collect();
    assert_eq!(ids, ["t"]);
}

#[test]
fn odd_rows_are_dropped_and_the_rest_is_bounded() {
    let l = decode_automations(
        br#"{"now":7,"automations":[null,3,"x",[1],{},{"id":"","kind":"timer","next_at":"2026-12-25T18:00:00Z"},
        {"id":"a","kind":"routine","next_at":"2026-12-25T18:00:00Z"},{"id":"a","kind":"timer"},
        {"id":"ok","kind":"timer","next_at":"2026-12-25T18:00:00Z","days":"mon","duration_s":"x"}]}"#,
    )
    .unwrap();
    assert_eq!((l.now_ms, l.rows.len()), (None, 1));
    assert_eq!(l.rows[0].id, "ok");

    let row = format!(
        r#"{{"id":"a","kind":"timer","next_at":"2026-12-25T18:00:00Z","text":"{}"}}"#,
        "ñ".repeat(TEXT_MAX_CHARS + 1)
    );
    let many = format!(
        r#"{{"automations":[{}]}}"#,
        vec![row; AUTOMATIONS_MAX + 1].join(",")
    );
    let l = decode_automations(many.as_bytes()).unwrap();
    assert_eq!(l.rows.len(), AUTOMATIONS_MAX);
    assert_eq!(
        l.rows[0].text.as_ref().unwrap().chars().count(),
        TEXT_MAX_CHARS
    );
    for bad in [&b"[]"[..], b"{}", b"", br#"{"automations":{}}"#] {
        assert!(decode_automations(bad).is_none());
        assert!(decode_notices(bad).is_none());
    }
}

#[test]
fn snooze_body() {
    let s = Snooze {
        in_s: 600,
        request_id: "r-1",
    };
    assert_eq!(
        serde_json::to_string(&s).unwrap(),
        r#"{"in_s":600,"request_id":"r-1"}"#
    );
}

#[test]
fn events() {
    assert_eq!(
        decode_event(r#"{"type":"automations_changed"}"#),
        Event::AutomationsChanged
    );
    let ev = decode_event(r#"{"type":"notice","notice":{"id":"n1","text":"cita"}}"#);
    assert_eq!(ev, Event::Notice);
    assert_eq!(
        decode_event(r#"{"type":"notice_seen","id":"n1"}"#),
        Event::NoticeSeen { id: "n1".into() }
    );
    assert_eq!(decode_event(r#"{"type":"notice_seen"}"#), Event::Unknown);
}

proptest! {
    #[test]
    fn dates_never_panic(s in "\\PC{0,40}") {
        let _ = parse_utc_ms(&s);
    }
    #[test]
    fn almost_dates_never_panic(s in "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[.0-9é]{0,4}[-+Z0-9:é]{0,7}") {
        let _ = parse_utc_ms(&s);
    }
    #[test]
    fn replies_never_panic(b in proptest::collection::vec(any::<u8>(), 0..300)) {
        let _ = decode_automations(&b);
        let _ = decode_notices(&b);
    }
}

/// The list has no limit and comes oldest first: the one that just went off is never lost.
#[test]
fn the_latest_notices_are_kept() {
    let row = |i: usize| {
        format!(
            r#"{{"id":"n{i}","kind":"timer","due_at":"2026-12-{:02}T{:02}:{:02}:00Z","ring":true}}"#,
            1 + i / 1440,
            i / 60 % 24,
            i % 60
        )
    };
    let body = format!(
        r#"{{"notices":[{}]}}"#,
        (0..=NOTICES_MAX).map(row).collect::<Vec<_>>().join(",")
    );
    let l = decode_notices(body.as_bytes()).unwrap();
    assert_eq!(l.rows.len(), NOTICES_MAX);
    assert_eq!(l.rows[0].id, format!("n{NOTICES_MAX}"));
}

#[test]
fn junk_in_days_ring_until_and_conversation() {
    let n = |extra: &str| {
        let b = format!(
            r#"{{"notices":[{{"id":"n","kind":"timer","due_at":"2026-12-25T18:00:00Z","ring":true{extra}}}]}}"#
        );
        decode_notices(b.as_bytes()).unwrap().rows.remove(0)
    };
    for u in ["", r#","ring_until":null"#] {
        assert!(n(u).ring && n(u).ring_until_ms.is_none());
    }
    for u in ["5", "-1", "1.5", "true", "[{}]", "{}", r#""soon""#] {
        assert!(!n(&format!(r#","ring_until":{u}"#)).ring, "{u}");
    }
    let long = "c".repeat(129);
    assert_eq!(
        n(&format!(r#","conversation":"{long}""#)).conversation,
        None
    );
    let b = br#"{"automations":[{"id":"a","kind":"reminder","next_at":"2026-12-25T18:00:00Z",
        "days":[{"":0},"mon","mon",7,"xxx","sun"]}]}"#;
    let days = decode_automations(b).unwrap().rows.remove(0).days;
    assert_eq!(days, [Weekday::Mon, Weekday::Sun]);
}

#[test]
fn orders_push_no_timer_out_of_the_list() {
    let row = |id: usize, kind| {
        format!(
            r#"{{"id":"a{id}","kind":"{kind}","next_at":"2026-12-25T18:00:00Z","owner":"person"}}"#
        )
    };
    let mut rows: Vec<String> = (0..20).map(|i| row(i, "order")).collect();
    rows.extend((20..20 + AUTOMATIONS_MAX).map(|i| row(i, "timer")));
    let body = format!(r#"{{"automations":[{}]}}"#, rows.join(","));
    let l = decode_automations(body.as_bytes()).unwrap();
    assert_eq!(l.rows.len(), AUTOMATIONS_MAX);
}
