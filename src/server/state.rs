use crate::auth::chromium;
use crate::config::{self, FeedConfig};
use crate::error::{Error, Result};
use crate::gql::endpoints;
use crate::gql::query_ids::Operation;
use crate::gql::{GqlClient, QueryIdStore};
use crate::model::{Tweet, User};
use crate::parse::tweet as parse_tweet;
use crate::parse::user as parse_user;
use crate::server::notif_sync::NotificationSync;
use crate::server::quotes::{self, QuoteHydrator};
use crate::store::about::{self, AboutFetcher, AboutStore};
use crate::store::ai_replies::{self, AiReplies};
use crate::store::community::{self, CommunityCache};
use crate::store::feed::FeedStore;
use crate::store::ingest::Activity;
use crate::store::insights::{self, InsightsStore};
use crate::tui::filter::{Classifier, FilterCache, FilterConfig};
use crate::tui::seen::SeenStore;
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::sync::{Arc, PoisonError};
use std::time::{Duration, Instant};
use tokio::sync::Mutex;
use unrager_model::SessionState;

/// How many tweets the server keeps from what it recently sent clients.
const RECENT_TWEETS: NonZeroUsize = NonZeroUsize::new(2000).unwrap();
/// Why X didn't give a part: its status, kind and message, or `None` when
/// it was only held back.
pub type SetbackError = Option<(axum::http::StatusCode, &'static str, String)>;

/// A part X recently failed or held back.
#[derive(Debug, Clone)]
pub struct Setback {
    pub left: Duration,
    pub error: SetbackError,
}

/// Requests to X for the insights on own posts that may run at once.
const INSIGHT_FETCHES: usize = 3;
/// Background fetches of insights that may wait their turn at once.
const INSIGHT_QUEUE: usize = 36;
/// Past this many per-part locks, the idle ones are let go.
const INSIGHT_LOCKS: usize = 512;

pub struct AppState {
    /// `serve --filter-only`: no X session is loaded and only the filter
    /// routes answer (what the browser extension needs).
    pub filter_only: bool,
    /// Whether browser cookies were loaded at startup. Without them the
    /// background feed ingest waits until they can be read, and X-backed
    /// routes re-extract the session on first use, so a keyring that unlocks
    /// later self-heals.
    pub x_session_loaded: bool,
    pub gql: Arc<GqlClient>,
    pub filter_config: Mutex<FilterConfig>,
    /// `Arc` so the background ingest worker can share the exact same cache
    /// instance — verdicts it computes warm the cache the SSE filter reads.
    pub filter_cache: Arc<Mutex<FilterCache>>,
    pub classifier: Mutex<Classifier>,
    /// A cheaply-cloneable handle to the same classifier, shared with route
    /// handlers so `/api/classify` doesn't need to lock `classifier` just to
    /// clone a handle out of it on every request.
    pub classifier_handle: crate::tui::filter::ClassifierHandle,
    pub seen: Mutex<SeenStore>,
    /// What X's last first page of notifications said, for keeping the shared
    /// seen marker in step with x.com's own.
    pub notification_sync: Mutex<NotificationSync>,
    pub session: Mutex<SessionState>,
    /// Read handle on the materialized Home buffer (`feed.db`). The ingest
    /// worker holds a separate write handle behind the single-writer lock.
    pub feed: Mutex<FeedStore>,
    /// Bumped on every feed read; the ingest worker uses it to gate polling.
    pub activity: Arc<Activity>,
    /// Cache over `about.db` — the same file the TUI uses, so flags a TUI
    /// session already resolved answer instantly here and vice versa.
    pub about: Mutex<AboutStore>,
    pub about_fetcher: AboutFetcher,
    /// Accounts whose posts are left out of Home, search, mentions, replies
    /// and notifications (`[ai_replies] hide`), and the list the browser
    /// extension prunes x.com's own timelines with.
    pub ai_replies: Arc<AiReplies>,
    /// What X last said about the user's own posts (`insights.db`).
    pub insights: std::sync::Mutex<InsightsStore>,
    /// One lock per post and part, so concurrent asks for the same missing
    /// part make one request to X.
    insight_locks: std::sync::Mutex<HashMap<String, Arc<Mutex<()>>>>,
    /// Post parts being refreshed in the background right now.
    insight_refreshing: std::sync::Mutex<HashSet<String>>,
    /// Post parts X just failed or held back, with until when and why.
    insight_setbacks: std::sync::Mutex<HashMap<String, (Instant, SetbackError)>>,
    /// Requests to X for insights at once, so a page of posts scrolling by
    /// can't burst the operations' budgets.
    pub insight_fetches: tokio::sync::Semaphore,
    /// When X last answered 404 for a first page of the full `Followers`
    /// GraphQL op (removed upstream in 2025), so `/api/users/{id}/followers`
    /// goes straight to the `BlueVerifiedFollowers` fallback for a while.
    pub followers_op_dead_since: std::sync::Mutex<Option<Instant>>,
    /// Tweets recently sent to a client, so a follow-up request about one of
    /// them (its filter verdict, ask, translate) is answered without another
    /// throttled GraphQL round trip to X.
    pub recent_tweets: std::sync::Mutex<lru::LruCache<String, Tweet>>,
    /// X Articles recently read in full.
    pub articles: crate::server::articles::ArticleCache,
    /// The posts quoted two layers down, which X names but doesn't send.
    quotes: QuoteHydrator,
    /// Lowercased handle → (numeric id, when it was looked up).
    user_ids: std::sync::Mutex<lru::LruCache<String, (String, Instant)>>,
    /// The signed-in account's (id, handle), so Mentions doesn't ask X who
    /// the user is on every load.
    viewer: std::sync::Mutex<Option<(String, String)>>,
    /// The last `/api/whoami` answer, with when X gave it.
    whoami: std::sync::Mutex<Option<(Instant, Value)>>,
    pub feed_cfg: FeedConfig,
    pub feed_db_path: PathBuf,
    pub lock_path: PathBuf,
    pub session_path: PathBuf,
    pub filter_toml_path: PathBuf,
    pub config_dir: PathBuf,
}

impl AppState {
    pub async fn build(filter_only: bool) -> Result<Self> {
        let session = if filter_only {
            None
        } else {
            match chromium::load_session().await {
                Ok(session) => Some(session),
                Err(e) => {
                    tracing::warn!(
                        "no X session ({e}); serving the filter, feed ingest waits for one"
                    );
                    None
                }
            }
        };
        let x_session_loaded = session.is_some();
        let session = session.unwrap_or_default();
        let config_dir = config::config_dir()?;
        let cache_dir = config::cache_dir()?;
        let app_config = config::AppConfig::load(&config_dir);
        let query_cache = cache_dir.join("query-ids.json");
        let mut store = QueryIdStore::with_fallbacks_and_cache(&query_cache);
        store.apply_config_overrides(&app_config.query_ids);
        let gql = Arc::new(GqlClient::new(session, store, query_cache)?);

        let filter_toml = config_dir.join("filter.toml");
        let filter_config = FilterConfig::load_or_init(&filter_toml)?;
        let filter_db = cache_dir.join("filter.db");
        let filter_cache = FilterCache::open(&filter_db, filter_config.rubric_hash())?;
        let mut classifier = Classifier::new(&filter_config);
        let _ = classifier.init().await;
        let classifier_handle = classifier.handle();

        let seen_db = cache_dir.join("seen.db");
        let seen = SeenStore::open(&seen_db)?;

        let feed_db_path = cache_dir.join("feed.db");
        let feed = FeedStore::open_reader(&feed_db_path)?;

        let about_store = AboutStore::open(&about::db_path(&cache_dir))?;
        let community = app_config.about.community_cache.then(|| {
            tracing::info!(
                "community flag cache on: handles in view are sent to {}",
                community::DEFAULT_URL
            );
            CommunityCache::new(community::DEFAULT_URL)
        });
        let about_fetcher = AboutFetcher::new(gql.clone()).with_community(community);

        let ai_replies = AiReplies::start(
            app_config.ai_replies.hide,
            &cache_dir,
            ai_replies::DEFAULT_URL,
        );

        let session_path = config_dir.join("server-session.json");
        let state: SessionState = load_session_state(&session_path).unwrap_or_default();

        Ok(Self {
            filter_only,
            x_session_loaded,
            gql,
            filter_config: Mutex::new(filter_config),
            filter_cache: Arc::new(Mutex::new(filter_cache)),
            classifier: Mutex::new(classifier),
            classifier_handle,
            seen: Mutex::new(seen),
            notification_sync: Mutex::new(NotificationSync::default()),
            session: Mutex::new(state),
            feed: Mutex::new(feed),
            activity: Arc::new(Activity::idle()),
            about: Mutex::new(about_store),
            about_fetcher,
            ai_replies,
            insights: std::sync::Mutex::new(InsightsStore::open(&insights::db_path(&cache_dir))?),
            insight_locks: std::sync::Mutex::new(HashMap::new()),
            insight_refreshing: std::sync::Mutex::new(HashSet::new()),
            insight_setbacks: std::sync::Mutex::new(HashMap::new()),
            insight_fetches: tokio::sync::Semaphore::new(INSIGHT_FETCHES),
            followers_op_dead_since: std::sync::Mutex::new(None),
            recent_tweets: std::sync::Mutex::new(lru::LruCache::new(RECENT_TWEETS)),
            articles: Default::default(),
            quotes: QuoteHydrator::new(),
            user_ids: std::sync::Mutex::new(lru::LruCache::new(USER_IDS)),
            viewer: std::sync::Mutex::new(None),
            whoami: std::sync::Mutex::new(None),
            feed_cfg: app_config.feed.clone(),
            feed_db_path,
            lock_path: cache_dir.join("server.lock"),
            session_path,
            filter_toml_path: filter_toml,
            config_dir,
        })
    }
}

impl AppState {
    /// The lock that serializes fetching one part of one post.
    pub fn insight_lock(&self, key: &str) -> Arc<Mutex<()>> {
        let mut locks = self
            .insight_locks
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if locks.len() > INSIGHT_LOCKS {
            locks.retain(|_, lock| Arc::strong_count(lock) > 1);
        }
        locks.entry(key.to_string()).or_default().clone()
    }

    /// Claims a background refresh of `key`; false when one is running, or
    /// when `INSIGHT_QUEUE` are already waiting their turn (a profile
    /// scrolled fast would otherwise queue every post it passed; the client
    /// asks again for the ones still on screen).
    pub fn begin_refresh(&self, key: &str) -> bool {
        let mut running = self
            .insight_refreshing
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        running.len() < INSIGHT_QUEUE && running.insert(key.to_string())
    }

    pub fn end_refresh(&self, key: &str) {
        self.insight_refreshing
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(key);
    }

    /// Remembers that X failed (`error`) or held back (`None`) a part, so
    /// it's answered with that for `pause` instead of asked again.
    pub fn note_setback(&self, key: &str, pause: Duration, error: SetbackError) {
        let mut setbacks = self
            .insight_setbacks
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let now = Instant::now();
        setbacks.retain(|_, (until, _)| *until > now);
        setbacks.insert(key.to_string(), (now + pause, error));
    }

    /// A setback still in force for a part, with how long it has left.
    pub fn recent_setback(&self, key: &str) -> Option<Setback> {
        let setbacks = self
            .insight_setbacks
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let (until, error) = setbacks.get(key)?;
        let left = until.checked_duration_since(Instant::now())?;
        Some(Setback {
            left,
            error: error.clone(),
        })
    }

    /// Keeps tweets a client was just sent for [`tweet`](Self::tweet).
    pub fn remember<'a>(&self, tweets: impl IntoIterator<Item = &'a Tweet>) {
        let mut recent = self
            .recent_tweets
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        for tweet in tweets {
            recent.put(tweet.rest_id.clone(), tweet.clone());
        }
    }

    /// Fills in the quotes under each of `tweets`, down to three layers, from
    /// X where it only named them. Posts whose quotes can't be fetched go out
    /// with the layers they have.
    pub async fn hydrate_quotes(&self, tweets: &mut [Tweet]) {
        self.quotes
            .hydrate(tweets, &|id| {
                let gql = self.gql.clone();
                Box::pin(async move { quotes::fetch_quoted(&gql, id).await })
            })
            .await;
    }

    /// Whether `id` is a post the signed-in user wrote, going by what this
    /// server recently sent a client and the Home buffer; X is never asked.
    /// The filter never judges those.
    pub async fn is_own_post(&self, id: &str) -> bool {
        let Some(me) = self.gql.self_user_id() else {
            return false;
        };
        let recent = self
            .recent_tweets
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .peek(id)
            .map(|t| t.author.rest_id == me);
        match recent {
            Some(own) => own,
            None => self
                .feed
                .lock()
                .await
                .tweet(id)
                .is_some_and(|t| t.author.rest_id == me),
        }
    }

    /// A tweet by id: from what this server recently sent, then the Home
    /// buffer, and only then from X.
    pub async fn tweet(&self, id: &str) -> Result<Tweet> {
        let recent = self
            .recent_tweets
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(id)
            .cloned();
        if let Some(tweet) = recent {
            return Ok(tweet);
        }
        let stored = self.feed.lock().await.tweet(id);
        let tweet = match stored {
            Some(tweet) => tweet,
            None => fetch_tweet(&self.gql, id).await?,
        };
        self.remember([&tweet]);
        Ok(tweet)
    }

    /// An account by handle with its profile fields, fresh from X,
    /// remembering its id for
    /// [`user_id`](Self::user_id).
    pub async fn user(&self, handle: &str) -> Result<User> {
        let response = self
            .gql
            .get(
                Operation::UserByScreenName,
                &endpoints::user_by_screen_name_variables(handle),
                &endpoints::user_by_screen_name_features(),
            )
            .await?;
        let user = user_from_response(&response, handle)?;
        self.user_ids
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .put(handle_key(handle), (user.rest_id.clone(), Instant::now()));
        Ok(user)
    }

    /// An account's numeric id by handle. Handles rarely change hands, so a
    /// profile's every page and a brief don't each cost a lookup on X first.
    pub async fn user_id(&self, handle: &str) -> Result<String> {
        let cached = self
            .user_ids
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&handle_key(handle))
            .filter(|(_, at)| at.elapsed() < USER_ID_TTL)
            .map(|(id, _)| id.clone());
        match cached {
            Some(id) => Ok(id),
            None => Ok(self.user(handle).await?.rest_id),
        }
    }

    /// The signed-in account's handle, asked of X once per session.
    /// The last whoami answer, while it's younger than `ttl` and still the
    /// account `me` (the session's `twid`, when it has one).
    pub fn cached_whoami(&self, me: Option<&str>, ttl: Duration) -> Option<Value> {
        let guard = self.whoami.lock().unwrap_or_else(PoisonError::into_inner);
        let (at, answer) = guard.as_ref()?;
        let same = me.is_none_or(|me| answer.get("rest_id").and_then(Value::as_str) == Some(me));
        (same && at.elapsed() < ttl).then(|| answer.clone())
    }

    pub fn remember_whoami(&self, answer: Value) {
        *self.whoami.lock().unwrap_or_else(PoisonError::into_inner) =
            Some((Instant::now(), answer));
    }

    pub async fn viewer_handle(&self) -> Result<String> {
        let me = self.gql.self_user_id();
        let cached = self
            .viewer
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        if let Some((id, handle)) = cached
            && me.as_ref() == Some(&id)
        {
            return Ok(handle);
        }
        let handle = crate::cli::common::current_handle(&self.gql).await?;
        if let Some(id) = me {
            *self.viewer.lock().unwrap_or_else(PoisonError::into_inner) =
                Some((id, handle.clone()));
        }
        Ok(handle)
    }
}

