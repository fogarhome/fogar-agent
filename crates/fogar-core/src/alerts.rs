//! Timers, reminders and the alerts they leave (IPC v20; the gateway's `/automations` and
//! `/notices`). Pure state: the engine does the calls, owns the clocks and publishes the views.
//!
//! - Each list is a [`Feed`]: one read at a time, one more after it if something changed meanwhile,
//!   and a read that failed is asked again until it comes (never while the last one came).
//! - Rows keep the gateway's times; the views are on this Mac's clock, corrected with the `now` of
//!   each read. A reply that crossed a sleep of the Mac says nothing about the clock: read again.
//! - `ring` is resolved against the wall clock when it is used ([`Alerts::expire`]), never by a
//!   timer armed long before: this Mac may have slept.
//! - The closed app is opened for an alert that rings at most once, and never for one an app
//!   already had on screen ([`Alerts::wants_app`]).
//! - An alert's voice starts by itself at most once ([`Alerts::announce`]).

use crate::conversation;
use fogar_ports::{
    clock::Mono,
    gateway_http::{HttpReply, PathId},
    ipc::{
        ALERT_TEXT_MAX_BYTES, ALERTS_MAX, AUTOMATIONS_MAX, AlertKind, AlertView, AutomationView,
        ListenState, OrderOutcome, Weekday,
    },
};
use fogar_proto::automations::{
    self as wire, Automation, AutomationKind, Listing, Notice, Outcome, decode_automations,
    decode_notices,
};
use std::{collections::HashSet, time::Duration};

/// The gateway's `now` has whole seconds and arrives late: a correction this close to the last one
/// is the same (else every read would move every time shown).
pub(crate) const CLOCK_SLACK_MS: u64 = 2_000;
/// While something rings until a given time, that time is checked at least this often: a timer
/// stops while the Mac sleeps and would come late by as much.
const RING_CHECK: Duration = Duration::from_secs(30);

/// How a read ended, for [`Feed::ended`].
pub(crate) struct Ended<'a> {
    pub(crate) reply: Option<&'a HttpReply>,
    /// Asking again may help (no answer, a 5xx); not after a refusal or a body over the cap.
    pub(crate) retry: bool,
    pub(crate) now: Mono,
    pub(crate) wall_ms: u64,
    /// The longest a read can take while the Mac is awake.
    pub(crate) longest: Duration,
    /// A failed read is asked again after these: the first time, and then.
    pub(crate) retry_after: (Duration, Duration),
}

/// One of the gateway's lists.
pub(crate) struct Feed<T> {
    /// `None`: this gateway has no timers, or it is not known yet.
    rows: Option<Vec<T>>,
    /// The wall time when the read in flight started.
    sent_ms: Option<u64>,
    /// Something changed while it ran: read once more after it.
    again: bool,
    /// A row was taken out while it ran, and its reply could bring it back: dropped.
    stale: bool,
    /// The last read did not come (or could not start).
    missing: bool,
    retry_at: Option<Mono>,
}

impl<T> Default for Feed<T> {
    fn default() -> Self {
        Self {
            rows: None,
            sent_ms: None,
            again: false,
            stale: false,
            missing: false,
            retry_at: None,
        }
    }
}

impl<T> Feed<T> {
    /// A read is wanted. `false`: one runs, and another follows it.
    pub(crate) fn want(&mut self) -> bool {
        self.retry_at = None;
        self.again = self.sent_ms.is_some();
        !self.again
    }

    /// The wanted read started at `sent_ms`; `None`: it could not (offline).
    pub(crate) fn started(&mut self, sent_ms: Option<u64>) {
        self.sent_ms = sent_ms;
        self.missing |= sent_ms.is_none();
    }

    pub(crate) fn retry_at(&self) -> Option<Mono> {
        self.retry_at
    }

    pub(crate) fn due(&self, now: Mono) -> bool {
        self.retry_at.is_some_and(|t| t.0 <= now.0)
    }

    /// The link is back in its place: whether a read is owed (its event will not come again).
    pub(crate) fn owed(&mut self) -> bool {
        std::mem::take(&mut self.missing)
    }

