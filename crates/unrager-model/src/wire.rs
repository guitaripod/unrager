use crate::tweet::{AboutProfile, Tweet, User};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

/// Outcome class of `GET /api/about/{rest_id}`. Serializes lowercase.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AboutStatus {
    /// X returned an `about_profile` for the user; `profile` is present and
    /// `alpha2`/`flag` are derived server-side from `account_based_in`
    /// (still absent when the user hasn't set a country). Cacheable.
    Resolved,
    /// X has no `about_profile` for this user. Clients may cache for the
    /// session — there is nothing to show.
    None,
    /// Rate-limited or transient upstream failure. Clients must NOT cache;
    /// retry later with backoff.
    Deferred,
}

/// Wire response for `GET /api/about/{rest_id}?screen_name={handle}`.
/// `profile`, `alpha2`, and `flag` are omitted when absent; clients must
/// also accept explicit `null`s.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AboutView {
    pub status: AboutStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile: Option<AboutProfile>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub alpha2: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub flag: Option<String>,
}

impl AboutView {
    pub fn resolved(profile: AboutProfile, alpha2: Option<String>, flag: Option<String>) -> Self {
        Self {
            status: AboutStatus::Resolved,
            profile: Some(profile),
            alpha2,
            flag,
        }
    }

    pub fn none() -> Self {
        Self {
            status: AboutStatus::None,
            profile: None,
            alpha2: None,
            flag: None,
        }
    }

