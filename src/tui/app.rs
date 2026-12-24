use crate::cli::common;
use crate::config::{self, AppConfig};
use crate::error::Result;
use crate::gql::GqlClient;
use crate::model::Tweet;
use crate::store::about::{AboutFetcher, AboutStore};
use crate::store::ai_replies::{self, AiReplies};
use crate::store::feed::FeedStore;
use crate::store::ingest::Activity;
use crate::tui::ask;
use crate::tui::background::Background;
use crate::tui::brief::BriefView;
use crate::tui::event::{Event, EventTx};
use crate::tui::filter::{Classifier, FilterCache, FilterConfig, FilterMode, FilterState};
use crate::tui::focus::{FocusEntry, TweetDetail};
use crate::tui::media::{self, MediaRegistry};
use crate::tui::seen::SeenStore;
use crate::tui::session::{self, SessionState};
use crate::tui::source::{Source, SourceKind};
use crate::tui::ui;
use crate::tui::whisper::{self, WhisperEntry, WhisperState};
use crate::tui::youtube::YoutubeRegistry;
use ratatui::DefaultTerminal;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

pub const DEFAULT_STATUS: &str = "? for help";

#[derive(Debug, Default)]
pub struct InlineThread {
    pub loading: bool,
    pub replies: Vec<(usize, Tweet)>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ActivePane {
    Source,
    Detail,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InputMode {
    Normal,
    Command,
    Help,
    Changelog,
    Leader,
    ScreenshotCompose,
    Compose,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TimestampStyle {
    Absolute,
    Relative,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MetricsStyle {
    Visible,
    Hidden,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DisplayNameStyle {
    Visible,
    Hidden,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FeedMode {
    All,
    Originals,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum ReplySortOrder {
    #[default]
    Newest,
    Oldest,
    Likes,
    Replies,
    Retweets,
    Views,
}

impl ReplySortOrder {
    pub fn cycle(self) -> Self {
        match self {
            Self::Newest => Self::Oldest,
            Self::Oldest => Self::Likes,
            Self::Likes => Self::Replies,
            Self::Replies => Self::Retweets,
            Self::Retweets => Self::Views,
            Self::Views => Self::Newest,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Newest => "newest",
            Self::Oldest => "oldest",
            Self::Likes => "likes",
            Self::Replies => "replies",
            Self::Retweets => "retweets",
            Self::Views => "views",
        }
    }
}

pub struct App {
    pub running: bool,
    pub mode: InputMode,
    pub command_buffer: String,
    pub source: Source,
    pub focus_stack: Vec<FocusEntry>,
    pub active: ActivePane,
    pub history: Vec<SourceKind>,
    pub history_cursor: usize,
    pub status: String,
    pub status_until: Option<Instant>,
    pub error: Option<String>,
    pub last_tick: Instant,
    pub terminal_focused: bool,
    pub last_render_at: Option<Instant>,
    pub dirty: bool,
    pub seen: SeenStore,
    pub about: AboutStore,
    pub about_inflight: HashSet<String>,
    pub about_pending: std::collections::VecDeque<(String, String)>,
    pub about_fetcher: AboutFetcher,
    /// Accounts left out of Home, search, mentions, replies and
    /// notifications (`[ai_replies] hide`).
    pub ai_replies: Arc<AiReplies>,
    pub session_path: PathBuf,
    pub timestamps: TimestampStyle,
    pub metrics: MetricsStyle,
    pub display_names: DisplayNameStyle,
    pub split_pct: u16,
    pub spinner_frame: usize,
    pub is_dark: bool,
    /// The host terminal's background brightness, captured once at startup
    /// via an OSC 11 query. Frozen for the lifetime of the process —
    /// re-running the query inside the TUI would fight crossterm's
    /// `EventStream` for stdin, so mid-session system light↔dark toggles
    /// are not auto-detected. Users whose system theme changes can work
    /// around this with `:theme x-light` / `:theme x-dark` (which flips
    /// `is_dark` and so toggles the other half of the Mordor AND gate), or
    /// restart the app to re-detect.
    pub terminal_is_dark: bool,
    pub theme_name: String,
    pub expanded_bodies: HashSet<String>,
    pub inline_threads: HashMap<String, InlineThread>,
    pub media: MediaRegistry,
    pub background: Background,
    pub(super) sound: Option<crate::tui::sound::Player>,
    pub(super) last_mordor_active: bool,
    pub youtube: YoutubeRegistry,
    pub songlink_reg: crate::tui::songlink::SongLinkRegistry,
    pub media_auto_expand: bool,
    /// When true, every tweet row in feeds reserves a gutter for a
    /// square author-avatar chip. Toggled via leader `a`. Persisted in
    /// session. Honored at render time only when the terminal is in
    /// kitty mode — halfblock/disabled terminals fall back to the
    /// no-gutter layout.
    pub feed_avatars: bool,
    /// When true, screenshots render `Display Name @handle`. When false
    /// (the default), screenshots show `@handle` only so the rasterized
    /// image is less doxy. Toggle with `n` inside the screenshot composer.
    /// Persisted in `session.json`.
    pub screenshot_show_display_names: bool,
    /// When true, screenshots include the metrics row under the body
    /// (replies / retweets / likes / views / quotes / bookmarks).
    /// Defaults to `false` — postcards read cleaner without the
    /// numerical noise. Toggle with `m` inside the screenshot composer.
    /// Persisted in `session.json`.
    pub screenshot_show_metrics: bool,
    pub feed_mode: FeedMode,
    pub self_handle: Option<String>,
    pub filter_mode: FilterMode,
    pub filter_cfg: Option<FilterConfig>,
    pub filter_cache: Option<FilterCache>,
    pub filter_classifier: Option<Classifier>,
    pub filter_verdicts: HashMap<String, FilterState>,
    pub filter_inflight: HashSet<String>,
    pub filter_hidden_count: usize,
    pub filter_counted_ids: HashSet<String>,
    /// Once-per-session latch for the "feed store has no rubric marker" log,
    /// so a buffer written by a pre-rubric-marker `unrager serve` produces one
    /// actionable warning instead of a line per store read.
    pub(super) rubric_marker_warned: bool,
    pub pending_classification: Vec<Tweet>,
    pub translations: HashMap<String, String>,
    pub translation_inflight: HashSet<String>,
    pub engage_inflight: HashSet<String>,
    pub liked_tweet_ids: HashSet<String>,
    pub brief_cache: HashMap<String, BriefView>,
    pub reply_sort: ReplySortOrder,
    /// Cycleable sort for the User source's post list; `Newest` (default)
    /// keeps X's order untouched, metric modes reorder the loaded list.
    pub post_sort: ReplySortOrder,
    pub app_config: AppConfig,
    pub help_scroll: u16,
    pub whisper: WhisperState,
    pub notif_seen: SeenStore,
    pub notif_unread_badge: usize,
    pub(super) notif_sync: crate::tui::notif_sync::NotificationSync,
    pub(super) client: Arc<GqlClient>,
    pub(super) tx: EventTx,
    pub(super) pending_open: Option<crate::tui::event::RequestId>,
    pub(super) pending_user_detail: Option<crate::tui::event::RequestId>,
    pub(super) pending_notif_scroll: Option<String>,
    pub(super) fetch_baseline: Option<usize>,
    pub update_available: Option<String>,
    pub changelog: Option<Vec<crate::update::ReleaseEntry>>,
    pub changelog_scroll: u16,
    pub changelog_loading: bool,
    pub compose: Option<crate::tui::app_screenshot::ComposeState>,
    pub tweet_compose_bar: Option<crate::tui::compose::TweetComposeBar>,
    pub tweet_compose_draft: Option<String>,
    /// Read handle on the shared materialized Home buffer (`feed.db`). When
    /// present and warm, standing Home feeds are served from it instantly
    /// instead of fetching X live on open.
    pub(super) feed_store: Option<FeedStore>,
    /// In-process ingest worker, spawned only when this TUI won the feed
    /// writer lock (i.e. no `unrager serve` is already keeping the buffer
    /// fresh). Holds the worker's shutdown sender and activity signal.
    pub(super) self_ingest: Option<SelfIngest>,
}

/// Handle to the TUI's own ingest worker. Keeping `shutdown` alive holds the
/// worker open; dropping it (on app exit) stops the worker. `activity` is
/// touched on every store read so the worker parks when the user goes idle.
pub(super) struct SelfIngest {
    #[allow(dead_code)]
    pub shutdown: tokio::sync::watch::Sender<bool>,
    pub activity: Arc<Activity>,
}

/// Win the feed writer lock and launch an in-process ingest worker, so a
/// standalone TUI (no `unrager serve` running) still gets an instant,
/// pre-classified Home buffer. Returns `None` — and the TUI reads the shared
/// store read-only or falls back to live fetches — when another process owns
/// the lock, when there's no classifier/config, or in demo mode.
fn spawn_self_ingest(
    feed_db_path: &Path,
    cache_dir: &Path,
    app_config: &AppConfig,
    filter_cfg: Option<&FilterConfig>,
    classifier: Option<&Classifier>,
    client: Arc<GqlClient>,
) -> Option<SelfIngest> {
    if crate::tui::demo::is_demo_mode() {
        return None;
    }
    let cfg = filter_cfg?;
    let classifier = classifier?;
    let store = match FeedStore::open_writer(feed_db_path) {
        Ok(Some(s)) => s,
        Ok(None) => {
            tracing::info!("feed writer lock held elsewhere; TUI reads the shared store read-only");
            return None;
        }
        Err(e) => {
            tracing::warn!("TUI feed writer open failed: {e}");
            return None;
        }
    };
    let worker_cache = match FilterCache::open(&cache_dir.join("filter.db"), cfg.rubric_hash()) {
        Ok(c) => Arc::new(tokio::sync::Mutex::new(c)),
        Err(e) => {
            tracing::warn!("TUI ingest filter cache open failed: {e}");
            return None;
        }
    };
    let activity = Arc::new(Activity::active());
    let (shutdown, rx) = tokio::sync::watch::channel(false);
    tokio::spawn(crate::store::ingest::run(
        client,
        classifier.handle(),
        worker_cache,
        store,
        app_config.feed.clone(),
        activity.clone(),
        rx,
    ));
    tracing::info!("TUI feed self-ingest worker started (no serve detected)");
    Some(SelfIngest { shutdown, activity })
}

pub const SPINNER_FRAMES: &[&str] = &["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];

pub(super) const FETCH_TARGET_TWEETS: usize = 25;

/// Consecutive paginated fetches that surface zero new tweets (X recycling
/// its recommendations behind a stale cursor) before the automatic paginate
/// burst pauses (`try_advance_fetch_target` stops issuing fetches). A page
/// whose tweets were all hidden by the filter still counts as progress and
/// resets the streak, so this only trips on genuine recycling — generous
/// enough to ride out a recycled blip while paginating toward a full batch,
/// bounded so it never hammers the API into a cooldown. The pause is not a
/// dead end: `exhausted` stays cursor-driven, so scrolling re-attempts.
pub(super) const EMPTY_APPEND_LIMIT: u32 = 5;

/// Home feeds stay behind a "collecting…" curtain until this many tweets
/// survive the filter, then reveal the whole batch at once — rather than
/// trickling survivors in one at a time as the classifier finishes, which
/// makes a heavily-filtered feed look broken. The curtain also lifts when
/// the load cycle finishes (feed exhausted or nothing left to classify) so
/// it never hangs below the target.
pub(super) const INITIAL_RENDER_TARGET: usize = 25;

/// How often a tick redraws while nothing animates: often enough for the
/// clock's seconds, relative timestamps, expiring status messages and
/// read-dimming, a quarter of the tick rate otherwise spent repainting an
/// unchanged screen.
const IDLE_REDRAW_INTERVAL: std::time::Duration = std::time::Duration::from_secs(1);

impl App {
    pub async fn new(tx: EventTx, is_dark: bool) -> Result<Self> {
        let client = Arc::new(common::build_gql_client().await?);

        let cache_dir = config::cache_dir()?;
        let config_dir = config::config_dir()?;
        let seen = SeenStore::open(&cache_dir.join("seen.db"))?;
        let notif_seen = SeenStore::open(&cache_dir.join("notif_seen.db"))?;
        let about = AboutStore::open(&crate::store::about::db_path(&cache_dir))?;
        let about_fetcher = AboutFetcher::new(client.clone());
        let session_path = config_dir.join("session.json");

        let app_config = AppConfig::load(&config_dir);
        let ai_replies = AiReplies::start(
            app_config.ai_replies.hide,
            &cache_dir,
            ai_replies::DEFAULT_URL,
        );

        let (filter_cfg, filter_cache, filter_classifier) =
            super::app_llm::init_filter_stack(&config_dir, &cache_dir);
        let filter_classifier = match filter_classifier {
            Some(mut c) => match c.init().await {
                Ok(()) => Some(c),
                Err(e) => {
                    tracing::warn!("ollama init failed: {e} — filter disabled");
                    None
                }
            },
            None => None,
        };

        let feed_db_path = cache_dir.join("feed.db");
        let feed_store = FeedStore::open_reader(&feed_db_path).ok();
        let self_ingest = spawn_self_ingest(
            &feed_db_path,
            &cache_dir,
            &app_config,
            filter_cfg.as_ref(),
            filter_classifier.as_ref(),
            client.clone(),
        );

        let loaded = session::load(&session_path);
        let initial_kind = loaded
            .as_ref()
            .map(|s| s.source_kind.clone())
            .unwrap_or(SourceKind::Home { following: false });
        let loaded_metrics = loaded
            .as_ref()
            .and_then(|s| s.metrics)
            .unwrap_or(MetricsStyle::Visible);
        let loaded_display_names = loaded
            .as_ref()
            .and_then(|s| s.display_names)
            .unwrap_or(DisplayNameStyle::Visible);
        let loaded_timestamps = loaded
            .as_ref()
            .and_then(|s| s.timestamps)
            .unwrap_or(TimestampStyle::Relative);
        let loaded_feed_mode = loaded
            .as_ref()
            .and_then(|s| s.feed_mode)
            .unwrap_or(FeedMode::All);
        let loaded_feed_avatars = loaded.as_ref().and_then(|s| s.feed_avatars).unwrap_or(true);
        let loaded_screenshot_show_display_names = loaded
            .as_ref()
            .and_then(|s| s.screenshot_show_display_names)
            .unwrap_or(false);
        let loaded_screenshot_show_metrics = loaded
            .as_ref()
            .and_then(|s| s.screenshot_show_metrics)
            .unwrap_or(false);
        let loaded_reply_sort = loaded
            .as_ref()
            .and_then(|s| s.reply_sort)
            .unwrap_or_default();
        let loaded_post_sort = loaded
            .as_ref()
            .and_then(|s| s.post_sort)
            .unwrap_or_default();

        let theme_name = loaded
            .as_ref()
            .and_then(|s| s.theme.clone())
            .unwrap_or_else(|| app_config.theme.name.clone());
        let theme = crate::tui::theme::Theme::by_name(&theme_name, is_dark)
            .unwrap_or_else(|| crate::tui::theme::Theme::for_mode(is_dark));
        let theme_is_dark = theme.is_dark;
        crate::tui::theme::set_active(theme);

        let source = Source::new(initial_kind.clone());

        let mut whisper_state = WhisperState::new();
        if let Some(ref s) = loaded {
            if let Some(ref cursor) = s.whisper_cursor {
                if let Ok(ts) = cursor.parse::<i64>() {
                    whisper_state.watermark_ts = ts;
                }
            }
        }

        whisper::start_poll_loop(tx.clone());
        super::app_fetch::spawn_update_check(tx.clone());
        let downloads = cache_dir.join("media");
        tokio::task::spawn_blocking(move || {
            super::external::prune_downloads(&downloads, super::external::DOWNLOADS_CAP_BYTES)
        });

        let warm_client = client.clone();
        tokio::spawn(async move { warm_client.warm_transaction_key().await });

        let media = MediaRegistry::new();
        let background = Background::new();
        let sound = super::sound::Player::init(&cache_dir, &config_dir, &app_config.sound);
        if media.is_kitty() {
            // Kitty caches images across program invocations by id, so a
            // wallpaper placement from a prior dark-terminal run would
            // otherwise remain visible in a subsequent light-terminal session
            // until another program displaces it. Delete up-front; we prime
            // lazily in `update_background` once Mordor is actually active.
            background.clear_stale();
        }

        let app = Self {
            running: true,
            mode: InputMode::Normal,
            command_buffer: String::new(),
            source,
            focus_stack: Vec::new(),
            active: ActivePane::Source,
            history: vec![initial_kind],
            history_cursor: 0,
            status: DEFAULT_STATUS.into(),
            status_until: None,
            error: None,
            last_tick: Instant::now(),
            terminal_focused: true,
            last_render_at: None,
            dirty: true,
            seen,
            about,
            about_inflight: HashSet::new(),
            about_pending: std::collections::VecDeque::new(),
            about_fetcher,
            ai_replies,
            session_path,
            timestamps: loaded_timestamps,
            metrics: loaded_metrics,
            display_names: loaded_display_names,
            split_pct: 50,
            spinner_frame: 0,
            is_dark: theme_is_dark,
            terminal_is_dark: is_dark,
            theme_name,
            expanded_bodies: HashSet::new(),
            inline_threads: HashMap::new(),
            media,
            background,
            sound,
            last_mordor_active: false,
            youtube: YoutubeRegistry::new(),
            songlink_reg: crate::tui::songlink::SongLinkRegistry::new(),
            media_auto_expand: false,
            feed_avatars: loaded_feed_avatars,
            screenshot_show_display_names: loaded_screenshot_show_display_names,
            screenshot_show_metrics: loaded_screenshot_show_metrics,
            feed_mode: loaded_feed_mode,
            reply_sort: loaded_reply_sort,
            post_sort: loaded_post_sort,
            self_handle: None,
            filter_mode: FilterMode::On,
            filter_cfg,
            filter_cache,
            filter_classifier,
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
            app_config,
            help_scroll: 0,
            whisper: whisper_state,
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
            feed_store,
            self_ingest,
        };
        app.apply_effective_theme();
        Ok(app)
    }

    pub fn set_status(&mut self, msg: impl Into<String>) {
        self.status = msg.into();
        self.status_until = Some(Instant::now() + Duration::from_secs(3));
    }

    pub fn rate_limit_remaining(&self) -> Option<std::time::Duration> {
        self.client.rate_limit_remaining()
    }

    pub fn read_rate_limit_remaining(&self) -> Option<std::time::Duration> {
        self.client.read_rate_limit_remaining()
    }

    pub fn write_rate_limit_remaining(&self) -> Option<std::time::Duration> {
        self.client.write_rate_limit_remaining()
    }

    pub(super) fn block_if_read_limited(&mut self) -> bool {
        if let Some(remaining) = self.read_rate_limit_remaining() {
            self.set_status(format!(
                "X cooldown on reads · wait {}",
                ui::format_countdown(remaining)
            ));
            true
        } else {
            false
        }
    }

    pub(super) fn block_if_write_limited(&mut self) -> bool {
        if let Some(remaining) = self.write_rate_limit_remaining() {
            self.set_status(format!(
                "X cooldown on writes · wait {}",
                ui::format_countdown(remaining)
            ));
            true
        } else {
            false
        }
    }

    pub fn clear_status(&mut self) {
        self.status = DEFAULT_STATUS.into();
        self.status_until = None;
    }

    fn tick_status(&mut self) {
        if let Some(until) = self.status_until
            && Instant::now() >= until
        {
            self.clear_status();
        }
    }

    pub fn filter_pending_count(&self) -> usize {
        self.filter_inflight.len()
    }

    /// Queues every external resource a tweet needs: image thumbnails (kitty
    /// or halfblock) and YouTube oEmbed metadata. Both registries are
    /// idempotent on repeat calls.
    pub fn ensure_tweet_resources(&mut self, tweet: &Tweet) {
        self.media.ensure_tweet_media(tweet, &self.tx);
        self.youtube.ensure_tweet(tweet, &self.tx);
        self.songlink_reg.ensure_tweet(tweet, &self.tx);
        if self.feed_avatars && self.media.is_kitty() {
            self.queue_avatar(&tweet.author);
        }
    }

    pub(super) fn handle_songlink_loaded(
        &mut self,
        source_url: String,
        result: std::result::Result<crate::tui::songlink::SongLinkMeta, String>,
    ) {
        let thumbnail = match &result {
            Ok(meta) if !meta.thumbnail_url.is_empty() => Some(meta.thumbnail_url.clone()),
            _ => None,
        };
        self.songlink_reg.apply_result(&source_url, result);
        if let Some(thumb) = thumbnail {
            self.media.ensure_card_thumbnail_url(&thumb, &self.tx);
        }
    }

    pub fn is_own_profile(&self) -> bool {
        match (&self.self_handle, &self.source.kind) {
            (Some(self_handle), Some(SourceKind::User { handle })) => {
                self_handle.eq_ignore_ascii_case(handle)
            }
            _ => false,
        }
    }

    pub fn save_session(&self) {
        let Some(kind) = self.source.kind.clone() else {
            return;
        };
        let state = SessionState {
            source_kind: kind,
            selected: self.source.selected(),
            metrics: Some(self.metrics),
            display_names: Some(self.display_names),
            timestamps: Some(self.timestamps),
            feed_mode: Some(self.feed_mode),
            feed_avatars: Some(self.feed_avatars),
            reply_sort: Some(self.reply_sort),
            post_sort: Some(self.post_sort),
            whisper_cursor: if self.whisper.watermark_ts > 0 {
                Some(self.whisper.watermark_ts.to_string())
            } else {
                None
            },
            theme: Some(self.theme_name.clone()),
            screenshot_show_display_names: Some(self.screenshot_show_display_names),
            screenshot_show_metrics: Some(self.screenshot_show_metrics),
        };
        if let Err(e) = session::save(&self.session_path, &state) {
            tracing::warn!("failed to save session: {e}");
        }
    }

    /// Install `name` as the active theme, updating `is_dark` to match
    /// the resolved variant. Returns `Err` with a human-readable message
    /// when the name is unknown. Persists via `save_session` on the caller.
    pub fn set_theme(&mut self, name: &str) -> std::result::Result<String, String> {
        let theme = crate::tui::theme::Theme::by_name(name, self.is_dark)
            .ok_or_else(|| format!("unknown theme: {name}"))?;
        let resolved_name = theme.name.to_string();
        self.is_dark = theme.is_dark;
        self.theme_name = name.trim().to_ascii_lowercase();
        self.apply_effective_theme();
        Ok(resolved_name)
    }

    /// Reconciles the active theme with the current source. Mordor-tinted
    /// accents overlay the For You feed only when *both* the chosen theme
    /// and the host terminal are dark — a light terminal would bleed cream
    /// through transparent cells, and a light theme would clash with the
    /// fiery palette. Using both signals means a runtime `:theme` switch
    /// propagates the tint live via `is_dark`, while startup detection still
    /// guards against session/terminal mismatches (e.g. x-dark theme saved
    /// from a prior dark-terminal run, now opened in a light terminal).
    pub fn apply_effective_theme(&self) {
        let base = crate::tui::theme::Theme::by_name(&self.theme_name, self.is_dark)
            .unwrap_or_else(|| crate::tui::theme::Theme::for_mode(self.is_dark));
        let effective = if self.mordor_active() {
            crate::tui::theme::Theme::mordor_from(&base)
        } else {
            base
        };
        crate::tui::theme::set_active(effective);
    }

    /// Whether the Mordor wallpaper + fiery accent tint should currently be
    /// visible. Centralised so the theme layer (`apply_effective_theme`)
    /// and the kitty background layer (`ui::update_background`) can't
    /// disagree. Both halves of the gate must be true: the chosen theme
    /// (`is_dark`) and the terminal background (`terminal_is_dark`). The
    /// theme half updates live on `:theme`; the terminal half is frozen at
    /// startup — see the `terminal_is_dark` field for the rationale and
    /// the user-facing workaround.
    pub fn mordor_active(&self) -> bool {
        self.is_dark
            && self.terminal_is_dark
            && matches!(
                self.source.kind,
                Some(SourceKind::Home { following: false })
            )
    }

    /// Starts the opt-in ambient loop on the false→true edge of Mordor mode
    /// and stops it on the inverse edge. Cheap — safe to call on every
    /// event tick.
    fn sync_mordor_sound(&mut self) {
        let now = self.mordor_active();
        if now != self.last_mordor_active
            && let Some(player) = &self.sound
        {
            if now {
                player.start_loop();
            } else {
                player.stop_loop();
            }
        }
        self.last_mordor_active = now;
    }

    pub fn is_split(&self) -> bool {
        !self.focus_stack.is_empty()
    }

    pub fn top_detail(&self) -> Option<&TweetDetail> {
        self.focus_stack.last().and_then(|entry| match entry {
            FocusEntry::Tweet(d) => Some(d),
            FocusEntry::Likers(_)
            | FocusEntry::Notifications(_)
            | FocusEntry::Ask(_)
            | FocusEntry::Brief(_) => None,
        })
    }

    pub fn top_is_notifications(&self) -> bool {
        matches!(self.focus_stack.last(), Some(FocusEntry::Notifications(_)))
    }

    pub fn is_any_loading(&self) -> bool {
        self.source.loading
            || self.pending_open.is_some()
            || self.pending_user_detail.is_some()
            || self.focus_stack.last().is_some_and(|e| match e {
                FocusEntry::Tweet(d) => d.loading,
                FocusEntry::Likers(l) => l.loading,
                FocusEntry::Notifications(n) => n.loading,
                FocusEntry::Ask(a) => a.streaming,
                FocusEntry::Brief(b) => b.loading_tweets || b.streaming,
            })
    }

    pub fn handle_event(&mut self, event: Event, terminal: &mut DefaultTerminal) -> Result<()> {
        if !matches!(event, Event::Render | Event::Tick) {
            self.dirty = true;
        }
        let event = self.without_listed_accounts(event);
        match event {
            Event::Render => {
                const BLURRED_MIN_INTERVAL: std::time::Duration = std::time::Duration::from_secs(1);
                if !self.dirty {
                    return Ok(());
                }
                let defer = !self.terminal_focused
                    && self
                        .last_render_at
                        .is_some_and(|t| t.elapsed() < BLURRED_MIN_INTERVAL);
                if defer {
                    return Ok(());
                }
                let (tw, th) = terminal.size().map(|r| (r.width, r.height))?;
                {
                    let _su = media::SyncUpdate::begin();
                    ui::emit_media_placements(self, tw);
                    terminal.draw(|frame| ui::draw(frame, self))?;
                }
                ui::update_background(self, tw, th);
                self.last_render_at = Some(Instant::now());
                self.dirty = false;
            }
            Event::Tick => {
                self.last_tick = Instant::now();
                let animating = self.is_any_loading();
                if animating {
                    self.spinner_frame = self.spinner_frame.wrapping_add(1);
                }
                self.tick_status();
                self.mark_current_seen();
                self.drain_about_pending();
                if animating
                    || self
                        .last_render_at
                        .is_none_or(|t| t.elapsed() >= IDLE_REDRAW_INTERVAL)
                {
                    self.dirty = true;
                }
            }
            Event::Key(key) => self.handle_key(key),
            Event::Resize(_, _) => {
                let (tw, th) = terminal.size().map(|r| (r.width, r.height))?;
                self.media.refresh_cell_size();
                {
                    let _su = media::SyncUpdate::begin();
                    ui::emit_media_placements(self, tw);
                    terminal.draw(|frame| ui::draw(frame, self))?;
                }
                ui::update_background(self, tw, th);
            }
            Event::TimelineLoaded {
                kind,
                result,
                append,
                silent,
            } => self.handle_timeline_loaded(kind, result, append, silent),
            Event::ThreadLoaded { focal_id, result } => {
                self.handle_thread_loaded(focal_id, result);
            }
            Event::OpenTweetResolved { request_id, result } => {
                self.handle_open_tweet_resolved(request_id, result);
            }
            Event::InlineThreadLoaded { focal_id, result } => {
                self.handle_inline_thread_loaded(focal_id, result);
            }
            Event::MediaLoadedKitty { url, id, w, h } => {
                self.media.mark_ready_kitty(&url, id, w, h);
            }
            Event::MediaLoadedPixels { url, pixels, w, h } => {
                self.media.mark_ready_pixels(&url, pixels, w, h);
            }
            Event::MediaFailed { url, err } => {
                self.media.mark_failed(&url, err);
            }
            Event::YoutubeMetaLoaded { video_id, result } => {
                self.youtube.apply_result(&video_id, result);
            }
            Event::MediaOpenResult { result } => {
                self.handle_media_open_result(result);
            }
            Event::TweetClassified { rest_id, verdict } => {
                self.handle_tweet_classified(rest_id, verdict);
            }
            Event::TweetTranslated {
                rest_id,
                translated,
            } => {
                self.handle_tweet_translated(rest_id, translated);
            }
            Event::TweetTranslateFailed { rest_id, err } => {
                self.handle_tweet_translate_failed(rest_id, err);
            }
            Event::SelfHandleResolved { handle } => {
                self.self_handle = Some(handle.clone());
                self.switch_source(SourceKind::User { handle });
            }
            Event::SelfHandleBackgroundResolved { handle } => {
                tracing::info!(%handle, "self handle resolved in background");
                self.self_handle = Some(handle);
            }
            Event::NotificationPageLoaded { result, append } => {
                self.handle_notification_page_loaded(result, append);
            }
            Event::UserTimelineLoaded { request_id, result } => {
                self.handle_user_timeline_loaded(request_id, result);
            }
            Event::LikersPageLoaded {
                tweet_id,
                result,
                append,
            } => {
                self.handle_likers_page_loaded(tweet_id, result, append);
            }
            Event::WhisperPollTick => self.handle_whisper_poll_tick(),
            Event::NotificationsLoaded { page } => {
                self.handle_notifications_loaded(page);
            }
            Event::NotificationsFailed { err } => {
                self.whisper.poll_inflight = false;
                tracing::warn!("notification poll failed: {err}");
            }
            Event::WhisperTextReady { text } => {
                self.whisper.llm_inflight = false;
                self.whisper.push_entry(WhisperEntry {
                    text,
                    created: Instant::now(),
                    priority: 1,
                });
            }
            Event::AskToken { tweet_id, token } => {
                self.handle_ask_token(tweet_id, token);
            }
            Event::AskStreamFinished { tweet_id, error } => {
                self.handle_ask_stream_finished(tweet_id, error);
            }
            Event::AskThreadLoaded {
                tweet_id,
                replies,
                ancestors,
                siblings,
            } => {
                self.handle_ask_thread_loaded(tweet_id, replies, ancestors, siblings);
            }
            Event::BriefSampleReady {
                handle,
                count,
                span_label,
                error,
                sample,
            } => {
                self.handle_brief_sample_ready(handle, count, span_label, error, sample);
            }
            Event::BriefToken { handle, token } => {
                self.handle_brief_token(handle, token);
            }
            Event::BriefStreamFinished { handle, error } => {
                self.handle_brief_stream_finished(handle, error);
            }
            Event::BriefFetchProgress {
                handle,
                pages,
                authored,
            } => {
                self.handle_brief_fetch_progress(handle, pages, authored);
            }
            Event::WhisperSurgeReady { summary, sentiment } => {
                self.whisper.llm_inflight = false;
                self.whisper.surge_sentiment = Some(sentiment);
                self.whisper.text = summary;
            }
            Event::EngageResult {
                rest_id,
                action,
                error,
            } => {
                self.handle_engage_result(rest_id, action, error);
            }
            Event::ThreadRefreshed { focal_id, result } => {
                self.handle_thread_refreshed(focal_id, result);
            }
            Event::UpdateAvailable { version } => {
                self.update_available = Some(version);
            }
            Event::ChangelogLoaded { releases } => {
                self.changelog = Some(releases);
                self.changelog_loading = false;
            }
            Event::ScreenshotSaved { result } => self.handle_screenshot_saved(result),
            Event::ScreenshotCopied { result } => self.handle_screenshot_copied(result),
            Event::ScreenshotThreadResolved {
                result,
                shot,
                destination,
            } => self.handle_screenshot_thread_resolved(result, shot, destination),
            Event::OpenResolvedUrl { url } => self.open_url(&url),
            Event::SongLinkMetaLoaded { source_url, result } => {
                self.handle_songlink_loaded(source_url, result);
            }
            Event::AboutProfileResolved { rest_id, result } => {
                self.handle_about_profile_resolved(rest_id, result);
            }
            Event::Quit => self.running = false,
            Event::FocusGained => {
                self.terminal_focused = true;
                if matches!(
                    self.focus_stack.last(),
                    Some(FocusEntry::Ask(_) | FocusEntry::Brief(_))
                ) && let Some(llm) = self.filter_cfg.as_ref().map(|c| c.llm.clone())
                {
                    ask::preload(llm);
                }
            }
            Event::FocusLost => {
                self.terminal_focused = false;
                if matches!(
                    self.focus_stack.last(),
                    Some(FocusEntry::Ask(_) | FocusEntry::Brief(_))
                ) && let Some(llm) = self.filter_cfg.as_ref().map(|c| c.llm.clone())
                {
                    ask::unload(llm);
                }
            }
        }
        self.sync_mordor_sound();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::super::app_fetch::{build_reply_tree, filter_incoming_page};
    use super::super::test_util::{dummy_app, make_page, make_tweet};
    use super::*;
    use crate::tui::filter::{FilterCache, FilterDecision};
    use chrono::Utc;
    use tempfile::NamedTempFile;

    fn off_filter(counted: &mut HashSet<String>) -> crate::tui::app_fetch::FilterContext<'_> {
        crate::tui::app_fetch::FilterContext {
            mode: FilterMode::Off,
            has_classifier: false,
            cache: None,
            counted_ids: counted,
        }
    }

    fn on_filter<'a>(
        cache: Option<&'a FilterCache>,
        has_classifier: bool,
        counted: &'a mut HashSet<String>,
    ) -> crate::tui::app_fetch::FilterContext<'a> {
        crate::tui::app_fetch::FilterContext {
            mode: FilterMode::On,
            has_classifier,
            cache,
            counted_ids: counted,
        }
    }

    fn tweet_at(id: &str, secs_ago: i64) -> Tweet {
        let mut t = make_tweet(id, id);
        t.created_at = Utc::now() - chrono::Duration::seconds(secs_ago);
        t
    }

    fn dupe_page(count: usize, cursor: &str) -> crate::parse::timeline::TimelinePage {
        let mut page = make_page(
            (0..count)
                .map(|i| make_tweet(&format!("a{i}"), "dupe"))
                .collect(),
        );
        page.next_cursor = Some(cursor.to_string());
        page
    }

    /// Paginated (older) tweets must append BELOW the cursor on both feeds so
    /// the list grows downward like a normal infinite scroll.
    #[tokio::test]
    async fn paginated_tweets_land_below_cursor() {
        for following in [true, false] {
            let kind = SourceKind::Home { following };
            let (mut app, _rx, _tmp) = dummy_app();
            app.source = Source::new(kind.clone());
            app.filter_mode = FilterMode::Off;
            let page1 = make_page(
                (0..10)
                    .map(|i| tweet_at(&format!("a{i}"), i * 10))
                    .collect(),
            );
            app.handle_timeline_loaded(kind.clone(), Ok(page1), false, false);
            app.source.set_selected(9);
            let older = make_page(
                (0..5)
                    .map(|i| tweet_at(&format!("b{i}"), 200 + i * 10))
                    .collect(),
            );
            app.handle_timeline_loaded(kind.clone(), Ok(older), true, false);
            let sel = app.source.selected();
            let new_positions: Vec<usize> = app
                .source
                .tweets
                .iter()
                .enumerate()
                .filter(|(_, t)| t.rest_id.starts_with('b'))
                .map(|(i, _)| i)
                .collect();
            assert!(
                new_positions.iter().all(|&p| p > sel),
                "following={following}: new tweets {new_positions:?} not all below cursor {sel}"
            );
        }
    }

    /// On the Following feed a classified tweet OLDER than everything loaded
    /// sorts to the tail — below a scrolled-down cursor.
    #[tokio::test]
    async fn drain_following_older_lands_below_cursor() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: true });
        app.filter_mode = FilterMode::On;
        app.source.tweets = (0..10)
            .map(|i| tweet_at(&format!("a{i}"), i * 10))
            .collect();
        app.source.set_selected(9);
        let new_old = tweet_at("b0", 500);
        app.filter_verdicts.insert(
            "b0".into(),
            crate::tui::filter::FilterState::Classified(FilterDecision::Keep),
        );
        app.pending_classification.push(new_old);
        app.drain_pending_classification();
        let pos = app
            .source
            .tweets
            .iter()
            .position(|t| t.rest_id == "b0")
            .unwrap();
        assert!(
            pos > app.source.selected(),
            "older tweet should land below cursor"
        );
    }

    /// The deliberate chronological insert keeps the cursor pinned to its
    /// focal tweet when a genuinely newer tweet (a top-of-feed refresh, never
    /// a paginated older page) sorts in above it.
    #[tokio::test]
    async fn drain_following_newer_inserts_chronologically() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: true });
        app.filter_mode = FilterMode::On;
        app.source.tweets = (0..10)
            .map(|i| tweet_at(&format!("a{i}"), 100 + i * 10))
            .collect();
        app.source.set_selected(5);
        let newer = tweet_at("b0", 0);
        app.filter_verdicts.insert(
            "b0".into(),
            crate::tui::filter::FilterState::Classified(FilterDecision::Keep),
        );
        app.pending_classification.push(newer);
        app.drain_pending_classification();
        let pos = app
            .source
            .tweets
            .iter()
            .position(|t| t.rest_id == "b0")
            .unwrap();
        assert_eq!(pos, 0, "newer tweet sorts to the top");
        assert_eq!(
            app.source.tweets[app.source.selected()].rest_id,
            "a5",
            "cursor stays pinned to its focal tweet"
        );
    }

