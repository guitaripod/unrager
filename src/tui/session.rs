use crate::error::Result;
use crate::tui::app::{DisplayNameStyle, FeedMode, MetricsStyle, ReplySortOrder, TimestampStyle};
use crate::tui::source::SourceKind;
use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionState {
    pub source_kind: SourceKind,
    pub selected: usize,
    #[serde(default)]
    pub metrics: Option<MetricsStyle>,
    #[serde(default)]
    pub display_names: Option<DisplayNameStyle>,
    #[serde(default)]
    pub timestamps: Option<TimestampStyle>,
    #[serde(default)]
    pub feed_mode: Option<FeedMode>,
    #[serde(default)]
    pub feed_avatars: Option<bool>,
    #[serde(default)]
    pub reply_sort: Option<ReplySortOrder>,
    #[serde(default)]
    pub post_sort: Option<ReplySortOrder>,
    #[serde(default)]
    pub whisper_cursor: Option<String>,
    #[serde(default)]
    pub theme: Option<String>,
    #[serde(default)]
    pub screenshot_show_display_names: Option<bool>,
    #[serde(default)]
    pub screenshot_show_metrics: Option<bool>,
}

pub fn load(path: &Path) -> Option<SessionState> {
    let bytes = std::fs::read(path).ok()?;
    serde_json::from_slice(&bytes).ok()
}

pub fn save(path: &Path, state: &SessionState) -> Result<()> {
    crate::util::write_atomic(path, &serde_json::to_vec_pretty(state)?)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::NamedTempFile;

    #[test]
    fn roundtrip_home() {
        let tmp = NamedTempFile::new().unwrap();
        let state = SessionState {
            source_kind: SourceKind::Home { following: true },
            selected: 7,
            metrics: Some(MetricsStyle::Hidden),
            display_names: Some(DisplayNameStyle::Hidden),
            timestamps: Some(TimestampStyle::Absolute),
            feed_mode: Some(FeedMode::Originals),
            feed_avatars: Some(true),
            reply_sort: Some(ReplySortOrder::Likes),
            post_sort: Some(ReplySortOrder::Retweets),
            whisper_cursor: Some("cursor-abc".into()),
            theme: Some("x-dark".into()),
            screenshot_show_display_names: Some(true),
            screenshot_show_metrics: Some(true),
        };
        save(tmp.path(), &state).unwrap();
        let loaded = load(tmp.path()).unwrap();
        assert!(matches!(
            loaded.source_kind,
            SourceKind::Home { following: true }
        ));
        assert_eq!(loaded.selected, 7);
        assert_eq!(loaded.metrics, Some(MetricsStyle::Hidden));
        assert_eq!(loaded.display_names, Some(DisplayNameStyle::Hidden));
        assert_eq!(loaded.post_sort, Some(ReplySortOrder::Retweets));
    }

    #[test]
    fn roundtrip_user() {
        let tmp = NamedTempFile::new().unwrap();
        let state = SessionState {
            source_kind: SourceKind::User {
                handle: "jack".into(),
            },
            selected: 0,
            metrics: None,
            display_names: None,
            timestamps: None,
            feed_mode: None,
            feed_avatars: None,
            reply_sort: None,
            post_sort: None,
            whisper_cursor: None,
            theme: None,
            screenshot_show_display_names: None,
            screenshot_show_metrics: None,
        };
        save(tmp.path(), &state).unwrap();
        let loaded = load(tmp.path()).unwrap();
        match loaded.source_kind {
            SourceKind::User { handle } => assert_eq!(handle, "jack"),
            _ => panic!("wrong variant"),
        }
    }

    #[test]
    fn missing_file_returns_none() {
        assert!(load(Path::new("/tmp/definitely-not-a-real-file-xyz-9999.json")).is_none());
    }
}