/// How long a handle's id is trusted before it's looked up again, in case
/// the account was renamed and the handle taken by someone else.
const USER_ID_TTL: Duration = Duration::from_secs(6 * 60 * 60);
const USER_IDS: NonZeroUsize = NonZeroUsize::new(512).unwrap();

fn handle_key(handle: &str) -> String {
    handle.trim_start_matches('@').to_ascii_lowercase()
}

/// A post by id from X, telling a deleted or withheld post apart from a
/// failed request.
pub async fn fetch_tweet(gql: &GqlClient, id: &str) -> Result<Tweet> {
    let response = gql
        .get(
            Operation::TweetResultByRestId,
            &endpoints::tweet_by_rest_id_variables(id),
            &endpoints::tweet_read_features(),
        )
        .await?;
    if let Some(gone) = tweet_unavailability(&response) {
        return Err(gone);
    }
    parse_tweet::parse_tweet_result_by_rest_id(&response)
}

/// Why X won't show a post, read from a `TweetResultByRestId` answer: no
/// result at all (deleted, or never existed), a tombstone, or
/// `TweetUnavailable` with its reason. `None` for a post X does show.
pub(crate) fn tweet_unavailability(response: &Value) -> Option<Error> {
    let wrapper = response.pointer("/data/tweetResult")?;
    let Some(result) = wrapper.get("result") else {
        return Some(Error::NotFound("post not found or deleted".into()));
    };
    match result.get("__typename").and_then(Value::as_str) {
        Some("TweetTombstone") => {
            let text = result
                .pointer("/tombstone/text/text")
                .and_then(Value::as_str)
                .unwrap_or("");
            Some(Error::Unavailable {
                reason: unavailable_reason(text, "deleted").into(),
            })
        }
        Some("TweetUnavailable") => {
            let reason = result.get("reason").and_then(Value::as_str).unwrap_or("");
            Some(Error::Unavailable {
                reason: unavailable_reason(reason, "unavailable").into(),
            })
        }
        _ => None,
    }
}

