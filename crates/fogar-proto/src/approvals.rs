//! The approvals' REST bodies (§20). CERTAIN: gateway v5.17.0 `docs/client-protocol.md` §20 and
//! `api/approval_routes.py`. `GET /conversations/{id}/approvals` since 5.11, `GET /approvals` since
//! 5.16 (older gateways: 404). The events are in [`crate::events`].
//!
//! Errors of `POST /approvals/{id}` use [`crate::account::ApiError`]: `{"detail": {"code", ...}}`
//! for `invalid_params` (with `field`, `error`), `approval_not_found`, `already_resolved`,
//! `audit_unavailable`, `orchestrator_unavailable`; `{"detail": "missing_scope"}` for the 403 (and
//! a string `approval_not_found` when the authorization layer hides the conversation).

use alloc::{string::String, vec::Vec};
use core::fmt;
use serde::{
    Deserialize, Deserializer, Serialize,
    de::{self, IgnoredAny, MapAccess, SeqAccess, Visitor},
};

use crate::events::{
    ApprovalDecision, ApprovalEv, decision_resolved, lenient_decision, lenient_obj,
};
use crate::server::{drain_map, lenient_other, lenient_string};

/// Most pending approvals the gateway keeps (`MAX_PENDING`), and so the most a list carries.
pub const APPROVALS_MAX: usize = 64;

/// Decodes the body of `GET /approvals` or `GET /conversations/{id}/approvals`: a JSON array of
/// `approval_requested` objects, oldest first. Tolerant: an element that is not an object, or
/// has no `id` (it could never be answered), is skipped; past [`APPROVALS_MAX`] the rest is read
/// past, never kept. `None` when the body is not a JSON array (an error body, garbage).
pub fn decode_approvals(body: &[u8]) -> Option<Vec<ApprovalEv>> {
    serde_json::from_slice::<ListBody>(body).ok()?.0
}

struct ListBody(Option<Vec<ApprovalEv>>);

impl<'de> Deserialize<'de> for ListBody {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        d.deserialize_any(ListVisitor).map(ListBody)
    }
}

/// One element: `Some` for an object (as lenient as [`ApprovalEv`]), `None` for anything else.
struct Item(Option<ApprovalEv>);

impl<'de> Deserialize<'de> for Item {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        lenient_obj(d).map(Item)
    }
}

struct ListVisitor;

impl<'de> Visitor<'de> for ListVisitor {
    type Value = Option<Vec<ApprovalEv>>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut a: A) -> Result<Self::Value, A::Error> {
        let mut out = Vec::new();
        loop {
            if out.len() == APPROVALS_MAX {
                if a.next_element::<IgnoredAny>()?.is_none() {
                    break;
                }
                continue;
            }
            match a.next_element::<Item>()? {
                None => break,
                Some(Item(Some(ev))) if !ev.id.is_empty() => out.push(ev),
                Some(_) => {}
            }
        }
        Ok(Some(out))
    }
    fn visit_map<A: MapAccess<'de>>(self, a: A) -> Result<Self::Value, A::Error> {
        drain_map(a)?;
        Ok(None)
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
        Ok(None)
    }
    lenient_other!(None);
}

/// `POST /approvals/{id}` body, exactly `{"decision": "approve" | "deny"}` (the gateway refuses any
/// other field with `422 invalid_params`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct AnswerApproval {
    pub decision: Answer,
}

impl AnswerApproval {
    pub fn new(approve: bool) -> Self {
        Self {
            decision: if approve {
                Answer::Approve
            } else {
                Answer::Deny
            },
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Answer {
    Approve,
    Deny,
}

/// `200` of `POST /approvals/{id}`: `{"id", "decision": "approved" | "denied"}` (answered in
/// OpenClaw). An unknown or missing `decision` reads as `Resolved`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ApprovalAnswered {
    #[serde(default, deserialize_with = "lenient_string")]
    pub id: String,
    #[serde(default = "decision_resolved", deserialize_with = "lenient_decision")]
    pub decision: ApprovalDecision,
}
