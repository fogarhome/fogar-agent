//! Timers, reminders and the notices they leave when their time comes (the gateway's
//! `/automations` and `/notices`, and their three `/events` events).
//!
//! Source: the contract agreed between the gateway and its clients (vault, spec «Automatizaciones:
//! temporizadores, recordatorios y avisos», 2026-12-25); no gateway has shipped it yet. A gateway
//! without it answers `404` to `GET /automations`, or `200` with its panel's HTML.
//!
//! The texts are the person's: `Debug` shows sizes, never text. The readers are tolerant and
//! bounded like `vocabulary`: a row we cannot use (no id, unknown kind, no date) is dropped, at
//! most [`AUTOMATIONS_MAX`] / [`NOTICES_MAX`] rows are kept and a text is cut at the contract's
//! [`TEXT_MAX_CHARS`]. A `ring` whose `ring_until` cannot be read does not ring.

use alloc::{string::String, vec::Vec};
use core::{fmt, marker::PhantomData};
use serde::{
    Deserialize, Deserializer, Serialize,
    de::{self, MapAccess, SeqAccess, Visitor},
};

use crate::{
    server::{
        FromJsonStr, Lenient, Redacted, drain_map, drain_seq, lenient_bool, lenient_opt_string,
        lenient_other, lenient_u32,
    },
    vocabulary::rows,
};

/// Active automations one device can see: 100 of the person and 100 of the home.
pub const AUTOMATIONS_MAX: usize = 200;
/// Notices kept of one `GET /notices`: the latest ones. That list has no limit and comes oldest
/// first, and the one that just went off must never be the one left out.
pub const NOTICES_MAX: usize = 200;
/// Notices read of one reply before keeping the latest; more than fit in a body the size allowed.
const NOTICES_READ_MAX: usize = 4096;
/// The orders come in the same list, also the paused ones, and are taken out: they must not push
/// a timer out of it.
const AUTOMATIONS_READ_MAX: usize = 2 * AUTOMATIONS_MAX;
/// Longest `text`, in characters.
pub const TEXT_MAX_CHARS: usize = 500;
/// Longest id kept, in bytes.
const ID_MAX_BYTES: usize = 128;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AutomationKind {
    Timer,
    Reminder,
    /// Something the agent does by itself later. Only read as a notice: [`decode_automations`]
    /// leaves orders out.
    Order,
}

/// How a run of an order ended, or what holds it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    Done,
    Failed,
    /// Cut half way: nobody knows whether it was done.
    Unconfirmed,
    /// It needs a permission.
    Waiting,
    /// It can no longer run.
    Paused,
    /// No runs left today.
    Limit,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Weekday {
    Mon,
    Tue,
    Wed,
    Thu,
    Fri,
    Sat,
    Sun,
}

/// One active timer or reminder of `GET /automations`.
#[derive(Clone, PartialEq, Eq)]
pub struct Automation {
    pub id: String,
    pub kind: AutomationKind,
    pub text: Option<String>,
    /// When it goes off next, in ms since 1970 on the gateway's clock.
    pub next_at_ms: u64,
    /// A timer's whole length.
    pub duration_s: Option<u32>,
    /// The days it repeats, Monday first; empty: only once.
    pub days: Vec<Weekday>,
    /// `owner: "home"`; else the person's.
    pub home: bool,
}

/// One timer or reminder whose time came and nobody has seen yet.
#[derive(Clone, PartialEq, Eq)]
pub struct Notice {
    pub id: String,
    pub kind: AutomationKind,
    pub text: Option<String>,
    /// Its time, in ms since 1970 on the gateway's clock.
    pub due_at_ms: u64,
    /// Sent more than a minute after its time.
    pub late: bool,
    /// This device is the one that sounds, until `ring_until_ms` (`None`: until it is seen).
    pub ring: bool,
    pub ring_until_ms: Option<u64>,
    pub home: bool,
    /// The conversation it was asked in (an order's: the one with its result), if any.
    pub conversation: Option<String>,
    /// What left it.
    pub automation: Option<String>,
    /// An order's. `None`: not an order, or one that ended in a way we do not know.
    pub outcome: Option<Outcome>,
    /// `card: "sticky"`: it stays on screen until dismissed.
    pub sticky: bool,
}

