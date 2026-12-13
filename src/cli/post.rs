use crate::api::{MediaFile, validate_set};
use crate::cli::common;
use crate::error::{Error, Result};
use crate::gql::GqlClient;
use crate::gql::endpoints::{self, BatchCompose};
use crate::gql::query_ids::Operation;
use crate::util::parse_tweet_ref;
use clap::Args as ClapArgs;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::time::Duration;

const MAX_WEIGHT: usize = 280;
const URL_WEIGHT: usize = 23;
const MAX_MEDIA: usize = 4;
const ALT_TEXT_MAX: usize = 1000;
const ALT_TEXT_PATH: &str = "/i/api/1.1/media/metadata/create.json";

#[derive(Debug, ClapArgs)]
pub struct Args {
    #[arg(
        help = "Thread file: a `## N` heading per post, its text, then `Media: a.jpg, b.jpg` \
                (paths beside the file, or `none`) and one `Alt:` line per image"
    )]
    pub file: PathBuf,

    #[arg(
        long,
        help = "Check every post and image and print the plan, without posting"
    )]
    pub dry_run: bool,

    #[arg(
        long,
        value_name = "ID_OR_URL",
        help = "Post under this post instead of starting a new thread (with --from, to finish one that stopped)"
    )]
    pub reply_to: Option<String>,

    #[arg(long, default_value_t = 1, value_name = "N", help = "Start at post N")]
    pub from: usize,

    #[arg(
        long,
        default_value_t = 4,
        value_name = "SECONDS",
        help = "Pause between posts"
    )]
    pub gap: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ThreadPost {
    pub number: usize,
    pub text: String,
    pub media: Vec<PathBuf>,
    pub alt: Vec<String>,
}

pub async fn run(args: Args) -> Result<()> {
    let source = std::fs::read_to_string(&args.file)
        .map_err(|e| Error::Config(format!("cannot read {}: {e}", args.file.display())))?;
    let base = args
        .file
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_default();
    let posts = parse_thread(&source, &base)?;
    let files = check_posts(&posts)?;
    let total = posts.len();
    if args.from == 0 || args.from > total {
        return Err(Error::Config(format!(
            "--from {} is outside the thread's {total} posts",
            args.from
        )));
    }
    if args.from > 1 && args.reply_to.is_none() {
        return Err(Error::Config(
            "--from past the first post needs --reply-to, the post to continue under".into(),
        ));
    }
    let reply_to = args.reply_to.as_deref().map(parse_tweet_ref).transpose()?;

    print_plan(&posts, args.from, reply_to.as_deref());
    if args.dry_run {
        println!("dry run: nothing was posted");
        return Ok(());
    }

    let client = common::build_gql_client().await?;
    client.warm_transaction_key().await;
    let handle = common::current_handle(&client).await?;
    println!("posting as @{handle}");

    let mut media_ids = Vec::with_capacity(total);
    for (post, post_files) in posts.iter().zip(&files) {
        if post.number < args.from {
            media_ids.push(Vec::new());
            continue;
        }
        media_ids.push(upload_post_media(&client, post, post_files).await?);
    }

    let mut previous = reply_to;
    for (post, ids) in posts.iter().zip(&media_ids) {
        if post.number < args.from {
            continue;
        }
        if post.number > args.from {
            tokio::time::sleep(Duration::from_secs(args.gap)).await;
        }
        let batch = batch_for(post.number, total, args.reply_to.is_some());
        let variables =
            endpoints::create_tweet_variables(&post.text, previous.as_deref(), ids, batch);
        let response = client
            .post(
                Operation::CreateTweet,
                &variables,
                &endpoints::create_tweet_features(),
            )
            .await
            .map_err(|e| stopped_at(post.number, &args, previous.as_deref(), e))?;
        let id = created_id(&response).ok_or_else(|| {
            stopped_at(
                post.number,
                &args,
                previous.as_deref(),
                Error::GraphqlShape(format!(
                    "X answered without a post id: {}",
                    truncate(&response.to_string(), 300)
                )),
            )
        })?;
        println!("{}/{total} https://x.com/{handle}/status/{id}", post.number);
        previous = Some(id);
    }
    Ok(())
}

