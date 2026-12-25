//! `/automations` and `/notices` of the mock gateway, after the contract agreed on 2026-12-25 (vault,
//! spec «Automatizaciones: temporizadores, recordatorios y avisos»; no gateway has shipped it
//! yet, so nothing here is pinned to a commit). Served by the events hub.
//!
//! Modelled: both lists with `now`, creating with `in_s` (idempotent by `request_id`), cancelling,
//! seen (repeatable), the limit of 100, `ring`, `ring_until` and `late` computed on every send, and
//! `404` on every route for a gateway without the feature (`HubConfig::automations` off).
//! Nothing goes off by itself: a test says when (`EventsHub::fire`).
//! NOT modelled: creating with `at` / `days` (`422`), the home's time zone, `in_the_past`,
//! `timezone_not_set`.

use super::http::HookReply;
use serde_json::{Value, json};
use std::collections::HashMap;

/// Active automations per owner.
const MAX_PER_OWNER: usize = 100;
/// A timer rings for ten minutes; a reminder until it is seen.
const TIMER_RINGS_MS: u64 = 10 * 60_000;
/// Sent this long after its time, a notice is `late`.
const LATE_MS: u64 = 60_000;

#[derive(Debug, Clone, Copy)]
pub(super) enum Call<'a> {
    List,
    Create,
    Cancel(&'a str),
    Notices,
    Seen(&'a str),
}

impl Call<'_> {
    pub(super) fn is_write(&self) -> bool {
        !matches!(self, Call::List | Call::Notices)
    }
}

/// One automation, active or gone off (then it is a notice).
#[derive(Debug, Clone)]
struct Item {
    id: String,
    kind: &'static str,
    text: Option<String>,
    at_ms: u64,
    duration_s: Option<u64>,
    days: Vec<&'static str>,
    home: bool,
    conversation: Option<String>,
    request_id: Option<String>,
}

/// What a test plants (`EventsHub::add_automation`).
#[derive(Debug, Clone, Default)]
pub struct Planted<'a> {
    /// `None`: a timer with no name.
    pub text: Option<&'a str>,
    /// A reminder instead of a timer.
    pub reminder: bool,
    pub in_s: u64,
    /// The days it repeats (`mon`…): it stays active once it goes off.
    pub days: &'a [&'static str],
    pub home: bool,
    pub conversation: Option<&'a str>,
}

#[derive(Debug, Default)]
pub(super) struct Automations {
    active: Vec<Item>,
    notices: Vec<Item>,
    /// Notices already seen: marking one again is `204` too.
    seen: Vec<String>,
    /// Automations cancelled: cancelling one again is `204` too.
    cancelled: Vec<String>,
    /// What each `request_id` made; a repeated one answers it, also once it went off.
    created: HashMap<String, Value>,
    next_id: u64,
}

/// What a call answered, and the events it leaves.
pub(super) struct Done {
    pub(super) reply: HookReply,
    pub(super) events: Vec<Value>,
}

fn reply(status: u16, body: &Value) -> HookReply {
    HookReply::Plain {
        status,
        body: body.to_string().into_bytes(),
    }
}

fn code(status: u16, c: &str) -> HookReply {
    reply(status, &json!({ "detail": c }))
}

fn no_content() -> HookReply {
    HookReply::Plain {
        status: 204,
        body: Vec::new(),
    }
}

