use crate::auth::XSession;
use crate::config::AppConfig;
use crate::gql::{GqlClient, QueryIdStore};
use crate::model::{Tweet, User};
use crate::parse::timeline::TimelinePage;
use crate::store::about::{AboutFetcher, AboutStore};
use crate::store::ai_replies::AiReplies;
use crate::tui::app::*;
use crate::tui::event::Event;
use crate::tui::filter::FilterMode;
use crate::tui::media::MediaRegistry;
use crate::tui::seen::SeenStore;
use crate::tui::source::{Source, SourceKind};
use crate::tui::whisper::WhisperState;
use chrono::Utc;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Instant;
use tempfile::TempDir;
use tokio::sync::mpsc;

pub fn dummy_app() -> (App, mpsc::UnboundedReceiver<Event>, TempDir) {
    let (tx, rx) = mpsc::unbounded_channel();
    let session = XSession {
        auth_token: "test".into(),
        ct0: "test".into(),
        twid: "test".into(),
    };
    let tmp = TempDir::new().unwrap();
    let store = QueryIdStore::with_fallbacks();
    let client = Arc::new(GqlClient::new(session, store, tmp.path().join("qids.json")).unwrap());
    let seen = SeenStore::open(&tmp.path().join("seen.db")).unwrap();
    let notif_seen = SeenStore::open(&tmp.path().join("notif_seen.db")).unwrap();
    let about = AboutStore::open(&tmp.path().join("about.db")).unwrap();
    let about_fetcher = AboutFetcher::new(client.clone());
    let app = App {
        running: true,
        mode: InputMode::Normal,
        command_buffer: String::new(),
        source: Source::new(SourceKind::Home { following: true }),
        focus_stack: Vec::new(),
        active: ActivePane::Source,
        history: vec![SourceKind::Home { following: true }],
        history_cursor: 0,
        status: DEFAULT_STATUS.into(),
        status_until: None,
        error: None,
        last_tick: Instant::now(),
        terminal_focused: true,
        last_render_at: None,
        dirty: false,
        seen,
        about,
        about_inflight: HashSet::new(),
        about_pending: std::collections::VecDeque::new(),
        about_fetcher,
        ai_replies: AiReplies::off(),
        session_path: tmp.path().join("session.json"),
        timestamps: TimestampStyle::Relative,
        metrics: MetricsStyle::Visible,
        display_names: DisplayNameStyle::Visible,
        split_pct: 50,
        spinner_frame: 0,
        is_dark: true,
        terminal_is_dark: true,
        theme_name: "x-dark".into(),
        expanded_bodies: HashSet::new(),
        inline_threads: HashMap::new(),
        media: MediaRegistry::new(),
        background: crate::tui::background::Background::new(),
        sound: None,
        last_mordor_active: false,
        youtube: crate::tui::youtube::YoutubeRegistry::new(),
        songlink_reg: crate::tui::songlink::SongLinkRegistry::new(),
        media_auto_expand: false,
        feed_avatars: true,
        screenshot_show_display_names: false,
        screenshot_show_metrics: false,
        feed_mode: FeedMode::All,
        self_handle: Some("testuser".into()),
        filter_mode: FilterMode::Off,
        filter_cfg: None,
        filter_cache: None,
        filter_classifier: None,
        filter_verdicts: HashMap::new(),
        filter_inflight: HashSet::new(),
        filter_hidden_count: 0,
        filter_counted_ids: HashSet::new(),
        rubric_marker_warned: false,
        pending_classification: Vec::new(),
        translations: HashMap::new(),
        translation_inflight: HashSet::new(),
        engage_inflight: HashSet::new(),
        liked_tweet_ids: HashSet::new(),
        brief_cache: HashMap::new(),
        reply_sort: ReplySortOrder::Newest,
        post_sort: ReplySortOrder::Newest,
        app_config: AppConfig::default(),
        help_scroll: 0,
        whisper: WhisperState::new(),
        notif_seen,
        notif_unread_badge: 0,
        notif_sync: crate::tui::notif_sync::NotificationSync::default(),
        client,
        tx,
        pending_open: None,
        pending_user_detail: None,
        pending_notif_scroll: None,
        fetch_baseline: None,
        update_available: None,
        changelog: None,
        changelog_scroll: 0,
        changelog_loading: false,
        compose: None,
        tweet_compose_bar: None,
        tweet_compose_draft: None,
        feed_store: None,
        self_ingest: None,
    };
    (app, rx, tmp)
}

pub fn make_tweet(id: &str, text: &str) -> Tweet {
    Tweet {
        rest_id: id.to_string(),
        author: User {
            rest_id: "1".to_string(),
            handle: "test".to_string(),
            name: "Test".to_string(),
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
        },
        created_at: Utc::now(),
        text: text.to_string(),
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
        media: vec![],
        url: format!("https://x.com/test/status/{id}"),
        urls: vec![],
        retweeted_by: None,
    }
}

pub fn make_page(tweets: Vec<Tweet>) -> TimelinePage {
    TimelinePage {
        tweets,
        next_cursor: None,
        top_cursor: None,
        profile_user: None,
        pinned: None,
    }
}