    /// Pages of tweets the feed already holds (X recycling its recommendations
    /// behind a stale cursor) count up `empty_appends` so the auto-paginate
    /// burst pauses (see `try_advance_fetch_target`), but they must NOT mark a
    /// cursor-present feed exhausted — that would dead-end For You with a false
    /// `[end of timeline]`. The feed stays re-fetchable so scrolling retries.
    #[tokio::test]
    async fn repeated_all_dupe_pages_pause_without_dead_ending() {
        let (mut app, _rx, _tmp) = dummy_app();
        let kind = SourceKind::Home { following: false };
        app.source = Source::new(kind.clone());
        app.filter_mode = FilterMode::Off;
        let mut seed = make_page(
            (0..10)
                .map(|i| tweet_at(&format!("a{i}"), i * 10))
                .collect(),
        );
        seed.next_cursor = Some("c".into());
        app.handle_timeline_loaded(kind.clone(), Ok(seed), false, false);
        assert!(!app.source.exhausted);

        for n in 1..=EMPTY_APPEND_LIMIT + 1 {
            app.handle_timeline_loaded(kind.clone(), Ok(dupe_page(10, "c")), true, false);
            assert_eq!(app.source.empty_appends, n);
            assert!(
                !app.source.exhausted,
                "cursor-present recycling must never dead-end the feed (n={n})"
            );
        }
        assert_eq!(
            app.source.tweets.len(),
            10,
            "no duplicate tweets accumulated"
        );
    }

