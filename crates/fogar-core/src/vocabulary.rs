//! The person's speech vocabulary, for the app (IPC v10): the REST call behind each request, how
//! the gateway's answer reads back (`vocabulary_routes.py` statuses and codes) and what a
//! `vocabulary_learned` event becomes in the view. Pure: no I/O, no time.
//!
//! Everything here is the person's words: `Debug` prints sizes, never text, nothing is logged and
//! nothing is written to disk (the lists live on the gateway; the app asks for them when it shows
//! them).

use crate::conversation::clean;
use fogar_ports::{
    gateway_http::{HttpCall, HttpReply},
    ipc::{
        VOCABULARY_LEARNED_MAX, VOCABULARY_LIST_MAX, VOCABULARY_RULE_MAX_BYTES,
        VOCABULARY_TERM_MAX_BYTES, VocabularyEntry, VocabularyFailure, VocabularyKind,
        VocabularyList,
    },
};
use fogar_proto::{
    account::ApiError,
    vocabulary::{
        Learned, NewRule, NewTerm, RuleRow, TermRow, VocabularyLearnedEv, decode_rule,
        decode_rules, decode_term, decode_terms,
    },
};
use std::borrow::Cow;

/// What the app asked. `Debug` hides the texts.
pub(crate) enum Request {
    List(VocabularyKind),
    AddTerm(String),
    AddRule { from: String, to: String },
    Delete { kind: VocabularyKind, id: u64 },
}

impl std::fmt::Debug for Request {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Request::List(k) => write!(f, "List({k:?})"),
            Request::AddTerm(t) => write!(f, "AddTerm({} B)", t.len()),
            Request::AddRule { from, to } => write!(f, "AddRule({} B, {} B)", from.len(), to.len()),
            Request::Delete { kind, id } => write!(f, "Delete({kind:?}, {id})"),
        }
    }
}

/// What a request is, without its text: how its answer is read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Shape {
    ListTerms,
    ListRules,
    AddTerm,
    AddRule,
    Delete,
}

/// The answer of a request that went through.
#[derive(Debug)]
pub(crate) enum Reply {
    List(VocabularyList),
    Added(VocabularyEntry),
    Deleted,
}

pub(crate) type Answer = Result<Reply, VocabularyFailure>;

impl Shape {
    pub(crate) fn is_write(self) -> bool {
        !matches!(self, Shape::ListTerms | Shape::ListRules)
    }
}

/// A text the gateway would take: not blank and at most `max` bytes. The gateway has the last
/// word (invisible characters, a duplicate); this only spares a call that cannot work.
fn fits(s: &str, max: usize) -> bool {
    !s.trim().is_empty() && s.len() <= max
}

impl Request {
    pub(crate) fn shape(&self) -> Shape {
        match self {
            Request::List(VocabularyKind::Rule) => Shape::ListRules,
            Request::List(_) => Shape::ListTerms,
            Request::AddTerm(_) => Shape::AddTerm,
            Request::AddRule { .. } => Shape::AddRule,
            Request::Delete { .. } => Shape::Delete,
        }
    }

    /// `Invalid` for a text that cannot be accepted (no call is made).
    pub(crate) fn validate(&self) -> Result<(), VocabularyFailure> {
        let ok = match self {
            Request::AddTerm(t) => fits(t, VOCABULARY_TERM_MAX_BYTES),
            Request::AddRule { from, to } => {
                fits(from, VOCABULARY_RULE_MAX_BYTES) && fits(to, VOCABULARY_RULE_MAX_BYTES)
            }
            // A row id of the gateway is a positive integer that fits SQLite's INTEGER.
            Request::Delete { id, .. } => (1..=i64::MAX as u64).contains(id),
            Request::List(_) => true,
        };
        ok.then_some(()).ok_or(VocabularyFailure::Invalid)
    }

    /// The call, and its JSON body when it has one. `None`: the body could not be built.
    pub(crate) fn call(&self) -> Option<(HttpCall, Option<Vec<u8>>)> {
        Some(match self {
            Request::List(VocabularyKind::Rule) => (HttpCall::ListRules, None),
            Request::List(_) => (HttpCall::ListTerms, None),
            Request::AddTerm(t) => {
                let body = serde_json::to_vec(&NewTerm {
                    term: Cow::Borrowed(t.trim()),
                })
                .ok()?;
                (HttpCall::AddTerm, Some(body))
            }
            Request::AddRule { from, to } => {
                let body = serde_json::to_vec(&NewRule {
                    from: Cow::Borrowed(from.trim()),
                    to: Cow::Borrowed(to.trim()),
                })
                .ok()?;
                (HttpCall::AddRule, Some(body))
            }
            Request::Delete {
                kind: VocabularyKind::Rule,
                id,
            } => (HttpCall::DeleteRule { id: *id }, None),
            Request::Delete { id, .. } => (HttpCall::DeleteTerm { id: *id }, None),
        })
    }

