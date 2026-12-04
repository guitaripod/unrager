use serde_json::{Map, Value};
use std::collections::HashMap;
use unrager_model::{
    Article, ArticleBlock, ArticleMedia, ArticleSpan, ArticleSpanStyle, ArticleText,
};

/// Words a reader gets through in a minute of Latin-script prose.
const WORDS_PER_MINUTE: f64 = 230.0;
/// Characters a reader gets through in a minute of Chinese, Japanese or Korean.
const CJK_CHARS_PER_MINUTE: f64 = 500.0;
/// Seconds a reader spends on each picture or clip.
const SECONDS_PER_MEDIA: f64 = 5.0;
/// The highest bitrate picked for an inline clip, which plays in a column
/// and not full screen.
const INLINE_VIDEO_BITRATE: u64 = 2_500_000;

/// The article on a `TweetResultByRestId` answer asked for with
/// `withArticleRichContentState`, or `None` when the post carries none or X
/// left its body out.
pub fn parse_article_response(response: &Value) -> Option<Article> {
    let result = response.pointer("/data/tweetResult/result")?;
    let tweet = result.get("tweet").unwrap_or(result);
    let article = tweet.pointer("/article/article_results/result")?;
    parse_article(article)
}

/// An `article_results.result` object read into an [`Article`]. `None` when
/// it has no `content_state`, which X sends only when the rich body was
/// asked for.
pub fn parse_article(article: &Value) -> Option<Article> {
    let id = article.get("rest_id").and_then(Value::as_str)?.to_string();
    let content = article.get("content_state")?;
    let media = media_by_id(article);
    let entities = entity_map(content);
    let blocks = content
        .get("blocks")
        .and_then(Value::as_array)
        .map(|raw| build_blocks(raw, &entities, &media))
        .unwrap_or_default();
    let (word_count, reading_minutes) = reading_time(&blocks);
    let published_at = article
        .pointer("/metadata/first_published_at_secs")
        .and_then(Value::as_i64);
    let modified_at = article
        .pointer("/lifecycle_state/modified_at_secs")
        .and_then(Value::as_i64)
        .filter(|modified| Some(*modified) != published_at);
    Some(Article {
        id,
        title: string_at(article, "title"),
        preview_text: string_at(article, "preview_text"),
        cover: article
            .pointer("/cover_media/media_info")
            .and_then(media_from_info),
        published_at,
        modified_at,
        word_count,
        reading_minutes,
        blocks,
    })
}

/// The article as plain text with Markdown-style headings and bullets, the
/// shape a language model reads best.
pub fn plain_text(article: &Article) -> String {
    let mut out = format!("# {}\n\n", article.title);
    for block in &article.blocks {
        match block {
            ArticleBlock::Paragraph { text } => push_line(&mut out, "", &text.text),
            ArticleBlock::Heading { level, text } => {
                let marks = "#".repeat(usize::from(*level) + 1);
                push_line(&mut out, &format!("{marks} "), &text.text);
            }
            ArticleBlock::Quote { text } => push_line(&mut out, "> ", &text.text),
            ArticleBlock::ListItem {
                ordered,
                depth,
                number,
                text,
            } => {
                let indent = "  ".repeat(usize::from(*depth));
                let marker = if *ordered {
                    format!("{indent}{number}. ")
                } else {
                    format!("{indent}- ")
                };
                push_line(&mut out, &marker, &text.text);
            }
            ArticleBlock::Media {
                caption: Some(caption),
                ..
            } => push_line(&mut out, "[Picture] ", caption),
            ArticleBlock::Post {
                tweet: Some(tweet), ..
            } => push_line(
                &mut out,
                &format!("[Embedded post by @{}] ", tweet.author.handle),
                &tweet.text,
            ),
            ArticleBlock::Code { code, .. } => {
                out.push_str("```\n");
                out.push_str(code);
                out.push_str("\n```\n\n");
            }
            ArticleBlock::Table { header, rows } => {
                push_line(&mut out, "", &header.join(" | "));
                for row in rows {
                    push_line(&mut out, "", &row.join(" | "));
                }
            }
            ArticleBlock::Media { .. } | ArticleBlock::Post { .. } | ArticleBlock::Divider => {}
        }
    }
    out.trim_end().to_string()
}

