use crate::gql::endpoints;
use crate::gql::query_ids::Operation;
use crate::parse::timeline;
use crate::server::error::ApiError;
use crate::server::notif_sync;
use crate::server::state::AppState;
use crate::store::feed::FeedVariant;
use crate::tui::whisper;
use axum::Json;
use axum::extract::{Path, Query, State};
use serde::Deserialize;
use std::sync::Arc;
use unrager_model::{TimelinePage, Tweet};

#[derive(Debug, Deserialize, Default)]
pub struct PageQuery {
    #[serde(default)]
    pub cursor: Option<String>,
    #[serde(default)]
    pub count: Option<u32>,
}

const DEFAULT_COUNT: u32 = 20;
const MAX_COUNT: u32 = 100;

/// A page size the client asked for, kept to 1..=100 so one request can't
/// ask X for an outsized page.
pub(crate) fn page_count(requested: Option<u32>, default: u32) -> u32 {
    requested.unwrap_or(default).clamp(1, MAX_COUNT)
}

#[derive(Debug, Deserialize, Default)]
pub struct HomeQuery {
    #[serde(default)]
    pub following: bool,
    #[serde(default)]
    pub cursor: Option<String>,
    #[serde(default)]
    pub count: Option<u32>,
    #[serde(default)]
    pub mode: Option<String>,
}

pub async fn home(
    State(state): State<Arc<AppState>>,
    Query(q): Query<HomeQuery>,
) -> std::result::Result<Json<TimelinePage>, ApiError> {
    state.activity.touch();
    let count = page_count(q.count, DEFAULT_COUNT);
    let variant = FeedVariant::from_following(q.following);
    let cursor = q.cursor.as_deref().filter(|c| !c.is_empty());

    let stored = if crate::store::feed::cursor_belongs_to_store(cursor) {
        let store = state.feed.lock().await;
        let cold = store.count(variant).map(|n| n == 0).unwrap_or(true);
        if cold && cursor.is_none() {
            None
        } else {
            Some(store.read_page(variant, cursor, count as usize)?)
        }
    } else {
        None
    };

    let page = match stored {
        Some(page) => {
            let tweets: Vec<Tweet> = page.items.into_iter().map(|s| s.tweet).collect();
            TimelinePage {
                tweets: apply_mode(tweets, q.mode.as_deref()),
                cursor: page.next_cursor,
                pinned: None,
            }
        }
        None => home_live(&state, q.following, count, cursor, q.mode.as_deref()).await?,
    };
    Ok(serve_pruned(&state, page).await)
}

/// Live fetch used when the materialized buffer is still cold (e.g. the very
/// first launch before the ingest worker has filled it) and for continuing
/// pagination with the live X cursor such a cold first page handed out.
async fn home_live(
    state: &Arc<AppState>,
    following: bool,
    count: u32,
    cursor: Option<&str>,
    mode: Option<&str>,
) -> std::result::Result<TimelinePage, ApiError> {
    let op = if following {
        Operation::HomeLatestTimeline
    } else {
        Operation::HomeTimeline
    };
    let response = state
        .gql
        .post(
            op,
            &endpoints::home_timeline_variables(count, cursor, &[]),
            &endpoints::home_timeline_features(),
        )
        .await?;
    let instructions =
        timeline::extract_instructions(&response, "/data/home/home_timeline_urt/instructions")?;
    let page = timeline::walk(instructions);
    Ok(TimelinePage {
        tweets: apply_mode(page.tweets, mode),
        cursor: page.next_cursor,
        pinned: None,
    })
}

fn apply_mode(tweets: Vec<Tweet>, mode: Option<&str>) -> Vec<Tweet> {
    if mode == Some("originals") {
        filter_originals(tweets)
    } else {
        tweets
    }
}

fn filter_originals(v: Vec<Tweet>) -> Vec<Tweet> {
    v.into_iter()
        .filter(|t| t.in_reply_to_tweet_id.is_none() && t.quoted_tweet.is_none() && !t.is_repost())
        .collect()
}

#[derive(Debug, Deserialize, Default)]
pub struct UserQuery {
    #[serde(default)]
    pub cursor: Option<String>,
    #[serde(default)]
    pub count: Option<u32>,
    #[serde(default)]
    pub include_replies: bool,
}

pub async fn user(
    State(state): State<Arc<AppState>>,
    Path(handle): Path<String>,
    Query(q): Query<UserQuery>,
) -> std::result::Result<Json<TimelinePage>, ApiError> {
    user_timeline(&state, &handle, &q, q.include_replies).await
}

/// The tweets-and-replies variant of a user timeline (the TUI's `R` toggle),
/// exposed both as this subresource and as `?include_replies=true` on the
/// base route.
pub async fn user_replies(
    State(state): State<Arc<AppState>>,
    Path(handle): Path<String>,
    Query(q): Query<UserQuery>,
) -> std::result::Result<Json<TimelinePage>, ApiError> {
    user_timeline(&state, &handle, &q, true).await
}