    /// Reads of before are never answered (a fresh link, a sign-out); the rows stay.
    pub(crate) fn forget_reads(&mut self) {
        let rows = self.rows.take();
        *self = Self {
            rows,
            ..Self::default()
        };
    }

    /// Takes a row out for good: also from the reply of a read in flight.
    fn remove(&mut self, gone: impl Fn(&T) -> bool) {
        if let Some(rows) = &mut self.rows {
            rows.retain(|r| !gone(r));
        }
        if self.sent_ms.is_some() {
            self.stale = true;
            self.again = true;
        }
    }

    /// A read ended. Returns the gateway's `now` if it came with one; [`Feed::reread`] says
    /// whether to read again.
    fn ended(
        &mut self,
        e: &Ended<'_>,
        decode: fn(&[u8]) -> Option<Listing<T>>,
        id: fn(&T) -> &str,
    ) -> Option<u64> {
        let sent = self.sent_ms.take().unwrap_or(e.wall_ms);
        let longest = u64::try_from(e.longest.as_millis()).unwrap_or(u64::MAX);
        // It ran for longer than a read can: the Mac slept (or its clock was set) meanwhile.
        let jumped = e.wall_ms.abs_diff(sent) > longest.saturating_add(CLOCK_SLACK_MS);
        self.again |= jumped;
        if std::mem::take(&mut self.stale) || jumped {
            return None;
        }
        let status = e.reply.map(|r| r.status);
        let Some(r) = e
            .reply
            .filter(|_| matches!(status, Some(200..=299 | 404)) && !e.retry)
        else {
            let (first, then) = e.retry_after;
            let after = if self.missing { then } else { first };
            self.missing = e.retry;
            self.retry_at = e.retry.then(|| e.now.saturating_add(after));
            return None;
        };
        self.missing = false;
        // An older gateway: 404, or its panel's page.
        let list = decode(&r.body).filter(|_| r.status != 404);
        let now_ms = list.as_ref().and_then(|l| l.now_ms);
        self.rows = list.map(|l| {
            let mut rows = l.rows;
            let mut ids = HashSet::new();
            // An id no call could name could never be seen or cancelled.
            rows.retain(|r| PathId::new(id(r)).is_some() && ids.insert(id(r).to_owned()));
            rows
        });
        now_ms
    }

    /// Something changed during the read that just ended.
    pub(crate) fn reread(&mut self) -> bool {
        std::mem::take(&mut self.again)
    }
}

#[derive(Default)]
pub(crate) struct Alerts {
    pub(crate) notices: Feed<Notice>,
    pub(crate) automations: Feed<Automation>,
    /// This Mac's clock minus the gateway's, in ms.
    offset_ms: i64,
    /// The alerts whose turn to sound by themselves passed; only ids still listed.
    /// shortcut: in memory only, so an alert that still rings may sound again after the agent
    /// restarts; store it if that ever bothers.
    announced: HashSet<String>,
    /// The alerts an app had on screen, or for which it was already asked to open; only ids still
    /// listed. shortcut: in memory only, like `announced`.
    app_done: HashSet<String>,
}

fn kind(k: AutomationKind) -> AlertKind {
    match k {
        AutomationKind::Timer => AlertKind::Timer,
        AutomationKind::Reminder => AlertKind::Reminder,
        AutomationKind::Order => AlertKind::Order,
    }
}

fn outcome(o: Outcome) -> OrderOutcome {
    match o {
        Outcome::Done => OrderOutcome::Done,
        Outcome::Failed => OrderOutcome::Failed,
        Outcome::Unconfirmed => OrderOutcome::Unconfirmed,
        Outcome::Waiting => OrderOutcome::Waiting,
        Outcome::Paused => OrderOutcome::Paused,
        Outcome::Limit => OrderOutcome::Limit,
    }
}

/// The person's words on one line, cleaned like a conversation title.
fn text(t: Option<&str>) -> Option<String> {
    let line = t?.replace(char::is_whitespace, " ");
    Some(conversation::clean(&line, ALERT_TEXT_MAX_BYTES))
}

