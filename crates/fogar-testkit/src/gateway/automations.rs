//! `/automations` and `/notices` of the mock gateway, after §21 of the pinned gateway spec.
//! Served by the events hub.
//!
//! Modelled: both lists with `now`, snoozing a notice (idempotent by `request_id`),
//! cancelling, seen (repeatable), an order's notice (`outcome`, `card`) and going on with one that
//! waits (gateway 5.32), the limit of 100, `ring`, `ring_until` and `late` computed on every send, and
//! `404` on every route for a gateway without the feature (`HubConfig::automations` off).
//! Nothing goes off by itself: a test says when (`EventsHub::fire`).
//! NOT modelled: creating (`POST /automations`), which this product never does; the home's time
//! zone; a newer notice of the same automation taking the place of the unseen one; the
//! `automations_changed` of giving up an order that waits.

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
    Cancel(&'a str),
    Notices,
    Seen(&'a str),
    Snooze(&'a str),
    Continue(&'a str),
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
    /// An order: how it ends when it goes off.
    outcome: Option<&'static str>,
    sticky: bool,
    /// Of a notice: what left it.
    automation: Option<String>,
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
    /// An order of the agent's, which ends so (`waiting`, `done`…) when it goes off.
    pub order: Option<&'static str>,
    /// Its notice stays on screen.
    pub sticky: bool,
}

#[derive(Debug, Default)]
pub(super) struct Automations {
    active: Vec<Item>,
    notices: Vec<Item>,
    /// Notices already seen: marking one again is `204` too.
    seen: Vec<String>,
    /// Automations cancelled: cancelling one again is `204` too.
    cancelled: Vec<String>,
    /// What each snooze's `request_id` made; a repeated one answers it, also once it went off.
    snoozed: HashMap<String, Value>,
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
        let until = (self.kind != "reminder").then(|| self.at_ms + TIMER_RINGS_MS);
        let mut v = json!({
            "id": self.id, "kind": self.kind, "text": self.text, "due_at": iso(self.at_ms),
            "late": now > self.at_ms + LATE_MS,
            "ring": ring_here && until.is_none_or(|u| now < u),
            "ring_until": until.map(iso),
            "owner": self.owner(), "conversation": self.conversation,
            "automation_id": self.automation,
        });
        if self.kind == "order" {
            v["outcome"] = self.outcome.into();
            v["card"] = if self.sticky { "sticky" } else { "auto" }.into();
        }
        v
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
            kind: match (p.order, p.reminder) {
                (Some(_), _) => "order",
                (None, true) => "reminder",
                (None, false) => "timer",
            },
            text: p.text.map(str::to_owned),
            at_ms: now + p.in_s * 1000,
            duration_s: (!p.reminder && p.order.is_none()).then_some(p.in_s),
            days: p.days.to_vec(),
            home: p.home,
            conversation: p.conversation.map(str::to_owned),
            outcome: p.order,
            sticky: p.sticky,
            automation: None,
        });
        id
    }

    /// Its time came `ago_ms` ago: a notice with its own id. A repeating one stays active, and so
    /// does an order while its run waits.
    pub(super) fn fire(&mut self, id: &str, now: u64, ago_ms: u64) -> Option<String> {
        let ix = self.active.iter().position(|a| a.id == id)?;
        let mut n = self.active[ix].clone();
        if n.days.is_empty() && n.outcome != Some("waiting") {
            self.active.remove(ix);
        }
        n.automation = Some(n.id);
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
            Call::Snooze(id) => self.snooze(id, body, now),
            Call::Cancel(id) => match self.active.iter().position(|a| a.id == id) {
                None if self.cancelled.iter().any(|c| c == id) => (no_content(), Vec::new()),
                None => (code(404, "automation_not_found"), Vec::new()),
                Some(ix) => {
                    self.cancelled.push(self.active.remove(ix).id);
                    (no_content(), vec![json!({ "type": "automations_changed" })])
                }
            },
            Call::Continue(id) => {
                let waits =
                    |n: &&Item| n.automation.as_deref() == Some(id) && n.outcome == Some("waiting");
                let notice = self.notices.iter().find(waits).map(|n| n.id.clone());
                match (
                    self.active.iter().find(|a| a.id == id && a.kind == "order"),
                    notice,
                ) {
                    (Some(a), Some(n)) => {
                        let body = a.active_json();
                        let mut events: Vec<Value> = self.see(&n).into_iter().collect();
                        events.push(json!({ "type": "automations_changed" }));
                        (reply(200, &body), events)
                    }
                    (Some(_), None) => (code(409, "order_not_waiting"), Vec::new()),
                    (None, _) => (code(404, "automation_not_found"), Vec::new()),
                }
            }
            Call::Seen(id) => match self.see(id) {
                Some(ev) => (no_content(), vec![ev]),
                None if self.seen.iter().any(|s| s == id) => (no_content(), Vec::new()),
                None => (code(404, "notice_not_found"), Vec::new()),
            },
        };
        Done { reply, events }
    }

    /// The same thing `in_s` from now (its owner's), and the notice seen; the events it leaves.
    fn snooze(&mut self, id: &str, body: &[u8], now: u64) -> (HookReply, Vec<Value>) {
        let refuse = |status, c| (code(status, c), Vec::new());
        let v: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
        let known = |o: &serde_json::Map<String, Value>| {
            o.keys()
                .all(|k| ["in_s", "request_id"].contains(&k.as_str()))
        };
        let (true, Some(request_id), Some(in_s)) = (
            v.as_object().is_some_and(known),
            v["request_id"].as_str().filter(|r| !r.is_empty()),
            v["in_s"].as_u64().filter(|s| *s > 0),
        ) else {
            return refuse(422, "invalid_automation");
        };
        if let Some(a) = self.snoozed.get(request_id) {
            return (reply(200, a), Vec::new());
        }
        let Some(n) = self.notices.iter().find(|n| n.id == id).cloned() else {
            return if self.seen.iter().any(|s| s == id) {
                refuse(409, "notice_seen")
            } else {
                refuse(404, "notice_not_found")
            };
        };
        if self.active.iter().filter(|a| a.home == n.home).count() >= MAX_PER_OWNER {
            return refuse(409, "automations_limit");
        }
        let a = Item {
            id: self.id("au"),
            at_ms: now + in_s * 1000,
            duration_s: (n.kind == "timer").then_some(in_s),
            // An order's comes back as a reminder: nothing runs again.
            kind: if n.kind == "order" {
                "reminder"
            } else {
                n.kind
            },
            outcome: None,
            days: Vec::new(),
            ..n
        };
        let made = a.active_json();
        self.active.push(a);
        self.snoozed.insert(request_id.to_owned(), made.clone());
        let mut events: Vec<Value> = self.see(id).into_iter().collect();
        events.push(json!({ "type": "automations_changed" }));
        (reply(201, &made), events)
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