    /// A null cursor is a genuine end (Following/Search reaching the bottom) and
    /// still marks the feed exhausted so `[end of timeline]` shows there.
    #[tokio::test]
    async fn null_cursor_still_exhausts() {
        let (mut app, _rx, _tmp) = dummy_app();
        let kind = SourceKind::Home { following: true };
        app.source = Source::new(kind.clone());
        app.filter_mode = FilterMode::Off;
        app.source.tweets = (0..5).map(|i| tweet_at(&format!("a{i}"), i * 10)).collect();
        app.source.cursor = Some("c".into());
        let mut end = make_page(vec![tweet_at("b0", 999)]);
        end.next_cursor = None;
        app.handle_timeline_loaded(kind, Ok(end), true, false);
        assert!(
            app.source.exhausted,
            "null cursor is a real end of timeline"
        );
    }

    /// A page that adds even one new tweet resets the empty-append streak so a
    /// brief overlap never accumulates toward false exhaustion.
    #[tokio::test]
    async fn progress_resets_empty_append_streak() {
        let (mut app, _rx, _tmp) = dummy_app();
        let kind = SourceKind::Home { following: false };
        app.source = Source::new(kind.clone());
        app.filter_mode = FilterMode::Off;
        let mut seed = make_page(
            (0..10)
                .map(|i| tweet_at(&format!("a{i}"), i * 10))
                .collect(),
        );
        seed.next_cursor = Some("c".into());
        app.handle_timeline_loaded(kind.clone(), Ok(seed), false, false);

        app.handle_timeline_loaded(kind.clone(), Ok(dupe_page(10, "c")), true, false);
        assert_eq!(app.source.empty_appends, 1);

        let fresh = {
            let mut p = make_page(vec![tweet_at("z0", 999)]);
            p.next_cursor = Some("c".into());
            p
        };
        app.handle_timeline_loaded(kind.clone(), Ok(fresh), true, false);
        assert_eq!(app.source.empty_appends, 0, "progress clears the streak");
        assert!(!app.source.exhausted);
    }