/// Reads a thread file into its posts. Anything before the first `## `
/// heading is a preamble for the reader and never posted.
pub fn parse_thread(source: &str, base: &Path) -> Result<Vec<ThreadPost>> {
    let mut posts: Vec<ThreadPost> = Vec::new();
    let mut text_lines: Vec<&str> = Vec::new();
    let mut in_post = false;
    let mut text_done = false;

    for line in source.lines() {
        if let Some(heading) = line.strip_prefix("## ") {
            finish_post(&mut posts, &mut text_lines)?;
            let number = heading.trim().parse::<usize>().map_err(|_| {
                Error::Config(format!("heading `## {heading}` is not a post number"))
            })?;
            if number != posts.len() + 1 {
                return Err(Error::Config(format!(
                    "post `## {number}` is out of order: expected {}",
                    posts.len() + 1
                )));
            }
            posts.push(ThreadPost {
                number,
                text: String::new(),
                media: Vec::new(),
                alt: Vec::new(),
            });
            in_post = true;
            text_done = false;
            continue;
        }
        if !in_post {
            continue;
        }
        if let Some(list) = line.strip_prefix("Media:") {
            text_done = true;
            let post = posts.last_mut().expect("in_post implies a post");
            post.media = media_list(list, base);
            continue;
        }
        if let Some(alt) = line.strip_prefix("Alt:") {
            text_done = true;
            let post = posts.last_mut().expect("in_post implies a post");
            post.alt.push(alt.trim().to_string());
            continue;
        }
        if !text_done {
            text_lines.push(line);
        }
    }
    finish_post(&mut posts, &mut text_lines)?;

    if posts.is_empty() {
        return Err(Error::Config(
            "no posts found: each post starts with a `## 1`, `## 2`… heading".into(),
        ));
    }
    Ok(posts)
}

fn finish_post(posts: &mut [ThreadPost], text_lines: &mut Vec<&str>) -> Result<()> {
    if let Some(post) = posts.last_mut() {
        post.text = text_lines.join("\n").trim().to_string();
        if post.text.is_empty() && post.media.is_empty() {
            return Err(Error::Config(format!(
                "post {} has neither text nor media",
                post.number
            )));
        }
    }
    text_lines.clear();
    Ok(())
}

fn media_list(list: &str, base: &Path) -> Vec<PathBuf> {
    let list = list.trim();
    if list.is_empty() || list.eq_ignore_ascii_case("none") {
        return Vec::new();
    }
    list.split(',')
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .map(|p| base.join(p))
        .collect()
}

/// Checks every post against X's limits before anything is uploaded, so a
/// thread never stops half posted over a problem that was there from the
/// start, and returns each post's media files.
fn check_posts(posts: &[ThreadPost]) -> Result<Vec<Vec<MediaFile>>> {
    let mut problems = Vec::new();
    let mut files = Vec::with_capacity(posts.len());
    for post in posts {
        let weight = weighted_length(&post.text);
        if weight > MAX_WEIGHT {
            problems.push(format!(
                "post {} is {weight} of {MAX_WEIGHT} characters",
                post.number
            ));
        }
        if post.media.len() > MAX_MEDIA {
            problems.push(format!(
                "post {} has {} images; X takes {MAX_MEDIA}",
                post.number,
                post.media.len()
            ));
        }
        if !post.alt.is_empty() && post.alt.len() != post.media.len() {
            problems.push(format!(
                "post {} has {} Alt lines for {} images",
                post.number,
                post.alt.len(),
                post.media.len()
            ));
        }
        if let Some(long) = post.alt.iter().find(|a| a.chars().count() > ALT_TEXT_MAX) {
            problems.push(format!(
                "post {} has alt text of {} characters; X takes {ALT_TEXT_MAX}",
                post.number,
                long.chars().count()
            ));
        }
        let post_files: Vec<MediaFile> = post
            .media
            .iter()
            .filter_map(|path| match MediaFile::from_path(path) {
                Ok(file) => Some(file),
                Err(e) => {
                    problems.push(format!("post {}: {e}", post.number));
                    None
                }
            })
            .collect();
        if post_files.len() == post.media.len()
            && let Err(e) = validate_set(&post_files)
        {
            problems.push(format!("post {}: {e}", post.number));
        }
        files.push(post_files);
    }
    if problems.is_empty() {
        Ok(files)
    } else {
        Err(Error::Config(format!(
            "the thread is not ready:\n  {}",
            problems.join("\n  ")
        )))
    }
}