fn push_line(out: &mut String, prefix: &str, text: &str) {
    out.push_str(prefix);
    out.push_str(text.trim());
    out.push_str("\n\n");
}

fn string_at(value: &Value, key: &str) -> String {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(crate::parse::tweet::decode_html_entities)
        .unwrap_or_default()
}

/// `entityMap` keyed by its string key. X sends a list of `{key, value}`
/// pairs; the stock Draft.js shape, an object keyed the same way, is read too.
fn entity_map(content: &Value) -> HashMap<String, Value> {
    match content.get("entityMap") {
        Some(Value::Array(list)) => list
            .iter()
            .filter_map(|entry| {
                let key = match entry.get("key")? {
                    Value::String(key) => key.clone(),
                    Value::Number(key) => key.to_string(),
                    _ => return None,
                };
                Some((key, entry.get("value")?.clone()))
            })
            .collect(),
        Some(Value::Object(map)) => map.iter().map(|(k, v)| (k.clone(), v.clone())).collect(),
        _ => HashMap::new(),
    }
}

fn media_by_id(article: &Value) -> HashMap<String, ArticleMedia> {
    article
        .get("media_entities")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|entity| {
            let id = entity.get("media_id").and_then(Value::as_str)?;
            let media = media_from_info(entity.get("media_info")?)?;
            Some((id.to_string(), media))
        })
        .collect()
}

/// A `media_info` object as an [`ArticleMedia`]: a picture as it is, a clip
/// as its poster frame plus the MP4 that suits an inline player.
fn media_from_info(info: &Value) -> Option<ArticleMedia> {
    let typename = info.get("__typename").and_then(Value::as_str).unwrap_or("");
    let picture = match typename {
        "ApiVideo" | "ApiGif" => info.get("preview_image")?,
        _ => info,
    };
    let url = picture.get("original_img_url").and_then(Value::as_str)?;
    let dimension = |key: &str| {
        picture
            .get(key)
            .and_then(Value::as_u64)
            .and_then(|v| u32::try_from(v).ok())
    };
    let video_url = matches!(typename, "ApiVideo" | "ApiGif")
        .then(|| inline_variant(info))
        .flatten();
    Some(ArticleMedia {
        url: url.to_string(),
        width: dimension("original_img_width"),
        height: dimension("original_img_height"),
        video_url,
        duration_ms: info.get("duration_millis").and_then(Value::as_u64),
        is_gif: typename == "ApiGif",
    })
}

/// The best MP4 at or under [`INLINE_VIDEO_BITRATE`], else the smallest one.
fn inline_variant(info: &Value) -> Option<String> {
    let mut mp4s: Vec<(u64, &str)> = info
        .get("variants")
        .and_then(Value::as_array)?
        .iter()
        .filter(|v| v.get("content_type").and_then(Value::as_str) == Some("video/mp4"))
        .filter_map(|v| {
            let url = v.get("url").and_then(Value::as_str)?;
            Some((v.get("bit_rate").and_then(Value::as_u64).unwrap_or(0), url))
        })
        .collect();
    mp4s.sort_by_key(|(rate, _)| *rate);
    mp4s.iter()
        .rev()
        .find(|(rate, _)| *rate <= INLINE_VIDEO_BITRATE)
        .or_else(|| mp4s.first())
        .map(|(_, url)| (*url).to_string())
}

