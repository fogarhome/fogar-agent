//! `/me/vocabulary[/replacements]` of the mock gateway, after fogar-gateway `feature/vocabulary`
//! (`api/vocabulary_routes.py`, `services/vocabulary.py`, G1; `docs/client-protocol.md` §16
//! «Learning», G2). Served by the events hub next to the conversations.
//!
//! Modelled: the person's own list and rules (a row has `source` `manual` or `learned`), `201`
//! for a new row and `200` for the same one again (any case), `409 rule_exists` (same `from`,
//! another `to`), `409 vocabulary_full` only when [`MAX_PER_OWNER`] rows are all manual (at the cap
//! an add forgets a learned row first: the oldest, the mock counts no hits), a manual add of a word
//! the gateway learned keeps the row and makes it `manual` (200), `422` for a blank or too long text,
//! `204` for a delete and `404` for a row that is not there, `403 person_required` for a device
//! with no person, `429 too_many_writes` after `HubConfig::vocabulary_write_limit` writes, and
//! `404` for every route when the gateway does not learn vocabulary (`HubConfig::vocabulary`
//! off: an older gateway has no such path).
//! NOT modelled: the `Retry-After` header (the hook reply has no headers), the audit, the
//! household's routes, the 60-day block after undoing a learned row, `503 database_busy`.

use super::http::HookReply;
use serde_json::{Value, json};

/// `MAX_PER_OWNER`: terms, and rules, of one person.
const MAX_PER_OWNER: usize = 200;
const TERM_MAX_BYTES: usize = 40;
const RULE_MAX_BYTES: usize = 60;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Kind {
    Term,
    Rule,
}

/// A vocabulary call, as the hub's router names it.
#[derive(Debug, Clone, Copy)]
pub(super) enum Call<'a> {
    List(Kind),
    Add(Kind),
    Delete(Kind, &'a str),
}

impl Call<'_> {
    pub(super) fn is_write(&self) -> bool {
        !matches!(self, Call::List(_))
    }
}

#[derive(Debug, Clone)]
struct Row {
    id: u64,
    /// `term`, or a rule's `from`.
    a: String,
    /// A rule's `to`; empty for a term.
    b: String,
    learned: bool,
}

/// What a test can plant or read of the person's vocabulary.
#[derive(Debug, Default)]
pub(super) struct Vocab {
    terms: Vec<Row>,
    rules: Vec<Row>,
    next_id: u64,
    writes: usize,
}

fn detail(status: u16, v: Value) -> HookReply {
    HookReply::Plain {
        status,
        body: json!({ "detail": v }).to_string().into_bytes(),
    }
}

fn code(status: u16, c: &str) -> HookReply {
    detail(status, json!({ "code": c }))
}

fn invalid(field: &str) -> HookReply {
    detail(
        422,
        json!([{"type": "value_error", "loc": ["body", field], "msg": "invalid"}]),
    )
}

/// `vocab.clean`: trimmed, not empty, at most `max` bytes.
fn clean(v: &Value, max: usize) -> Option<String> {
    let s = v.as_str()?.trim();
    (!s.is_empty() && s.len() <= max).then(|| s.to_owned())
}

impl Vocab {
    fn rows(&mut self, k: Kind) -> &mut Vec<Row> {
        match k {
            Kind::Term => &mut self.terms,
            Kind::Rule => &mut self.rules,
        }
    }

    /// A learned row (what `vocabulary_learned` announces): its id.
    pub(super) fn learn(&mut self, k: Kind, a: &str, b: &str) -> u64 {
        self.next_id += 1;
        let id = self.next_id;
        self.rows(k).push(Row {
            id,
            a: a.to_owned(),
            b: b.to_owned(),
            learned: true,
        });
        id
    }

    pub(super) fn ids(&self, k: Kind) -> Vec<u64> {
        match k {
            Kind::Term => self.terms.iter().map(|r| r.id).collect(),
            Kind::Rule => self.rules.iter().map(|r| r.id).collect(),
        }
    }