impl fmt::Debug for Automation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Automation")
            .field("id", &self.id)
            .field("kind", &self.kind)
            .field("text", &self.text.as_ref().map(|t| Redacted(t.len())))
            .field("next_at_ms", &self.next_at_ms)
            .field("days", &self.days)
            .field("home", &self.home)
            .finish_non_exhaustive()
    }
}

impl fmt::Debug for Notice {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Notice")
            .field("id", &self.id)
            .field("kind", &self.kind)
            .field("text", &self.text.as_ref().map(|t| Redacted(t.len())))
            .field("due_at_ms", &self.due_at_ms)
            .field("late", &self.late)
            .field("ring", &self.ring)
            .field("ring_until_ms", &self.ring_until_ms)
            .field("home", &self.home)
            .field("outcome", &self.outcome)
            .field("sticky", &self.sticky)
            .finish_non_exhaustive()
    }
}

/// A list and the gateway's clock when it answered (`now`), to correct this machine's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Listing<T> {
    pub now_ms: Option<u64>,
    pub rows: Vec<T>,
}

/// `POST /notices/{id}/snooze`: the same thing again `in_s` from now, and that notice seen, in one
/// step. `request_id` makes a repeated call answer the first one's automation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct Snooze<'a> {
    pub in_s: u32,
    pub request_id: &'a str,
}

/// What an automation or a notice may say; each reader keeps what it needs.
#[derive(Deserialize)]
struct Raw {
    #[serde(default, deserialize_with = "lenient_opt_string")]
    id: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    kind: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    text: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    next_at: Option<String>,
    #[serde(default, deserialize_with = "lenient_u32")]
    duration_s: Option<u32>,
    #[serde(default, deserialize_with = "days")]
    days: Vec<Weekday>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    due_at: Option<String>,
    #[serde(default, deserialize_with = "lenient_bool")]
    late: bool,
    #[serde(default, deserialize_with = "lenient_bool")]
    ring: bool,
    #[serde(default, deserialize_with = "until")]
    ring_until: Until,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    owner: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    conversation: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    automation_id: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    outcome: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    card: Option<String>,
}

fn text(t: Option<String>) -> Option<String> {
    let t = t.filter(|t| !t.trim().is_empty())?;
    Some(match t.char_indices().nth(TEXT_MAX_CHARS) {
        Some((end, _)) => String::from(&t[..end]),
        None => t,
    })
}

impl FromJsonStr for Weekday {
    fn from_json_str<E: de::Error>(s: &str) -> Option<Self> {
        Some(match s {
            "mon" => Weekday::Mon,
            "tue" => Weekday::Tue,
            "wed" => Weekday::Wed,
            "thu" => Weekday::Thu,
            "fri" => Weekday::Fri,
            "sat" => Weekday::Sat,
            "sun" => Weekday::Sun,
            _ => return None,
        })
    }
}

/// Each known day once; anything else is skipped without being kept.
struct Days;

impl<'de> Visitor<'de> for Days {
    type Value = Vec<Weekday>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut a: A) -> Result<Self::Value, A::Error> {
        let mut out = Vec::new();
        while let Some(d) = a.next_element_seed(Lenient::<Weekday>(PhantomData))? {
            if let Some(d) = d.filter(|d| !out.contains(d)) {
                out.push(d);
            }
        }
        Ok(out)
    }
    fn visit_map<A: MapAccess<'de>>(self, a: A) -> Result<Self::Value, A::Error> {
        drain_map(a)?;
        Ok(Vec::new())
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
        Ok(Vec::new())
    }
    lenient_other!(Vec::new());
}

fn days<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<Weekday>, D::Error> {
    d.deserialize_any(Days)
}

/// `ring_until`: `null` (or absent) is «until seen», which an unreadable one must not become.
#[derive(Default, Clone, Copy, PartialEq)]
enum Until {
    #[default]
    Seen,
    At(u64),
    Unreadable,
}