/// ms since 1970 as the gateway writes it: whole seconds and `Z` (`2026-12-25T18:00:00Z`).
fn iso(ms: u64) -> String {
    let (days, ms_of_day) = (ms / 86_400_000, ms % 86_400_000);
    // `civil_from_days` (H. Hinnant), for dates after 1970.
    let z = days + 719_468;
    let (era, doe) = (z / 146_097, z % 146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let (d, m) = (
        doy - (153 * mp + 2) / 5 + 1,
        if mp < 10 { mp + 3 } else { mp - 9 },
    );
    let y = yoe + era * 400 + u64::from(m <= 2);
    let s = ms_of_day / 1000;
    format!(
        "{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z",
        s / 3600,
        s / 60 % 60,
        s % 60
    )
}

impl Item {
    fn owner(&self) -> &'static str {
        if self.home { "home" } else { "person" }
    }

    fn active_json(&self) -> Value {
        json!({
            "id": self.id, "kind": self.kind, "text": self.text, "next_at": iso(self.at_ms),
            "duration_s": self.duration_s, "local_time": null, "days": self.days,
            "owner": self.owner(), "conversation": self.conversation, "device": null,
            "created_at": iso(self.at_ms.saturating_sub(self.duration_s.unwrap_or(0) * 1000)),
        })
    }

    fn notice_json(&self, now: u64, ring_here: bool) -> Value {
        let until = (self.kind == "timer").then(|| self.at_ms + TIMER_RINGS_MS);
        json!({
            "id": self.id, "kind": self.kind, "text": self.text, "due_at": iso(self.at_ms),
            "late": now > self.at_ms + LATE_MS,
            "ring": ring_here && until.is_none_or(|u| now < u),
            "ring_until": until.map(iso),
            "owner": self.owner(), "conversation": self.conversation,
        })
    }
}

impl Automations {
    fn id(&mut self, prefix: &str) -> String {
        self.next_id += 1;
        format!("{prefix}-{}", self.next_id)
    }

    pub(super) fn add(&mut self, p: &Planted<'_>, now: u64) -> String {
        let id = self.id("au");
        self.active.push(Item {
            id: id.clone(),
            kind: if p.reminder { "reminder" } else { "timer" },
            text: p.text.map(str::to_owned),
            at_ms: now + p.in_s * 1000,
            duration_s: (!p.reminder).then_some(p.in_s),
            days: p.days.to_vec(),
            home: p.home,
            conversation: p.conversation.map(str::to_owned),
            request_id: None,
        });
        id
    }

    /// Its time came `ago_ms` ago: a notice with its own id. A repeating one stays active.
    pub(super) fn fire(&mut self, id: &str, now: u64, ago_ms: u64) -> Option<String> {
        let ix = self.active.iter().position(|a| a.id == id)?;
        let mut n = self.active[ix].clone();
        if n.days.is_empty() {
            self.active.remove(ix);
        }
        n.id = self.id("no");
        n.at_ms = now.saturating_sub(ago_ms);
        self.notices.push(n);
        self.notices.last().map(|n| n.id.clone())
    }

    pub(super) fn notice_event(&self, id: &str, now: u64, ring_here: bool) -> Option<Value> {
        let n = self.notices.iter().find(|n| n.id == id)?;
        Some(json!({ "type": "notice", "notice": n.notice_json(now, ring_here) }))
    }

    /// Seen here or on another device; the event it leaves. `None`: it was not waiting.
    pub(super) fn see(&mut self, id: &str) -> Option<Value> {
        let ix = self.notices.iter().position(|n| n.id == id)?;
        self.seen.push(self.notices.remove(ix).id);
        Some(json!({ "type": "notice_seen", "id": id }))
    }

    pub(super) fn active_ids(&self) -> Vec<String> {
        self.active.iter().map(|a| a.id.clone()).collect()
    }

    pub(super) fn notice_ids(&self) -> Vec<String> {
        self.notices.iter().map(|a| a.id.clone()).collect()
    }

    pub(super) fn has_notice(&self, id: &str) -> bool {
        self.notices.iter().any(|n| n.id == id)
    }