    pub fn deferred() -> Self {
        Self {
            status: AboutStatus::Deferred,
            profile: None,
            alpha2: None,
            flag: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TimelinePage {
    pub tweets: Vec<Tweet>,
    pub cursor: Option<String>,
    /// A profile's pinned post, on the first page of a user timeline only;
    /// it is never also in `tweets`. Omitted everywhere else.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pinned: Option<Tweet>,
}

/// Freshness of one materialized Home variant, reported by `GET /api/feed/status`
/// so clients can show "updated Nm ago". `age_secs` is `-1` when the variant has
/// never been ingested (cold buffer).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeedStatus {
    pub variant: String,
    pub last_ingest_at: i64,
    pub last_ingest_count: i64,
    pub age_secs: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeedStatusResponse {
    pub feeds: Vec<FeedStatus>,
}

/// X's request budget for one GraphQL operation, reported by
/// `GET /api/rate-limits` from the `x-rate-limit-*` headers of its last
/// answer. Once `reset_at` (unix seconds) has passed the window has refilled
/// and `remaining` is stale. `cooldown_secs` is how long the server still
/// refuses the operation after a 429, `0` when it doesn't.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RateBudget {
    pub operation: String,
    pub limit: u64,
    pub remaining: u64,
    pub reset_at: u64,
    pub cooldown_secs: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RateLimitsResponse {
    pub budgets: Vec<RateBudget>,
}

/// The order X ranks a conversation's replies in, over the whole conversation
/// and across its pages, with each reply keeping the answers under it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReplySort {
    #[default]
    Top,
    Newest,
    Liked,
}

/// One page of a thread. The first page always carries `focal` (the server
/// 404s when the focal tweet is genuinely absent); cursor continuation pages
/// omit it entirely — they only append replies, and clients keep rendering
/// the focal they already have. `sort` is the order the replies came in, which
/// a server that predates sorting leaves out.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ThreadView {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub focal: Option<Tweet>,
    #[serde(default)]
    pub ancestors: Vec<Tweet>,
    #[serde(default)]
    pub replies: Vec<Tweet>,
    pub cursor: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sort: Option<ReplySort>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ProfileView {
    pub user: User,
    pub pinned: Option<Tweet>,
    #[serde(default)]
    pub recent: Vec<Tweet>,
    pub cursor: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Verdict {
    Hide,
    Keep,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FilterVerdictEvent {
    pub id: String,
    pub verdict: Verdict,
    /// The rule a HIDE was for, as the user wrote it (or a built-in rule's
    /// short name). Absent when the model didn't cite one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// The user set this verdict on the post themselves.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub overridden: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TokenEvent {
    #[serde(default)]
    pub token: String,
    #[serde(default)]
    pub done: bool,
    /// Set on the final event when the model failed (unreachable, error reply,
    /// stream cut). Absent on a normal finish, so an older client that doesn't
    /// know the field still sees an ordinary end of stream.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BriefChunk {
    #[serde(default)]
    pub token: String,
    #[serde(default)]
    pub done: bool,
    #[serde(default)]
    pub tweet_count: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AskPreset {
    Explain,
    Summary,
    Counter,
    Eli5,
    Entities,
}

impl AskPreset {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Explain => "explain",
            Self::Summary => "summary",
            Self::Counter => "counter",
            Self::Eli5 => "eli5",
            Self::Entities => "entities",
        }
    }
}

/// One turn of an ask conversation (`POST /api/sse/ask`). Roles serialize
/// lowercase to match Ollama's chat roles.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AskRole {
    User,
    Assistant,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AskTurn {
    pub role: AskRole,
    pub text: String,
}

/// A lightweight tweet reference carried as ask context — only what the
/// prompt builder needs, so clients don't round-trip full `Tweet`s.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AskContextEntry {
    pub handle: String,
    pub text: String,
}

/// Request body for `POST /api/sse/ask` — the conversational ask stream with
/// thread context, mirroring the TUI's ask view. `turns` is the whole
/// conversation, oldest first, and must end with the user's current
/// question; `ancestors`/`siblings`/`replies` are optional thread context the
/// client already has loaded (ancestors root-first). The response is the
/// same `TokenEvent` SSE stream as `GET /api/sse/ask`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AskRequest {
    pub tweet_id: String,
    pub turns: Vec<AskTurn>,
    #[serde(default)]
    pub ancestors: Vec<AskContextEntry>,
    #[serde(default)]
    pub siblings: Vec<AskContextEntry>,
    #[serde(default)]
    pub replies: Vec<AskContextEntry>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FilterTopic {
    pub name: String,
    pub description: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NotificationActor {
    pub handle: String,
    pub name: String,
    pub rest_id: String,
    #[serde(default)]
    pub verified: bool,
    #[serde(default)]
    pub avatar_url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Notification {
    pub id: String,
    #[serde(rename = "type")]
    pub kind: String,
    #[serde(default)]
    pub actors: Vec<NotificationActor>,
    #[serde(default)]
    pub target_tweet_id: Option<String>,
    #[serde(default)]
    pub target_tweet_snippet: Option<String>,
    #[serde(default)]
    pub target_tweet_like_count: Option<u64>,
    /// Whether the signed-in user has liked the target tweet, so a client
    /// offering to like a reply, mention or quote starts from the right state.
    #[serde(default)]
    pub target_tweet_favorited: bool,
    /// Media on the target tweet (when the notification is about a post with
    /// attachments), so clients can show a thumbnail. Empty otherwise.
    #[serde(default)]
    pub target_media: Vec<crate::Media>,
    /// How many people the notification stands for beyond those in `actors`.
    /// Absent when everyone is listed, which X does for most groups: its
    /// "A and 6 others" then comes with all seven in `actors`.
    #[serde(default)]
    pub others_count: Option<u64>,
    /// X's fully rendered notification text ("Your poll has ended",
    /// "A and 3 others liked your post"). Clients should render this verbatim
    /// for actor-less notification kinds instead of synthesizing copy.
    #[serde(default)]
    pub message: Option<String>,
    /// The x.com page the notification opens when it has no post of its own
    /// (a Community Note's page).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    pub timestamp: DateTime<Utc>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ComposeResult {
    pub id: String,
    pub url: String,
    #[serde(default)]
    pub idempotent: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NotificationsPage {
    #[serde(default)]
    pub notifications: Vec<Notification>,
    #[serde(default)]
    pub cursor: Option<String>,
}

/// One page of a user list (`GET /api/users/{id}/followers` and
/// `/api/users/{id}/following`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UserListPage {
    #[serde(default)]
    pub users: Vec<User>,
    #[serde(default)]
    pub cursor: Option<String>,
    /// True when X would only give the verified part of the list (the full
    /// followers list is gone from its API), so a client can say the list is
    /// partial rather than present it as everyone.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub verified_only: bool,
}

/// `POST /api/media/upload`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MediaUploadResult {
    pub media_id: String,
}

/// `GET /api/tweets/{id}/analytics` — the numbers X's "Post engagements" view
/// shows on the signed-in account's own posts. Only those have any.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct PostAnalytics {
    pub impressions: u64,
    pub engagements: u64,
    pub detail_expands: u64,
    pub profile_visits: u64,
    pub link_clicks: u64,
    pub follows: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_views: Option<u64>,
    /// Impressions in each hour of the first 48 after the post went out.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub hourly_impressions: Vec<u64>,
}

/// One part of [`PostInsights`], named in `?parts=` and in what the answer
/// had to leave out.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InsightPart {
    Analytics,
    Likers,
    Reposters,
}

/// `GET /api/tweets/{id}/insights` — what the browser extension shows on the
/// signed-in account's own posts without being asked: X's analytics and the
/// newest people who liked and reposted the post, fetched together. Requests
/// like this one go out on their own as posts scroll by, so the server holds
/// a part back rather than spend the last of X's budget for it, and says so.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct PostInsights {
    /// Absent when X has none for the post (it isn't the account's own, or
    /// it's too new), or when the part was left out.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub analytics: Option<PostAnalytics>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub likers: Option<UserListPage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reposters: Option<UserListPage>,
    /// Parts held back to leave X's budget to the apps, or because X asked
    /// to wait: ask for them again after `retry_after_secs`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub deferred: Vec<InsightPart>,
    /// Parts X failed to answer this time.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub failed: Vec<InsightPart>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_after_secs: Option<u64>,
    /// Parts answered from the server's cache while it asks X for newer
    /// ones: ask again in a moment for those.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub refreshing: Vec<InsightPart>,
    /// When X answered each part given (unix milliseconds).
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub fetched_at: std::collections::BTreeMap<InsightPart, i64>,
}

