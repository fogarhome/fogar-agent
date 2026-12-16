//! The speech vocabulary of the signed-in person (gateway G1/G2, `vocabulary_routes.py`,
//! `client-protocol.md` §16 «Learning»): the REST bodies and replies of `/me/vocabulary[…]` and
//! the `vocabulary_learned` event of `/events`.
//!
//! The texts are the person's: `Debug` shows sizes, never text. Every reader is tolerant and
//! bounded: a row or an entry that is not what we expect (wrong kind, no positive id, text empty
//! or past the gateway's own limits) is dropped, never an error, and at most [`LIST_MAX`] rows /
//! [`LEARNED_MAX`] entries are kept, so a hostile or odd gateway costs a bounded amount.

use alloc::{borrow::Cow, string::String, vec::Vec};
use core::{fmt, marker::PhantomData};
use serde::{
    Deserialize, Deserializer, Serialize,
    de::{self, MapAccess, SeqAccess, Visitor},
};

use crate::server::{FromJsonStr, Lenient, Redacted, drain_seq, lenient_opt_string, lenient_other};

/// A term's longest text, in bytes (the gateway's `TERM_MAX_BYTES`).
pub const TERM_MAX_BYTES: usize = 40;
/// A rule's `from` and `to`, in bytes at most (the gateway's `RULE_MAX_BYTES`).
pub const RULE_MAX_BYTES: usize = 60;
/// Rows kept of one `GET /me/vocabulary[/replacements]` (the gateway's `MAX_PER_OWNER`).
pub const LIST_MAX: usize = 200;
/// Entries kept of one `vocabulary_learned` event (and as many `retired` ids).
pub const LEARNED_MAX: usize = 20;
/// Longest `retired` id kept (`r` and the row id).
const RETIRED_MAX_BYTES: usize = 21;

// ---- requests -----------------------------------------------------------------------------

/// `POST /me/vocabulary {"term"}`. `Debug` hides the text.
#[derive(Clone, PartialEq, Eq, Serialize)]
pub struct NewTerm<'a> {
    pub term: Cow<'a, str>,
}

impl fmt::Debug for NewTerm<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "NewTerm({:?})", Redacted(self.term.len()))
    }
}

/// `POST /me/vocabulary/replacements {"from", "to"}`. `Debug` hides the texts.
#[derive(Clone, PartialEq, Eq, Serialize)]
pub struct NewRule<'a> {
    pub from: Cow<'a, str>,
    pub to: Cow<'a, str>,
}

impl fmt::Debug for NewRule<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "NewRule({:?}, {:?})",
            Redacted(self.from.len()),
            Redacted(self.to.len())
        )
    }
}

// ---- replies ------------------------------------------------------------------------------

/// One word of the person's vocabulary.
#[derive(Clone, PartialEq, Eq)]
pub struct TermRow {
    pub id: u64,
    pub term: String,
    /// The gateway learned it (`source: "learned"`); else the person added it.
    pub learned: bool,
}

/// One replacement rule of the person's vocabulary.
#[derive(Clone, PartialEq, Eq)]
pub struct RuleRow {
    pub id: u64,
    pub from: String,
    pub to: String,
    pub learned: bool,
}

impl fmt::Debug for TermRow {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TermRow")
            .field("id", &self.id)
            .field("term", &Redacted(self.term.len()))
            .field("learned", &self.learned)
            .finish()
    }
}

impl fmt::Debug for RuleRow {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RuleRow")
            .field("id", &self.id)
            .field("from", &Redacted(self.from.len()))
            .field("to", &Redacted(self.to.len()))
            .field("learned", &self.learned)
            .finish()
    }
}

/// A positive JSON integer (a row id); anything else is `None`.
struct LenientId;

impl<'de> Visitor<'de> for LenientId {
    type Value = Option<u64>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_u64<E: de::Error>(self, v: u64) -> Result<Self::Value, E> {
        Ok((v > 0).then_some(v))
    }
    fn visit_i64<E: de::Error>(self, v: i64) -> Result<Self::Value, E> {
        Ok(u64::try_from(v).ok().filter(|v| *v > 0))
    }
    fn visit_some<D: Deserializer<'de>>(self, d: D) -> Result<Self::Value, D::Error> {
        d.deserialize_any(self)
    }
    fn visit_seq<A: SeqAccess<'de>>(self, a: A) -> Result<Self::Value, A::Error> {
        drain_seq(a)?;
        Ok(None)
    }
    fn visit_map<A: MapAccess<'de>>(self, mut a: A) -> Result<Self::Value, A::Error> {
        while a.next_entry::<de::IgnoredAny, de::IgnoredAny>()?.is_some() {}
        Ok(None)
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
        Ok(None)
    }
    fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
        Ok(None)
    }
    fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
        Ok(None)
    }
    fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(None)
    }
    fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(None)
    }
}