async fn user_timeline(
    state: &Arc<AppState>,
    handle: &str,
    q: &UserQuery,
    include_replies: bool,
) -> std::result::Result<Json<TimelinePage>, ApiError> {
    let screen = handle.trim_start_matches('@');
    if screen.is_empty() {
        return Err(ApiError::bad_request("empty handle"));
    }
    let count = page_count(q.count, DEFAULT_COUNT);
    let user_id = state.user_id(screen).await?;
    let op = if include_replies {
        Operation::UserTweetsAndReplies
    } else {
        Operation::UserTweets
    };
    let response = state
        .gql
        .get(
            op,
            &endpoints::user_tweets_variables(&user_id, count, q.cursor.as_deref()),
            &endpoints::user_tweets_features(),
        )
        .await?;
    let instructions = timeline::extract_instructions_multi(
        &response,
        &[
            "/data/user/result/timeline/timeline/instructions",
            "/data/user/result/timeline_v2/timeline/instructions",
        ],
    )?;
    let page = timeline::walk(instructions);
    Ok(serve(
        state,
        TimelinePage {
            tweets: page.tweets,
            cursor: page.next_cursor,
            pinned: page.pinned,
        },
    )
    .await)
}

#[derive(Debug, Deserialize)]
pub struct SearchQuery {
    pub q: String,
    #[serde(default = "default_product")]
    pub product: String,
    #[serde(default)]
    pub cursor: Option<String>,
    #[serde(default)]
    pub count: Option<u32>,
}

fn default_product() -> String {
    "Latest".into()
}

pub async fn search(
    State(state): State<Arc<AppState>>,
    Query(q): Query<SearchQuery>,
) -> std::result::Result<Json<TimelinePage>, ApiError> {
    if q.q.trim().is_empty() {
        return Err(ApiError::bad_request("empty query"));
    }
    let count = page_count(q.count, DEFAULT_COUNT);
    let product = normalize_product(&q.product);
    let response = state
        .gql
        .post(
            Operation::SearchTimeline,
            &endpoints::search_timeline_variables(&q.q, count, product, q.cursor.as_deref()),
            &endpoints::search_timeline_features(),
        )
        .await?;
    let instructions = timeline::extract_instructions(
        &response,
        "/data/search_by_raw_query/search_timeline/timeline/instructions",
    )?;
    let page = timeline::walk(instructions);
    Ok(serve_pruned(
        &state,
        TimelinePage {
            tweets: page.tweets,
            cursor: page.next_cursor,
            pinned: None,
        },
    )
    .await)
}

/// `GET /api/sources/search/people` — the People tab of X search. Its results
/// are accounts, not tweets, so they can't ride the tweet page the other
/// products use: the page of tweets the parser extracts from them is empty.
pub async fn search_people(
    State(state): State<Arc<AppState>>,
    Query(q): Query<SearchQuery>,
) -> std::result::Result<Json<unrager_model::UserListPage>, ApiError> {
    if q.q.trim().is_empty() {
        return Err(ApiError::bad_request("empty query"));
    }
    let count = page_count(q.count, DEFAULT_COUNT);
    let response = state
        .gql
        .post(
            Operation::SearchTimeline,
            &endpoints::search_timeline_variables(&q.q, count, "People", q.cursor.as_deref()),
            &endpoints::search_timeline_features(),
        )
        .await?;
    let instructions = timeline::extract_instructions(
        &response,
        "/data/search_by_raw_query/search_timeline/timeline/instructions",
    )?;
    let page = crate::parse::user::parse_user_list_instructions(instructions);
    Ok(Json(unrager_model::UserListPage {
        users: page.users,
        cursor: page.next_cursor,
        verified_only: false,
    }))
}

fn normalize_product(s: &str) -> &'static str {
    match s.to_ascii_lowercase().as_str() {
        "top" => "Top",
        "latest" => "Latest",
        "people" => "People",
        "photos" => "Photos",
        "videos" => "Videos",
        _ => "Latest",
    }
}

pub async fn mentions(
    State(state): State<Arc<AppState>>,
    Query(q): Query<PageQuery>,
) -> std::result::Result<Json<TimelinePage>, ApiError> {
    let handle = state.viewer_handle().await?;
    let query = format!("@{handle} -from:{handle}");
    let count = page_count(q.count, DEFAULT_COUNT);
    let response = state
        .gql
        .post(
            Operation::SearchTimeline,
            &endpoints::search_timeline_variables(&query, count, "Latest", q.cursor.as_deref()),
            &endpoints::search_timeline_features(),
        )
        .await?;
    let instructions = timeline::extract_instructions(
        &response,
        "/data/search_by_raw_query/search_timeline/timeline/instructions",
    )?;
    let page = timeline::walk(instructions);
    Ok(serve_pruned(
        &state,
        TimelinePage {
            tweets: page.tweets,
            cursor: page.next_cursor,
            pinned: None,
        },
    )
    .await)
}