    /// With an aggressive filter, paginated pages can come back with every
    /// new tweet hidden (added=0, held=0) yet still be genuine forward
    /// progress — they must NOT count toward exhaustion, or the feed stops
    /// after a handful of survivors instead of paginating toward a full page.
    #[tokio::test]
    async fn heavily_filtered_new_pages_are_not_exhaustion() {
        let (mut app, _rx, _tmp) = dummy_app();
        let cache_tmp = NamedTempFile::new().unwrap();
        let mut cache = FilterCache::open(cache_tmp.path(), "h".into()).unwrap();
        let pages = EMPTY_APPEND_LIMIT as usize + 2;
        for i in 0..pages {
            for j in 0..3 {
                cache.put(&format!("h{i}_{j}"), FilterDecision::Hide);
            }
        }
        app.filter_cache = Some(cache);
        let cfg = crate::tui::filter::FilterConfig {
            drop_topics: vec![],
            extra_guidance: String::new(),
            strictness: Default::default(),
            llm: crate::tui::filter::LlmConfig {
                backend: crate::tui::filter::LlmBackend::Ollama,
                model: "test".into(),
                host: "http://127.0.0.1:1".into(),
                timeout_seconds: 1,
                keep_alive: "10s".into(),
                api_key: None,
                filter_model: None,
                quick_model: None,
            },
        };
        app.filter_classifier = Some(crate::tui::filter::Classifier::new(&cfg));
        app.filter_mode = crate::tui::filter::FilterMode::On;
        let kind = SourceKind::Home { following: false };
        app.source = Source::new(kind.clone());
        app.source.tweets = vec![make_tweet("seed", "keep")];
        app.source.cursor = Some("c".into());

        for i in 0..pages {
            let mut p = make_page(
                (0..3)
                    .map(|j| make_tweet(&format!("h{i}_{j}"), "x"))
                    .collect(),
            );
            p.next_cursor = Some("c".into());
            app.handle_timeline_loaded(kind.clone(), Ok(p), true, false);
            assert_eq!(
                app.source.empty_appends, 0,
                "page {i}: new-but-hidden is progress"
            );
            assert!(
                !app.source.exhausted,
                "page {i}: heavy filtering is not exhaustion"
            );
        }
    }

