use crate::error::{Error, Result};
use directories::ProjectDirs;
use serde::Deserialize;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Deserialize, Default)]
pub struct AppConfig {
    #[serde(default = "default_browser")]
    pub browser: String,
    /// Restrict cookie extraction to a single Chromium-family browser by label
    /// (e.g. `"Vivaldi"`, `"Brave"`). When set, the session loader uses only
    /// that browser's profiles and never falls back to another. Unset = the
    /// default auto-detect order. Overridden by the `UNRAGER_BROWSER` env var.
    #[serde(default)]
    pub cookie_browser: Option<String>,
    #[serde(default)]
    pub query_ids: std::collections::HashMap<String, String>,
    #[serde(default)]
    pub clock: ClockConfig,
    #[cfg(feature = "tui")]
    #[serde(default)]
    pub theme: crate::tui::theme::ThemeConfig,
    #[serde(default)]
    pub sound: SoundConfig,
    #[serde(default)]
    pub oauth: OAuthConfig,
    #[serde(default)]
    pub feed: FeedConfig,
    #[serde(default)]
    pub about: AboutConfig,
    #[serde(default)]
    pub ai_replies: AiRepliesConfig,
}

/// The Blocked for AI Reply list of accounts run by AI reply bots.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct AiRepliesConfig {
    /// Leave the listed accounts' posts and replies out of Home, search,
    /// mentions, the replies under a post and notifications. Off by default:
    /// the list is a third party's judgement. The list is fetched from
    /// blockedforaireply.com every 30 minutes; the request carries nothing
    /// about you.
    #[serde(default)]
    pub hide: bool,
}

/// Where country flags come from.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct AboutConfig {
    /// Ask the X-Posed community cache for an author's country before asking
    /// X, so flags load in one batched request and keep loading while X
    /// rate-limits `AboutAccountQuery`. Off by default: each lookup sends the
    /// handles being looked at to a third-party service. Applies to
    /// `unrager serve` (the iPhone app's flags); the terminal client asks X.
    #[serde(default)]
    pub community_cache: bool,
}

/// Controls the materialized Home-feed buffer (`feed.db`) and how aggressively
/// the background ingest worker polls X. Kept small and activity-gated so the
/// GPU does no classification work when the app is idle.
#[derive(Debug, Clone, Deserialize)]
pub struct FeedConfig {
    /// Maximum rows kept per Home variant (For You / Following). The buffer is a
    /// ring — older rows are trimmed once the cap is exceeded.
    #[serde(default = "default_buffer_cap")]
    pub buffer_cap: usize,
    /// Poll interval (seconds) while a client has touched the feed recently — the
    /// brisk cadence that keeps an open app fresh.
    #[serde(default = "default_active_poll_secs")]
    pub active_poll_secs: u64,
    /// Poll interval (seconds) while no client is active but the buffer is still
    /// filling toward the cap in the background.
    #[serde(default = "default_recent_poll_secs")]
    pub recent_poll_secs: u64,
}

impl Default for FeedConfig {
    fn default() -> Self {
        Self {
            buffer_cap: default_buffer_cap(),
            active_poll_secs: default_active_poll_secs(),
            recent_poll_secs: default_recent_poll_secs(),
        }
    }
}

fn default_buffer_cap() -> usize {
    500
}

fn default_active_poll_secs() -> u64 {
    180
}

fn default_recent_poll_secs() -> u64 {
    1200
}

/// OAuth client identity used only by the write path (`unrager auth login`,
/// `tweet`, `reply`). Unset means the user must provide one via
/// `UNRAGER_X_CLIENT_ID` or `config.toml`; the binary no longer embeds a
/// default, so the app identity is always the user's own.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct OAuthConfig {
    pub client_id: Option<String>,
}

/// Mordor-mode audio configuration. Only `source` is required. When a
/// valid source is present AND `ffmpeg` is on `$PATH`, `sound::Player`
/// slices/fades/downmixes the file into a small Opus loop under
/// `~/.cache/unrager/`. Everything else degrades gracefully.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct SoundConfig {
    pub source: Option<String>,
    #[serde(default)]
    pub start: Option<String>,
    #[serde(default)]
    pub end: Option<String>,
    #[serde(default)]
    pub duration: Option<f32>,
    #[serde(default = "default_fade_ms")]
    pub fade_ms: u32,
    #[serde(default = "default_volume")]
    pub volume: f32,
}

fn default_fade_ms() -> u32 {
    50
}