#[derive(Debug, Deserialize, Default)]
pub struct BookmarkQuery {
    #[serde(default)]
    pub q: Option<String>,
    #[serde(default)]
    pub cursor: Option<String>,
    #[serde(default)]
    pub count: Option<u32>,
}

/// With a non-empty `q`, searches bookmarks (`BookmarkSearchTimeline`);
/// without one, serves the full Bookmarks timeline.
pub async fn bookmarks(
    State(state): State<Arc<AppState>>,
    Query(q): Query<BookmarkQuery>,
) -> std::result::Result<Json<TimelinePage>, ApiError> {
    let count = page_count(q.count, DEFAULT_COUNT);
    let query = q.q.as_deref().map(str::trim).filter(|s| !s.is_empty());
    let (response, path) = match query {
        Some(search) => (
            state
                .gql
                .get(
                    Operation::BookmarkSearchTimeline,
                    &endpoints::bookmark_search_variables(search, count, q.cursor.as_deref()),
                    &endpoints::bookmark_search_features(),
                )
                .await?,
            "/data/search_by_raw_query/bookmarks_search_timeline/timeline/instructions",
        ),
        None => (
            state
                .gql
                .get(
                    Operation::Bookmarks,
                    &endpoints::bookmarks_timeline_variables(count, q.cursor.as_deref()),
                    &endpoints::bookmarks_timeline_features(),
                )
                .await?,
            "/data/bookmark_timeline_v2/timeline/instructions",
        ),
    };
    let instructions = timeline::extract_instructions(&response, path)?;
    let page = timeline::walk(instructions);
    Ok(serve(
        &state,
        TimelinePage {
            tweets: page.tweets,
            cursor: page.next_cursor,
            pinned: None,
        },
    )
    .await)
}

pub async fn notifications(
    State(state): State<Arc<AppState>>,
    Query(q): Query<PageQuery>,
) -> std::result::Result<Json<unrager_model::NotificationsPage>, ApiError> {
    let count = page_count(q.count, 40);
    let page = whisper::fetch_notifications(&state.gql, q.cursor.as_deref(), count).await?;
    if q.cursor.is_none() {
        notif_sync::observe(&state, &page).await;
    }
    let notifications: Vec<unrager_model::Notification> = page
        .notifications
        .into_iter()
        .filter(|n| !state.ai_replies.lists_all(&n.actors))
        .map(|n| unrager_model::Notification {
            others_count: Some(n.people_count().saturating_sub(n.actors.len() as u64))
                .filter(|unlisted| *unlisted > 0),
            url: n.url,
            id: n.id,
            kind: n.notification_type,
            actors: n
                .actors
                .into_iter()
                .map(|u| unrager_model::NotificationActor {
                    handle: u.handle,
                    name: u.name,
                    rest_id: u.rest_id,
                    verified: u.verified,
                    avatar_url: u.avatar_url,
                })
                .collect(),
            target_tweet_id: n.target_tweet_id,
            target_tweet_snippet: n.target_tweet_snippet,
            target_tweet_like_count: n.target_tweet_like_count,
            target_tweet_favorited: n.target_tweet_favorited,
            target_media: n.target_media,
            message: n.message,
            timestamp: n.timestamp,
        })
        .collect();
    Ok(Json(unrager_model::NotificationsPage {
        notifications,
        cursor: page.next_cursor,
    }))
}

/// `serve` for the feeds the AI reply list applies to (Home, search,
/// mentions), less the listed accounts' posts.
async fn serve_pruned(state: &AppState, mut page: TimelinePage) -> Json<TimelinePage> {
    let dropped = state.ai_replies.drop_posts(&mut page.tweets, None);
    if dropped > 0 {
        tracing::debug!(dropped, "left out posts by accounts on the AI reply list");
    }
    serve(state, page).await
}

/// Hands a page to the client, keeping its tweets for follow-up requests
/// about them (filter verdicts, ask, translate).
async fn serve(state: &AppState, mut page: TimelinePage) -> Json<TimelinePage> {
    state.hydrate_quotes(&mut page.tweets).await;
    if let Some(pinned) = page.pinned.as_mut() {
        state.hydrate_quotes(std::slice::from_mut(pinned)).await;
    }
    state.remember(&page.tweets);
    Json(page)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn page_sizes_stay_within_bounds() {
        assert_eq!(page_count(None, DEFAULT_COUNT), DEFAULT_COUNT);
        assert_eq!(page_count(Some(0), DEFAULT_COUNT), 1);
        assert_eq!(page_count(Some(35), DEFAULT_COUNT), 35);
        assert_eq!(page_count(Some(100_000), DEFAULT_COUNT), MAX_COUNT);
    }
}
