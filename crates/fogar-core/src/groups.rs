//! Conversation groups, for the app (IPC v15, gateway 5.18 §14): which names the agent shows,
//! the REST call behind each request and how the gateway's answer reads back. Pure: no I/O, no
//! time.
//!
//! The groups are OpenClaw's (each session's `category` and its catalogue); the gateway and the
//! agent keep no copy. A name IS the group's identity (rename, delete and move name it), so it is
//! never cleaned or cut: a name the app could be fooled by (control, bidi or invisible
//! characters) or that is too long for the frame is not shown at all. Names are people's words:
//! `Debug` prints sizes, nothing is logged and nothing is written to disk.

use crate::discovery::spoofing;
use fogar_ports::{
    gateway_http::{HttpCall, HttpReply, PathId, PathName},
    ipc::{GROUP_NAME_MAX_BYTES, GROUPS_MAX, GroupFailure},
};
use fogar_proto::{
    account::ApiError,
    conversations::{GroupName, Groups, SetGroup},
};
use std::borrow::Cow;

/// What the app asked (validated names, already trimmed). `Debug` hides the names.
pub(crate) enum Request {
    Create(String),
    Move { id: String, group: Option<String> },
    Rename { name: String, to: String },
    Delete(String),
}

impl std::fmt::Debug for Request {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Request::Create(n) => write!(f, "Create({} B)", n.len()),
            Request::Move { id, group } => {
                write!(f, "Move({id}, {:?})", group.as_ref().map(String::len))
            }
            Request::Rename { name, to } => write!(f, "Rename({} B, {} B)", name.len(), to.len()),
            Request::Delete(n) => write!(f, "Delete({} B)", n.len()),
        }
    }
}

pub(crate) type Answer = Result<(), GroupFailure>;

/// A name the agent shows and sends: not blank, at most `GROUP_NAME_MAX_BYTES`, no character
/// that could fool the person. Exactly as given otherwise. Variation selectors are marks, not
/// format characters: the gateway takes them and emoji need them («✈️ Viajes»).
pub(crate) fn shown(name: &str) -> bool {
    let fools =
        |c| spoofing(c) && !matches!(c, '\u{FE00}'..='\u{FE0F}' | '\u{E0100}'..='\u{E01EF}');
    !name.trim().is_empty() && name.len() <= GROUP_NAME_MAX_BYTES && !name.chars().any(fools)
}

/// The name the app typed, trimmed as the gateway trims it; `None` when it cannot be accepted
/// (also one that could never be renamed or deleted: a `.`/`..` path segment).
pub(crate) fn typed(name: &str) -> Option<String> {
    let name = name.trim();
    (shown(name) && PathName::new(name, GROUP_NAME_MAX_BYTES).is_some()).then(|| name.to_owned())
}

/// The catalogue as the app gets it: the names it shows, in OpenClaw's order, at most
/// `GROUPS_MAX`.
pub(crate) fn catalogue(g: Groups) -> Vec<String> {
    let mut names: Vec<String> = g.groups.into_iter().filter(|n| shown(n)).collect();
    names.truncate(GROUPS_MAX);
    names
}

/// A conversation's group as the list shows it.
pub(crate) fn member(group: Option<&str>) -> Option<String> {
    group.filter(|g| shown(g)).map(str::to_owned)
}

impl Request {
    /// A rename or delete: the gateway asks `manage` for them, so a `403` is about this request,
    /// never about the account's write scope.
    pub(crate) fn needs_manage(&self) -> bool {
        matches!(self, Request::Rename { .. } | Request::Delete(_))
    }

    /// The call and its JSON body. `None`: a name or id that cannot go in the path.
    pub(crate) fn call(&self) -> Option<(HttpCall, Option<Vec<u8>>)> {
        let name_body = |n: &str| {
            serde_json::to_vec(&GroupName {
                name: Cow::Borrowed(n),
            })
            .ok()
        };
        let path = |n: &str| PathName::new(n, GROUP_NAME_MAX_BYTES);
        Some(match self {
            Request::Create(n) => (HttpCall::CreateGroup, Some(name_body(n)?)),
            Request::Rename { name, to } => (
                HttpCall::RenameGroup { name: path(name)? },
                Some(name_body(to)?),
            ),
            Request::Delete(n) => (HttpCall::DeleteGroup { name: path(n)? }, None),
            Request::Move { id, group } => {
                let body = serde_json::to_vec(&SetGroup {
                    group: group.as_deref().map(Cow::Borrowed),
                })
                .ok()?;
                (
                    HttpCall::SetGroup {
                        id: PathId::new(id)?,
                    },
                    Some(body),
                )
            }
        })
    }
}

/// How a call ended, as the app is told. `reply`: `None` without an answer at all (deadline,
/// transport, a body over the cap). The answer's body is not needed: the list and the catalogue
/// are read again after every write that went through.
pub(crate) fn answer(reply: Option<&HttpReply>) -> Answer {
    use GroupFailure as F;
    let Some(r) = reply else {
        return Err(F::NotReady);
    };
    if (200..=299).contains(&r.status) {
        return Ok(());
    }
    let code = serde_json::from_slice::<ApiError>(r.body.as_slice()).ok();
    let code = code.as_ref().and_then(ApiError::any_code);
    Err(match (r.status, code) {
        (403, _) => F::Forbidden,
        (404, _) => F::NotFound,
        (409, Some("group_exists")) => F::Exists,
        (409, Some("too_many_groups")) => F::TooMany,
        (422, _) => F::Invalid,
        (502 | 503, _) => F::Unavailable,
        // 401 (the link deals with a revoked account), another 409, a 5xx or anything else.
        _ => F::NotReady,
    })
}