fn build_blocks(
    raw: &[Value],
    entities: &HashMap<String, Value>,
    media: &HashMap<String, ArticleMedia>,
) -> Vec<ArticleBlock> {
    let mut blocks = Vec::new();
    let mut numbering: Vec<u32> = Vec::new();
    for block in raw {
        let kind = block
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("unstyled");
        let is_list = kind.ends_with("list-item");
        if !is_list {
            numbering.clear();
        }
        let text = || styled_text(block, entities);
        let built = match kind {
            "header-one" => Some(ArticleBlock::Heading {
                level: 1,
                text: text(),
            }),
            "header-two" => Some(ArticleBlock::Heading {
                level: 2,
                text: text(),
            }),
            "header-three" | "header-four" | "header-five" | "header-six" => {
                Some(ArticleBlock::Heading {
                    level: 3,
                    text: text(),
                })
            }
            "blockquote" => Some(ArticleBlock::Quote { text: text() }),
            "unordered-list-item" | "ordered-list-item" => {
                let ordered = kind == "ordered-list-item";
                let depth = block
                    .get("depth")
                    .and_then(Value::as_u64)
                    .map_or(0, |d| d.min(4) as u8);
                Some(list_item(&mut numbering, ordered, depth, text()))
            }
            "code-block" => Some(ArticleBlock::Code {
                language: None,
                code: block
                    .get("text")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
            }),
            "atomic" => atomic_block(block, entities, media),
            _ => Some(ArticleBlock::Paragraph { text: text() }),
        };
        if let Some(built) = built.filter(|b| !is_blank(b)) {
            blocks.push(built);
        }
    }
    blocks
}

fn list_item(
    numbering: &mut Vec<u32>,
    ordered: bool,
    depth: u8,
    text: ArticleText,
) -> ArticleBlock {
    let level = usize::from(depth);
    numbering.truncate(level + 1);
    numbering.resize(level + 1, 0);
    let number = if ordered {
        numbering[level] += 1;
        numbering[level]
    } else {
        numbering[level] = 0;
        0
    };
    ArticleBlock::ListItem {
        ordered,
        depth,
        number,
        text,
    }
}

fn is_blank(block: &ArticleBlock) -> bool {
    match block {
        ArticleBlock::Paragraph { text }
        | ArticleBlock::Heading { text, .. }
        | ArticleBlock::Quote { text } => text.text.trim().is_empty(),
        ArticleBlock::Media { items, .. } => items.is_empty(),
        ArticleBlock::Code { code, .. } => code.trim().is_empty(),
        _ => false,
    }
}

fn atomic_block(
    block: &Value,
    entities: &HashMap<String, Value>,
    media: &HashMap<String, ArticleMedia>,
) -> Option<ArticleBlock> {
    let key = block.pointer("/entityRanges/0/key").map(|key| match key {
        Value::String(key) => key.clone(),
        other => other.to_string(),
    })?;
    let entity = entities.get(&key)?;
    let data = entity.get("data").unwrap_or(&Value::Null);
    match entity.get("type").and_then(Value::as_str)? {
        "MEDIA" => {
            let items = data
                .get("mediaItems")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|item| {
                    let id = match item.get("mediaId")? {
                        Value::String(id) => id.clone(),
                        other => other.to_string(),
                    };
                    media.get(&id).cloned()
                })
                .collect();
            let caption = data
                .get("caption")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|c| !c.is_empty())
                .map(str::to_string);
            Some(ArticleBlock::Media { items, caption })
        }
        "TWEET" => {
            let tweet_id = match data.get("tweetId")? {
                Value::String(id) => id.clone(),
                other => other.to_string(),
            };
            Some(ArticleBlock::Post {
                tweet_id,
                tweet: None,
            })
        }
        "MARKDOWN" => data
            .get("markdown")
            .and_then(Value::as_str)
            .and_then(markdown_block),
        "DIVIDER" => Some(ArticleBlock::Divider),
        _ => None,
    }
}

