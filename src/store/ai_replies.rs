//! The Blocked for AI Reply list (blockedforaireply.com): accounts whose
//! replies were found to be written by AI reply bots, reviewed by people,
//! with an appeal process for anyone listed by mistake. Opt-in
//! (`[ai_replies] hide`): their posts and replies are left out of Home,
//! search, mentions, the replies under a post and notifications, never out
//! of a profile or bookmarks, where the reader went looking.
//!
//! The list is a plain file of account ids, fetched with a conditional GET
//! and kept in `ai-replies.txt` in the cache dir so a restart hides at once.
//! The request carries nothing about the reader.

use crate::model::{Tweet, User};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};
use std::time::{Duration, SystemTime};

pub const DEFAULT_URL: &str = "https://blockedforaireply.com/api/ids.txt";
const FILE_NAME: &str = "ai-replies.txt";
/// How often the list is asked for again. The site caches it for 10 minutes
/// and updates it a few times a day.
const REFRESH: Duration = Duration::from_secs(30 * 60);
/// How soon a failed fetch is tried again.
const RETRY: Duration = Duration::from_secs(5 * 60);
const TIMEOUT: Duration = Duration::from_secs(20);
/// A list past this size is not the list.
const MAX_BYTES: usize = 8 * 1024 * 1024;

pub struct AiReplies {
    enabled: bool,
    ids: RwLock<Arc<HashSet<u64>>>,
}

impl AiReplies {
    /// The list switched off: nothing is fetched and nothing is listed.
    pub fn off() -> Arc<Self> {
        Arc::new(Self {
            enabled: false,
            ids: RwLock::new(Arc::default()),
        })
    }

    /// The list as last saved in `cache_dir`, refreshed in the background
    /// from `url` for as long as the process runs. Off when `hide` is false.
    pub fn start(hide: bool, cache_dir: &Path, url: &str) -> Arc<Self> {
        if !hide {
            return Self::off();
        }
        let path = cache_dir.join(FILE_NAME);
        let saved = std::fs::read_to_string(&path)
            .ok()
            .and_then(|body| parse(&body));
        let due = match &saved {
            Some(_) => REFRESH.saturating_sub(age(&path)),
            None => Duration::ZERO,
        };
        let this = Arc::new(Self {
            enabled: true,
            ids: RwLock::new(Arc::new(saved.unwrap_or_default())),
        });
        tracing::info!(
            listed = this.len(),
            "AI reply list on: hiding listed accounts, refreshed from {url}"
        );
        match tokio::runtime::Handle::try_current() {
            Ok(runtime) => {
                runtime.spawn(Arc::clone(&this).refresh_forever(url.to_string(), path, due));
            }
            Err(_) => tracing::warn!("AI reply list: no async runtime, the list won't refresh"),
        }
        this
    }

    /// A list holding `ids`, for tests elsewhere in the crate.
    #[cfg(test)]
    pub(crate) fn listing(ids: &[u64]) -> Arc<Self> {
        Arc::new(Self {
            enabled: true,
            ids: RwLock::new(Arc::new(ids.iter().copied().collect())),
        })
    }

    pub fn enabled(&self) -> bool {
        self.enabled
    }

    pub fn len(&self) -> usize {
        self.snapshot().len()
    }

    pub fn is_empty(&self) -> bool {
        self.snapshot().is_empty()
    }

    pub fn snapshot(&self) -> Arc<HashSet<u64>> {
        Arc::clone(&self.ids.read().unwrap_or_else(|e| e.into_inner()))
    }

    pub fn is_listed(&self, rest_id: &str) -> bool {
        self.enabled
            && rest_id
                .parse::<u64>()
                .is_ok_and(|id| self.snapshot().contains(&id))
    }

    /// Whether `tweet` is by a listed account, or reached the timeline as a
    /// listed account's repost.
    pub fn is_listed_post(&self, tweet: &Tweet) -> bool {
        self.is_listed(&tweet.author.rest_id)
            || tweet
                .retweeted_by
                .as_ref()
                .is_some_and(|by| self.is_listed(&by.rest_id))
    }

    /// Whether everyone in `people` is listed: a notification only they are
    /// in is a bot's reply, mention or quote. One they share with others
    /// stays.
    pub fn lists_all(&self, people: &[User]) -> bool {
        !people.is_empty() && people.iter().all(|u| self.is_listed(&u.rest_id))
    }

