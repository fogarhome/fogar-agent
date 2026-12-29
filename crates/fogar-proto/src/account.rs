//! Account REST bodies: login, `/auth/me`, scopes and the API error body.
//! CERTAIN (5.0, M22): gateway `docs/client-protocol.md` §0 «Iniciar sesión», «Permisos» and
//! `models/admin_schemas.py` at 290efa0. HTTP itself lives in an adapter.

use alloc::{borrow::Cow, string::String, vec::Vec};
use core::fmt;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::pairing::ClientType;

/// A device permission. CERTAIN (5.0, M22). `Other` is a scope this client does not know yet
/// (read leniently); it is never written: serializing it is an error.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Scope {
    #[serde(rename = "conversations:read")]
    ConversationsRead,
    /// Needed for `/ws/stream` (else close 4011). Includes `conversations:read`.
    #[serde(rename = "conversations:write")]
    ConversationsWrite,
    #[serde(rename = "home:read")]
    HomeRead,
    /// Acting on the house (gateway 5.2).
    #[serde(rename = "home:control")]
    HomeControl,
    /// Speaking through a device of the home (gateway 5.2).
    #[serde(rename = "home:announce")]
    HomeAnnounce,
    #[serde(rename = "home:admin")]
    HomeAdmin,
    #[serde(other, skip_serializing)]
    Other,
}

/// `POST /auth/login`. Absent options are not sent. `Debug` redacts the password.
#[derive(Clone, PartialEq, Eq, Serialize)]
pub struct LoginRequest<'a> {
    pub username: Cow<'a, str>,
    pub password: Cow<'a, str>,
    pub device_name: Cow<'a, str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub client_type: Option<ClientType>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub capabilities: Option<Vec<Cow<'a, str>>>,
    /// Without it the gateway grants `conversations:write`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scopes: Option<Vec<Scope>>,
    /// `[A-Za-z0-9_-]{32,128}`: with it, signing in again is the same device. An older gateway
    /// ignores it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub installation_id: Option<Cow<'a, str>>,
    /// Only after `403 password_change_required` (5.40): the password the person chooses.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub new_password: Option<Cow<'a, str>>,
}

impl fmt::Debug for LoginRequest<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("LoginRequest")
            .field("username", &self.username)
            .field("password", &"<redacted>")
            .field("device_name", &self.device_name)
            .field("client_type", &self.client_type)
            .field("capabilities", &self.capabilities)
            .field("scopes", &self.scopes)
            .finish_non_exhaustive()
    }
}

/// `201` of `POST /auth/login`. `token` arrives only here, once: persist it, never log it.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct LoginResponse {
    pub client_id: String,
    pub token: String,
    #[serde(default)]
    pub scopes: Vec<Scope>,
    pub user: User,
    /// The doc always shows it; the gateway code sends `null` when the device has no home.
    #[serde(default)]
    pub home: Option<Home>,
}

impl fmt::Debug for LoginResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("LoginResponse")
            .field("client_id", &self.client_id)
            .field("token", &"<redacted>")
            .field("scopes", &self.scopes)
            .field("user", &self.user)
            .field("home", &self.home)
            .finish()
    }
}

/// `role` stays a string (`owner`, `admin`, `member`; may grow). `Debug` hides `display_name`
/// (personal data).
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct User {
    pub id: String,
    pub username: String,
    pub display_name: String,
    pub role: String,
}

impl fmt::Debug for User {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("User")
            .field("id", &self.id)
            .field("username", &self.username)
            .field("display_name", &"<redacted>")
            .field("role", &self.role)
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Home {
    pub id: String,
    pub name: String,
}

/// `GET /auth/me` (and the reply of `PATCH /auth/me`). `device` is not documented: ignored.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Me {
    pub user: User,
    #[serde(default)]
    pub home: Option<Home>,
    /// The effective scopes of this device.
    #[serde(default)]
    pub scopes: Vec<Scope>,
    #[serde(default)]
    pub notify_client_id: Option<String>,
    /// The levels this person can use with this device (5.4, §0 «Quién ve qué»: `read` <
    /// `operate` < `sensitive` < `manage`, `manage` = the whole home). Kept as raw JSON so an
    /// odd element never costs the rest of `/auth/me`. `None`: a gateway before 5.4.
    #[serde(default)]
    pub levels: Option<Vec<Value>>,
    /// What the person may see and do (`house.view`, `people`…), raw like `levels`. `None`: a
    /// gateway without them.
    #[serde(default)]
    pub permissions: Option<Vec<Value>>,
}

/// `PATCH /auth/me`: choose this person's notification device (`422 invalid_notify_device`).
/// `None` is sent as `null`: it clears the notification device (gateway `MeUpdate`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct UpdateMe<'a> {
    pub notify_client_id: Option<Cow<'a, str>>,
}

/// Any non-2xx JSON body: `{"detail": "<code>"}`, `{"detail": {"code": "<code>", ...}}` (the
/// approvals' errors, §20) or FastAPI's 422 list.
/// `Debug` shows only the code: the raw body is server text and stays out of logs.
#[derive(Clone, PartialEq, Deserialize)]
pub struct ApiError {
    pub detail: Value,
}

impl fmt::Debug for ApiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut d = f.debug_struct("ApiError");
        match self.code() {
            Some(code) => d.field("detail", &code),
            None => d.field("detail", &format_args!("<non-string detail>")),
        };
        d.finish()
    }
}

impl ApiError {
    /// The error code when `detail` is a string (`missing_scope`, `invalid_credentials`…) or an
    /// object with a string `code` (`approval_not_found`, `invalid_params`…).
    pub fn code(&self) -> Option<&str> {
        self.detail
            .as_str()
            .or_else(|| self.detail.get("code").and_then(Value::as_str))
    }

    /// The code of a `{"detail": {"code": "…"}}` error (the vocabulary routes' `person_required`,
    /// `too_many_writes`, `vocabulary_full`…); the string form of [`ApiError::code`] counts too.
    pub fn any_code(&self) -> Option<&str> {
        self.code()
            .or_else(|| self.detail.get("code").and_then(Value::as_str))
    }
}