/// A Markdown entity as a block: a fenced code block, a pipe table, or, for
/// anything else, its text as a paragraph.
pub fn markdown_block(markdown: &str) -> Option<ArticleBlock> {
    let trimmed = markdown.trim_matches(|c: char| c == '\n' || c == '\r');
    if trimmed.trim().is_empty() {
        return None;
    }
    if let Some(code) = fenced_code(trimmed) {
        return Some(code);
    }
    if let Some(table) = pipe_table(trimmed) {
        return Some(table);
    }
    Some(ArticleBlock::Paragraph {
        text: ArticleText {
            text: trimmed.trim().to_string(),
            spans: Vec::new(),
        },
    })
}

fn fenced_code(markdown: &str) -> Option<ArticleBlock> {
    let body = markdown.trim();
    let rest = body.strip_prefix("```")?;
    let (info, code) = rest.split_once('\n').unwrap_or((rest, ""));
    let code = code.trim_end();
    let code = code
        .strip_suffix("```")
        .unwrap_or(code)
        .trim_end_matches('\n');
    let language = info.trim();
    Some(ArticleBlock::Code {
        language: (!language.is_empty()).then(|| language.to_string()),
        code: code.to_string(),
    })
}

fn pipe_table(markdown: &str) -> Option<ArticleBlock> {
    let lines: Vec<&str> = markdown
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect();
    if lines.len() < 2 || !lines.iter().all(|l| l.starts_with('|')) {
        return None;
    }
    let is_rule = |line: &str| {
        line.chars()
            .all(|c| matches!(c, '|' | '-' | ':' | ' ' | '\t'))
            && line.contains('-')
    };
    if !is_rule(lines[1]) {
        return None;
    }
    let cells = |line: &str| -> Vec<String> {
        line.trim()
            .trim_start_matches('|')
            .trim_end_matches('|')
            .split('|')
            .map(|c| c.trim().replace("**", "").replace('`', ""))
            .collect()
    };
    let header = cells(lines[0]);
    let rows = lines[2..]
        .iter()
        .filter(|l| !is_rule(l))
        .map(|l| {
            let mut row = cells(l);
            row.resize(header.len(), String::new());
            row
        })
        .collect();
    Some(ArticleBlock::Table { header, rows })
}

fn styled_text(block: &Value, entities: &HashMap<String, Value>) -> ArticleText {
    let text = block
        .get("text")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let limit = text.encode_utf16().count() as u32;
    let mut spans = Vec::new();
    for range in block
        .get("inlineStyleRanges")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let style = match range
            .get("style")
            .and_then(Value::as_str)
            .map(str::to_ascii_lowercase)
            .as_deref()
        {
            Some("bold") => ArticleSpanStyle::Bold,
            Some("italic") => ArticleSpanStyle::Italic,
            Some("strikethrough") => ArticleSpanStyle::Strikethrough,
            Some("code") => ArticleSpanStyle::Code,
            _ => continue,
        };
        if let Some(span) = span(range, limit, style, None) {
            spans.push(span);
        }
    }
    for range in block
        .get("entityRanges")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let key = match range.get("key") {
            Some(Value::String(key)) => key.clone(),
            Some(other) => other.to_string(),
            None => continue,
        };
        let Some(entity) = entities.get(&key) else {
            continue;
        };
        if let Some(url) = entity_link(entity) {
            if let Some(span) = span(range, limit, ArticleSpanStyle::Link, Some(url)) {
                spans.push(span);
            }
        }
    }
    add_bare_links(block, limit, &mut spans);
    ArticleText { text, spans }
}

/// The address a text entity links to: a link's URL, or a mention's profile.
fn entity_link(entity: &Value) -> Option<String> {
    let data = entity.get("data").and_then(Value::as_object);
    let field = |data: Option<&Map<String, Value>>, key: &str| {
        data.and_then(|d| d.get(key))
            .and_then(Value::as_str)
            .map(str::to_string)
    };
    match entity.get("type").and_then(Value::as_str)? {
        "LINK" => field(data, "url"),
        "MENTION" => field(data, "screen_name")
            .or_else(|| field(data, "screenName"))
            .map(|handle| format!("https://x.com/{}", handle.trim_start_matches('@'))),
        _ => None,
    }
}