/// A `GET /conversations/groups` answer: `Some(catalogue)`, `Some(None)` for a gateway without
/// groups (`404`: before 5.18), `None` when nothing can be said (keep what was known).
pub(crate) fn read(reply: Option<&HttpReply>) -> Option<Option<Vec<String>>> {
    let r = reply?;
    match r.status {
        200 => serde_json::from_slice::<Groups>(&r.body)
            .ok()
            .map(|g| Some(catalogue(g))),
        404 => Some(None),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn http(status: u16, body: &str) -> HttpReply {
        HttpReply::new(status, body.as_bytes().to_vec())
    }

    #[test]
    fn names_are_shown_exactly_or_not_at_all() {
        assert!(shown("Trabajo / 2026 é🔥"));
        assert!(
            shown(" con espacios "),
            "never trimmed on read: it is the identity"
        );
        for bad in ["", "   ", "a\u{202E}b", "a\nb", "a\u{200B}b"] {
            assert!(!shown(bad), "{bad:?}");
        }
        assert!(shown(&"x".repeat(GROUP_NAME_MAX_BYTES)));
        assert!(!shown(&"x".repeat(GROUP_NAME_MAX_BYTES + 1)));
        assert_eq!(typed("  Casa  ").as_deref(), Some("Casa"));
        assert_eq!(typed(" \u{202E} "), None);
        assert!(
            shown("\u{2708}\u{FE0F} Viajes"),
            "emoji keep their variation selector"
        );
        assert!(!shown("a\u{200D}b"), "a joiner is a format character");
        for path in ["..", "a/./b"] {
            assert!(
                shown(path) && typed(path).is_none(),
                "{path:?}: never deletable"
            );
        }
        let g = Groups {
            groups: vec!["A".into(), "b\u{202E}".into(), "C".into()],
        };
        assert_eq!(catalogue(g), ["A", "C"]);
        let many = Groups {
            groups: (0..150).map(|i| i.to_string()).collect(),
        };
        assert_eq!(catalogue(many).len(), GROUPS_MAX);
        assert_eq!(member(Some("x\u{2066}")), None);
        assert_eq!(member(Some("Casa")).as_deref(), Some("Casa"));
    }

    #[test]
    fn calls_and_bodies() {
        let (c, b) = Request::Rename {
            name: "a/b c".into(),
            to: "Nuevo".into(),
        }
        .call()
        .unwrap();
        assert_eq!(c.path(), "/conversations/groups/a%2Fb%20c");
        assert_eq!(c.method(), "PATCH");
        assert_eq!(b.unwrap(), br#"{"name":"Nuevo"}"#);
        let (c, b) = Request::Move {
            id: "c1".into(),
            group: None,
        }
        .call()
        .unwrap();
        assert_eq!(
            (c.method(), c.path()),
            ("PUT", "/conversations/c1/group".into())
        );
        assert_eq!(b.unwrap(), br#"{"group":null}"#);
        let (c, b) = Request::Delete("x".into()).call().unwrap();
        assert_eq!((c.method(), b), ("DELETE", None));
        assert!(
            Request::Move {
                id: "../x".into(),
                group: None
            }
            .call()
            .is_none()
        );
        assert!(Request::Delete(".".into()).call().is_none());
        let r = Request::Create("sentinel".into());
        assert!(!format!("{r:?}").contains("sentinel"));
    }

    #[test]
    fn answers() {
        use GroupFailure as F;
        assert_eq!(answer(Some(&http(201, r#"{"groups":[]}"#))), Ok(()));
        assert_eq!(answer(None), Err(F::NotReady));
        let cases = [
            (403, r#"{"detail":"x"}"#, F::Forbidden),
            (404, r#"{"detail":"group_not_found"}"#, F::NotFound),
            (409, r#"{"detail":"group_exists"}"#, F::Exists),
            (409, r#"{"detail":"too_many_groups"}"#, F::TooMany),
            (409, r#"{}"#, F::NotReady),
            (
                422,
                r#"{"detail":{"code":"invalid_group_name"}}"#,
                F::Invalid,
            ),
            (
                502,
                r#"{"detail":{"code":"orchestrator_error"}}"#,
                F::Unavailable,
            ),
            (503, r#"{}"#, F::Unavailable),
            (500, "", F::NotReady),
        ];
        for (status, body, want) in cases {
            assert_eq!(
                answer(Some(&http(status, body))),
                Err(want),
                "{status} {body}"
            );
        }
    }

    #[test]
    fn reads() {
        assert_eq!(
            read(Some(&http(200, r#"{"groups":["A","B"]}"#))),
            Some(Some(vec!["A".to_owned(), "B".to_owned()]))
        );
        assert_eq!(read(Some(&http(404, "{}"))), Some(None));
        assert_eq!(read(Some(&http(503, "{}"))), None);
        assert_eq!(read(Some(&http(200, "nope"))), None);
        assert_eq!(read(None), None);
    }
}
