use crate::error::{Error, Result};
use crate::gql::GqlClient;
use crate::gql::endpoints;
use crate::gql::query_ids::Operation;
use crate::model::Tweet;
use crate::parse::timeline::{self, TimelinePage};
use crate::tui::app::ReplySortOrder;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashSet;

const PAGE_SIZE: u32 = 40;

#[derive(Debug, Default, Clone, Copy)]
pub struct PaneState {
    pub selected: usize,
    /// Line offset for panes that scroll freely (the ask conversation).
    pub scroll: u16,
    /// For item lists: the first item shown and how many of its rows are
    /// scrolled off the top, kept by `ui::render_scrollable`.
    pub top: usize,
    pub top_offset: usize,
}

impl PaneState {
    pub fn with_selected(selected: usize) -> Self {
        Self {
            selected,
            ..Self::default()
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum SourceKind {
    Home {
        following: bool,
    },
    User {
        handle: String,
    },
    Search {
        query: String,
        product: SearchProduct,
    },
    Mentions {
        target: Option<String>,
    },
    Bookmarks {
        query: String,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SearchProduct {
    Top,
    Latest,
    People,
    Photos,
    Videos,
}

impl SearchProduct {
    pub const fn as_api(self) -> &'static str {
        match self {
            Self::Top => "Top",
            Self::Latest => "Latest",
            Self::People => "People",
            Self::Photos => "Photos",
            Self::Videos => "Videos",
        }
    }
}

impl SourceKind {
    pub fn title(&self) -> String {
        match self {
            Self::Home { following: false } => "home: For You".into(),
            Self::Home { following: true } => "home: Following".into(),
            Self::User { handle } => format!("user: @{handle}"),
            Self::Search { query, product } => {
                format!("search: {query}  [{}]", product.as_api())
            }
            Self::Mentions { target: None } => "mentions".into(),
            Self::Mentions { target: Some(h) } => format!("mentions: @{h}"),
            Self::Bookmarks { query } => format!("bookmarks: {query}"),
        }
    }
}

#[derive(Debug, Default)]
pub struct Source {
    pub kind: Option<SourceKind>,
    pub tweets: Vec<Tweet>,
    pub cursor: Option<String>,
    /// Shown as the loading spinner: a fetch in flight, or the classifier
    /// still judging the last page.
    pub loading: bool,
    /// Only a non-silent fetch in flight, which `loading` can't tell apart
    /// from a page still being classified.
    pub fetch_in_flight: bool,
    pub silent_refreshing: bool,
    pub exhausted: bool,
    /// Consecutive `append` fetches that added no net-new tweets. Drives
    /// `EMPTY_APPEND_LIMIT`-based exhaustion so a recycling cursor can't spin
    /// the auto-paginate loop forever. Reset whenever a load makes progress.
    pub empty_appends: u32,
    /// Sticky once the initial batch is ready: Home feeds render the
    /// "collecting…" curtain until `INITIAL_RENDER_TARGET` tweets are
    /// gathered (or the load cycle ends), then reveal them all at once.
    pub render_floor_met: bool,
    pub state: PaneState,
    pub profile_user: Option<crate::model::User>,
}

impl Source {
    pub fn new(kind: SourceKind) -> Self {
        Self {
            kind: Some(kind),
            state: PaneState::default(),
            ..Self::default()
        }
    }

    pub fn title(&self) -> String {
        self.kind
            .as_ref()
            .map(SourceKind::title)
            .unwrap_or_else(|| "(empty)".to_string())
    }

    pub fn len(&self) -> usize {
        self.tweets.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn selected(&self) -> usize {
        self.state.selected
    }

    pub fn set_selected(&mut self, index: usize) {
        self.state.selected = index;
    }

    pub fn reset_with(&mut self, page: TimelinePage) {
        self.tweets = page.tweets;
        self.cursor = page.next_cursor;
        self.exhausted = self.cursor.is_none();
        self.empty_appends = 0;
        self.render_floor_met = false;
        let last = self.tweets.len().saturating_sub(1);
        let current = self.state.selected.min(last);
        self.state = PaneState::with_selected(current);
    }

    pub fn append(&mut self, page: TimelinePage) {
        let existing: HashSet<&str> = self.tweets.iter().map(|t| t.rest_id.as_str()).collect();
        let deduped: Vec<Tweet> = page
            .tweets
            .into_iter()
            .filter(|t| !existing.contains(t.rest_id.as_str()))
            .collect();
        self.tweets.extend(deduped);
        self.cursor = page.next_cursor;
        self.exhausted = self.cursor.is_none();
    }

    pub fn prepend_fresh(&mut self, page: TimelinePage) -> usize {
        let existing: HashSet<&str> = self.tweets.iter().map(|t| t.rest_id.as_str()).collect();
        let new_tweets: Vec<Tweet> = page
            .tweets
            .into_iter()
            .filter(|t| !existing.contains(t.rest_id.as_str()))
            .collect();
        let added = new_tweets.len();
        if added == 0 {
            return 0;
        }
        let mut combined = new_tweets;
        combined.append(&mut self.tweets);
        self.tweets = combined;
        added
    }

    pub fn select_next(&mut self) {
        if self.is_empty() {
            return;
        }
        let current = self.selected();
        if current + 1 < self.len() {
            self.set_selected(current + 1);
        }
    }

    pub fn select_prev(&mut self) {
        let current = self.selected();
        if current > 0 {
            self.set_selected(current - 1);
        }
    }

    pub fn advance(&mut self, delta: isize) {
        if self.is_empty() {
            return;
        }
        let current = self.selected() as isize;
        let next = (current + delta).clamp(0, self.len() as isize - 1) as usize;
        self.set_selected(next);
    }

    pub fn jump_top(&mut self) {
        self.state = PaneState::default();
    }

    pub fn jump_bottom(&mut self) {
        if !self.is_empty() {
            self.set_selected(self.len() - 1);
        }
    }

    pub fn near_bottom(&self) -> bool {
        if self.is_empty() {
            return true;
        }
        self.selected() + 5 >= self.len()
    }
}

pub async fn fetch_page(
    client: &GqlClient,
    kind: &SourceKind,
    cursor: Option<String>,
    seen_ids: &[String],
) -> Result<TimelinePage> {
    if crate::tui::demo::is_demo_mode() {
        return Ok(match cursor {
            None => crate::tui::demo::page(),
            Some(_) => TimelinePage::default(),
        });
    }
    match kind {
        SourceKind::Home { following } => fetch_home(client, *following, cursor, seen_ids).await,
        SourceKind::User { handle } => fetch_user(client, handle, cursor).await,
        SourceKind::Search { query, product } => {
            fetch_search(client, query, product.as_api(), cursor).await
        }
        SourceKind::Mentions { target } => {
            let handle = match target {
                Some(h) => h.clone(),
                None => fetch_self_handle(client).await?,
            };
            let query = format!("@{handle} -from:{handle}");
            fetch_search(client, &query, "Latest", cursor).await
        }
        SourceKind::Bookmarks { query } => fetch_bookmarks(client, query, cursor).await,
    }
}

async fn fetch_home(
    client: &GqlClient,
    following: bool,
    cursor: Option<String>,
    seen_ids: &[String],
) -> Result<TimelinePage> {
    let op = if following {
        Operation::HomeLatestTimeline
    } else {
        Operation::HomeTimeline
    };
    let seen_refs: Vec<&str> = seen_ids.iter().map(String::as_str).collect();
    let response = client
        .post(
            op,
            &endpoints::home_timeline_variables(PAGE_SIZE, cursor.as_deref(), &seen_refs),
            &endpoints::home_timeline_features(),
        )
        .await?;

    let instructions =
        timeline::extract_instructions(&response, "/data/home/home_timeline_urt/instructions")?;
    Ok(timeline::walk(instructions))
}

pub async fn fetch_user(
    client: &GqlClient,
    handle: &str,
    cursor: Option<String>,
) -> Result<TimelinePage> {
    let profile = resolve_user_profile(client, handle).await?;
    let user_id = profile.rest_id.clone();
    let mut page = fetch_user_tweets_by_id(client, &user_id, cursor).await?;
    page.profile_user = Some(profile);
    show_pinned_first(&mut page);
    Ok(page)
}

/// The TUI's profile view lists the pinned post above the others, as x.com
/// does. X sends it only with the first page.
fn show_pinned_first(page: &mut TimelinePage) {
    if let Some(pinned) = page.pinned.take()
        && !page.tweets.iter().any(|t| t.rest_id == pinned.rest_id)
    {
        page.tweets.insert(0, pinned);
    }
}

/// Orders a profile's post list per `order`. `Newest` keeps the incoming
/// order untouched (X's newest-first, pinned post first); `Oldest` sorts all
/// posts oldest-first; every metric mode sorts all posts descending, stable
/// on ties. `Views` falls back to likeCount when viewCount is nil.
pub(super) fn sort_profile_posts(tweets: &[Tweet], order: ReplySortOrder) -> Vec<Tweet> {
    let mut sorted = tweets.to_vec();
    match order {
        ReplySortOrder::Newest => {}
        ReplySortOrder::Oldest => sorted.sort_by_key(|t| t.created_at),
        ReplySortOrder::Likes => sorted.sort_by_key(|t| std::cmp::Reverse(t.like_count)),
        ReplySortOrder::Replies => sorted.sort_by_key(|t| std::cmp::Reverse(t.reply_count)),
        ReplySortOrder::Retweets => sorted.sort_by_key(|t| std::cmp::Reverse(t.retweet_count)),
        ReplySortOrder::Views => {
            sorted.sort_by_key(|t| std::cmp::Reverse(t.view_count.unwrap_or(t.like_count)))
        }
    }
    sorted
}

pub async fn fetch_user_tweets_by_id(
    client: &GqlClient,
    user_id: &str,
    cursor: Option<String>,
) -> Result<TimelinePage> {
    let response = client
        .get(
            Operation::UserTweets,
            &endpoints::user_tweets_variables(user_id, PAGE_SIZE, cursor.as_deref()),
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
    Ok(timeline::walk(instructions))
}

pub async fn resolve_user_id(client: &GqlClient, handle: &str) -> Result<String> {
    resolve_user_profile(client, handle)
        .await
        .map(|u| u.rest_id)
}

pub async fn resolve_user_profile(client: &GqlClient, handle: &str) -> Result<crate::model::User> {
    let response = client
        .get(
            Operation::UserByScreenName,
            &endpoints::user_by_screen_name_variables(handle),
            &endpoints::user_by_screen_name_features(),
        )
        .await?;
    let user = response
        .pointer("/data/user/result")
        .ok_or_else(|| Error::GraphqlShape(format!("no such user: @{handle}")))?;
    let typename = user.get("__typename").and_then(Value::as_str).unwrap_or("");
    if typename == "UserUnavailable" {
        return Err(Error::GraphqlShape(format!(
            "@{handle} is unavailable (suspended, deactivated, or protected)"
        )));
    }
    crate::parse::user::parse_user_result(user)
        .ok_or_else(|| Error::GraphqlShape(format!("@{handle} missing required user fields")))
}

async fn fetch_search(
    client: &GqlClient,
    query: &str,
    product: &str,
    cursor: Option<String>,
) -> Result<TimelinePage> {
    let response = client
        .post(
            Operation::SearchTimeline,
            &endpoints::search_timeline_variables(query, PAGE_SIZE, product, cursor.as_deref()),
            &endpoints::search_timeline_features(),
        )
        .await?;
    let instructions = timeline::extract_instructions(
        &response,
        "/data/search_by_raw_query/search_timeline/timeline/instructions",
    )?;
    Ok(timeline::walk(instructions))
}

async fn fetch_bookmarks(
    client: &GqlClient,
    query: &str,
    cursor: Option<String>,
) -> Result<TimelinePage> {
    let response = client
        .get(
            Operation::BookmarkSearchTimeline,
            &endpoints::bookmark_search_variables(query, PAGE_SIZE, cursor.as_deref()),
            &endpoints::bookmark_search_features(),
        )
        .await?;
    let instructions = timeline::extract_instructions(
        &response,
        "/data/search_by_raw_query/bookmarks_search_timeline/timeline/instructions",
    )?;
    Ok(timeline::walk(instructions))
}

pub async fn fetch_self_handle(client: &GqlClient) -> Result<String> {
    if crate::tui::demo::is_demo_mode() {
        return Ok(crate::tui::demo::DEMO_HANDLE.into());
    }
    let response = client
        .get(
            Operation::Viewer,
            &endpoints::viewer_variables(),
            &endpoints::viewer_features(),
        )
        .await?;
    Ok(crate::parse::viewer::parse(&response)?.handle)
}

pub async fn fetch_single_tweet(client: &GqlClient, id: &str) -> Result<Tweet> {
    let response = client
        .get(
            Operation::TweetResultByRestId,
            &endpoints::tweet_by_rest_id_variables(id),
            &endpoints::tweet_read_features(),
        )
        .await?;
    crate::parse::tweet::parse_tweet_result_by_rest_id(&response)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tui::test_util::{make_page, make_tweet};

    #[test]
    fn pinned_post_leads_the_profile_once() {
        let mut page = make_page(vec![make_tweet("2", "newest")]);
        page.pinned = Some(make_tweet("1", "pinned"));
        show_pinned_first(&mut page);
        let ids: Vec<&str> = page.tweets.iter().map(|t| t.rest_id.as_str()).collect();
        assert_eq!(ids, ["1", "2"]);

        let mut repeated = make_page(vec![make_tweet("1", "pinned")]);
        repeated.pinned = Some(make_tweet("1", "pinned"));
        show_pinned_first(&mut repeated);
        assert_eq!(repeated.tweets.len(), 1);
    }

    fn post(id: &str, likes: u64, replies: u64, retweets: u64, views: Option<u64>) -> Tweet {
        let mut t = make_tweet(id, id);
        t.like_count = likes;
        t.reply_count = replies;
        t.retweet_count = retweets;
        t.view_count = views;
        t
    }

    fn ids(posts: &[Tweet]) -> Vec<&str> {
        posts.iter().map(|t| t.rest_id.as_str()).collect()
    }

    #[test]
    fn metric_sorts_order_descending() {
        let posts = vec![
            post("a", 1, 9, 2, None),
            post("b", 3, 1, 7, None),
            post("c", 2, 5, 4, None),
        ];
        assert_eq!(
            ids(&sort_profile_posts(&posts, ReplySortOrder::Likes)),
            ["b", "c", "a"]
        );
        assert_eq!(
            ids(&sort_profile_posts(&posts, ReplySortOrder::Replies)),
            ["a", "c", "b"]
        );
        assert_eq!(
            ids(&sort_profile_posts(&posts, ReplySortOrder::Retweets)),
            ["b", "c", "a"]
        );
    }

    #[test]
    fn views_sort_falls_back_to_likes_when_nil() {
        let posts = vec![
            post("a", 5, 0, 0, None),
            post("b", 1, 0, 0, Some(3)),
            post("c", 2, 0, 0, Some(9)),
        ];
        assert_eq!(
            ids(&sort_profile_posts(&posts, ReplySortOrder::Views)),
            ["c", "a", "b"]
        );
    }

    #[test]
    fn ties_keep_incoming_order() {
        let tied = vec![post("a", 2, 0, 0, None), post("b", 2, 0, 0, None)];
        assert_eq!(
            ids(&sort_profile_posts(&tied, ReplySortOrder::Likes)),
            ["a", "b"]
        );
        let mixed = vec![
            post("a", 2, 0, 0, None),
            post("b", 2, 0, 0, None),
            post("c", 3, 0, 0, None),
        ];
        assert_eq!(
            ids(&sort_profile_posts(&mixed, ReplySortOrder::Likes)),
            ["c", "a", "b"]
        );
    }

    #[test]
    fn newest_keeps_incoming_order() {
        let mut pinned_old = post("p", 1, 0, 0, None);
        pinned_old.created_at = chrono::Utc::now() - chrono::Duration::hours(2);
        let mut middle = post("m", 3, 0, 0, None);
        middle.created_at = chrono::Utc::now() - chrono::Duration::hours(1);
        let mut newest = post("n", 2, 0, 0, None);
        newest.created_at = chrono::Utc::now();
        let posts = vec![pinned_old, middle, newest];
        assert_eq!(
            ids(&sort_profile_posts(&posts, ReplySortOrder::Newest)),
            ["p", "m", "n"]
        );
    }

    #[test]
    fn oldest_sorts_ascending_regardless_of_pinned() {
        let mut pinned = post("p", 1, 0, 0, None);
        pinned.created_at = chrono::Utc::now() - chrono::Duration::hours(1);
        let mut newest = post("n", 2, 0, 0, None);
        newest.created_at = chrono::Utc::now();
        let mut oldest = post("o", 3, 0, 0, None);
        oldest.created_at = chrono::Utc::now() - chrono::Duration::hours(3);
        let posts = vec![pinned, newest, oldest];
        assert_eq!(
            ids(&sort_profile_posts(&posts, ReplySortOrder::Oldest)),
            ["o", "p", "n"]
        );
    }
}