struct UntilVisitor;

impl<'de> Visitor<'de> for UntilVisitor {
    type Value = Until;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_str<E: de::Error>(self, s: &str) -> Result<Until, E> {
        Ok(parse_utc_ms(s).map_or(Until::Unreadable, Until::At))
    }
    fn visit_unit<E: de::Error>(self) -> Result<Until, E> {
        Ok(Until::Seen)
    }
    fn visit_bool<E: de::Error>(self, _: bool) -> Result<Until, E> {
        Ok(Until::Unreadable)
    }
    fn visit_i64<E: de::Error>(self, _: i64) -> Result<Until, E> {
        Ok(Until::Unreadable)
    }
    fn visit_u64<E: de::Error>(self, _: u64) -> Result<Until, E> {
        Ok(Until::Unreadable)
    }
    fn visit_f64<E: de::Error>(self, _: f64) -> Result<Until, E> {
        Ok(Until::Unreadable)
    }
    fn visit_seq<A: SeqAccess<'de>>(self, a: A) -> Result<Until, A::Error> {
        drain_seq(a)?;
        Ok(Until::Unreadable)
    }
    fn visit_map<A: MapAccess<'de>>(self, a: A) -> Result<Until, A::Error> {
        drain_map(a)?;
        Ok(Until::Unreadable)
    }
}

fn until<'de, D: Deserializer<'de>>(d: D) -> Result<Until, D::Error> {
    d.deserialize_any(UntilVisitor)
}

fn outcome(s: &str) -> Option<Outcome> {
    Some(match s {
        "done" => Outcome::Done,
        "failed" => Outcome::Failed,
        "unconfirmed" => Outcome::Unconfirmed,
        "waiting" => Outcome::Waiting,
        "paused" => Outcome::Paused,
        "limit" => Outcome::Limit,
        _ => return None,
    })
}

impl Raw {
    fn id_and_kind(&mut self) -> Option<(String, AutomationKind)> {
        let kind = match self.kind.as_deref()? {
            "timer" => AutomationKind::Timer,
            "reminder" => AutomationKind::Reminder,
            "order" => AutomationKind::Order,
            _ => return None,
        };
        let id = self.id.take()?;
        (1..=ID_MAX_BYTES).contains(&id.len()).then_some((id, kind))
    }
    fn home(&self) -> bool {
        self.owner.as_deref() == Some("home")
    }
    fn automation(mut self) -> Option<Automation> {
        let (id, kind) = self
            .id_and_kind()
            .filter(|(_, k)| *k != AutomationKind::Order)?;
        Some(Automation {
            id,
            kind,
            next_at_ms: parse_utc_ms(self.next_at.as_deref()?)?,
            duration_s: self.duration_s,
            days: core::mem::take(&mut self.days),
            home: self.home(),
            text: text(self.text),
        })
    }
    fn notice(mut self) -> Option<Notice> {
        let (id, kind) = self.id_and_kind()?;
        let order = kind == AutomationKind::Order;
        let bounded = |c: &String| (1..=ID_MAX_BYTES).contains(&c.len());
        Some(Notice {
            id,
            kind,
            due_at_ms: parse_utc_ms(self.due_at.as_deref()?)?,
            late: self.late,
            ring: self.ring && self.ring_until != Until::Unreadable,
            ring_until_ms: match self.ring_until {
                Until::At(ms) => Some(ms),
                _ => None,
            },
            home: self.home(),
            conversation: self.conversation.filter(bounded),
            automation: self.automation_id.filter(bounded),
            outcome: self.outcome.as_deref().filter(|_| order).and_then(outcome),
            sticky: order && self.card.as_deref() == Some("sticky"),
            text: text(self.text),
        })
    }
}