/// Links X found in a block's text (`data.urls`) that no link entity covers.
fn add_bare_links(block: &Value, limit: u32, spans: &mut Vec<ArticleSpan>) {
    let Some(urls) = block.pointer("/data/urls").and_then(Value::as_array) else {
        return;
    };
    for url in urls {
        let (Some(from), Some(to), Some(text)) = (
            url.get("fromIndex").and_then(Value::as_u64),
            url.get("toIndex").and_then(Value::as_u64),
            url.get("text").and_then(Value::as_str),
        ) else {
            continue;
        };
        let (from, to) = (from as u32, (to as u32).min(limit));
        if to <= from {
            continue;
        }
        let covered = spans.iter().any(|s| {
            s.style == ArticleSpanStyle::Link && s.offset < to && s.offset + s.length > from
        });
        if covered {
            continue;
        }
        let target = if text.starts_with("http://") || text.starts_with("https://") {
            text.to_string()
        } else {
            format!("https://{text}")
        };
        spans.push(ArticleSpan {
            offset: from,
            length: to - from,
            style: ArticleSpanStyle::Link,
            url: Some(target),
        });
    }
}

fn span(
    range: &Value,
    limit: u32,
    style: ArticleSpanStyle,
    url: Option<String>,
) -> Option<ArticleSpan> {
    let offset = u32::try_from(range.get("offset")?.as_u64()?).ok()?;
    let length = u32::try_from(range.get("length")?.as_u64()?).ok()?;
    if offset >= limit || length == 0 {
        return None;
    }
    Some(ArticleSpan {
        offset,
        length: length.min(limit - offset),
        style,
        url,
    })
}

/// Words in the article and the whole minutes it takes to read, never under
/// one: Latin-script words at [`WORDS_PER_MINUTE`], CJK characters at
/// [`CJK_CHARS_PER_MINUTE`], plus a few seconds per picture or clip.
fn reading_time(blocks: &[ArticleBlock]) -> (u32, u32) {
    let mut words = 0u32;
    let mut cjk = 0u32;
    let mut media = 0u32;
    let mut count = |text: &str| {
        let (w, c) = count_words(text);
        words += w;
        cjk += c;
    };
    for block in blocks {
        match block {
            ArticleBlock::Paragraph { text }
            | ArticleBlock::Heading { text, .. }
            | ArticleBlock::Quote { text }
            | ArticleBlock::ListItem { text, .. } => count(&text.text),
            ArticleBlock::Code { code, .. } => count(code),
            ArticleBlock::Table { header, rows } => {
                header
                    .iter()
                    .chain(rows.iter().flatten())
                    .for_each(|c| count(c));
            }
            ArticleBlock::Media { items, caption } => {
                media += items.len() as u32;
                if let Some(caption) = caption {
                    count(caption);
                }
            }
            ArticleBlock::Post { .. } => media += 1,
            ArticleBlock::Divider => {}
        }
    }
    let minutes = f64::from(words) / WORDS_PER_MINUTE
        + f64::from(cjk) / CJK_CHARS_PER_MINUTE
        + f64::from(media) * SECONDS_PER_MEDIA / 60.0;
    (words + cjk, (minutes.ceil() as u32).max(1))
}

/// Latin-script words and CJK characters in `text`.
fn count_words(text: &str) -> (u32, u32) {
    let mut words = 0;
    let mut cjk = 0;
    let mut in_word = false;
    for c in text.chars() {
        if is_cjk(c) {
            cjk += 1;
            in_word = false;
        } else if c.is_alphanumeric() {
            if !in_word {
                words += 1;
            }
            in_word = true;
        } else if c.is_whitespace() {
            in_word = false;
        }
    }
    (words, cjk)
}