    /// A first page the filter mostly hides leaves the feed short of its
    /// target once every verdict is in; the next page must be fetched rather
    /// than the feed waiting forever behind "collecting…".
    #[tokio::test]
    async fn a_mostly_hidden_first_page_fetches_the_next_one() {
        let (mut app, _rx, _tmp) = dummy_app();
        let cache_tmp = NamedTempFile::new().unwrap();
        app.filter_cache = Some(FilterCache::open(cache_tmp.path(), "h".into()).unwrap());
        let cfg = crate::tui::filter::FilterConfig {
            drop_topics: vec![],
            extra_guidance: String::new(),
            strictness: Default::default(),
            llm: crate::tui::filter::LlmConfig {
                backend: crate::tui::filter::LlmBackend::Ollama,
                model: "test".into(),
                host: "http://127.0.0.1:1".into(),
                timeout_seconds: 1,
                keep_alive: "10s".into(),
                api_key: None,
                filter_model: None,
                quick_model: None,
            },
        };
        app.filter_classifier = Some(crate::tui::filter::Classifier::new(&cfg));
        app.filter_mode = crate::tui::filter::FilterMode::On;
        let kind = SourceKind::Home { following: false };
        app.source = Source::new(kind.clone());
        app.fetch_source(false, false);
        let mut page = make_page((0..30).map(|i| make_tweet(&format!("t{i}"), "x")).collect());
        page.next_cursor = Some("c".into());
        app.handle_timeline_loaded(kind.clone(), Ok(page), false, false);
        for i in 0..30 {
            let verdict = if i < 20 {
                FilterDecision::Hide
            } else {
                FilterDecision::Keep
            };
            app.handle_tweet_classified(format!("t{i}"), Some(verdict.into()));
        }
        assert!(app.pending_classification.is_empty());
        assert_eq!(app.source.tweets.len(), 10);
        assert!(
            app.source.fetch_in_flight,
            "the next page was never requested"
        );
    }