/// `GET /automations`: the rows that are well formed. `None`: not that reply.
pub fn decode_automations(body: &[u8]) -> Option<Listing<Automation>> {
    #[derive(Deserialize)]
    struct Body {
        #[serde(default, deserialize_with = "lenient_opt_string")]
        now: Option<String>,
        #[serde(deserialize_with = "rows::<_, _, AUTOMATIONS_READ_MAX>")]
        automations: Vec<Raw>,
    }
    let b: Body = serde_json::from_slice(body).ok()?;
    Some(Listing {
        now_ms: b.now.as_deref().and_then(parse_utc_ms),
        rows: b
            .automations
            .into_iter()
            .filter_map(Raw::automation)
            .take(AUTOMATIONS_MAX)
            .collect(),
    })
}

/// `GET /notices`: like [`decode_automations`], latest first.
pub fn decode_notices(body: &[u8]) -> Option<Listing<Notice>> {
    #[derive(Deserialize)]
    struct Body {
        #[serde(default, deserialize_with = "lenient_opt_string")]
        now: Option<String>,
        #[serde(deserialize_with = "rows::<_, _, NOTICES_READ_MAX>")]
        notices: Vec<Raw>,
    }
    let b: Body = serde_json::from_slice(body).ok()?;
    let mut rows: Vec<Notice> = b.notices.into_iter().filter_map(Raw::notice).collect();
    rows.sort_by_key(|n| core::cmp::Reverse(n.due_at_ms));
    rows.truncate(NOTICES_MAX);
    Some(Listing {
        now_ms: b.now.as_deref().and_then(parse_utc_ms),
        rows,
    })
}

/// An ISO 8601 date with its offset (`2026-12-25T18:00:00Z`, `…T19:00:00.5+01:00`), in ms since
/// 1970. `None` for anything else, a date before 1970 and one without an offset (whose clock is
/// unknown).
pub fn parse_utc_ms(s: &str) -> Option<u64> {
    let num = |r: core::ops::Range<usize>| -> Option<i64> {
        let t = s.get(r)?;
        t.bytes()
            .all(|b| b.is_ascii_digit())
            .then(|| t.parse().ok())?
    };
    let is = |at: usize, c: &[u8]| s.as_bytes().get(at).is_some_and(|b| c.contains(b));
    if !(is(4, b"-") && is(7, b"-") && is(10, b"T ") && is(13, b":") && is(16, b":")) {
        return None;
    }
    let (y, mo, d) = (num(0..4)?, num(5..7)?, num(8..10)?);
    let (h, mi, sec) = (num(11..13)?, num(14..16)?, num(17..19)?);
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
    let month_days = match mo {
        2 => 28 + i64::from(leap),
        4 | 6 | 9 | 11 => 30,
        1..=12 => 31,
        _ => return None,
    };
    if !(1..=month_days).contains(&d) || h > 23 || mi > 59 || sec > 59 {
        return None;
    }
    let mut rest = s.get(19..)?;
    let mut ms = 0;
    if let Some(frac) = rest.strip_prefix('.') {
        let n = frac.bytes().take_while(u8::is_ascii_digit).count();
        if n == 0 {
            return None;
        }
        for i in 0..3 {
            let digit = frac.as_bytes().get(i).filter(|_| i < n);
            ms = ms * 10 + i64::from(digit.map_or(0, |b| b - b'0'));
        }
        rest = frac.get(n..)?;
    }
    let offset_min = match (rest.as_bytes(), s.len().checked_sub(5)?) {
        ([b'Z'], _) => 0,
        ([sign @ (b'+' | b'-'), _, _, b':', _, _], at) => {
            let (oh, om) = (num(at..at + 2)?, num(at + 3..at + 5)?);
            if oh > 23 || om > 59 {
                return None;
            }
            (oh * 60 + om) * if *sign == b'-' { -1 } else { 1 }
        }
        _ => return None,
    };
    // Days since 1970 of a Gregorian date, counting years from March (H. Hinnant, `days_from_civil`).
    let y = if mo <= 2 { y - 1 } else { y };
    let (era, yoe) = (y.div_euclid(400), y.rem_euclid(400));
    let doy = (153 * ((mo + 9) % 12) + 2) / 5 + d - 1;
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468;
    let secs = ((days * 24 + h) * 60 + mi - offset_min) * 60 + sec;
    u64::try_from(secs * 1000 + ms).ok()
}