    pub(crate) fn is_write(&self) -> bool {
        self.shape().is_write()
    }
}

/// The text of a row as the app shows it: no control, bidi or invisible characters (a gateway
/// name or title gets the same), `None` when nothing is left.
fn shown(s: &str, max: usize) -> Option<String> {
    let s = clean(s, max);
    (!s.trim().is_empty()).then_some(s)
}

fn term_entry(r: TermRow) -> Option<VocabularyEntry> {
    Some(VocabularyEntry::Term {
        id: r.id,
        term: shown(&r.term, VOCABULARY_TERM_MAX_BYTES)?,
        learned: r.learned,
    })
}

fn rule_entry(r: RuleRow) -> Option<VocabularyEntry> {
    Some(VocabularyEntry::Rule {
        id: r.id,
        from: shown(&r.from, VOCABULARY_RULE_MAX_BYTES)?,
        to: shown(&r.to, VOCABULARY_RULE_MAX_BYTES)?,
        learned: r.learned,
    })
}

/// How a call ended, as the app is told. `reply`: `None` without an answer at all (deadline,
/// transport, a body over the cap).
pub(crate) fn answer(shape: Shape, reply: Option<&HttpReply>) -> Answer {
    use VocabularyFailure as F;
    let Some(r) = reply else {
        return Err(F::NotReady);
    };
    match r.status {
        200..=299 => {
            let body = r.body.as_slice();
            match shape {
                Shape::ListTerms => decode_terms(body).map(|rows| {
                    let mut entries: Vec<_> = rows.into_iter().filter_map(term_entry).collect();
                    entries.truncate(VOCABULARY_LIST_MAX);
                    Reply::List(VocabularyList::new(VocabularyKind::Term, entries))
                }),
                Shape::ListRules => decode_rules(body).map(|rows| {
                    let mut entries: Vec<_> = rows.into_iter().filter_map(rule_entry).collect();
                    entries.truncate(VOCABULARY_LIST_MAX);
                    Reply::List(VocabularyList::new(VocabularyKind::Rule, entries))
                }),
                Shape::AddTerm => decode_term(body).and_then(term_entry).map(Reply::Added),
                Shape::AddRule => decode_rule(body).and_then(rule_entry).map(Reply::Added),
                Shape::Delete => Some(Reply::Deleted),
            }
            .ok_or(F::NotReady)
        }
        status => {
            let code = serde_json::from_slice::<ApiError>(r.body.as_slice()).ok();
            let code = code.as_ref().and_then(ApiError::any_code);
            Err(match (status, code) {
                (403, Some("person_required")) => F::PersonRequired,
                (403, Some("missing_scope")) => F::MissingScope,
                // A row that is not there (already deleted, another person's): nothing to undo.
                (404, _) if shape == Shape::Delete => return Ok(Reply::Deleted),
                // No such route: a gateway before vocabulary learning.
                (404, _) => F::Unsupported,
                (409, Some("vocabulary_full")) => F::Full,
                (409, _) => F::Conflict,
                (422, _) => F::Invalid,
                (429, _) => F::TooManyWrites,
                // 401 (the link deals with a revoked account), 5xx, an odd 403 or anything else.
                _ => F::NotReady,
            })
        }
    }
}