    /// Drops the listed accounts' posts from `tweets`, and the replies to
    /// them that follow them in the list (a thread lists a reply after the
    /// post it answers), which would otherwise answer nothing. The post with
    /// id `keep` (one the reader opened) always stays. Returns how many went.
    pub fn drop_posts(&self, tweets: &mut Vec<Tweet>, keep: Option<&str>) -> usize {
        if !self.enabled || self.is_empty() {
            return 0;
        }
        let before = tweets.len();
        let mut dropped: HashSet<String> = HashSet::new();
        tweets.retain(|t| {
            if keep == Some(t.rest_id.as_str()) {
                return true;
            }
            let answers_dropped = t
                .in_reply_to_tweet_id
                .as_ref()
                .is_some_and(|parent| dropped.contains(parent));
            if answers_dropped || self.is_listed_post(t) {
                dropped.insert(t.rest_id.clone());
                return false;
            }
            true
        });
        before - tweets.len()
    }

    fn replace(&self, ids: HashSet<u64>) {
        *self.ids.write().unwrap_or_else(|e| e.into_inner()) = Arc::new(ids);
    }

    async fn refresh_forever(self: Arc<Self>, url: String, path: PathBuf, first: Duration) {
        let http = reqwest::Client::builder()
            .timeout(TIMEOUT)
            .user_agent(concat!("unrager/", env!("CARGO_PKG_VERSION")))
            .build()
            .unwrap_or_default();
        let mut etag: Option<String> = None;
        tokio::time::sleep(first).await;
        loop {
            let wait = match fetch(&http, &url, etag.as_deref()).await {
                Ok(Fetched::Unchanged) => {
                    tracing::debug!("AI reply list unchanged");
                    REFRESH
                }
                Ok(Fetched::List { ids, body, tag }) => {
                    tracing::info!(
                        listed = ids.len(),
                        was = self.len(),
                        "AI reply list refreshed"
                    );
                    self.replace(ids);
                    save(&path, &body);
                    etag = tag;
                    REFRESH
                }
                Err(e) => {
                    tracing::warn!("AI reply list fetch failed, keeping the last one: {e}");
                    RETRY
                }
            };
            tokio::time::sleep(wait).await;
        }
    }
}

enum Fetched {
    Unchanged,
    List {
        ids: HashSet<u64>,
        body: String,
        tag: Option<String>,
    },
}

async fn fetch(http: &reqwest::Client, url: &str, etag: Option<&str>) -> Result<Fetched, String> {
    let mut request = http.get(url);
    if let Some(tag) = etag {
        request = request.header(reqwest::header::IF_NONE_MATCH, tag);
    }
    let response = request.send().await.map_err(|e| e.to_string())?;
    if response.status() == reqwest::StatusCode::NOT_MODIFIED {
        return Ok(Fetched::Unchanged);
    }
    if !response.status().is_success() {
        return Err(format!("HTTP {}", response.status()));
    }
    let tag = response
        .headers()
        .get(reqwest::header::ETAG)
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);
    let body = response.text().await.map_err(|e| e.to_string())?;
    if body.len() > MAX_BYTES {
        return Err(format!(
            "list is {} bytes, past the {MAX_BYTES} limit",
            body.len()
        ));
    }
    let ids = parse(&body).ok_or("not a list of account ids")?;
    Ok(Fetched::List { ids, body, tag })
}

/// One account id per line. Anything else in the body (an error page, a
/// truncated line) rejects the whole of it, as does a list with no ids.
fn parse(body: &str) -> Option<HashSet<u64>> {
    let ids: Option<HashSet<u64>> = body
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(|line| line.parse::<u64>().ok().filter(|id| *id > 0))
        .collect();
    ids.filter(|ids| !ids.is_empty())
}

/// Writes the list beside a temporary name first, so a reader never sees half
/// of it.
fn save(path: &Path, body: &str) {
    let tmp = path.with_extension("txt.tmp");
    let saved = std::fs::write(&tmp, body).and_then(|()| std::fs::rename(&tmp, path));
    if let Err(e) = saved {
        tracing::warn!("AI reply list not saved to {}: {e}", path.display());
    }
}