fn is_cjk(c: char) -> bool {
    matches!(c as u32,
        0x3040..=0x30FF | 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xAC00..=0xD7AF | 0xF900..=0xFAFF)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn response(content: Value, media: Value) -> Value {
        json!({"data": {"tweetResult": {"result": {
            "__typename": "Tweet",
            "rest_id": "100",
            "article": {"article_results": {"result": {
                "rest_id": "900",
                "title": "Ships &amp; harbours",
                "preview_text": "A short look",
                "cover_media": {"media_info": {
                    "__typename": "ApiImage",
                    "original_img_url": "https://pbs.twimg.com/media/cover.jpg",
                    "original_img_width": 1600,
                    "original_img_height": 900
                }},
                "metadata": {"first_published_at_secs": 1_700_000_000},
                "lifecycle_state": {"modified_at_secs": 1_700_000_000},
                "media_entities": media,
                "content_state": content
            }}}
        }}}})
    }

    fn block(kind: &str, text: &str) -> Value {
        json!({"type": kind, "text": text, "data": {}, "entityRanges": [], "inlineStyleRanges": [], "key": "k"})
    }

    #[test]
    fn reads_title_cover_and_dates() {
        let article = parse_article_response(&response(
            json!({"blocks": [block("unstyled", "Hello there")], "entityMap": []}),
            json!([]),
        ))
        .expect("article");
        assert_eq!(article.id, "900");
        assert_eq!(article.title, "Ships & harbours");
        let cover = article.cover.expect("cover");
        assert_eq!(cover.width, Some(1600));
        assert_eq!(article.published_at, Some(1_700_000_000));
        assert_eq!(article.modified_at, None, "unchanged since publication");
        assert_eq!(article.reading_minutes, 1);
    }

    #[test]
    fn none_without_rich_content() {
        let mut r = response(json!({}), json!([]));
        r.pointer_mut("/data/tweetResult/result/article/article_results/result")
            .and_then(Value::as_object_mut)
            .unwrap()
            .remove("content_state");
        assert!(parse_article_response(&r).is_none());
    }

    #[test]
    fn reads_post_wrapped_in_visibility_results() {
        let inner = response(
            json!({"blocks": [block("unstyled", "x")], "entityMap": []}),
            json!([]),
        );
        let wrapped = json!({"data": {"tweetResult": {"result": {
            "__typename": "TweetWithVisibilityResults",
            "tweet": inner.pointer("/data/tweetResult/result").unwrap().clone()
        }}}});
        assert!(parse_article_response(&wrapped).is_some());
    }

    #[test]
    fn maps_block_kinds_and_drops_blank_paragraphs() {
        let article = parse_article_response(&response(
            json!({"blocks": [
                block("header-one", "Big"),
                block("header-two", "Smaller"),
                block("unstyled", "   "),
                block("blockquote", "Said"),
                block("unstyled", "Body")
            ], "entityMap": []}),
            json!([]),
        ))
        .unwrap();
        assert_eq!(article.blocks.len(), 4);
        assert!(matches!(
            &article.blocks[0],
            ArticleBlock::Heading { level: 1, .. }
        ));
        assert!(matches!(
            &article.blocks[1],
            ArticleBlock::Heading { level: 2, .. }
        ));
        assert!(matches!(&article.blocks[2], ArticleBlock::Quote { .. }));
    }

    #[test]
    fn numbers_ordered_lists_per_run_and_depth() {
        let mut nested = block("ordered-list-item", "a1");
        nested["depth"] = json!(1);
        let article = parse_article_response(&response(
            json!({"blocks": [
                block("ordered-list-item", "one"),
                nested.clone(),
                nested,
                block("ordered-list-item", "two"),
                block("unstyled", "break"),
                block("ordered-list-item", "again"),
                block("unordered-list-item", "dot")
            ], "entityMap": []}),
            json!([]),
        ))
        .unwrap();
        let numbers: Vec<(u8, u32)> = article
            .blocks
            .iter()
            .filter_map(|b| match b {
                ArticleBlock::ListItem { depth, number, .. } => Some((*depth, *number)),
                _ => None,
            })
            .collect();
        assert_eq!(
            numbers,
            vec![(0, 1), (1, 1), (1, 2), (0, 2), (0, 1), (0, 0)]
        );
    }

    #[test]
    fn styles_and_links_keep_utf16_offsets() {
        let mut b = block("unstyled", "😀 bold and link");
        b["inlineStyleRanges"] = json!([{"offset": 3, "length": 4, "style": "Bold"}, {"offset": 0, "length": 99, "style": "Italic"}]);
        b["entityRanges"] =
            json!([{"key": 0, "offset": 12, "length": 4}, {"key": 1, "offset": 0, "length": 2}]);
        let article = parse_article_response(&response(
            json!({"blocks": [b], "entityMap": [
                {"key": "0", "value": {"type": "LINK", "data": {"url": "https://example.com"}}},
                {"key": "1", "value": {"type": "TWEMOJI", "data": {"url": "https://abs.twimg.com/emoji/v2/svg/1f600.svg"}}}
            ]}),
            json!([]),
        ))
        .unwrap();
        let ArticleBlock::Paragraph { text } = &article.blocks[0] else {
            panic!("paragraph");
        };
        let bold = &text.spans[0];
        assert_eq!(
            (bold.offset, bold.length, bold.style),
            (3, 4, ArticleSpanStyle::Bold)
        );
        let italic = &text.spans[1];
        assert_eq!(italic.length, 16, "clamped to the text's UTF-16 length");
        let link = &text.spans[2];
        assert_eq!(link.style, ArticleSpanStyle::Link);
        assert_eq!(link.url.as_deref(), Some("https://example.com"));
        assert_eq!(text.spans.len(), 3, "twemoji ranges carry no style");
    }

    #[test]
    fn bare_links_fill_in_where_no_entity_covers() {
        let mut b = block("unstyled", "see example.org and https://a.b");
        b["data"] = json!({"urls": [
            {"fromIndex": 4, "toIndex": 15, "text": "example.org"},
            {"fromIndex": 20, "toIndex": 31, "text": "https://a.b"}
        ]});
        b["entityRanges"] = json!([{"key": 0, "offset": 20, "length": 11}]);
        let article = parse_article_response(&response(
            json!({"blocks": [b], "entityMap": [
                {"key": "0", "value": {"type": "LINK", "data": {"url": "https://a.b"}}}
            ]}),
            json!([]),
        ))
        .unwrap();
        let ArticleBlock::Paragraph { text } = &article.blocks[0] else {
            panic!()
        };
        let links: Vec<_> = text.spans.iter().filter_map(|s| s.url.as_deref()).collect();
        assert_eq!(links, vec!["https://a.b", "https://example.org"]);
    }

    #[test]
    fn atomic_media_post_markdown_and_divider() {
        let atomic = |key: u32| {
            let mut b = block("atomic", " ");
            b["entityRanges"] = json!([{"key": key, "offset": 0, "length": 1}]);
            b
        };
        let article = parse_article_response(&response(
            json!({"blocks": [atomic(0), atomic(1), atomic(2), atomic(3), atomic(4), atomic(5)], "entityMap": [
                {"key": "0", "value": {"type": "MEDIA", "data": {"caption": " A ship ", "mediaItems": [{"mediaId": "11"}, {"mediaId": "missing"}]}}},
                {"key": "1", "value": {"type": "TWEET", "data": {"tweetId": "4242"}}},
                {"key": "2", "value": {"type": "MARKDOWN", "data": {"markdown": "```rust\nfn main() {}\n```"}}},
                {"key": "3", "value": {"type": "MARKDOWN", "data": {"markdown": "\n| A | **B** |\n|---|:--:|\n| 1 | 2 |\n| 3 |\n"}}},
                {"key": "4", "value": {"type": "DIVIDER", "data": {}}},
                {"key": "5", "value": {"type": "MEDIA", "data": {"mediaItems": [{"mediaId": "12"}]}}}
            ]}),
            json!([
                {"media_id": "11", "media_info": {"__typename": "ApiImage", "original_img_url": "https://pbs.twimg.com/media/a.jpg", "original_img_width": 10, "original_img_height": 5}},
                {"media_id": "12", "media_info": {"__typename": "ApiVideo", "duration_millis": 4200,
                    "preview_image": {"original_img_url": "https://pbs.twimg.com/thumb.jpg", "original_img_width": 1280, "original_img_height": 720},
                    "variants": [
                        {"content_type": "application/x-mpegURL", "url": "https://video.twimg.com/pl.m3u8"},
                        {"content_type": "video/mp4", "bit_rate": 10_368_000, "url": "https://video.twimg.com/big.mp4"},
                        {"content_type": "video/mp4", "bit_rate": 2_176_000, "url": "https://video.twimg.com/mid.mp4"},
                        {"content_type": "video/mp4", "bit_rate": 256_000, "url": "https://video.twimg.com/small.mp4"}
                    ]}}
            ]),
        ))
        .unwrap();
        let ArticleBlock::Media { items, caption } = &article.blocks[0] else {
            panic!("media")
        };
        assert_eq!(items.len(), 1);
        assert_eq!(caption.as_deref(), Some("A ship"));
        assert!(
            matches!(&article.blocks[1], ArticleBlock::Post { tweet_id, .. } if tweet_id == "4242")
        );
        assert_eq!(
            article.blocks[2],
            ArticleBlock::Code {
                language: Some("rust".into()),
                code: "fn main() {}".into()
            }
        );
        assert_eq!(
            article.blocks[3],
            ArticleBlock::Table {
                header: vec!["A".into(), "B".into()],
                rows: vec![
                    vec!["1".into(), "2".into()],
                    vec!["3".into(), String::new()]
                ]
            }
        );
        assert_eq!(article.blocks[4], ArticleBlock::Divider);
        let ArticleBlock::Media { items, .. } = &article.blocks[5] else {
            panic!("video")
        };
        assert_eq!(
            items[0].video_url.as_deref(),
            Some("https://video.twimg.com/mid.mp4")
        );
        assert_eq!(items[0].url, "https://pbs.twimg.com/thumb.jpg");
        assert_eq!(items[0].duration_ms, Some(4200));
    }

    #[test]
    fn plain_markdown_becomes_a_paragraph() {
        assert_eq!(
            markdown_block("just *some* words"),
            Some(ArticleBlock::Paragraph {
                text: ArticleText {
                    text: "just *some* words".into(),
                    spans: vec![]
                }
            })
        );
        assert_eq!(markdown_block("\n\n"), None);
    }

    #[test]
    fn reading_time_counts_latin_words_and_cjk_characters() {
        let long = "word ".repeat(460);
        let article = parse_article_response(&response(
            json!({"blocks": [block("unstyled", &long), block("unstyled", &"字".repeat(500))], "entityMap": []}),
            json!([]),
        ))
        .unwrap();
        assert_eq!(article.word_count, 960);
        assert_eq!(article.reading_minutes, 3);
    }

    #[test]
    fn plain_text_reads_like_markdown() {
        let article = parse_article_response(&response(
            json!({"blocks": [block("header-one", "Intro"), block("unordered-list-item", "point"), block("unstyled", "End.")], "entityMap": []}),
            json!([]),
        ))
        .unwrap();
        assert_eq!(
            plain_text(&article),
            "# Ships & harbours\n\n## Intro\n\n- point\n\nEnd."
        );
    }
}