/// Monday first, whatever order they came in.
fn days(d: &[wire::Weekday]) -> Vec<Weekday> {
    use wire::Weekday as W;
    [
        (W::Mon, Weekday::Mon),
        (W::Tue, Weekday::Tue),
        (W::Wed, Weekday::Wed),
        (W::Thu, Weekday::Thu),
        (W::Fri, Weekday::Fri),
        (W::Sat, Weekday::Sat),
        (W::Sun, Weekday::Sun),
    ]
    .into_iter()
    .filter(|(w, _)| d.contains(w))
    .map(|(_, v)| v)
    .collect()
}

/// `ring` as it is at `wall_ms`, for a view published before.
pub(crate) fn resolve_ring(alerts: &mut [AlertView], wall_ms: u64) {
    for a in alerts {
        a.ring &= a.ring_until_ms.is_none_or(|t| wall_ms < t);
    }
}

impl Alerts {
    /// The gateway's time on this Mac's clock.
    fn local(&self, ms: u64) -> u64 {
        ms.saturating_add_signed(self.offset_ms)
    }

    fn set_clock(&mut self, gateway_ms: Option<u64>, wall_ms: u64) {
        let Some(gateway_ms) = gateway_ms else {
            return;
        };
        let offset = i64::try_from(i128::from(wall_ms) - i128::from(gateway_ms)).unwrap_or(0);
        if offset.abs_diff(self.offset_ms) > CLOCK_SLACK_MS {
            self.offset_ms = offset;
        }
    }

    pub(crate) fn notices_read(&mut self, e: &Ended<'_>) {
        let now = self.notices.ended(e, decode_notices, |n| &n.id);
        self.set_clock(now, e.wall_ms);
        if let Some(rows) = &self.notices.rows {
            self.announced.retain(|id| rows.iter().any(|n| n.id == *id));
            self.app_done.retain(|id| rows.iter().any(|n| n.id == *id));
        }
    }

    pub(crate) fn automations_read(&mut self, e: &Ended<'_>) {
        let now = self.automations.ended(e, decode_automations, |a| &a.id);
        self.set_clock(now, e.wall_ms);
    }

    pub(crate) fn forget_reads(&mut self) {
        self.notices.forget_reads();
        self.automations.forget_reads();
    }

    /// `None`: there is no list to know from.
    pub(crate) fn has_alert(&self, id: &str) -> Option<bool> {
        let rows = self.notices.rows.as_ref()?;
        Some(rows.iter().any(|n| n.id == id))
    }

    /// The order this alert says waits for a permission.
    pub(crate) fn waiting_order(&self, id: &str) -> Option<PathId> {
        let mut rows = self.notices.rows.iter().flatten();
        let n = rows.find(|n| n.id == id && n.outcome == Some(Outcome::Waiting))?;
        PathId::new(n.automation.as_deref()?)
    }

    pub(crate) fn has_automation(&self, id: &str) -> Option<bool> {
        let rows = self.automations.rows.as_ref()?;
        Some(rows.iter().any(|a| a.id == id))
    }

    pub(crate) fn remove_alert(&mut self, id: &str) {
        self.notices.remove(|n| n.id == id);
        self.announced.remove(id);
        self.app_done.remove(id);
    }

    pub(crate) fn remove_automation(&mut self, id: &str) {
        self.automations.remove(|a| a.id == id);
    }

    /// The alert is on screen for the first time while it rings here: its one chance to sound by
    /// itself, whether or not something else keeps it silent (its voice is never queued).
    /// After [`Alerts::expire`].
    pub(crate) fn announce(&mut self, id: &str) -> bool {
        self.rings(id) && self.announced.insert(id.to_owned())
    }

    /// As of the last [`Alerts::expire`].
    pub(crate) fn rings(&self, id: &str) -> bool {
        let rows = self.notices.rows.as_deref().unwrap_or_default();
        rows.iter().any(|n| n.id == id && n.ring)
    }