/// What a `vocabulary_learned` event shows: the entries the app can undo, as `learned: true`
/// rows. `None` when nothing is left to show.
pub(crate) fn learned_view(ev: VocabularyLearnedEv) -> Option<Vec<VocabularyEntry>> {
    let entries: Vec<VocabularyEntry> = ev
        .learned
        .into_iter()
        .filter_map(|l| match l {
            Learned::Term { id, term } => term_entry(TermRow {
                id,
                term,
                learned: true,
            }),
            Learned::Rule { id, from, to } => rule_entry(RuleRow {
                id,
                from,
                to,
                learned: true,
            }),
        })
        .take(VOCABULARY_LEARNED_MAX)
        .collect();
    (!entries.is_empty()).then_some(entries)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;

    fn http(status: u16, body: &str) -> HttpReply {
        HttpReply::new(status, body.as_bytes().to_vec())
    }

    #[test]
    fn requests_become_the_gateways_calls() {
        let (call, body) = Request::AddTerm("  main ".into()).call().unwrap();
        assert_eq!(call, HttpCall::AddTerm);
        assert_eq!(body.unwrap(), br#"{"term":"main"}"#);
        let (call, body) = Request::AddRule {
            from: "mina".into(),
            to: "main".into(),
        }
        .call()
        .unwrap();
        assert_eq!(call, HttpCall::AddRule);
        assert_eq!(body.unwrap(), br#"{"from":"mina","to":"main"}"#);
        assert_eq!(
            Request::Delete {
                kind: VocabularyKind::Rule,
                id: 9
            }
            .call()
            .unwrap()
            .0,
            HttpCall::DeleteRule { id: 9 }
        );
        for (r, ok) in [
            (Request::AddTerm(String::new()), false),
            (Request::AddTerm("   ".into()), false),
            (Request::AddTerm("a".repeat(40)), true),
            (Request::AddTerm("a".repeat(41)), false),
            (
                Request::AddRule {
                    from: "a".repeat(60),
                    to: "b".into(),
                },
                true,
            ),
            (
                Request::AddRule {
                    from: "a".into(),
                    to: "b".repeat(61),
                },
                false,
            ),
            (
                Request::Delete {
                    kind: VocabularyKind::Term,
                    id: 0,
                },
                false,
            ),
            (
                Request::Delete {
                    kind: VocabularyKind::Term,
                    id: u64::MAX,
                },
                false,
            ),
            (Request::List(VocabularyKind::Term), true),
        ] {
            assert_eq!(r.validate().is_ok(), ok, "{r:?}");
        }
    }

    #[test]
    fn every_gateway_answer_has_a_meaning() {
        use VocabularyFailure as F;
        let list = answer(
            Shape::ListTerms,
            Some(&http(200, r#"[{"id":7,"term":"main","source":"learned"}]"#)),
        );
        let Ok(Reply::List(l)) = list else { panic!() };
        assert_eq!(l.kind, VocabularyKind::Term);
        assert_eq!(
            l.entries,
            vec![VocabularyEntry::Term {
                id: 7,
                term: "main".into(),
                learned: true
            }]
        );
        assert!(matches!(
            answer(
                Shape::AddRule,
                Some(&http(
                    201,
                    r#"{"id":9,"from":"mina","to":"main","source":"manual"}"#
                ))
            ),
            Ok(Reply::Added(VocabularyEntry::Rule {
                id: 9,
                learned: false,
                ..
            }))
        ));
        assert!(matches!(
            answer(Shape::Delete, Some(&http(204, ""))),
            Ok(Reply::Deleted)
        ));
        // A row already gone is not an error; the same 404 on a list is a gateway without it.
        assert!(matches!(
            answer(Shape::Delete, Some(&http(404, r#"{"detail":"Not found"}"#))),
            Ok(Reply::Deleted)
        ));
        let fail =
            |shape, status, body: &str| answer(shape, Some(&http(status, body))).unwrap_err();
        assert_eq!(
            fail(Shape::ListTerms, 404, r#"{"detail":"Not Found"}"#),
            F::Unsupported
        );
        assert_eq!(fail(Shape::AddTerm, 404, ""), F::Unsupported);
        assert_eq!(
            fail(
                Shape::ListTerms,
                403,
                r#"{"detail":{"code":"person_required"}}"#
            ),
            F::PersonRequired
        );
        assert_eq!(
            fail(Shape::AddTerm, 403, r#"{"detail":"missing_scope"}"#),
            F::MissingScope
        );
        assert_eq!(
            fail(
                Shape::AddTerm,
                429,
                r#"{"detail":{"code":"too_many_writes"}}"#
            ),
            F::TooManyWrites
        );
        assert_eq!(fail(Shape::AddTerm, 429, ""), F::TooManyWrites);
        assert_eq!(
            fail(
                Shape::AddTerm,
                409,
                r#"{"detail":{"code":"vocabulary_full"}}"#
            ),
            F::Full
        );
        assert_eq!(
            fail(Shape::AddRule, 409, r#"{"detail":{"code":"rule_exists"}}"#),
            F::Conflict
        );
        assert_eq!(
            fail(Shape::AddRule, 422, r#"{"detail":[{"msg":"x"}]}"#),
            F::Invalid
        );
        for status in [401, 500, 503, 302] {
            assert_eq!(fail(Shape::ListRules, status, ""), F::NotReady, "{status}");
        }
        // No answer, or a 2xx that is not what it should be.
        assert_eq!(answer(Shape::ListTerms, None).unwrap_err(), F::NotReady);
        assert_eq!(fail(Shape::ListTerms, 200, "{}"), F::NotReady);
        assert_eq!(fail(Shape::AddTerm, 200, "[]"), F::NotReady);
    }

    #[test]
    fn the_person_sees_only_clean_bounded_rows() {
        // A bidi override and a zero-width space are gone; a row with nothing left is dropped.
        let body = serde_json::json!([
            {"id": 1, "term": "ma\u{202e}in"},
            {"id": 2, "term": "\u{200b}\u{202e}"},
            {"id": 3, "term": "ok"},
            // Invisible fillers and selectors: gone, and a row made only of them is dropped.
            {"id": 4, "term": "\u{3164}\u{FFA0}\u{115F}\u{1160}"},
            {"id": 5, "term": "\u{2800}\u{00AD}\u{034F}\u{180E}"},
            {"id": 6, "term": "\u{FE0F}\u{E0100}\u{E0041}\u{FFF9}\u{2028}\u{2029}"},
            {"id": 7, "term": "so\u{00AD}ft\u{3164}\u{E0067}"},
        ])
        .to_string();
        let Ok(Reply::List(l)) = answer(Shape::ListTerms, Some(&http(200, &body))) else {
            panic!()
        };
        let terms: Vec<_> = l
            .entries
            .iter()
            .map(|e| match e {
                VocabularyEntry::Term { term, .. } => term.as_str(),
                _ => unreachable!(),
            })
            .collect();
        assert_eq!(terms, ["main", "ok", "soft"]);
        // A rule with an invisible side is dropped as a whole.
        let rules = serde_json::json!([
            {"id": 1, "from": "mina", "to": "\u{3164}"},
            {"id": 2, "from": "mi\u{2800}na", "to": "main"},
        ])
        .to_string();
        let Ok(Reply::List(l)) = answer(Shape::ListRules, Some(&http(200, &rules))) else {
            panic!()
        };
        assert_eq!(
            l.entries,
            [VocabularyEntry::Rule {
                id: 2,
                from: "mina".into(),
                to: "main".into(),
                learned: false
            }]
        );
        let rows: Vec<String> = (1..=300)
            .map(|i| format!(r#"{{"id":{i},"term":"w{i}"}}"#))
            .collect();
        let big = format!("[{}]", rows.join(","));
        let Ok(Reply::List(l)) = answer(Shape::ListTerms, Some(&http(200, &big))) else {
            panic!()
        };
        assert_eq!(l.entries.len(), VOCABULARY_LIST_MAX);
    }

    #[test]
    fn learned_events_show_clean_entries_and_nothing_when_empty() {
        let ev = VocabularyLearnedEv {
            learned: vec![
                Learned::Term {
                    id: 7,
                    term: "main".into(),
                },
                Learned::Rule {
                    id: 9,
                    from: "mina".into(),
                    to: "ma\u{202e}in".into(),
                },
            ],
        };
        let entries = learned_view(ev).unwrap();
        assert_eq!(
            entries,
            vec![
                VocabularyEntry::Term {
                    id: 7,
                    term: "main".into(),
                    learned: true
                },
                VocabularyEntry::Rule {
                    id: 9,
                    from: "mina".into(),
                    to: "main".into(),
                    learned: true
                },
            ]
        );
        assert!(learned_view(VocabularyLearnedEv::default()).is_none());
        // Entries that clean to nothing leave nothing to show.
        let blank = VocabularyLearnedEv {
            learned: vec![Learned::Term {
                id: 1,
                term: "\u{200b}".into(),
            }],
        };
        assert!(learned_view(blank).is_none());
        let filler = VocabularyLearnedEv {
            learned: vec![Learned::Term {
                id: 1,
                term: "\u{3164}\u{2800}\u{E0100}".into(),
            }],
        };
        assert!(learned_view(filler).is_none());
    }

    /// `fogar-ports` and `fogar-proto` do not depend on each other, so the limits are written in
    /// both; the one crate that sees both keeps them equal.
    #[test]
    fn the_ports_limits_are_the_protocols() {
        use fogar_proto::vocabulary as p;
        assert_eq!(VOCABULARY_TERM_MAX_BYTES, p::TERM_MAX_BYTES);
        assert_eq!(VOCABULARY_RULE_MAX_BYTES, p::RULE_MAX_BYTES);
        assert_eq!(VOCABULARY_LIST_MAX, p::LIST_MAX);
        assert_eq!(VOCABULARY_LEARNED_MAX, p::LEARNED_MAX);
    }

    #[test]
    fn debug_hides_the_words() {
        for r in [
            Request::AddTerm("sentinelword".into()),
            Request::AddRule {
                from: "sentinelfrom".into(),
                to: "sentinelto".into(),
            },
        ] {
            assert!(!format!("{r:?}").contains("sentinel"));
        }
    }
}
