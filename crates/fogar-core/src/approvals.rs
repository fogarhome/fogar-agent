//! The approvals tray (IPC v10, gateway §20): every pending approval the account sees, from
//! `GET /approvals` and the `/events` `approval_*` events, plus the just-closed ones held for
//! [`RESOLVED_HOLD`] so the app can say «Aprobado por …». Pure state: the engine does the calls,
//! owns the clock and publishes [`Tray::items`].
//!
//! - Each `GET /approvals` read REPLACES the pending set ([`Tray::replace`]): ids are the
//!   gateway's in-memory UUIDs and all change after it restarts.
//! - An event without a usable id (empty, or not a [`PathId`]) is dropped: it could never be
//!   answered. Text is cut at ingest (`APPROVAL_TITLE_MAX_BYTES`, `APPROVAL_SUMMARY_MAX_BYTES`).
//! - The `summary` (an `exec`'s command) never hides anything: control, bidi and invisible
//!   characters other than line breaks and tabs are shown escaped (`<U+202E>`), never dropped,
//!   and such a summary, like one cut at ingest, is marked `cut` (the app then offers no
//!   «Aprobar» for an `exec`). `title` and `by` are cleaned like a conversation title.
//! - Full (`queues::APPROVALS`): a held resolved one goes first, otherwise the newest is refused
//!   (the engine counts it and reads again on the next resync). The most urgent never goes.
//! - No expiry timer: the gateway sends `approval_resolved` `expired` itself. The only timer is
//!   the hold of closed ones, so an empty tray never wakes the engine.

use crate::{conversation, queues};
use fogar_ports::{
    clock::Mono,
    gateway_http::PathId,
    ipc::{
        APPROVAL_SUMMARY_MAX_BYTES, APPROVAL_TITLE_MAX_BYTES, ApprovalDecision, ApprovalKind,
        ApprovalResolution, ApprovalRisk, ApprovalView,
    },
};
use fogar_proto::events::{self as ev, ApprovalEv, Event};
use std::{fmt::Write as _, time::Duration};

/// How long a closed approval stays in the tray (its card shows who answered).
pub(crate) const RESOLVED_HOLD: Duration = Duration::from_secs(8);

struct Item {
    view: ApprovalView,
    /// `Some` once closed: it leaves the tray then.
    drop_at: Option<Mono>,
}

/// What [`Tray::request`] did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Added {
    Changed,
    Same,
    /// The tray is full of pending ones: refused.
    Full,
}

#[derive(Default)]
pub(crate) struct Tray {
    /// Oldest first, as the gateway lists them; ≤ `queues::APPROVALS`.
    items: Vec<Item>,
}

pub(crate) fn decision(d: ev::ApprovalDecision) -> ApprovalDecision {
    match d {
        ev::ApprovalDecision::Approved => ApprovalDecision::Approved,
        ev::ApprovalDecision::Denied => ApprovalDecision::Denied,
        ev::ApprovalDecision::Expired => ApprovalDecision::Expired,
        ev::ApprovalDecision::Resolved => ApprovalDecision::Resolved,
    }
}

/// An `approval_*` event in the form the tray keeps (already cut and escaped), so the replay
/// buffer never holds raw gateway text.
#[derive(Clone)]
pub(crate) enum Change {
    Requested(ApprovalView),
    Resolved {
        id: String,
        decision: ApprovalDecision,
        by: Option<String>,
    },
}

/// `None` for anything that is not a usable `approval_*` event.
pub(crate) fn change(e: Event) -> Option<Change> {
    match e {
        Event::ApprovalRequested(a) => view(a).map(Change::Requested),
        Event::ApprovalResolved(r) => {
            PathId::new(&r.id)?;
            Some(Change::Resolved {
                id: r.id,
                decision: decision(r.decision),
                by: r
                    .by
                    .map(|b| conversation::clean(&b, conversation::ID_MAX_BYTES)),
            })
        }
        _ => None,
    }
}

/// `s` with every control, bidi or invisible character but `\n` and `\t` written out as
/// `<U+XXXX>`; `true` when there was one.
fn escaped(s: &str) -> (String, bool) {
    let hidden = |c: char| crate::discovery::spoofing(c) && !matches!(c, '\n' | '\t');
    if !s.chars().any(hidden) {
        return (s.to_owned(), false);
    }
    let mut out = String::with_capacity(s.len() + 16);
    for c in s.chars() {
        if hidden(c) {
            let _ = write!(out, "<U+{:04X}>", u32::from(c));
        } else {
            out.push(c);
        }
    }
    (out, true)
}