/// `POST /api/insights` — glances at several posts in one request, by post id.
/// A post whose every part failed is in `errors`, with the error's kind.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct InsightsBatch {
    #[serde(default)]
    pub posts: std::collections::BTreeMap<String, PostInsights>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub errors: std::collections::BTreeMap<String, String>,
}

/// Where an account says it's based, as a flag.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UserFlag {
    pub country: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub alpha2: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub flag: Option<String>,
}

/// `POST /api/flags` — the flags of the accounts asked about whose country
/// is known (from `about.db` or the community cache), by account id. One
/// left out has none known yet.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct FlagsResponse {
    #[serde(default)]
    pub flags: std::collections::BTreeMap<String, UserFlag>,
}

/// `GET`/`PUT /api/notifications/seen` — the newest-seen notification marker,
/// persisted server-side so badge state syncs across clients.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct NotificationsSeenMarker {
    #[serde(default)]
    pub marker: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
pub struct SessionState {
    pub current_source: Option<crate::source::SourceKind>,
    #[serde(default)]
    pub feed_mode: crate::source::FeedMode,
    #[serde(default)]
    pub filter_enabled: bool,
    #[serde(default)]
    pub theme: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn insights_leave_out_what_they_lack() {
        let empty = serde_json::to_value(PostInsights::default()).unwrap();
        assert_eq!(empty, json!({}));
        let partial = PostInsights {
            likers: Some(UserListPage {
                users: Vec::new(),
                cursor: Some("c".into()),
                verified_only: false,
            }),
            deferred: vec![InsightPart::Reposters],
            retry_after_secs: Some(120),
            ..PostInsights::default()
        };
        let wire = serde_json::to_value(&partial).unwrap();
        assert_eq!(
            wire,
            json!({
                "likers": {"users": [], "cursor": "c"},
                "deferred": ["reposters"],
                "retry_after_secs": 120
            })
        );
        assert_eq!(
            serde_json::from_value::<PostInsights>(wire).unwrap(),
            partial
        );
    }

    #[test]
    fn refreshing_parts_and_fetch_times_are_keyed_by_part() {
        let mut insights = PostInsights {
            refreshing: vec![InsightPart::Likers],
            ..PostInsights::default()
        };
        insights
            .fetched_at
            .insert(InsightPart::Analytics, 1_700_000_000_000);
        let wire = serde_json::to_value(&insights).unwrap();
        assert_eq!(
            wire,
            json!({"refreshing": ["likers"], "fetched_at": {"analytics": 1_700_000_000_000_i64}})
        );
        assert_eq!(
            serde_json::from_value::<PostInsights>(wire).unwrap(),
            insights
        );
        let flags: FlagsResponse = serde_json::from_value(
            json!({"flags": {"7": {"country": "Finland", "alpha2": "FI", "flag": "🇫🇮"}}}),
        )
        .unwrap();
        assert_eq!(flags.flags["7"].alpha2.as_deref(), Some("FI"));
    }