/// The length X counts toward its 280: a link is 23 whatever its length, and
/// a character outside Latin, the general punctuation block's common marks
/// and similar narrow scripts counts twice (CJK, emoji), as in twitter-text's
/// v3 weighting.
pub fn weighted_length(text: &str) -> usize {
    text.split_inclusive(char::is_whitespace)
        .map(|word| {
            let bare = word.trim_end();
            if bare.starts_with("https://") || bare.starts_with("http://") {
                URL_WEIGHT + (word.len() - bare.len())
            } else {
                word.chars().map(char_weight).sum()
            }
        })
        .sum()
}

fn char_weight(c: char) -> usize {
    match c as u32 {
        0..=4351 | 8192..=8205 | 8208..=8223 | 8242..=8247 => 1,
        _ => 2,
    }
}

fn batch_for(number: usize, total: usize, under_existing: bool) -> BatchCompose {
    if total == 1 {
        BatchCompose::Single
    } else if number == 1 && !under_existing {
        BatchCompose::First
    } else {
        BatchCompose::Subsequent
    }
}

async fn upload_post_media(
    client: &GqlClient,
    post: &ThreadPost,
    files: &[MediaFile],
) -> Result<Vec<String>> {
    let mut ids = Vec::with_capacity(files.len());
    for (index, file) in files.iter().enumerate() {
        let bytes = std::fs::read(&file.path)?;
        let id = client
            .upload_media_session(&bytes, &file.mime, file.category.as_api())
            .await?;
        if let Some(alt) = post.alt.get(index).filter(|a| !a.is_empty()) {
            client
                .post_json_1_1(
                    ALT_TEXT_PATH,
                    &json!({ "media_id": id, "alt_text": { "text": alt } }),
                )
                .await?;
        }
        println!(
            "uploaded {} for post {}",
            file.path.file_name().unwrap_or_default().to_string_lossy(),
            post.number
        );
        ids.push(id);
    }
    Ok(ids)
}

fn created_id(response: &Value) -> Option<String> {
    let result = response.pointer("/data/create_tweet/tweet_results/result")?;
    result
        .get("rest_id")
        .or_else(|| result.pointer("/legacy/id_str"))
        .or_else(|| result.pointer("/tweet/rest_id"))
        .and_then(Value::as_str)
        .map(str::to_string)
}

fn stopped_at(number: usize, args: &Args, previous: Option<&str>, error: Error) -> Error {
    let resume = match previous {
        Some(id) => format!(
            "resume with: unrager post {} --from {number} --reply-to {id}",
            args.file.display()
        ),
        None => "nothing was posted".to_string(),
    };
    Error::Config(format!("post {number} failed: {error}\n{resume}"))
}

fn print_plan(posts: &[ThreadPost], from: usize, reply_to: Option<&str>) {
    let total = posts.len();
    match reply_to {
        Some(id) => println!("{} posts under {id}", total + 1 - from),
        None => println!("a thread of {total} posts"),
    }
    for post in posts.iter().filter(|p| p.number >= from) {
        println!(
            "\n{}/{total}  {} of {MAX_WEIGHT}",
            post.number,
            weighted_length(&post.text)
        );
        println!("{}", post.text);
        for (index, path) in post.media.iter().enumerate() {
            let alt = post
                .alt
                .get(index)
                .map(String::as_str)
                .unwrap_or("(no alt text)");
            println!(
                "  [{}] {}",
                path.file_name().unwrap_or_default().to_string_lossy(),
                alt
            );
        }
    }
    println!();
}