    pub(super) fn handle(
        &mut self,
        call: Call<'_>,
        body: &[u8],
        now: u64,
        ring_here: bool,
    ) -> Done {
        let changed = || vec![json!({ "type": "automations_changed" })];
        let (reply, events) = match call {
            Call::List => {
                let mut rows: Vec<&Item> = self.active.iter().collect();
                rows.sort_by_key(|a| a.at_ms);
                let rows: Vec<Value> = rows.into_iter().map(Item::active_json).collect();
                let body = json!({
                    "now": iso(now), "timezone": "Europe/Madrid", "automations": rows,
                });
                (reply(200, &body), Vec::new())
            }
            Call::Notices => {
                let mut rows: Vec<&Item> = self.notices.iter().collect();
                rows.sort_by_key(|n| n.at_ms);
                let rows: Vec<Value> = rows
                    .into_iter()
                    .map(|n| n.notice_json(now, ring_here))
                    .collect();
                (
                    reply(200, &json!({ "now": iso(now), "notices": rows })),
                    Vec::new(),
                )
            }
            Call::Create => {
                let known = self.active.len();
                let r = self.create(body, now);
                let grew = self.active.len() > known;
                (r, if grew { changed() } else { Vec::new() })
            }
            Call::Cancel(id) => match self.active.iter().position(|a| a.id == id) {
                None if self.cancelled.iter().any(|c| c == id) => (no_content(), Vec::new()),
                None => (code(404, "automation_not_found"), Vec::new()),
                Some(ix) => {
                    self.cancelled.push(self.active.remove(ix).id);
                    (no_content(), changed())
                }
            },
            Call::Seen(id) => match self.see(id) {
                Some(ev) => (no_content(), vec![ev]),
                None if self.seen.iter().any(|s| s == id) => (no_content(), Vec::new()),
                None => (code(404, "notice_not_found"), Vec::new()),
            },
        };
        Done { reply, events }
    }

    fn create(&mut self, body: &[u8], now: u64) -> HookReply {
        let bad = || code(422, "invalid_automation");
        let v: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
        let Some(o) = v.as_object() else {
            return bad();
        };
        let allowed = ["kind", "text", "in_s", "conversation", "request_id"];
        if o.keys().any(|k| !allowed.contains(&k.as_str())) {
            return bad();
        }
        let str_of = |k: &str| o.get(k).and_then(Value::as_str);
        let (Some(request_id), Some(in_s)) = (
            str_of("request_id").filter(|r| !r.is_empty()),
            o.get("in_s").and_then(Value::as_u64).filter(|s| *s > 0),
        ) else {
            return bad();
        };
        let text = str_of("text").map(str::trim).filter(|t| !t.is_empty());
        if text.is_some_and(|t| t.chars().count() > 500) {
            return bad();
        }
        let kind = match str_of("kind") {
            Some("timer") => "timer",
            Some("reminder") if text.is_some() => "reminder",
            _ => return bad(),
        };
        let same = |a: &&Item| a.request_id.as_deref() == Some(request_id);
        let known = self.active.iter().find(same).map(Item::active_json);
        if let Some(a) = known.or_else(|| self.created.get(request_id).cloned()) {
            return reply(200, &a);
        }
        if self.active.iter().filter(|a| !a.home).count() >= MAX_PER_OWNER {
            return code(409, "automations_limit");
        }
        let planted = Planted {
            text,
            reminder: kind == "reminder",
            in_s,
            conversation: str_of("conversation"),
            ..Planted::default()
        };
        self.add(&planted, now);
        let Some(a) = self.active.last_mut() else {
            return bad();
        };
        a.request_id = Some(request_id.to_owned());
        let a = a.active_json();
        self.created.insert(request_id.to_owned(), a.clone());
        reply(201, &a)
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn iso_dates() {
        for (ms, s) in [
            (0, "1970-01-01T00:00:00Z"),
            (1_798_221_600_000, "2026-12-25T18:00:00Z"),
            (1_709_164_800_000, "2024-02-29T00:00:00Z"),
        ] {
            assert_eq!(super::iso(ms), s);
            assert_eq!(fogar_proto::automations::parse_utc_ms(s), Some(ms));
        }
    }
}