/// An account from a `UserByScreenName` answer: no result means no such
/// account (or one deactivated or renamed), `UserUnavailable` one X
/// withholds, with its reason.
fn user_from_response(response: &Value, handle: &str) -> Result<User> {
    let Some(node) = response
        .pointer("/data/user/result")
        .or_else(|| response.pointer("/data/user_v2/result"))
    else {
        return Err(Error::NotFound(format!("no account @{handle}")));
    };
    if node.get("__typename").and_then(Value::as_str) == Some("UserUnavailable") {
        let said = [node.get("reason"), node.get("message")]
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>()
            .join(" ");
        return Err(Error::Unavailable {
            reason: unavailable_reason(&said, "unavailable").into(),
        });
    }
    parse_user::parse_profile_result(node)
        .ok_or_else(|| Error::GraphqlShape(format!("@{handle} missing required user fields")))
}

/// Maps X's own wording (a reason code or a tombstone sentence) onto the
/// small set clients understand: `suspended`, `protected`, `deleted` or
/// `unavailable`; `fallback` when the wording names none of them.
fn unavailable_reason(said: &str, fallback: &'static str) -> &'static str {
    let lowered = said.to_ascii_lowercase();
    if lowered.contains("suspend") {
        "suspended"
    } else if lowered.contains("protect") || lowered.contains("limits who can view") {
        "protected"
    } else if lowered.contains("delet") {
        "deleted"
    } else if lowered.is_empty() {
        fallback
    } else {
        "unavailable"
    }
}

fn load_session_state(path: &std::path::Path) -> Option<SessionState> {
    let txt = std::fs::read_to_string(path).ok()?;
    serde_json::from_str(&txt)
        .inspect_err(|e| tracing::warn!("{} is unreadable, starting fresh: {e}", path.display()))
        .ok()
}

pub fn save_session_state(path: &std::path::Path, state: &SessionState) -> std::io::Result<()> {
    let txt = serde_json::to_vec_pretty(state).map_err(std::io::Error::other)?;
    crate::util::write_atomic(path, &txt)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn reason(error: Option<Error>) -> Option<String> {
        match error {
            Some(Error::Unavailable { reason }) => Some(reason),
            _ => None,
        }
    }

    #[test]
    fn a_missing_account_is_not_found() {
        let response = json!({"data": {"user": {}}});
        assert!(matches!(
            user_from_response(&response, "nobody"),
            Err(Error::NotFound(_))
        ));
        assert!(matches!(
            user_from_response(&json!({"data": {}}), "nobody"),
            Err(Error::NotFound(_))
        ));
    }

    #[test]
    fn a_withheld_account_says_why() {
        let suspended = json!({"data": {"user": {"result": {
            "__typename": "UserUnavailable",
            "reason": "Suspended",
            "message": "User is suspended"
        }}}});
        assert_eq!(
            reason(user_from_response(&suspended, "gone").err()).as_deref(),
            Some("suspended")
        );
        let unexplained = json!({"data": {"user": {"result": {"__typename": "UserUnavailable"}}}});
        assert_eq!(
            reason(user_from_response(&unexplained, "gone").err()).as_deref(),
            Some("unavailable")
        );
    }

    #[test]
    fn a_withheld_post_says_why() {
        let deleted = json!({"data": {"tweetResult": {"result": {
            "__typename": "TweetTombstone",
            "tombstone": {"text": {"text": "This Post was deleted by the Post author. Learn more"}}
        }}}});
        assert_eq!(
            reason(tweet_unavailability(&deleted)).as_deref(),
            Some("deleted")
        );
        let protected = json!({"data": {"tweetResult": {"result": {
            "__typename": "TweetTombstone",
            "tombstone": {"text": {"text": "You're unable to view this Post because this account owner limits who can view their Posts."}}
        }}}});
        assert_eq!(
            reason(tweet_unavailability(&protected)).as_deref(),
            Some("protected")
        );
        let suspended = json!({"data": {"tweetResult": {"result": {
            "__typename": "TweetUnavailable",
            "reason": "Suspended"
        }}}});
        assert_eq!(
            reason(tweet_unavailability(&suspended)).as_deref(),
            Some("suspended")
        );
        let odd = json!({"data": {"tweetResult": {"result": {
            "__typename": "TweetUnavailable",
            "reason": "NsfwLoggedOut"
        }}}});
        assert_eq!(
            reason(tweet_unavailability(&odd)).as_deref(),
            Some("unavailable")
        );
    }

    #[test]
    fn a_vanished_post_is_not_found_and_a_shown_one_passes() {
        let vanished = json!({"data": {"tweetResult": {}}});
        assert!(matches!(
            tweet_unavailability(&vanished),
            Some(Error::NotFound(_))
        ));
        let shown = json!({"data": {"tweetResult": {"result": {"__typename": "Tweet"}}}});
        assert!(tweet_unavailability(&shown).is_none());
        let wrapped = json!({"data": {"tweetResult": {"result": {
            "__typename": "TweetWithVisibilityResults",
            "tweet": {}
        }}}});
        assert!(tweet_unavailability(&wrapped).is_none());
    }

    #[test]
    fn handles_are_cached_case_insensitively() {
        assert_eq!(handle_key("@MiraKoski"), handle_key("mirakoski"));
    }
}