    #[test]
    fn a_token_event_carries_a_failure_only_when_there_is_one() {
        let ok = serde_json::to_value(TokenEvent {
            token: "hi".into(),
            done: false,
            error: None,
        })
        .unwrap();
        assert_eq!(ok, json!({ "token": "hi", "done": false }));

        let failed = serde_json::to_value(TokenEvent {
            token: String::new(),
            done: true,
            error: Some("model unreachable".into()),
        })
        .unwrap();
        assert_eq!(failed["error"], "model unreachable");

        let old_server: TokenEvent =
            serde_json::from_value(json!({ "token": "x", "done": true })).unwrap();
        assert_eq!(old_server.error, None);
    }

    fn sample_profile() -> AboutProfile {
        AboutProfile {
            rest_id: "42".into(),
            handle: "someone".into(),
            name: "Someone".into(),
            account_based_in: Some("United States".into()),
            location_accurate: Some(true),
            source: None,
            username_changes: None,
            affiliate_username: None,
            created_at: None,
            is_blue_verified: false,
            verified: false,
            verified_since: None,
            community: false,
        }
    }

    #[test]
    fn about_status_serializes_lowercase() {
        assert_eq!(
            serde_json::to_string(&AboutStatus::Resolved).unwrap(),
            r#""resolved""#
        );
        assert_eq!(
            serde_json::to_string(&AboutStatus::None).unwrap(),
            r#""none""#
        );
        assert_eq!(
            serde_json::to_string(&AboutStatus::Deferred).unwrap(),
            r#""deferred""#
        );
    }

    #[test]
    fn about_view_resolved_carries_profile_alpha2_flag() {
        let view = AboutView::resolved(sample_profile(), Some("US".into()), Some("🇺🇸".into()));
        let v = serde_json::to_value(&view).unwrap();
        assert_eq!(v["status"], "resolved");
        assert_eq!(v["alpha2"], "US");
        assert_eq!(v["flag"], "🇺🇸");
        assert_eq!(v["profile"]["rest_id"], "42");
        assert_eq!(v["profile"]["account_based_in"], "United States");
    }

    #[test]
    fn about_view_none_and_deferred_omit_absent_fields() {
        for view in [AboutView::none(), AboutView::deferred()] {
            let v = serde_json::to_value(&view).unwrap();
            let obj = v.as_object().unwrap();
            assert_eq!(obj.len(), 1, "only status should serialize: {v}");
            assert!(obj.contains_key("status"));
        }
    }