fn lenient_id<'de, D: Deserializer<'de>>(d: D) -> Result<Option<u64>, D::Error> {
    d.deserialize_any(LenientId)
}

/// A non-blank string of at most `RULE_MAX_BYTES` (the larger bound; a term's own bound is
/// checked after); anything else is skipped without allocating.
struct Text(String);

impl FromJsonStr for Text {
    fn from_json_str<E: de::Error>(s: &str) -> Option<Self> {
        (!s.trim().is_empty() && s.len() <= RULE_MAX_BYTES).then(|| Text(String::from(s)))
    }
}

fn text<'de, D: Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    Ok(d.deserialize_any(Lenient::<Text>(PhantomData))?
        .map(|t| t.0))
}

/// What a row or an entry may say; the caller keeps what its `kind` needs.
#[derive(Deserialize)]
struct Raw {
    #[serde(default, deserialize_with = "lenient_opt_string")]
    kind: Option<String>,
    #[serde(default, deserialize_with = "lenient_id")]
    id: Option<u64>,
    #[serde(default, deserialize_with = "text")]
    term: Option<String>,
    #[serde(default, deserialize_with = "text")]
    from: Option<String>,
    #[serde(default, deserialize_with = "text")]
    to: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    source: Option<String>,
}

impl Raw {
    fn term(&self) -> Option<(u64, String)> {
        let term = self.term.as_ref().filter(|t| t.len() <= TERM_MAX_BYTES)?;
        Some((self.id?, term.clone()))
    }
    fn rule(&self) -> Option<(u64, String, String)> {
        Some((self.id?, self.from.clone()?, self.to.clone()?))
    }
    fn learned(&self) -> bool {
        self.source.as_deref() == Some("learned")
    }
}

/// A JSON object read as [`Raw`]; anything else is `None` (a row that is not an object is
/// skipped).
struct Slot(Option<Raw>);

impl<'de> Deserialize<'de> for Slot {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Slot;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_map<A: MapAccess<'de>>(self, a: A) -> Result<Slot, A::Error> {
                Raw::deserialize(de::value::MapAccessDeserializer::new(a)).map(|r| Slot(Some(r)))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, a: A) -> Result<Slot, A::Error> {
                drain_seq(a)?;
                Ok(Slot(None))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Slot, E> {
                Ok(Slot(None))
            }
            lenient_other!(Slot(None));
        }
        d.deserialize_any(V)
    }
}

/// The objects of a JSON array, at most `cap` kept (the rest is skipped without being kept);
/// anything but an array is an error.
struct Raws {
    rows: Vec<Raw>,
}

struct RawsVisitor<const CAP: usize>;

impl<'de, const CAP: usize> Visitor<'de> for RawsVisitor<CAP> {
    type Value = Raws;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("an array")
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut a: A) -> Result<Raws, A::Error> {
        let mut rows = Vec::new();
        while let Some(Slot(slot)) = a.next_element::<Slot>()? {
            if let Some(r) = slot.filter(|_| rows.len() < CAP) {
                rows.push(r);
            }
        }
        Ok(Raws { rows })
    }
}

fn raws<const CAP: usize>(body: &[u8]) -> Option<Vec<Raw>> {
    let mut de = serde_json::Deserializer::from_slice(body);
    let r = de.deserialize_seq(RawsVisitor::<CAP>).ok()?;
    de.end().ok()?;
    Some(r.rows)
}

/// `GET /me/vocabulary`: the rows that are well formed, at most [`LIST_MAX`]. `None`: not a
/// JSON array.
pub fn decode_terms(body: &[u8]) -> Option<Vec<TermRow>> {
    Some(
        raws::<LIST_MAX>(body)?
            .iter()
            .filter_map(|r| {
                let (id, term) = r.term()?;
                Some(TermRow {
                    id,
                    term,
                    learned: r.learned(),
                })
            })
            .collect(),
    )
}

/// `GET /me/vocabulary/replacements`: like [`decode_terms`].
pub fn decode_rules(body: &[u8]) -> Option<Vec<RuleRow>> {
    Some(
        raws::<LIST_MAX>(body)?
            .iter()
            .filter_map(|r| {
                let (id, from, to) = r.rule()?;
                Some(RuleRow {
                    id,
                    from,
                    to,
                    learned: r.learned(),
                })
            })
            .collect(),
    )
}

/// The row a `POST /me/vocabulary` answers (`201` or `200`).
pub fn decode_term(body: &[u8]) -> Option<TermRow> {
    let raw: Raw = serde_json::from_slice(body).ok()?;
    let (id, term) = raw.term()?;
    Some(TermRow {
        id,
        term,
        learned: raw.learned(),
    })
}