    /// An app has it on screen. If the person quits it now, it is not opened again for this one.
    pub(crate) fn shown(&mut self, id: &str) {
        if self.has_alert(id) == Some(true) {
            self.app_done.insert(id.to_owned());
        }
    }

    /// Some alert rings, as of the last [`Alerts::expire`], that no app ever showed.
    pub(crate) fn wants_app(&self) -> bool {
        let mut rows = self.notices.rows.iter().flatten();
        rows.any(|n| n.ring && !self.app_done.contains(&n.id))
    }

    /// The app was asked to open: the one chance of every alert that rings now.
    pub(crate) fn app_asked(&mut self) {
        let ringing = self.notices.rows.iter().flatten().filter(|n| n.ring);
        self.app_done.extend(ringing.map(|n| n.id.clone()));
    }

    /// The person listened to it (so it was on screen): it does not sound by itself later.
    pub(crate) fn listened(&mut self, id: &str) {
        self.shown(id);
        self.announced.insert(id.to_owned());
    }

    /// The ones whose `ring_until` passed no longer ring. Returns whether any did.
    pub(crate) fn expire(&mut self, wall_ms: u64) -> bool {
        let offset = self.offset_ms;
        let mut changed = false;
        for n in self.notices.rows.iter_mut().flatten().filter(|n| n.ring) {
            n.ring = n
                .ring_until_ms
                .is_none_or(|t| wall_ms < t.saturating_add_signed(offset));
            changed |= !n.ring;
        }
        changed
    }

    /// How long until the next look at what rings (`None`: nothing stops ringing by itself).
    pub(crate) fn ring_check(&self, wall_ms: u64) -> Option<Duration> {
        let rows = self.notices.rows.iter().flatten().filter(|n| n.ring);
        rows.filter_map(|n| n.ring_until_ms)
            .min()
            .map(|t| Duration::from_millis(self.local(t).saturating_sub(wall_ms)).min(RING_CHECK))
    }

    /// The one being heard first (never sounding out of view), then the ones that ring, then the
    /// latest. `voice`: the alert being listened to.
    pub(crate) fn alerts(&self, voice: Option<(&str, ListenState)>) -> Option<Vec<AlertView>> {
        let mut rows: Vec<&Notice> = self.notices.rows.as_ref()?.iter().collect();
        // Stable: they came latest first.
        let heard = voice
            .filter(|(_, s)| matches!(s, ListenState::Loading | ListenState::Playing))
            .map(|(id, _)| id);
        rows.sort_by_key(|n| (heard != Some(n.id.as_str()), !n.ring));
        let view = |n: &Notice| {
            let mut v = AlertView::default();
            v.id = n.id.clone();
            v.kind = kind(n.kind);
            v.text = text(n.text.as_deref());
            v.due_ms = self.local(n.due_at_ms);
            v.late = n.late;
            v.ring = n.ring;
            v.ring_until_ms = n.ring_until_ms.map(|t| self.local(t));
            v.home = n.home;
            v.conversation = n.conversation.clone().filter(|c| PathId::new(c).is_some());
            v.voice = voice.filter(|(id, _)| *id == n.id).map(|(_, s)| s);
            v.outcome = n.outcome.map(outcome);
            v.sticky = n.sticky;
            v
        };
        Some(rows.into_iter().take(ALERTS_MAX).map(view).collect())
    }

