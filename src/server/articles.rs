use crate::error::{Error, Result};
use crate::gql::endpoints;
use crate::gql::query_ids::Operation;
use crate::parse::article as parse_article;
use crate::parse::tweet as parse_tweet;
use crate::server::state::{AppState, tweet_unavailability};
use futures::StreamExt;
use std::num::NonZeroUsize;
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};
use unrager_model::{ArticleBlock, ArticleView};

/// Articles kept after a read, so the summary that follows (or a reopen)
/// doesn't ask X again.
const CACHED_ARTICLES: NonZeroUsize = NonZeroUsize::new(32).unwrap();
/// How long a kept article is served before X is asked again, so counts and
/// edits stay close to current.
const ARTICLE_TTL: Duration = Duration::from_secs(10 * 60);
/// Embedded posts read per article; the rest render as links.
const EMBEDDED_POSTS: usize = 24;
/// Embedded posts read from X at once.
const EMBED_FETCHES: usize = 4;

/// Recently read articles by the id of the post carrying them.
pub struct ArticleCache(Mutex<lru::LruCache<String, (Instant, ArticleView)>>);

impl Default for ArticleCache {
    fn default() -> Self {
        Self(Mutex::new(lru::LruCache::new(CACHED_ARTICLES)))
    }
}

impl ArticleCache {
    fn get(&self, id: &str) -> Option<ArticleView> {
        let mut cache = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        match cache.get(id) {
            Some((at, view)) if at.elapsed() < ARTICLE_TTL => Some(view.clone()),
            Some(_) => {
                cache.pop(id);
                None
            }
            None => None,
        }
    }

    fn put(&self, id: &str, view: &ArticleView) {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .put(id.to_string(), (Instant::now(), view.clone()));
    }
}

/// The article carried by post `tweet_id`, with its embedded posts read.
/// `NotFound` when the post carries no article.
pub async fn article(state: &AppState, tweet_id: &str) -> Result<ArticleView> {
    if let Some(view) = state.articles.get(tweet_id) {
        return Ok(view);
    }
    let response = state
        .gql
        .get_with_toggles(
            Operation::TweetResultByRestId,
            &endpoints::tweet_by_rest_id_variables(tweet_id),
            &endpoints::tweet_read_features(),
            &endpoints::article_field_toggles(),
        )
        .await?;
    if let Some(gone) = tweet_unavailability(&response) {
        return Err(gone);
    }
    let mut tweet = parse_tweet::parse_tweet_result_by_rest_id(&response)?;
    let mut article = parse_article::parse_article_response(&response)
        .ok_or_else(|| Error::NotFound("this post carries no article".into()))?;
    state.hydrate_quotes(std::slice::from_mut(&mut tweet)).await;
    state.remember([&tweet]);
    embed_posts(state, &mut article.blocks).await;
    let view = ArticleView { tweet, article };
    state.articles.put(tweet_id, &view);
    Ok(view)
}

/// Reads the posts an article embeds, a few at a time; one that can't be
/// read stays a bare id, which clients show as a link.
async fn embed_posts(state: &AppState, blocks: &mut [ArticleBlock]) {
    let ids: Vec<String> = blocks
        .iter()
        .filter_map(|block| match block {
            ArticleBlock::Post { tweet_id, .. } => Some(tweet_id.clone()),
            _ => None,
        })
        .take(EMBEDDED_POSTS)
        .collect();
    if ids.is_empty() {
        return;
    }
    let found: std::collections::HashMap<String, unrager_model::Tweet> = futures::stream::iter(ids)
        .map(|id| async move {
            let tweet = state.tweet(&id).await;
            if let Err(error) = &tweet {
                tracing::info!(post = %id, "article embed unreadable: {error}");
            }
            (id, tweet.ok())
        })
        .buffer_unordered(EMBED_FETCHES)
        .filter_map(|(id, tweet)| async move { tweet.map(|t| (id, t)) })
        .collect()
        .await;
    for block in blocks {
        if let ArticleBlock::Post { tweet_id, tweet } = block {
            *tweet = found.get(tweet_id.as_str()).cloned().map(Box::new);
        }
    }
}