    #[test]
    fn about_view_decodes_explicit_nulls() {
        let view: AboutView = serde_json::from_str(
            r#"{"status":"deferred","profile":null,"alpha2":null,"flag":null}"#,
        )
        .unwrap();
        assert_eq!(view, AboutView::deferred());
        let view: AboutView =
            serde_json::from_str(r#"{"status":"none","profile":null,"alpha2":null,"flag":null}"#)
                .unwrap();
        assert_eq!(view, AboutView::none());
    }

    #[test]
    fn about_view_decodes_omitted_fields() {
        let view: AboutView = serde_json::from_str(r#"{"status":"none"}"#).unwrap();
        assert_eq!(view, AboutView::none());
    }

    #[test]
    fn about_view_roundtrips() {
        let view = AboutView::resolved(sample_profile(), Some("US".into()), Some("🇺🇸".into()));
        let json = serde_json::to_string(&view).unwrap();
        let back: AboutView = serde_json::from_str(&json).unwrap();
        assert_eq!(back, view);
    }

    #[test]
    fn about_view_resolved_without_country_still_resolved() {
        let mut profile = sample_profile();
        profile.account_based_in = None;
        let view = AboutView::resolved(profile, None, None);
        let v = serde_json::to_value(&view).unwrap();
        assert_eq!(v["status"], "resolved");
        assert!(v.as_object().unwrap().contains_key("profile"));
        assert!(!v.as_object().unwrap().contains_key("alpha2"));
        assert!(!v.as_object().unwrap().contains_key("flag"));
    }

    #[test]
    fn about_view_exact_wire_shape_for_deferred() {
        let v = serde_json::to_value(AboutView::deferred()).unwrap();
        assert_eq!(v, json!({"status": "deferred"}));
    }

    #[test]
    fn notification_defaults_others_count_and_message_when_absent() {
        let json = r#"
        {"id":"n1","type":"like","actors":[],"target_tweet_id":null,
         "target_tweet_snippet":null,"target_tweet_like_count":null,
         "target_media":[],"timestamp":"2026-06-19T12:30:00Z"}
        "#;
        let notif: Notification = serde_json::from_str(json).unwrap();
        assert_eq!(notif.others_count, None);
        assert_eq!(notif.message, None);
        assert!(!notif.target_tweet_favorited);
    }

    #[test]
    fn notification_carries_whether_its_post_is_liked() {
        let json = r#"
        {"id":"n1","type":"Reply","target_tweet_id":"1","target_tweet_favorited":true,
         "timestamp":"2026-06-19T12:30:00Z"}
        "#;
        let notif: Notification = serde_json::from_str(json).unwrap();
        assert!(notif.target_tweet_favorited);
    }

    #[test]
    fn notification_carries_others_count_and_message() {
        let json = r#"
        {"id":"n1","type":"like","actors":[],"others_count":47,
         "message":"A, B and 47 others liked your post",
         "timestamp":"2026-06-19T12:30:00Z"}
        "#;
        let notif: Notification = serde_json::from_str(json).unwrap();
        assert_eq!(notif.others_count, Some(47));
        assert_eq!(
            notif.message.as_deref(),
            Some("A, B and 47 others liked your post")
        );
    }

    #[test]
    fn user_list_page_roundtrips_and_defaults() {
        let page: UserListPage = serde_json::from_str(r#"{}"#).unwrap();
        assert!(page.users.is_empty());
        assert!(page.cursor.is_none());

        let page = UserListPage {
            users: vec![crate::User {
                rest_id: "1".into(),
                handle: "a".into(),
                name: "A".into(),
                verified: false,
                followers: 0,
                following: 0,
                avatar_url: None,
                followed_by_me: None,
                follows_me: None,
                banner_url: None,
                description: None,
                location: None,
                website: None,
                joined_at: None,
                protected: false,
                muting: None,
                blocking: None,
            }],
            cursor: Some("next".into()),
            verified_only: true,
        };
        let json = serde_json::to_string(&page).unwrap();
        let back: UserListPage = serde_json::from_str(&json).unwrap();
        assert_eq!(back, page);
        assert!(
            !serde_json::to_string(&UserListPage {
                verified_only: false,
                ..page.clone()
            })
            .unwrap()
            .contains("verified_only")
        );
    }

    #[test]
    fn ask_request_defaults_context_arrays() {
        let req: AskRequest = serde_json::from_str(
            r#"{"tweet_id":"1","turns":[{"role":"user","text":"Explain this post."}]}"#,
        )
        .unwrap();
        assert_eq!(req.tweet_id, "1");
        assert_eq!(req.turns.len(), 1);
        assert_eq!(req.turns[0].role, AskRole::User);
        assert!(req.ancestors.is_empty());
        assert!(req.siblings.is_empty());
        assert!(req.replies.is_empty());
    }

    #[test]
    fn ask_request_roundtrips_full_context_and_roles() {
        let req = AskRequest {
            tweet_id: "42".into(),
            turns: vec![
                AskTurn {
                    role: AskRole::User,
                    text: "Explain".into(),
                },
                AskTurn {
                    role: AskRole::Assistant,
                    text: "It means…".into(),
                },
                AskTurn {
                    role: AskRole::User,
                    text: "And the replies?".into(),
                },
            ],
            ancestors: vec![AskContextEntry {
                handle: "root".into(),
                text: "the root post".into(),
            }],
            siblings: vec![],
            replies: vec![AskContextEntry {
                handle: "carol".into(),
                text: "nice".into(),
            }],
        };
        let json = serde_json::to_string(&req).unwrap();
        assert!(json.contains(r#""role":"user""#));
        assert!(json.contains(r#""role":"assistant""#));
        let back: AskRequest = serde_json::from_str(&json).unwrap();
        assert_eq!(back, req);
    }

    #[test]
    fn user_followed_by_me_is_optional_and_omitted_when_absent() {
        let user: crate::User = serde_json::from_str(
            r#"{"rest_id":"1","handle":"a","name":"A","verified":false,
                "followers":0,"following":0,"avatar_url":null}"#,
        )
        .unwrap();
        assert_eq!(user.followed_by_me, None);
        let v = serde_json::to_value(&user).unwrap();
        assert!(!v.as_object().unwrap().contains_key("followed_by_me"));

        let followed: crate::User = serde_json::from_str(
            r#"{"rest_id":"1","handle":"a","name":"A","verified":false,
                "followers":0,"following":0,"followed_by_me":true}"#,
        )
        .unwrap();
        assert_eq!(followed.followed_by_me, Some(true));
        let v = serde_json::to_value(&followed).unwrap();
        assert_eq!(v["followed_by_me"], json!(true));
    }

    #[test]
    fn user_follows_me_is_optional_and_omitted_when_absent() {
        let bare: crate::User = serde_json::from_str(
            r#"{"rest_id":"1","handle":"a","name":"A","verified":false,
                "followers":0,"following":0}"#,
        )
        .unwrap();
        assert_eq!(bare.follows_me, None);
        let v = serde_json::to_value(&bare).unwrap();
        assert!(!v.as_object().unwrap().contains_key("follows_me"));

        let follower: crate::User = serde_json::from_str(
            r#"{"rest_id":"1","handle":"a","name":"A","verified":false,
                "followers":0,"following":0,"follows_me":true}"#,
        )
        .unwrap();
        assert_eq!(follower.follows_me, Some(true));
        let v = serde_json::to_value(&follower).unwrap();
        assert_eq!(v["follows_me"], json!(true));
    }

    #[test]
    fn user_banner_url_is_optional_and_omitted_when_absent() {
        let bare: crate::User = serde_json::from_str(
            r#"{"rest_id":"1","handle":"a","name":"A","verified":false,
                "followers":0,"following":0}"#,
        )
        .unwrap();
        assert_eq!(bare.banner_url, None);
        let v = serde_json::to_value(&bare).unwrap();
        assert!(!v.as_object().unwrap().contains_key("banner_url"));

        let with: crate::User = serde_json::from_str(
            r#"{"rest_id":"1","handle":"a","name":"A","verified":false,
                "followers":0,"following":0,"banner_url":"https://pbs.twimg.com/b/1500x500"}"#,
        )
        .unwrap();
        let v = serde_json::to_value(&with).unwrap();
        assert_eq!(v["banner_url"], json!("https://pbs.twimg.com/b/1500x500"));
    }

    #[test]
    fn user_profile_fields_decode_when_absent_and_roundtrip_when_present() {
        let bare: crate::User = serde_json::from_str(
            r#"{"rest_id":"1","handle":"a","name":"A","verified":false,
                "followers":0,"following":0}"#,
        )
        .unwrap();
        assert_eq!(bare.description, None);
        assert!(!bare.protected);
        assert_eq!((bare.muting, bare.blocking), (None, None));

        let full: crate::User = serde_json::from_str(
            r#"{"rest_id":"1","handle":"a","name":"A","verified":false,
                "followers":0,"following":0,"description":"bio","location":"Turku",
                "website":"https://a.example","joined_at":"2018-10-10T20:19:24Z",
                "protected":true,"muting":false,"blocking":true}"#,
        )
        .unwrap();
        let v = serde_json::to_value(&full).unwrap();
        assert_eq!(v["description"], json!("bio"));
        assert_eq!(v["location"], json!("Turku"));
        assert_eq!(v["website"], json!("https://a.example"));
        assert_eq!(v["joined_at"], json!("2018-10-10T20:19:24Z"));
        assert_eq!(v["protected"], json!(true));
        assert_eq!(v["muting"], json!(false));
        assert_eq!(v["blocking"], json!(true));
    }

    #[test]
    fn timeline_page_carries_pinned_only_when_there_is_one() {
        let page: TimelinePage = serde_json::from_str(r#"{"tweets":[],"cursor":null}"#).unwrap();
        assert!(page.pinned.is_none());
        let v = serde_json::to_value(&page).unwrap();
        assert!(v.get("pinned").is_none());
    }

    #[test]
    fn media_upload_result_wire_shape() {
        let v = serde_json::to_value(MediaUploadResult {
            media_id: "12345".into(),
        })
        .unwrap();
        assert_eq!(v, json!({"media_id": "12345"}));
    }

    #[test]
    fn notifications_seen_marker_roundtrips_null_and_value() {
        let empty: NotificationsSeenMarker = serde_json::from_str(r#"{"marker":null}"#).unwrap();
        assert_eq!(empty.marker, None);
        let omitted: NotificationsSeenMarker = serde_json::from_str(r#"{}"#).unwrap();
        assert_eq!(omitted.marker, None);
        let set: NotificationsSeenMarker = serde_json::from_str(r#"{"marker":"1234"}"#).unwrap();
        assert_eq!(set.marker.as_deref(), Some("1234"));
        assert_eq!(
            serde_json::to_value(&set).unwrap(),
            json!({"marker": "1234"})
        );
    }
}