    /// Soonest first.
    pub(crate) fn automations(&self) -> Option<Vec<AutomationView>> {
        let mut rows: Vec<&Automation> = self.automations.rows.as_ref()?.iter().collect();
        rows.sort_by_key(|a| a.next_at_ms);
        let view = |a: &Automation| {
            let mut v = AutomationView::default();
            v.id = a.id.clone();
            v.kind = kind(a.kind);
            v.text = text(a.text.as_deref());
            v.next_ms = self.local(a.next_at_ms);
            v.duration_s = a.duration_s;
            v.days = days(&a.days);
            v.home = a.home;
            v
        };
        Some(rows.into_iter().take(AUTOMATIONS_MAX).map(view).collect())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    /// 2026-12-25T18:00:00Z.
    const T0: u64 = 1_798_221_600_000;
    const FIRST: Duration = Duration::from_secs(5);
    const THEN: Duration = Duration::from_secs(30);

    fn notice(id: &str, due: &str, until: Option<&str>) -> Value {
        json!({"id": id, "kind": "timer", "due_at": format!("2026-12-25T{due}Z"), "ring": true,
               "ring_until": until.map(|u| format!("2026-12-25T{u}Z"))})
    }

    fn body(now: &str, rows: &[Value]) -> HttpReply {
        reply(
            200,
            &json!({"now": format!("2026-12-25T{now}Z"), "notices": rows}).to_string(),
        )
    }

    fn reply(status: u16, body: &str) -> HttpReply {
        HttpReply::new(status, body.into())
    }

    /// One read of the notices sent at `sent` and answered at `wall`.
    fn read(a: &mut Alerts, reply: Option<&HttpReply>, sent: u64, wall: u64) {
        assert!(a.notices.want());
        a.notices.started(Some(sent));
        a.notices_read(&Ended {
            reply,
            retry: reply.is_none_or(|r| r.status >= 500),
            now: Mono::ZERO,
            wall_ms: wall,
            longest: Duration::from_secs(10),
            retry_after: (FIRST, THEN),
        });
    }

    fn ids(a: &Alerts) -> Vec<String> {
        let v = a.alerts(None).unwrap_or_default();
        v.into_iter().map(|v| v.id).collect()
    }

    #[test]
    fn times_are_on_this_macs_clock_and_do_not_move_with_each_read() {
        let mut a = Alerts::default();
        let rows = [notice("n-1", "17:59:00", Some("18:09:00"))];
        // This Mac is an hour ahead.
        let hour = 3_600_000;
        read(&mut a, Some(&body("18:00:00", &rows)), T0 + hour, T0 + hour);
        let v = a.alerts(None).unwrap();
        assert_eq!(v[0].due_ms, T0 + hour - 60_000);
        assert_eq!(v[0].ring_until_ms, Some(T0 + hour + 540_000));
        let later = T0 + hour + 900;
        read(&mut a, Some(&body("18:00:00", &rows)), later, later);
        assert_eq!(a.alerts(None).unwrap(), v, "within the gateway's rounding");
        assert_eq!(a.ring_check(T0 + hour), Some(RING_CHECK));
        assert_eq!(
            a.ring_check(T0 + hour + 539_000),
            Some(Duration::from_secs(1))
        );
        assert!(!a.expire(T0 + hour + 539_999) && a.expire(T0 + hour + 540_000));
        assert_eq!(a.ring_check(T0 + hour + 540_000), None);
        assert!(!a.announce("n-1"));
    }

    #[test]
    fn extreme_clocks_saturate() {
        let mut a = Alerts::default();
        let rows = [notice("n-1", "17:59:00", Some("18:09:00"))];
        for wall in [0, u64::MAX] {
            read(&mut a, Some(&body("18:00:00", &rows)), wall, wall);
            a.expire(wall);
            assert_eq!(a.alerts(None).unwrap().len(), 1);
        }
    }

    #[test]
    fn a_reply_that_crossed_a_sleep_is_read_again() {
        let mut a = Alerts::default();
        let r = body("18:00:00", &[notice("n-1", "17:59:00", None)]);
        read(&mut a, Some(&r), T0, T0 + 3_600_000);
        assert!(a.alerts(None).is_none() && a.notices.reread());
        read(&mut a, Some(&r), T0, T0 + 9_000);
        assert!(a.alerts(None).is_some() && !a.notices.reread());
    }

    #[test]
    fn what_was_taken_out_during_a_read_does_not_come_back() {
        let mut a = Alerts::default();
        let r = body("18:00:00", &[notice("n-1", "17:59:00", None)]);
        read(&mut a, Some(&r), T0, T0);
        assert!(a.notices.want());
        a.notices.started(Some(T0));
        a.remove_alert("n-1");
        a.notices_read(&Ended {
            reply: Some(&r),
            retry: false,
            now: Mono::ZERO,
            wall_ms: T0,
            longest: FIRST,
            retry_after: (FIRST, THEN),
        });
        assert!(ids(&a).is_empty());
        assert!(a.notices.reread(), "and it is read again");
    }

    #[test]
    fn an_older_gateway_hides_the_list_and_a_failure_keeps_it() {
        let mut a = Alerts::default();
        let r = body("18:00:00", &[notice("n-1", "17:59:00", None)]);
        read(&mut a, Some(&r), T0, T0);
        assert!(a.announce("n-1") && !a.announce("n-1"), "once");
        // Asked again: soon, then slower.
        read(&mut a, None, T0, T0);
        assert_eq!(a.notices.retry_at(), Some(Mono(FIRST)));
        read(&mut a, Some(&reply(503, "")), T0, T0);
        assert_eq!(a.notices.retry_at(), Some(Mono(THEN)));
        read(&mut a, Some(&reply(403, "")), T0, T0);
        assert_eq!(a.notices.retry_at(), None, "a refusal stays one");
        assert_eq!(ids(&a), ["n-1"]);
        for old in [
            reply(404, r#"{"detail":"Not Found"}"#),
            reply(200, "<!doctype html>"),
        ] {
            read(&mut a, Some(&old), T0, T0);
            assert!(a.alerts(None).is_none());
            assert_eq!(a.notices.retry_at(), None);
        }
        // Back: it was announced already.
        read(&mut a, Some(&r), T0, T0);
        assert!(!a.announce("n-1"));
        read(&mut a, Some(&body("18:00:00", &[])), T0, T0);
        assert!(a.announced.is_empty(), "only what is still listed");
    }

    #[test]
    fn a_text_is_one_clean_line() {
        let t = text(Some("saca\nla \u{202E}basura\u{7}"));
        assert_eq!(t.as_deref(), Some("saca la basura"));
        assert_eq!(text(None), None);
    }

    #[test]
    fn order_bounds_and_bad_rows() {
        let mut a = Alerts::default();
        let mut rows = vec![
            notice("a/b", "17:00:00", None),
            notice("old", "16:00:00", None),
            notice("old", "16:00:00", None),
        ];
        for i in 0..70 {
            let mut n = notice(&format!("n-{i}"), &format!("17:{:02}:00", i % 60), None);
            n["ring"] = json!(false);
            rows.push(n);
        }
        read(&mut a, Some(&body("18:00:00", &rows)), T0, T0);
        let got = ids(&a);
        assert_eq!(got.len(), ALERTS_MAX);
        assert_eq!(&got[..2], ["old", "n-59"], "what rings, then the latest");
        assert_eq!(a.has_alert("n-0"), Some(true), "kept beyond the view");
        let first = |s| a.alerts(Some(("n-0", s))).unwrap()[0].id.clone();
        assert_eq!(first(ListenState::Playing), "n-0", "heard, so in view");
        assert_eq!(first(ListenState::Failed), "old");
        assert_eq!(a.has_alert("a/b"), Some(false));

        let list = json!({"automations": [
            {"id": "b", "kind": "reminder", "text": "x", "next_at": "2026-12-26T18:00:00Z",
             "days": ["sun", "mon"]},
            {"id": "a", "kind": "timer", "next_at": "2026-12-25T18:00:00Z", "duration_s": 60},
        ]});
        assert!(a.automations.want());
        a.automations.started(Some(T0));
        a.automations_read(&Ended {
            reply: Some(&reply(200, &list.to_string())),
            retry: false,
            now: Mono::ZERO,
            wall_ms: T0,
            longest: FIRST,
            retry_after: (FIRST, THEN),
        });
        let v = a.automations().unwrap();
        assert_eq!((v[0].id.as_str(), v[1].id.as_str()), ("a", "b"));
        assert_eq!(v[1].days, [Weekday::Mon, Weekday::Sun]);
    }
}