fn truncate(s: &str, max: usize) -> String {
    match s.char_indices().nth(max) {
        Some((i, _)) => format!("{}…", &s[..i]),
        None => s.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = "# Title\n\nPreamble that is never posted.\n\n## 1\nFirst line.\n\nSecond paragraph.\n\nMedia: one.jpg\nAlt: The first picture.\n\n## 2\nOnly text, with a link https://example.com/a/very/long/path/that/counts/as/twenty/three\n\nMedia: none\n\n## 3\nTwo pictures.\n\nMedia: a.png, b.png\nAlt: A\nAlt: B\n";

    #[test]
    fn parses_posts_media_and_alt_text() {
        let posts = parse_thread(SAMPLE, Path::new("/dir")).unwrap();
        assert_eq!(posts.len(), 3);
        assert_eq!(posts[0].text, "First line.\n\nSecond paragraph.");
        assert_eq!(posts[0].media, vec![PathBuf::from("/dir/one.jpg")]);
        assert_eq!(posts[0].alt, vec!["The first picture."]);
        assert!(posts[1].media.is_empty());
        assert!(posts[1].text.starts_with("Only text"));
        assert_eq!(
            posts[2].media,
            vec![PathBuf::from("/dir/a.png"), PathBuf::from("/dir/b.png")]
        );
        assert_eq!(posts[2].alt, vec!["A", "B"]);
    }

    #[test]
    fn refuses_posts_out_of_order() {
        let err = parse_thread("## 1\na\n## 3\nb\n", Path::new("/")).unwrap_err();
        assert!(err.to_string().contains("out of order"));
    }

    #[test]
    fn refuses_a_file_without_posts() {
        assert!(parse_thread("# just a title\n", Path::new("/")).is_err());
    }

    #[test]
    fn refuses_an_empty_post() {
        assert!(parse_thread("## 1\n\n## 2\nb\n", Path::new("/")).is_err());
    }

    #[test]
    fn a_link_counts_as_twenty_three() {
        assert_eq!(
            weighted_length("https://apps.apple.com/app/id6791660932"),
            23
        );
        assert_eq!(weighted_length("see https://example.com/x now"), 4 + 23 + 4);
        assert_eq!(weighted_length("go\nhttps://example.com/x"), 3 + 23);
    }

    #[test]
    fn wide_characters_count_twice() {
        assert_eq!(weighted_length("abc"), 3);
        assert_eq!(weighted_length("日本"), 4);
        assert_eq!(weighted_length("ok 👍"), 5);
        assert_eq!(weighted_length("Finnish: äö"), 11);
    }

    #[test]
    fn the_first_post_of_a_new_thread_opens_the_batch() {
        assert_eq!(batch_for(1, 1, false), BatchCompose::Single);
        assert_eq!(batch_for(1, 8, false), BatchCompose::First);
        assert_eq!(batch_for(2, 8, false), BatchCompose::Subsequent);
        assert_eq!(batch_for(1, 8, true), BatchCompose::Subsequent);
    }

    #[test]
    fn reads_the_id_of_the_created_post() {
        let response = json!({"data": {"create_tweet": {"tweet_results": {"result": {"rest_id": "123", "legacy": {"id_str": "123"}}}}}});
        assert_eq!(created_id(&response).as_deref(), Some("123"));
        let legacy_only = json!({"data": {"create_tweet": {"tweet_results": {"result": {"legacy": {"id_str": "9"}}}}}});
        assert_eq!(created_id(&legacy_only).as_deref(), Some("9"));
        assert_eq!(
            created_id(&json!({"data": {"create_tweet": {"tweet_results": {}}}})),
            None
        );
    }

    #[test]
    fn check_reports_every_problem_at_once() {
        let long = "x".repeat(281);
        let posts = vec![ThreadPost {
            number: 1,
            text: long,
            media: vec![PathBuf::from("/nonexistent/a.jpg")],
            alt: vec!["a".into(), "b".into()],
        }];
        let message = check_posts(&posts).unwrap_err().to_string();
        assert!(message.contains("281 of 280"));
        assert!(message.contains("2 Alt lines for 1 images"));
        assert!(message.contains("a.jpg"));
    }
}
