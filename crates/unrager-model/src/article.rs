use crate::tweet::Tweet;
use serde::{Deserialize, Serialize};

/// Wire response for `GET /api/article/{tweet_id}`: the post that carries an
/// X Article, with the article's full body.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ArticleView {
    pub tweet: Tweet,
    pub article: Article,
}

/// An X Article (long-form post) read in full. Block text offsets are in
/// UTF-16 code units, as X's editor writes them, so a client on Apple
/// platforms or the web can apply them to its own strings unchanged.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Article {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub preview_text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover: Option<ArticleMedia>,
    /// Unix seconds of first publication.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub published_at: Option<i64>,
    /// Unix seconds of the last edit, when it differs from publication.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub modified_at: Option<i64>,
    pub word_count: u32,
    pub reading_minutes: u32,
    pub blocks: Vec<ArticleBlock>,
}

/// One block of an article's body, in reading order.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ArticleBlock {
    Paragraph {
        text: ArticleText,
    },
    Heading {
        level: u8,
        text: ArticleText,
    },
    Quote {
        text: ArticleText,
    },
    /// A list entry. `number` counts runs of ordered entries at the same
    /// depth, starting from 1; it is 0 for an unordered entry.
    ListItem {
        ordered: bool,
        depth: u8,
        number: u32,
        text: ArticleText,
    },
    Media {
        items: Vec<ArticleMedia>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        caption: Option<String>,
    },
    /// An embedded post. `tweet` is present when the server could read it.
    Post {
        tweet_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tweet: Option<Box<Tweet>>,
    },
    Code {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        language: Option<String>,
        code: String,
    },
    Table {
        header: Vec<String>,
        rows: Vec<Vec<String>>,
    },
    Divider,
}

/// A run of text with its inline styling.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ArticleText {
    pub text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub spans: Vec<ArticleSpan>,
}

/// A styled stretch of an [`ArticleText`], in UTF-16 code units.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ArticleSpan {
    pub offset: u32,
    pub length: u32,
    pub style: ArticleSpanStyle,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ArticleSpanStyle {
    Bold,
    Italic,
    Strikethrough,
    Code,
    Link,
}

/// A picture or clip in an article. `video_url` is set for video and GIFs,
/// with `url` then holding the poster frame.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ArticleMedia {
    pub url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    #[serde(default)]
    pub is_gif: bool,
}

#[cfg(test)]
mod tests {
    use super::*;

    const FIXTURE: &str =
        include_str!("../../../UnragerKit/Tests/UnragerKitTests/Fixtures/article-view.json");

    #[test]
    fn shared_fixture_matches_the_wire_shape() {
        let raw: serde_json::Value = serde_json::from_str(FIXTURE).expect("fixture json");
        let view: ArticleView = serde_json::from_value(raw.clone()).expect("fixture decodes");
        assert_eq!(view.article.title, "How a wine glass learns to sing");
        assert_eq!(
            serde_json::to_value(&view.article).unwrap(),
            raw["article"],
            "the iOS fixture must be exactly what the server sends"
        );
        assert!(
            view.article
                .blocks
                .iter()
                .any(|b| matches!(b, ArticleBlock::Post { tweet: Some(_), .. }))
        );
    }
}