fn default_volume() -> f32 {
    0.5
}

#[derive(Debug, Clone, Deserialize)]
pub struct ClockConfig {
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub position: ClockPosition,
    #[serde(default = "default_true")]
    pub show_time: bool,
    #[serde(default = "default_true")]
    pub show_date: bool,
    #[serde(default)]
    pub show_seconds: bool,
    #[serde(default)]
    pub hour_format: HourFormat,
    #[serde(default)]
    pub date_format: DateFormatSetting,
    #[serde(default = "default_accent")]
    pub accent: String,
    #[serde(default = "default_true")]
    pub border: bool,
}

impl Default for ClockConfig {
    fn default() -> Self {
        Self {
            enabled: default_true(),
            position: ClockPosition::default(),
            show_time: default_true(),
            show_date: default_true(),
            show_seconds: false,
            hour_format: HourFormat::default(),
            date_format: DateFormatSetting::default(),
            accent: default_accent(),
            border: default_true(),
        }
    }
}

#[derive(Debug, Clone, Copy, Deserialize, Default, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum HourFormat {
    #[default]
    Auto,
    H24,
    H12,
}

/// Either a literal strftime string (e.g. `"%a %d %b"`) or the sentinel
/// `"auto"`, which lets the renderer pick a locale-appropriate format.
#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum DateFormatSetting {
    Literal(String),
}

impl Default for DateFormatSetting {
    fn default() -> Self {
        Self::Literal("auto".into())
    }
}

impl DateFormatSetting {
    pub fn as_str(&self) -> &str {
        match self {
            Self::Literal(s) => s.as_str(),
        }
    }
}

#[derive(Debug, Clone, Copy, Deserialize, Default, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ClockPosition {
    TopLeft,
    TopRight,
    BottomLeft,
    BottomRight,
    Header,
    #[default]
    Footer,
}

fn default_true() -> bool {
    true
}

fn default_accent() -> String {
    "cyan".into()
}

/// Platform-native "open a URL or path in the default app" command.
/// `xdg-open` doesn't exist on macOS; `open` doesn't exist on Linux.
#[cfg(target_os = "macos")]
pub const fn default_opener() -> &'static str {
    "open"
}

#[cfg(not(target_os = "macos"))]
pub const fn default_opener() -> &'static str {
    "xdg-open"
}

fn default_browser() -> String {
    default_opener().into()
}

impl AppConfig {
    pub fn load(config_dir: &Path) -> Self {
        let path = config_dir.join("config.toml");
        let Ok(raw) = std::fs::read_to_string(&path) else {
            return Self::default();
        };
        match toml::from_str::<Self>(&raw) {
            Ok(mut cfg) => {
                if cfg.feed.buffer_cap == 0 {
                    tracing::warn!("[feed] buffer_cap = 0 is invalid; using 1");
                    cfg.feed.buffer_cap = 1;
                }
                cfg
            }
            Err(e) => {
                tracing::warn!("failed to parse config.toml: {e} — using defaults");
                Self::default()
            }
        }
    }

    pub fn browser_parts(&self) -> (&str, Vec<&str>) {
        let mut parts = self.browser.split_whitespace();
        let program = parts.next().unwrap_or(default_opener());
        let args: Vec<&str> = parts.collect();
        (program, args)
    }

    pub fn has_url_placeholder(&self) -> bool {
        self.browser.contains("{}")
    }
}

pub fn project_dirs() -> Result<ProjectDirs> {
    ProjectDirs::from("", "", "unrager")
        .ok_or_else(|| Error::Config("could not resolve XDG project dirs".into()))
}

pub fn cache_dir() -> Result<PathBuf> {
    let path = project_dirs()?.cache_dir().to_path_buf();
    ensure_private_dir(&path)?;
    Ok(path)
}

pub fn config_dir() -> Result<PathBuf> {
    let path = project_dirs()?.config_dir().to_path_buf();
    ensure_private_dir(&path)?;
    Ok(path)
}

pub fn data_dir() -> Result<PathBuf> {
    let path = project_dirs()?.data_dir().to_path_buf();
    ensure_private_dir(&path)?;
    Ok(path)
}

fn ensure_private_dir(path: &Path) -> Result<()> {
    std::fs::create_dir_all(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let meta = std::fs::metadata(path)?;
        let mut perms = meta.permissions();
        if perms.mode() & 0o777 != 0o700 {
            perms.set_mode(0o700);
            std::fs::set_permissions(path, perms)?;
        }
    }
    Ok(())
}