fn age(path: &Path) -> Duration {
    std::fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|at| SystemTime::now().duration_since(at).ok())
        .unwrap_or(REFRESH)
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Utc;

    fn user(id: &str) -> User {
        User {
            rest_id: id.into(),
            handle: format!("user{id}"),
            name: String::new(),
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
        }
    }

    fn post(id: &str, author: &str) -> Tweet {
        Tweet {
            rest_id: id.into(),
            author: user(author),
            created_at: Utc::now(),
            text: String::new(),
            reply_count: 0,
            retweet_count: 0,
            like_count: 0,
            quote_count: 0,
            view_count: None,
            bookmark_count: 0,
            favorited: false,
            retweeted: false,
            bookmarked: false,
            lang: None,
            in_reply_to_tweet_id: None,
            in_reply_to_handle: None,
            quoted_tweet: None,
            quoted_tweet_id: None,
            media: Vec::new(),
            url: String::new(),
            urls: Vec::new(),
            retweeted_by: None,
        }
    }

    #[test]
    fn a_list_is_one_id_per_line() {
        let ids = parse("1998625138548649984\n57571999\r\n\n  2282838721 \n").unwrap();
        assert_eq!(ids.len(), 3);
        assert!(ids.contains(&57571999));
    }

    #[test]
    fn anything_but_ids_rejects_the_whole_body() {
        assert!(parse("<!doctype html><title>502</title>").is_none());
        assert!(parse("57571999\n2282838\u{2026}").is_none());
        assert!(parse("57571999\n0\n").is_none());
        assert!(parse("").is_none());
        assert!(parse("\n\n").is_none());
    }

    #[test]
    fn listed_posts_and_reposts_go_but_an_opened_one_stays() {
        let list = AiReplies::listing(&[7, 8]);
        let mut repost = post("4", "1");
        repost.retweeted_by = Some(user("8"));
        let mut tweets = vec![post("1", "1"), post("2", "7"), post("3", "7"), repost];

        let dropped = list.drop_posts(&mut tweets, Some("3"));

        assert_eq!(dropped, 2);
        let ids: Vec<&str> = tweets.iter().map(|t| t.rest_id.as_str()).collect();
        assert_eq!(ids, ["1", "3"]);
    }

    #[test]
    fn replies_to_a_listed_post_go_with_it() {
        let list = AiReplies::listing(&[7]);
        let mut bot = post("2", "7");
        bot.in_reply_to_tweet_id = Some("1".into());
        let mut answer = post("3", "1");
        answer.in_reply_to_tweet_id = Some("2".into());
        let mut answer_to_answer = post("4", "5");
        answer_to_answer.in_reply_to_tweet_id = Some("3".into());
        let mut sibling = post("5", "6");
        sibling.in_reply_to_tweet_id = Some("1".into());
        let mut tweets = vec![post("1", "1"), bot, answer, answer_to_answer, sibling];

        assert_eq!(list.drop_posts(&mut tweets, None), 3);
        let ids: Vec<&str> = tweets.iter().map(|t| t.rest_id.as_str()).collect();
        assert_eq!(ids, ["1", "5"]);
    }

    #[test]
    fn a_notification_goes_only_when_everyone_in_it_is_listed() {
        let list = AiReplies::listing(&[7, 8]);

        assert!(list.lists_all(&[user("7")]));
        assert!(list.lists_all(&[user("7"), user("8")]));
        assert!(!list.lists_all(&[user("7"), user("2")]));
        assert!(!list.lists_all(&[]));
    }

    #[test]
    fn a_list_that_is_off_lists_nobody() {
        let list = AiReplies::off();
        list.replace([7].into_iter().collect());
        let mut tweets = vec![post("1", "7")];

        assert!(!list.is_listed("7"));
        assert_eq!(list.drop_posts(&mut tweets, None), 0);
    }

    #[test]
    fn a_saved_list_is_read_back_whole() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join(FILE_NAME);
        save(&path, "11\n12\n");

        let ids = parse(&std::fs::read_to_string(&path).unwrap()).unwrap();

        assert_eq!(ids, [11, 12].into_iter().collect());
        assert!(!path.with_extension("txt.tmp").exists());
    }
}