/// The row a `POST /me/vocabulary/replacements` answers.
pub fn decode_rule(body: &[u8]) -> Option<RuleRow> {
    let raw: Raw = serde_json::from_slice(body).ok()?;
    let (id, from, to) = raw.rule()?;
    Some(RuleRow {
        id,
        from,
        to,
        learned: raw.learned(),
    })
}

// ---- the `vocabulary_learned` event -------------------------------------------------------

/// One thing the gateway learned (`vocabulary_learned.learned[]`); `id` is the row id of
/// `/me/vocabulary` / `/me/vocabulary/replacements`, so undoing is a `DELETE` of that row.
#[derive(Clone, PartialEq, Eq)]
pub enum Learned {
    Term { id: u64, term: String },
    Rule { id: u64, from: String, to: String },
}

impl fmt::Debug for Learned {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Learned::Term { id, term } => write!(f, "Term({id}, {:?})", Redacted(term.len())),
            Learned::Rule { id, from, to } => write!(
                f,
                "Rule({id}, {:?}, {:?})",
                Redacted(from.len()),
                Redacted(to.len())
            ),
        }
    }
}

/// `{"type":"vocabulary_learned","learned":[…],"retired":["r12"]}`: what the gateway learned
/// of the person's dictations just now, and the learned rules it retired (the person undid them
/// twice). Entries that are not well formed are dropped; at most [`LEARNED_MAX`] of each.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct VocabularyLearnedEv {
    pub learned: Vec<Learned>,
    /// `r<id>` of rules retired; never shown, the list refreshes.
    pub retired: Vec<String>,
}

#[derive(Deserialize)]
pub(crate) struct LearnedBody {
    #[serde(default, deserialize_with = "lenient_learned")]
    learned: Vec<Learned>,
    #[serde(default, deserialize_with = "lenient_retired")]
    retired: Vec<String>,
}

impl From<LearnedBody> for VocabularyLearnedEv {
    fn from(b: LearnedBody) -> Self {
        Self {
            learned: b.learned,
            retired: b.retired,
        }
    }
}

struct LearnedVisitor;

impl<'de> Visitor<'de> for LearnedVisitor {
    type Value = Vec<Learned>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut a: A) -> Result<Self::Value, A::Error> {
        let mut out = Vec::new();
        while let Some(Slot(slot)) = a.next_element::<Slot>()? {
            if out.len() >= LEARNED_MAX {
                continue; // skipped, not kept
            }
            let Some(raw) = slot else { continue };
            match raw.kind.as_deref() {
                Some("term") => {
                    if let Some((id, term)) = raw.term() {
                        out.push(Learned::Term { id, term });
                    }
                }
                Some("rule") => {
                    if let Some((id, from, to)) = raw.rule() {
                        out.push(Learned::Rule { id, from, to });
                    }
                }
                _ => {}
            }
        }
        Ok(out)
    }
    fn visit_map<A: MapAccess<'de>>(self, mut a: A) -> Result<Self::Value, A::Error> {
        while a.next_entry::<de::IgnoredAny, de::IgnoredAny>()?.is_some() {}
        Ok(Vec::new())
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
        Ok(Vec::new())
    }
    lenient_other!(Vec::new());
}

fn lenient_learned<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<Learned>, D::Error> {
    d.deserialize_any(LearnedVisitor)
}

/// `r<digits>` (a retired rule); at most [`LEARNED_MAX`] kept.
struct RetiredVisitor;

impl<'de> Visitor<'de> for RetiredVisitor {
    type Value = Vec<String>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut a: A) -> Result<Self::Value, A::Error> {
        let mut out = Vec::new();
        while let Some(s) = a.next_element_seed(Lenient::<RetiredId>(PhantomData))? {
            if let Some(RetiredId(s)) = s.filter(|_| out.len() < LEARNED_MAX) {
                out.push(s);
            }
        }
        Ok(out)
    }
    fn visit_map<A: MapAccess<'de>>(self, mut a: A) -> Result<Self::Value, A::Error> {
        while a.next_entry::<de::IgnoredAny, de::IgnoredAny>()?.is_some() {}
        Ok(Vec::new())
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
        Ok(Vec::new())
    }
    lenient_other!(Vec::new());
}

struct RetiredId(String);

impl FromJsonStr for RetiredId {
    fn from_json_str<E: de::Error>(s: &str) -> Option<Self> {
        let digits = s.strip_prefix('r')?;
        (s.len() <= RETIRED_MAX_BYTES
            && !digits.is_empty()
            && digits.bytes().all(|b| b.is_ascii_digit()))
        .then(|| RetiredId(String::from(s)))
    }
}

fn lenient_retired<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<String>, D::Error> {
    d.deserialize_any(RetiredVisitor)
}
