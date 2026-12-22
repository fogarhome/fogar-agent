//! A GitHub link's state for the app (IPC v17): the gateway's `/links/preview` answer read back.
//! The gateway checks the link, asks GitHub and caches the answer; the agent keeps nothing. Pure:
//! no I/O, no time.

use fogar_ports::{gateway_http::HttpReply, ipc::GithubState};
use serde::Deserialize;

/// The one field the app needs of `200 {kind, repo, number, title, state}`.
#[derive(Deserialize)]
struct Preview<'a> {
    state: &'a str,
}

/// `None`: no preview (`204`), an older gateway (`404`), any other answer or none at all.
pub(crate) fn state(reply: Option<&HttpReply>) -> Option<GithubState> {
    let r = reply.filter(|r| r.status == 200)?;
    match serde_json::from_slice::<Preview>(&r.body).ok()?.state {
        "open" => Some(GithubState::Open),
        "draft" => Some(GithubState::Draft),
        "merged" => Some(GithubState::Merged),
        "closed" => Some(GithubState::Closed),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reply(status: u16, body: &str) -> HttpReply {
        HttpReply::new(status, body.as_bytes().to_vec())
    }

    #[test]
    fn reads_the_four_states_and_nothing_else() {
        let body = |s: &str| {
            format!(r#"{{"kind":"pr","repo":"a/b","number":1,"title":"t","state":"{s}"}}"#)
        };
        for (s, want) in [
            ("open", GithubState::Open),
            ("draft", GithubState::Draft),
            ("merged", GithubState::Merged),
            ("closed", GithubState::Closed),
        ] {
            assert_eq!(state(Some(&reply(200, &body(s)))), Some(want));
        }
        for r in [
            reply(200, &body("reopened")),
            reply(200, "{}"),
            reply(200, "not json"),
            reply(204, ""),
            reply(404, r#"{"detail":"Not Found"}"#),
            reply(503, &body("open")),
        ] {
            assert_eq!(state(Some(&r)), None);
        }
        assert_eq!(state(None), None);
    }
}