    fn view(k: Kind, r: &Row) -> Value {
        let source = if r.learned { "learned" } else { "manual" };
        match k {
            Kind::Term => json!({
                "id": r.id, "term": r.a, "source": source, "hits": 0,
                "created_at": "2026-12-16T10:00:00Z", "last_used_at": null,
            }),
            Kind::Rule => json!({
                "id": r.id, "from": r.a, "to": r.b, "source": source,
                "created_at": "2026-12-16T10:00:00Z", "last_used_at": null,
            }),
        }
    }

    /// Answers one call. `person`: the device has a person; `limit`: writes allowed in all.
    pub(super) fn handle(
        &mut self,
        call: Call<'_>,
        body: &[u8],
        person: bool,
        limit: Option<usize>,
    ) -> HookReply {
        if !person {
            return code(403, "person_required");
        }
        if call.is_write() {
            if limit.is_some_and(|l| self.writes >= l) {
                return code(429, "too_many_writes");
            }
            self.writes += 1;
        }
        match call {
            Call::List(k) => {
                let rows = self.rows(k).clone();
                let list: Vec<Value> = rows.iter().map(|r| Self::view(k, r)).collect();
                HookReply::Plain {
                    status: 200,
                    body: Value::Array(list).to_string().into_bytes(),
                }
            }
            Call::Add(k) => self.add(k, body),
            Call::Delete(k, id) => {
                let Some(id) = id
                    .parse::<u64>()
                    .ok()
                    .filter(|i| (1..=i64::MAX as u64).contains(i))
                else {
                    return invalid("id");
                };
                let rows = self.rows(k);
                match rows.iter().position(|r| r.id == id) {
                    None => detail(404, json!("Not found")),
                    Some(p) => {
                        rows.remove(p);
                        HookReply::Plain {
                            status: 204,
                            body: Vec::new(),
                        }
                    }
                }
            }
        }
    }

    fn add(&mut self, k: Kind, body: &[u8]) -> HookReply {
        let body: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
        let Some(obj) = body.as_object() else {
            return invalid("body");
        };
        // `extra="forbid"`.
        let allowed: &[&str] = match k {
            Kind::Term => &["term"],
            Kind::Rule => &["from", "to"],
        };
        if let Some(extra) = obj.keys().find(|key| !allowed.contains(&key.as_str())) {
            return invalid(extra);
        }
        let (a, b) = match k {
            Kind::Term => {
                let Some(t) = obj.get("term").and_then(|v| clean(v, TERM_MAX_BYTES)) else {
                    return invalid("term");
                };
                (t, String::new())
            }
            Kind::Rule => {
                let Some(from) = obj.get("from").and_then(|v| clean(v, RULE_MAX_BYTES)) else {
                    return invalid("from");
                };
                let Some(to) = obj.get("to").and_then(|v| clean(v, RULE_MAX_BYTES)) else {
                    return invalid("to");
                };
                (from, to)
            }
        };
        if let Some(r) = self
            .rows(k)
            .iter_mut()
            .find(|r| r.a.to_lowercase() == a.to_lowercase())
        {
            if k == Kind::Rule && r.b != b {
                return code(409, "rule_exists");
            }
            // The person now owns what was learned.
            r.learned = false;
            let view = Self::view(k, r);
            return HookReply::Plain {
                status: 200,
                body: view.to_string().into_bytes(),
            };
        }
        if self.rows(k).len() >= MAX_PER_OWNER {
            // At the cap a learned row makes room (rows are in id order: the oldest goes).
            let rows = self.rows(k);
            let Some(p) = rows.iter().position(|r| r.learned) else {
                return code(409, "vocabulary_full");
            };
            rows.remove(p);
        }
        self.next_id += 1;
        let row = Row {
            id: self.next_id,
            a,
            b,
            learned: false,
        };
        let view = Self::view(k, &row);
        self.rows(k).push(row);
        HookReply::Plain {
            status: 201,
            body: view.to_string().into_bytes(),
        }
    }
}