/// The view of one `approval_requested`; `None` when its id could never be answered.
fn view(e: ApprovalEv) -> Option<ApprovalView> {
    PathId::new(&e.id)?;
    let mut v = ApprovalView::default();
    v.conversation = conversation::bounded(&e.conversation).to_owned();
    v.kind = match e.kind {
        ev::ApprovalKind::Exec => ApprovalKind::Exec,
        ev::ApprovalKind::Plugin => ApprovalKind::Plugin,
        ev::ApprovalKind::Other => ApprovalKind::Other,
    };
    v.risk = match e.risk {
        ev::ApprovalRisk::Normal => ApprovalRisk::Normal,
        ev::ApprovalRisk::High => ApprovalRisk::High,
    };
    v.title = conversation::clean(&e.title, APPROVAL_TITLE_MAX_BYTES);
    let (summary, hidden) = escaped(&e.summary);
    v.summary = conversation::cut(&summary, APPROVAL_SUMMARY_MAX_BYTES).to_owned();
    v.cut = hidden || v.summary.len() < summary.len() || v.title.len() < e.title.len();
    v.expires_at = e
        .expires_at
        .as_deref()
        .map(|s| conversation::bounded(s).to_owned());
    v.id = e.id;
    Some(v)
}

impl Tray {
    fn pos(&self, id: &str) -> Option<usize> {
        self.items.iter().position(|i| i.view.id == id)
    }

    /// Pending (not closed) and so answerable.
    pub(crate) fn is_pending(&self, id: &str) -> bool {
        self.pos(id)
            .is_some_and(|p| self.items[p].drop_at.is_none())
    }

    /// `approval_requested` (see [`change`]).
    pub(crate) fn request(&mut self, v: ApprovalView) -> Added {
        if let Some(p) = self.pos(&v.id) {
            let it = &mut self.items[p];
            if it.view == v && it.drop_at.is_none() {
                return Added::Same;
            }
            *it = Item {
                view: v,
                drop_at: None,
            };
            return Added::Changed;
        }
        if self.items.len() >= queues::APPROVALS {
            match self.items.iter().position(|i| i.drop_at.is_some()) {
                Some(p) => {
                    self.items.remove(p);
                }
                None => return Added::Full,
            }
        }
        self.items.push(Item {
            view: v,
            drop_at: None,
        });
        Added::Changed
    }

    /// `approval_resolved` (or our own answer): closed, held until `now + RESOLVED_HOLD`. A
    /// closed one only takes a newer `by` (the event after our own answer names who). `false`
    /// for an id not in the tray.
    pub(crate) fn resolve(
        &mut self,
        id: &str,
        decision: ApprovalDecision,
        by: Option<&str>,
        now: Mono,
    ) -> bool {
        let Some(p) = self.pos(id) else {
            return false;
        };
        let by = by.map(str::to_owned);
        let it = &mut self.items[p];
        let r = match (&it.view.resolved, it.drop_at) {
            (Some(old), Some(_)) if by.is_none() => old.clone(),
            (Some(old), Some(_)) => ApprovalResolution::new(old.decision, by),
            _ => ApprovalResolution::new(decision, by),
        };
        if it.view.resolved.as_ref() == Some(&r) {
            return false;
        }
        it.view.resolved = Some(r);
        it.drop_at.get_or_insert(now.saturating_add(RESOLVED_HOLD));
        true
    }

    /// Gone from the gateway (`404`): out at once.
    pub(crate) fn remove(&mut self, id: &str) -> bool {
        self.pos(id).map(|p| self.items.remove(p)).is_some()
    }

    /// A `GET /approvals` read: the pending set becomes exactly `list` (its first
    /// `queues::APPROVALS` usable ones); closed ones still held stay while there is room.
    /// Returns whether anything changed.
    pub(crate) fn replace(&mut self, list: Vec<ApprovalEv>) -> bool {
        let mut items: Vec<Item> = list
            .into_iter()
            .filter_map(view)
            .take(queues::APPROVALS)
            .map(|view| Item {
                view,
                drop_at: None,
            })
            .collect();
        let before = self.items();
        let held: Vec<Item> = std::mem::take(&mut self.items)
            .into_iter()
            .filter(|i| i.drop_at.is_some() && !items.iter().any(|n| n.view.id == i.view.id))
            .collect();
        let room = queues::APPROVALS - items.len();
        items.extend(held.into_iter().take(room));
        self.items = items;
        self.items.len() != before.len()
            || self.items.iter().zip(&before).any(|(i, b)| i.view != *b)
    }

    /// Drops the closed ones whose hold ended.
    pub(crate) fn tick(&mut self, now: Mono) -> bool {
        let n = self.items.len();
        self.items.retain(|i| i.drop_at.is_none_or(|t| t.0 > now.0));
        n != self.items.len()
    }

    /// When the next held one leaves (`None`: nothing held, no timer).
    pub(crate) fn next_at(&self) -> Option<Mono> {
        self.items
            .iter()
            .filter_map(|i| i.drop_at)
            .min_by_key(|t| t.0)
    }

    pub(crate) fn clear(&mut self) -> bool {
        let had = !self.items.is_empty();
        self.items.clear();
        had
    }

    pub(crate) fn items(&self) -> Vec<ApprovalView> {
        self.items.iter().map(|i| i.view.clone()).collect()
    }
}