    #[tokio::test]
    async fn a_late_page_from_the_previous_feed_leaves_the_current_fetch_alone() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: true });
        app.fetch_source(false, false);
        assert!(app.source.loading && app.source.fetch_in_flight);

        let late = make_page(vec![make_tweet("old", "from the feed left behind")]);
        app.handle_timeline_loaded(
            SourceKind::Home { following: false },
            Ok(late),
            false,
            false,
        );

        assert!(app.source.loading && app.source.fetch_in_flight);
        assert!(app.source.tweets.is_empty());
    }

    /// Home feeds stay hidden behind the "collecting…" curtain while the feed
    /// is below the render target and still actively loading, then reveal once
    /// the target is reached.
    #[test]
    fn render_floor_hidden_until_target_while_loading() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: false });
        app.source.tweets = (0..10).map(|i| make_tweet(&format!("a{i}"), "x")).collect();
        app.source.loading = true;
        app.pending_classification = vec![make_tweet("p", "x")];
        app.refresh_render_floor();
        assert!(
            !app.source.render_floor_met,
            "below target while loading stays hidden"
        );

        app.source.tweets = (0..INITIAL_RENDER_TARGET)
            .map(|i| make_tweet(&format!("a{i}"), "x"))
            .collect();
        app.refresh_render_floor();
        assert!(app.source.render_floor_met, "reaching the target reveals");
    }

    /// If the feed exhausts before the target, reveal whatever was collected
    /// so it never hangs on "collecting…".
    #[test]
    fn render_floor_reveals_on_exhaustion_below_target() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: false });
        app.source.tweets = (0..8).map(|i| make_tweet(&format!("a{i}"), "x")).collect();
        app.source.loading = true;
        app.pending_classification = vec![make_tweet("p", "x")];
        app.refresh_render_floor();
        assert!(!app.source.render_floor_met);
        app.source.exhausted = true;
        app.refresh_render_floor();
        assert!(
            app.source.render_floor_met,
            "exhausted reveals whatever was collected"
        );
    }

    /// Once revealed, a feed that later drops below the target (HIDE removals,
    /// a reload-in-progress) must not snap back behind the curtain.
    #[test]
    fn render_floor_is_sticky_once_met() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: false });
        app.source.render_floor_met = true;
        app.source.tweets = vec![make_tweet("a", "x")];
        app.source.loading = true;
        app.pending_classification = vec![make_tweet("p", "x")];
        app.refresh_render_floor();
        assert!(app.source.render_floor_met);
    }

    /// The likers pane paginates a stable cursor; a page that adds no new
    /// users means the end was reached, so it must stop re-fetching.
    #[tokio::test]
    async fn likers_append_all_dupes_marks_exhausted() {
        use crate::model::User;
        use crate::tui::focus::{FocusEntry, LikersPage, LikersView};
        let (mut app, _rx, _tmp) = dummy_app();
        let mk_user = |id: &str| User {
            rest_id: id.to_string(),
            handle: id.to_string(),
            name: id.to_string(),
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
        };
        let mut view = LikersView::new("tweet1".into(), "likers".into());
        view.users = vec![mk_user("u0"), mk_user("u1")];
        view.cursor = Some("c".into());
        view.exhausted = false;
        app.focus_stack.push(FocusEntry::Likers(view));

        let page = LikersPage {
            users: vec![mk_user("u0"), mk_user("u1")],
            next_cursor: Some("c2".into()),
        };
        app.handle_likers_page_loaded("tweet1".into(), Ok(page), true);

        match app.focus_stack.last() {
            Some(FocusEntry::Likers(v)) => {
                assert_eq!(v.users.len(), 2, "duplicate likers not appended");
                assert!(v.exhausted, "all-duplicate liker page marks exhausted");
            }
            _ => panic!("expected likers view on the focus stack"),
        }
    }

    /// For You no longer prunes tweets you've already seen — they stay in the
    /// feed (dimmed by the read-styling) so it fills out smoothly instead of
    /// running dry once you've worked through X's fresh pool.
    #[tokio::test]
    async fn for_you_keeps_already_seen_tweets() {
        let (mut app, _rx, _tmp) = dummy_app();
        let kind = SourceKind::Home { following: false };
        app.source = Source::new(kind.clone());
        app.filter_mode = FilterMode::Off;
        app.seen.mark_seen("1");
        app.seen.mark_seen("2");
        let page = make_page(vec![
            make_tweet("1", "seen"),
            make_tweet("2", "seen"),
            make_tweet("3", "new"),
        ]);
        app.handle_timeline_loaded(kind, Ok(page), false, false);
        assert_eq!(
            app.source.tweets.len(),
            3,
            "already-seen tweets are no longer pruned from For You"
        );
    }

    #[test]
    fn filter_originals_removes_replies_quotes_rts() {
        let mut reply = make_tweet("1", "replying");
        reply.in_reply_to_tweet_id = Some("0".into());
        let mut quote = make_tweet("2", "quoting");
        quote.quoted_tweet = Some(Box::new(make_tweet("99", "original")));
        let rt = make_tweet("3", "RT @someone big news");
        let original = make_tweet("4", "standalone thought");
        let mut repost = make_tweet("5", "someone's whole post");
        repost.retweeted_by = Some(make_tweet("6", "").author);

        let mut page = make_page(vec![reply, quote, rt, original, repost]);
        let kind = SourceKind::Home { following: false };
        let mut counted = HashSet::new();
        filter_incoming_page(
            &mut page,
            &kind,
            FeedMode::Originals,
            off_filter(&mut counted),
        );
        assert_eq!(page.tweets.len(), 1);
        assert_eq!(page.tweets[0].rest_id, "4");
    }

    #[test]
    fn filter_originals_only_applies_to_home() {
        let mut reply = make_tweet("1", "replying");
        reply.in_reply_to_tweet_id = Some("0".into());

        let mut page = make_page(vec![reply]);
        let kind = SourceKind::User {
            handle: "someone".into(),
        };
        let mut counted = HashSet::new();
        filter_incoming_page(
            &mut page,
            &kind,
            FeedMode::Originals,
            off_filter(&mut counted),
        );
        assert_eq!(page.tweets.len(), 1);
    }

    #[test]
    fn filter_cache_hides_tweets() {
        let cache_tmp = NamedTempFile::new().unwrap();
        let mut cache = FilterCache::open(cache_tmp.path(), "test_hash".to_string()).unwrap();
        cache.put("2", FilterDecision::Hide);
        cache.put("3", FilterDecision::Keep);

        let mut page = make_page(vec![
            make_tweet("1", "uncached"),
            make_tweet("2", "hidden"),
            make_tweet("3", "kept"),
        ]);
        let kind = SourceKind::Home { following: false };
        let mut counted = HashSet::new();
        let hidden = filter_incoming_page(
            &mut page,
            &kind,
            FeedMode::All,
            on_filter(Some(&cache), true, &mut counted),
        );
        assert_eq!(hidden, 1);
        assert_eq!(page.tweets.len(), 2);
        assert_eq!(page.tweets[0].rest_id, "1");
        assert_eq!(page.tweets[1].rest_id, "3");
    }

    #[test]
    fn filter_cache_does_not_recount_same_id() {
        let cache_tmp = NamedTempFile::new().unwrap();
        let mut cache = FilterCache::open(cache_tmp.path(), "test_hash".to_string()).unwrap();
        cache.put("hidden1", FilterDecision::Hide);
        cache.put("hidden2", FilterDecision::Hide);
        let kind = SourceKind::Home { following: true };
        let mut counted = HashSet::new();

        let mut page = make_page(vec![
            make_tweet("hidden1", "h"),
            make_tweet("hidden2", "h"),
            make_tweet("keep", "k"),
        ]);
        let first = filter_incoming_page(
            &mut page,
            &kind,
            FeedMode::All,
            on_filter(Some(&cache), true, &mut counted),
        );
        assert_eq!(first, 2);
        assert_eq!(counted.len(), 2);

        let mut page2 = make_page(vec![
            make_tweet("hidden1", "h"),
            make_tweet("hidden2", "h"),
            make_tweet("hidden3", "h"),
        ]);
        cache.put("hidden3", FilterDecision::Hide);
        let second = filter_incoming_page(
            &mut page2,
            &kind,
            FeedMode::All,
            on_filter(Some(&cache), true, &mut counted),
        );
        assert_eq!(second, 1, "already-counted ids must not increment again");
        assert_eq!(counted.len(), 3);
        assert!(page2.tweets.is_empty());
    }

    #[test]
    fn filter_cache_skipped_when_filter_off() {
        let cache_tmp = NamedTempFile::new().unwrap();
        let mut cache = FilterCache::open(cache_tmp.path(), "test_hash".to_string()).unwrap();
        cache.put("1", FilterDecision::Hide);

        let mut page = make_page(vec![make_tweet("1", "should stay")]);
        let kind = SourceKind::Home { following: false };
        let mut counted = HashSet::new();
        let hidden = filter_incoming_page(
            &mut page,
            &kind,
            FeedMode::All,
            crate::tui::app_fetch::FilterContext {
                mode: FilterMode::Off,
                has_classifier: true,
                cache: Some(&cache),
                counted_ids: &mut counted,
            },
        );
        assert_eq!(hidden, 0);
        assert_eq!(page.tweets.len(), 1);
    }

    #[test]
    fn filter_cache_skipped_when_no_classifier() {
        let cache_tmp = NamedTempFile::new().unwrap();
        let mut cache = FilterCache::open(cache_tmp.path(), "test_hash".to_string()).unwrap();
        cache.put("1", FilterDecision::Hide);

        let mut page = make_page(vec![make_tweet("1", "should stay")]);
        let kind = SourceKind::Home { following: false };
        let mut counted = HashSet::new();
        let hidden = filter_incoming_page(
            &mut page,
            &kind,
            FeedMode::All,
            on_filter(Some(&cache), false, &mut counted),
        );
        assert_eq!(hidden, 0);
        assert_eq!(page.tweets.len(), 1);
    }

    #[test]
    fn rage_filter_only_applies_to_home() {
        let cache_tmp = NamedTempFile::new().unwrap();
        let mut cache = FilterCache::open(cache_tmp.path(), "test_hash".to_string()).unwrap();
        cache.put("1", FilterDecision::Hide);

        let mut page = make_page(vec![make_tweet("1", "rage on a profile")]);
        let kind = SourceKind::User {
            handle: "someone".into(),
        };
        let mut counted = HashSet::new();
        let hidden = filter_incoming_page(
            &mut page,
            &kind,
            FeedMode::All,
            on_filter(Some(&cache), true, &mut counted),
        );
        assert_eq!(hidden, 0, "profiles are never rage-filtered");
        assert_eq!(page.tweets.len(), 1);
    }

    #[test]
    fn filter_pipeline_combined() {
        let cache_tmp = NamedTempFile::new().unwrap();
        let mut cache = FilterCache::open(cache_tmp.path(), "test_hash".to_string()).unwrap();
        cache.put("3", FilterDecision::Hide);

        let mut reply = make_tweet("2", "replying");
        reply.in_reply_to_tweet_id = Some("0".into());

        let mut page = make_page(vec![
            make_tweet("1", "standalone"),
            reply,
            make_tweet("3", "hidden by filter"),
            make_tweet("4", "survives"),
        ]);
        let kind = SourceKind::Home { following: false };
        let mut counted = HashSet::new();
        let hidden = filter_incoming_page(
            &mut page,
            &kind,
            FeedMode::Originals,
            on_filter(Some(&cache), true, &mut counted),
        );
        assert_eq!(
            hidden, 1,
            "the reply is dropped by Originals, tweet 3 by the cache"
        );
        assert_eq!(page.tweets.len(), 2);
        assert_eq!(page.tweets[0].rest_id, "1");
        assert_eq!(page.tweets[1].rest_id, "4");
    }

    #[test]
    fn build_reply_tree_flat_replies() {
        let replies = vec![
            {
                let mut t = make_tweet("a", "first reply");
                t.in_reply_to_tweet_id = Some("root".into());
                t.created_at = Utc::now() - chrono::Duration::seconds(2);
                t
            },
            {
                let mut t = make_tweet("b", "second reply");
                t.in_reply_to_tweet_id = Some("root".into());
                t.created_at = Utc::now() - chrono::Duration::seconds(1);
                t
            },
        ];
        let tree = build_reply_tree("root", &replies);
        assert_eq!(tree.len(), 2);
        assert_eq!(tree[0].0, 0);
        assert_eq!(tree[0].1.rest_id, "b");
        assert_eq!(tree[1].0, 0);
        assert_eq!(tree[1].1.rest_id, "a");
    }

    #[test]
    fn build_reply_tree_nested() {
        let replies = vec![
            {
                let mut t = make_tweet("a", "reply to root");
                t.in_reply_to_tweet_id = Some("root".into());
                t.created_at = Utc::now();
                t
            },
            {
                let mut t = make_tweet("b", "reply to a");
                t.in_reply_to_tweet_id = Some("a".into());
                t.created_at = Utc::now();
                t
            },
        ];
        let tree = build_reply_tree("root", &replies);
        assert_eq!(tree.len(), 2);
        assert_eq!(tree[0].1.rest_id, "a");
        assert_eq!(tree[0].0, 0);
        assert_eq!(tree[1].1.rest_id, "b");
        assert_eq!(tree[1].0, 1);
    }

    #[test]
    fn build_reply_tree_empty() {
        let tree = build_reply_tree("root", &[]);
        assert!(tree.is_empty());
    }

    #[tokio::test]
    async fn switch_source_resets_state() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source.tweets = vec![make_tweet("1", "old")];
        app.error = Some("stale error".into());
        app.filter_hidden_count = 5;
        app.expanded_bodies.insert("1".into());

        app.switch_source(SourceKind::User {
            handle: "someone".into(),
        });

        assert!(app.source.tweets.is_empty());
        assert!(app.error.is_none());
        assert_eq!(app.filter_hidden_count, 0);
        assert!(app.expanded_bodies.is_empty());
        assert_eq!(app.active, ActivePane::Source);
        assert!(app.focus_stack.is_empty());
    }

    #[tokio::test]
    async fn switch_source_noop_when_same() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: true });
        app.source.tweets = vec![make_tweet("1", "keep me")];

        app.switch_source(SourceKind::Home { following: true });

        assert_eq!(app.source.tweets.len(), 1);
    }

    #[tokio::test]
    async fn switch_source_pushes_history() {
        let (mut app, _rx, _tmp) = dummy_app();
        assert_eq!(app.history.len(), 1);

        app.switch_source(SourceKind::User {
            handle: "alice".into(),
        });
        assert_eq!(app.history.len(), 2);
        assert_eq!(app.history_cursor, 1);

        app.switch_source(SourceKind::User {
            handle: "bob".into(),
        });
        assert_eq!(app.history.len(), 3);
        assert_eq!(app.history_cursor, 2);
    }

    #[tokio::test]
    async fn history_back_and_forward() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.switch_source(SourceKind::User {
            handle: "alice".into(),
        });
        app.switch_source(SourceKind::User {
            handle: "bob".into(),
        });
        assert_eq!(app.history_cursor, 2);

        app.history_back();
        assert_eq!(app.history_cursor, 1);
        assert!(matches!(
            app.source.kind,
            Some(SourceKind::User { ref handle }) if handle == "alice"
        ));

        app.history_forward();
        assert_eq!(app.history_cursor, 2);
        assert!(matches!(
            app.source.kind,
            Some(SourceKind::User { ref handle }) if handle == "bob"
        ));
    }

    #[tokio::test]
    async fn back_out_pops_focus_stack() {
        let (mut app, _rx, _tmp) = dummy_app();
        let tweet = make_tweet("1", "focal");
        app.push_tweet(tweet);
        assert_eq!(app.focus_stack.len(), 1);
        assert_eq!(app.active, ActivePane::Detail);

        app.back_out(false);
        assert!(app.focus_stack.is_empty());
        assert_eq!(app.active, ActivePane::Source);
    }

    #[tokio::test]
    async fn back_out_navigates_history_when_stack_empty() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.switch_source(SourceKind::User {
            handle: "bob".into(),
        });
        assert!(app.focus_stack.is_empty());

        app.back_out(false);
        assert!(matches!(
            app.source.kind,
            Some(SourceKind::Home { following: true })
        ));
    }

    #[tokio::test]
    async fn handle_timeline_loaded_appends() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: true });
        app.source.tweets = vec![make_tweet("1", "existing")];

        let page = make_page(vec![make_tweet("2", "new"), make_tweet("3", "also new")]);
        app.handle_timeline_loaded(SourceKind::Home { following: true }, Ok(page), true, false);

        assert_eq!(app.source.tweets.len(), 3);
        assert!(app.error.is_none());
    }

    #[tokio::test]
    async fn handle_timeline_loaded_replaces_on_non_append() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: true });
        app.source.tweets = vec![make_tweet("old", "stale")];

        let page = make_page(vec![make_tweet("new", "fresh")]);
        app.handle_timeline_loaded(SourceKind::Home { following: true }, Ok(page), false, false);

        assert_eq!(app.source.tweets.len(), 1);
        assert_eq!(app.source.tweets[0].rest_id, "new");
    }

    #[tokio::test]
    async fn handle_timeline_loaded_error_sets_error() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: true });

        app.handle_timeline_loaded(
            SourceKind::Home { following: true },
            Err(crate::error::Error::GraphqlShape("test error".into())),
            false,
            false,
        );

        assert!(app.error.is_some());
        assert!(app.error.as_ref().unwrap().contains("test error"));
    }

    #[tokio::test]
    async fn handle_timeline_loaded_ignores_stale_source() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::User {
            handle: "stranger".into(),
        });

        let page = make_page(vec![make_tweet("1", "from wrong source")]);
        app.handle_timeline_loaded(SourceKind::Home { following: true }, Ok(page), false, false);

        assert!(app.source.tweets.is_empty());
    }

    #[test]
    fn selected_tweet_from_source() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source.tweets = vec![
            make_tweet("1", "first"),
            make_tweet("2", "second"),
            make_tweet("3", "third"),
        ];
        app.source.set_selected(1);

        let selected = app.selected_tweet().unwrap();
        assert_eq!(selected.rest_id, "2");
    }

    #[test]
    fn mark_current_seen_tracks() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source.tweets = vec![make_tweet("42", "read me")];
        app.source.set_selected(0);
        assert!(!app.seen.is_seen("42"));

        app.mark_current_seen();
        assert!(app.seen.is_seen("42"));
    }

    #[tokio::test]
    async fn engage_toggles_like() {
        use crate::tui::engage::EngageAction;

        let (mut app, _rx, _tmp) = dummy_app();
        let mut tweet = make_tweet("1", "like me");
        tweet.like_count = 5;
        app.source.tweets = vec![tweet];
        app.source.set_selected(0);

        app.engage(EngageAction::Like);

        assert!(app.source.tweets[0].favorited);
        assert_eq!(app.source.tweets[0].like_count, 6);
        assert!(app.liked_tweet_ids.contains("1"));
        assert!(app.engage_inflight.contains("1"));
    }

    #[tokio::test]
    async fn toggle_feed_mode_cycles() {
        let (mut app, _rx, _tmp) = dummy_app();
        assert!(matches!(app.feed_mode, FeedMode::All));

        app.toggle_feed_mode();
        assert!(matches!(app.feed_mode, FeedMode::Originals));

        app.toggle_feed_mode();
        assert!(matches!(app.feed_mode, FeedMode::All));
    }

    #[tokio::test]
    async fn push_tweet_opens_detail() {
        let (mut app, _rx, _tmp) = dummy_app();
        assert!(app.focus_stack.is_empty());

        app.push_tweet(make_tweet("1", "focus on me"));

        assert_eq!(app.focus_stack.len(), 1);
        assert_eq!(app.active, ActivePane::Detail);
        assert!(matches!(app.focus_stack.last(), Some(FocusEntry::Tweet(_))));
    }

    #[tokio::test]
    async fn switch_source_clears_all_transient_state() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.filter_verdicts
            .insert("1".into(), crate::tui::filter::FilterState::Unclassified);
        app.filter_inflight.insert("1".into());
        app.filter_counted_ids.insert("1".into());
        app.translations.insert("1".into(), "hello".into());
        app.translation_inflight.insert("1".into());
        app.engage_inflight.insert("1".into());
        app.inline_threads.insert(
            "1".into(),
            InlineThread {
                loading: false,
                replies: vec![],
                error: None,
            },
        );

        app.switch_source(SourceKind::User {
            handle: "someone".into(),
        });

        assert!(app.filter_verdicts.is_empty());
        assert!(app.filter_inflight.is_empty());
        assert!(app.filter_counted_ids.is_empty());
        assert!(app.translations.is_empty());
        assert!(app.translation_inflight.is_empty());
        assert!(app.engage_inflight.is_empty());
        assert!(app.inline_threads.is_empty());
    }

    #[tokio::test]
    async fn history_truncates_forward_on_branch() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.switch_source(SourceKind::User {
            handle: "alice".into(),
        });
        app.switch_source(SourceKind::User {
            handle: "carol".into(),
        });
        assert_eq!(app.history.len(), 3);

        app.history_back();
        assert_eq!(app.history_cursor, 1);

        app.switch_source(SourceKind::User {
            handle: "bob".into(),
        });
        assert_eq!(app.history.len(), 3);
        assert_eq!(app.history_cursor, 2);
        assert!(matches!(
            app.source.kind,
            Some(SourceKind::User { ref handle }) if handle == "bob"
        ));
    }

    #[tokio::test]
    async fn back_out_quits_on_home_with_can_quit() {
        let (mut app, _rx, _tmp) = dummy_app();
        assert!(app.running);

        app.back_out(true);
        assert!(!app.running);
    }

    #[tokio::test]
    async fn back_out_preserves_remaining_stack() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.push_tweet(make_tweet("1", "first"));
        app.push_tweet(make_tweet("2", "second"));
        assert_eq!(app.focus_stack.len(), 2);

        app.back_out(false);
        assert_eq!(app.focus_stack.len(), 1);
        assert_eq!(app.active, ActivePane::Detail);
    }

    #[tokio::test]
    async fn cold_start_holds_cached_tweets_until_newest_classifies() {
        let (mut app, _rx, _tmp) = dummy_app();
        let cache_tmp = NamedTempFile::new().unwrap();
        let mut cache = FilterCache::open(cache_tmp.path(), "h".into()).unwrap();
        cache.put("cached_keep", FilterDecision::Keep);
        app.filter_cache = Some(cache);
        let cfg = crate::tui::filter::FilterConfig {
            drop_topics: vec![],
            extra_guidance: String::new(),
            strictness: Default::default(),
            llm: crate::tui::filter::LlmConfig {
                backend: crate::tui::filter::LlmBackend::Ollama,
                model: "test".into(),
                host: "http://127.0.0.1:1".into(),
                timeout_seconds: 1,
                keep_alive: "10s".into(),
                api_key: None,
                filter_model: None,
                quick_model: None,
            },
        };
        app.filter_classifier = Some(crate::tui::filter::Classifier::new(&cfg));
        app.filter_mode = crate::tui::filter::FilterMode::On;
        app.source = crate::tui::source::Source::new(SourceKind::Home { following: true });

        let mut newest = make_tweet("uncached_new", "fresh");
        newest.created_at = Utc::now();
        let mut older = make_tweet("cached_keep", "old already classified");
        older.created_at = Utc::now() - chrono::Duration::hours(1);

        let page = make_page(vec![newest, older]);
        app.handle_timeline_loaded(SourceKind::Home { following: true }, Ok(page), false, false);

        assert!(
            app.source.tweets.is_empty(),
            "cold start must hold cached tweets behind the unclassified front"
        );
        assert_eq!(app.pending_classification.len(), 2);

        app.handle_tweet_classified("uncached_new".into(), Some(FilterDecision::Keep.into()));

        assert_eq!(app.source.tweets.len(), 2);
        assert_eq!(app.source.tweets[0].rest_id, "uncached_new");
        assert_eq!(app.source.tweets[1].rest_id, "cached_keep");
    }

    #[tokio::test]
    async fn the_users_own_posts_are_never_filtered() {
        let (mut app, _rx, tmp) = dummy_app();
        let session = crate::auth::XSession {
            twid: "u%3D42".into(),
            ..Default::default()
        };
        app.client = Arc::new(
            GqlClient::new(
                session,
                crate::gql::QueryIdStore::with_fallbacks(),
                tmp.path().join("own-qids.json"),
            )
            .unwrap(),
        );
        let cache_tmp = NamedTempFile::new().unwrap();
        let mut cache = FilterCache::open(cache_tmp.path(), "h".into()).unwrap();
        cache.put("mine", FilterDecision::Hide);
        cache.put("theirs", FilterDecision::Hide);
        app.filter_cache = Some(cache);
        let cfg: crate::tui::filter::FilterConfig =
            toml::from_str(crate::tui::filter::FilterConfig::default_content()).unwrap();
        app.filter_classifier = Some(crate::tui::filter::Classifier::new(&cfg));
        app.filter_mode = crate::tui::filter::FilterMode::On;
        app.source = crate::tui::source::Source::new(SourceKind::Home { following: false });
        let mut mine = make_tweet("mine", "a post the model once hid");
        mine.author.rest_id = "42".into();

        let page = make_page(vec![mine, make_tweet("theirs", "rage")]);
        app.handle_timeline_loaded(
            SourceKind::Home { following: false },
            Ok(page),
            false,
            false,
        );

        let shown: Vec<&str> = app
            .source
            .tweets
            .iter()
            .map(|t| t.rest_id.as_str())
            .collect();
        assert_eq!(shown, ["mine"]);
    }

    #[tokio::test]
    async fn failed_classification_shows_the_tweet_but_is_never_cached() {
        let (mut app, _rx, _tmp) = dummy_app();
        let cache_tmp = NamedTempFile::new().unwrap();
        app.filter_cache = Some(FilterCache::open(cache_tmp.path(), "h".into()).unwrap());
        app.filter_mode = crate::tui::filter::FilterMode::On;
        app.source = crate::tui::source::Source::new(SourceKind::Home { following: true });
        app.pending_classification
            .push(make_tweet("backend_down", "classifier never answered"));
        app.filter_inflight.insert("backend_down".into());

        app.handle_tweet_classified("backend_down".into(), None);

        assert_eq!(app.source.tweets.len(), 1, "fails open: the tweet is shown");
        assert!(app.pending_classification.is_empty());
        assert!(!app.filter_inflight.contains("backend_down"));
        assert!(
            !app.filter_cache.as_ref().unwrap().contains("backend_down"),
            "a failure must not be cached as KEEP, or it would never be retried"
        );
    }

    #[tokio::test]
    async fn warm_load_keeps_existing_split_behavior() {
        let (mut app, _rx, _tmp) = dummy_app();
        let cache_tmp = NamedTempFile::new().unwrap();
        let mut cache = FilterCache::open(cache_tmp.path(), "h".into()).unwrap();
        cache.put("cached_keep", FilterDecision::Keep);
        app.filter_cache = Some(cache);
        let cfg = crate::tui::filter::FilterConfig {
            drop_topics: vec![],
            extra_guidance: String::new(),
            strictness: Default::default(),
            llm: crate::tui::filter::LlmConfig {
                backend: crate::tui::filter::LlmBackend::Ollama,
                model: "test".into(),
                host: "http://127.0.0.1:1".into(),
                timeout_seconds: 1,
                keep_alive: "10s".into(),
                api_key: None,
                filter_model: None,
                quick_model: None,
            },
        };
        app.filter_classifier = Some(crate::tui::filter::Classifier::new(&cfg));
        app.filter_mode = crate::tui::filter::FilterMode::On;
        app.source = crate::tui::source::Source::new(SourceKind::Home { following: true });
        app.source.tweets = vec![make_tweet("existing", "already there")];

        let mut newest = make_tweet("uncached_new", "fresh");
        newest.created_at = Utc::now();
        let mut older = make_tweet("cached_keep", "old already classified");
        older.created_at = Utc::now() - chrono::Duration::hours(1);

        let page = make_page(vec![newest, older]);
        app.handle_timeline_loaded(SourceKind::Home { following: true }, Ok(page), false, false);

        assert!(
            app.source.tweets.iter().any(|t| t.rest_id == "cached_keep"),
            "non-cold-start must surface cached tweets immediately"
        );
        assert!(
            app.pending_classification
                .iter()
                .any(|t| t.rest_id == "uncached_new")
        );
    }

    #[tokio::test]
    async fn handle_timeline_loaded_clears_loading_flag() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: true });
        app.source.loading = true;

        let page = make_page(vec![make_tweet("1", "loaded")]);
        app.handle_timeline_loaded(SourceKind::Home { following: true }, Ok(page), false, false);

        assert!(!app.source.loading);
    }

    #[tokio::test]
    async fn toggle_feed_mode_noop_on_non_home() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::User {
            handle: "someone".into(),
        });
        app.source.kind = Some(SourceKind::User {
            handle: "someone".into(),
        });
        app.feed_mode = FeedMode::All;

        app.toggle_feed_mode();

        assert!(matches!(app.feed_mode, FeedMode::All));
    }

    #[tokio::test]
    async fn engage_noop_when_already_inflight() {
        use crate::tui::engage::EngageAction;

        let (mut app, _rx, _tmp) = dummy_app();
        let mut tweet = make_tweet("1", "already liking");
        tweet.like_count = 5;
        app.source.tweets = vec![tweet];
        app.source.set_selected(0);
        app.engage_inflight.insert("1".into());

        app.engage(EngageAction::Like);

        assert!(!app.source.tweets[0].favorited);
        assert_eq!(app.source.tweets[0].like_count, 5);
    }

    #[tokio::test]
    async fn selected_tweet_from_detail_pane() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.push_tweet(make_tweet("focal", "the focal tweet"));

        if let Some(FocusEntry::Tweet(detail)) = app.focus_stack.last_mut() {
            detail.replies = vec![make_tweet("r1", "reply 1"), make_tweet("r2", "reply 2")];
            detail.state.selected = 2;
        }

        let selected = app.selected_tweet().unwrap();
        assert_eq!(selected.rest_id, "r2");
    }

    #[tokio::test]
    async fn open_notifications_pushes_focus_entry() {
        let (mut app, _rx, _tmp) = dummy_app();
        assert!(app.focus_stack.is_empty());

        app.open_notifications();

        assert_eq!(app.focus_stack.len(), 1);
        assert!(matches!(
            app.focus_stack.last(),
            Some(FocusEntry::Notifications(_))
        ));
        assert_eq!(app.active, ActivePane::Detail);
    }

    #[tokio::test]
    async fn open_notifications_is_idempotent() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.open_notifications();
        app.open_notifications();
        assert_eq!(app.focus_stack.len(), 1);
    }

    #[tokio::test]
    async fn space_enters_leader_mode() {
        use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
        let (mut app, _rx, _tmp) = dummy_app();
        assert_eq!(app.mode, InputMode::Normal);
        app.handle_key(KeyEvent::new(KeyCode::Char(' '), KeyModifiers::NONE));
        assert_eq!(app.mode, InputMode::Leader);
    }

    #[tokio::test]
    async fn leader_o_toggles_feed_mode_and_exits() {
        use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
        let (mut app, _rx, _tmp) = dummy_app();
        app.source = Source::new(SourceKind::Home { following: false });
        assert!(matches!(app.feed_mode, FeedMode::All));

        app.mode = InputMode::Leader;
        app.handle_key(KeyEvent::new(KeyCode::Char('o'), KeyModifiers::NONE));

        assert!(matches!(app.feed_mode, FeedMode::Originals));
        assert_eq!(app.mode, InputMode::Normal);
    }

    #[tokio::test]
    async fn leader_unmapped_key_cancels_silently() {
        use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
        let (mut app, _rx, _tmp) = dummy_app();
        app.mode = InputMode::Leader;
        let feed_before = app.feed_mode;

        app.handle_key(KeyEvent::new(KeyCode::Char('z'), KeyModifiers::NONE));

        assert_eq!(app.mode, InputMode::Normal);
        assert_eq!(app.feed_mode, feed_before);
    }

    #[tokio::test]
    async fn start_compose_tweet_creates_bar_and_sets_mode() {
        let (mut app, _rx, _tmp) = dummy_app();
        assert_eq!(app.mode, InputMode::Normal);
        assert!(app.tweet_compose_bar.is_none());

        app.start_compose_tweet();

        assert_eq!(app.mode, InputMode::Compose);
        assert!(app.tweet_compose_bar.is_some());
        assert!(app.tweet_compose_draft.is_none());
    }

    #[tokio::test]
    async fn start_compose_tweet_idempotent() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.start_compose_tweet();
        if let Some(bar) = app.tweet_compose_bar.as_mut() {
            bar.editor.input.push_str("draft");
            bar.editor.cursor_pos = 5;
        }

        app.start_compose_tweet();

        assert_eq!(
            app.tweet_compose_bar.as_ref().unwrap().editor.input,
            "draft",
            "second start must not overwrite an open bar"
        );
    }

    #[tokio::test]
    async fn compose_tweet_draft_persists_across_esc() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.start_compose_tweet();
        if let Some(bar) = app.tweet_compose_bar.as_mut() {
            bar.editor.input.push_str("half-written thought");
            bar.editor.cursor_pos = bar.editor.input.len();
        }

        app.exit_compose_tweet_keep_draft();

        assert!(app.tweet_compose_bar.is_none());
        assert_eq!(app.mode, InputMode::Normal);
        assert_eq!(
            app.tweet_compose_draft.as_deref(),
            Some("half-written thought")
        );
    }

    #[tokio::test]
    async fn compose_tweet_draft_dropped_when_blank() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.start_compose_tweet();
        if let Some(bar) = app.tweet_compose_bar.as_mut() {
            bar.editor.input.push_str("   \n  ");
            bar.editor.cursor_pos = bar.editor.input.len();
        }

        app.exit_compose_tweet_keep_draft();

        assert!(app.tweet_compose_bar.is_none());
        assert!(
            app.tweet_compose_draft.is_none(),
            "whitespace-only buffer is not a draft worth keeping"
        );
    }

    #[tokio::test]
    async fn compose_tweet_draft_rehydrates_on_reopen() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.tweet_compose_draft = Some("resume me".into());

        app.start_compose_tweet();

        let bar = app.tweet_compose_bar.as_ref().expect("bar should exist");
        assert_eq!(bar.editor.input, "resume me");
        assert_eq!(bar.editor.cursor_pos, "resume me".len());
        assert!(
            app.tweet_compose_draft.is_none(),
            "draft must be consumed on rehydrate so it doesn't re-prepend on next reopen"
        );
    }

    #[tokio::test]
    async fn submit_compose_tweet_empty_is_noop() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.start_compose_tweet();

        app.submit_compose_tweet();

        assert!(
            app.tweet_compose_bar.is_some(),
            "submit on empty buffer must not close the modal"
        );
        assert_eq!(app.mode, InputMode::Compose);
    }

    #[tokio::test]
    async fn start_reply_hydrates_draft_from_tweet_detail() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.push_tweet(make_tweet("focal", "the focal tweet"));
        if let Some(FocusEntry::Tweet(detail)) = app.focus_stack.last_mut() {
            detail.reply_draft = Some("half-typed reply".into());
        }

        app.start_reply();

        let Some(FocusEntry::Tweet(detail)) = app.focus_stack.last() else {
            panic!("focus stack must hold the tweet");
        };
        let bar = detail.reply_bar.as_ref().expect("reply bar should exist");
        assert_eq!(bar.editor.input, "half-typed reply");
        assert!(detail.reply_draft.is_none());
    }

    #[tokio::test]
    async fn exit_reply_keep_draft_stashes_text() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.push_tweet(make_tweet("focal", "the focal tweet"));
        app.start_reply();
        if let Some(FocusEntry::Tweet(detail)) = app.focus_stack.last_mut()
            && let Some(bar) = detail.reply_bar.as_mut()
        {
            bar.editor.input.push_str("draft reply text");
            bar.editor.cursor_pos = bar.editor.input.len();
        }

        app.exit_reply_keep_draft();

        let Some(FocusEntry::Tweet(detail)) = app.focus_stack.last() else {
            panic!("focus stack must hold the tweet");
        };
        assert!(detail.reply_bar.is_none());
        assert_eq!(detail.reply_draft.as_deref(), Some("draft reply text"));
    }

    #[tokio::test]
    async fn back_out_drops_reply_draft_with_tweet_detail() {
        let (mut app, _rx, _tmp) = dummy_app();
        app.push_tweet(make_tweet("focal", "the focal tweet"));
        if let Some(FocusEntry::Tweet(detail)) = app.focus_stack.last_mut() {
            detail.reply_draft = Some("will die with the detail pane".into());
        }

        app.back_out(false);

        assert!(
            app.focus_stack.is_empty(),
            "back_out drops the detail and its reply_draft"
        );
    }
}
