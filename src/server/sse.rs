use crate::server::error::ApiError;
use crate::server::llm;
use crate::server::routes::classify::verdict_event;
use crate::server::routes::filter::is_post_id;
use crate::server::state::AppState;
use crate::tui::ask;
use crate::tui::filter::{
    self, CachedVerdict, ChatRequest, FilterCache, FilterDecision, Judgement, LlmConfig,
};
use async_stream::stream;
use axum::extract::{Query, State};
use axum::response::Sse;
use axum::response::sse::{Event, KeepAlive};
use futures::{Stream, StreamExt};
use serde::Deserialize;
use std::convert::Infallible;
use std::sync::Arc;
use tokio::sync::mpsc;
use unrager_model::{AskPreset, AskRequest, AskRole, AskTurn, FilterVerdictEvent, TokenEvent};

#[derive(Debug, Deserialize)]
pub struct FilterQuery {
    pub ids: String,
}

/// Posts judged at once per filter stream. Cached verdicts come back
/// immediately; the rest overlap their tweet lookup with the previous ones'
/// classification instead of waiting in line one by one.
const FILTER_STREAM_CONCURRENCY: usize = 4;

/// One post's verdict for the filter stream: kept if the user wrote it, else
/// cached, or looked up (recently served, the Home buffer, X) and
/// classified. `None` when the post can't be read or the model doesn't
/// answer; the client keeps showing it.
async fn verdict_for(state: &AppState, rubric: &str, id: String) -> Option<FilterVerdictEvent> {
    if state.is_own_post(&id).await {
        return Some(verdict_event(
            id,
            Judgement::from(FilterDecision::Keep).into(),
        ));
    }
    let cached = state.filter_cache.lock().await.lookup(&id);
    let verdict = match cached {
        Some(verdict) => verdict,
        None => {
            let tweet = state.tweet(&id).await.ok()?;
            if state.is_own_post(&id).await {
                return Some(verdict_event(
                    id,
                    Judgement::from(FilterDecision::Keep).into(),
                ));
            }
            let text = filter::build_classification_text(&tweet);
            let judged = state.classifier_handle.classify(&id, &text).await?;
            persist_verdict(
                &mut *state.filter_cache.lock().await,
                rubric,
                &id,
                judged.clone(),
            );
            CachedVerdict::from(judged)
        }
    };
    Some(verdict_event(id, verdict))
}

/// Posts one filter stream judges at most. Each one X hasn't sent this
/// server costs a lookup on X's read budget, which Home and threads share.
const FILTER_STREAM_MAX_IDS: usize = 100;

/// The comma-separated post ids of a filter stream, or why they're refused.
fn filter_ids(raw: &str) -> std::result::Result<Vec<String>, ApiError> {
    let ids: Vec<String> = raw
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if ids.len() > FILTER_STREAM_MAX_IDS {
        return Err(ApiError::bad_request(format!(
            "at most {FILTER_STREAM_MAX_IDS} ids per stream"
        )));
    }
    if let Some(bad) = ids.iter().find(|id| !is_post_id(id)) {
        return Err(ApiError::bad_request(format!("not a post id: {bad}")));
    }
    Ok(ids)
}

pub async fn filter_stream(
    State(state): State<Arc<AppState>>,
    Query(q): Query<FilterQuery>,
) -> std::result::Result<Sse<impl Stream<Item = std::result::Result<Event, Infallible>>>, ApiError>
{
    let ids = filter_ids(&q.ids)?;

    let (tx, mut rx) = mpsc::channel::<FilterVerdictEvent>(64);

    tokio::spawn(async move {
        let rubric_snapshot = state.filter_config.lock().await.rubric_hash();
        let mut verdicts = futures::stream::iter(ids)
            .map(|id| {
                let state = state.clone();
                let rubric = rubric_snapshot.clone();
                async move { verdict_for(&state, &rubric, id).await }
            })
            .buffer_unordered(FILTER_STREAM_CONCURRENCY);
        while let Some(verdict) = verdicts.next().await {
            if let Some(verdict) = verdict {
                if tx.send(verdict).await.is_err() {
                    break;
                }
            }
        }
    });

    let s = stream! {
        while let Some(v) = rx.recv().await {
            let data = serde_json::to_string(&v).unwrap_or_else(|_| "{}".into());
            yield Ok(Event::default().data(data));
        }
        yield Ok(Event::default().data("[DONE]"));
    };
    Ok(Sse::new(s).keep_alive(KeepAlive::new()))
}

#[derive(Debug, Deserialize)]
pub struct AskQuery {
    pub tweet_id: String,
    pub preset: String,
}

pub async fn ask_stream(
    State(state): State<Arc<AppState>>,
    Query(q): Query<AskQuery>,
) -> std::result::Result<Sse<impl Stream<Item = std::result::Result<Event, Infallible>>>, ApiError>
{
    let preset = parse_preset(&q.preset)
        .ok_or_else(|| ApiError::bad_request(format!("unknown preset: {}", q.preset)))?;
    let tweet = state.tweet(&q.tweet_id).await?;
    let cfg = state.filter_config.lock().await.clone();

    Ok(stream_tokens(
        cfg.llm.clone(),
        llm::ask_system_prompt(preset).to_string(),
        llm::tweet_as_prompt_text(&tweet),
        "ask",
    ))
}

/// `POST /api/sse/ask` — the conversational ask stream. Mirrors the TUI's ask
/// view: the focal tweet (fetched fresh, photos attached for multimodal
/// models) plus client-supplied thread context and the full turn history are
/// folded into the same prompt the TUI builds, and tokens stream back as the
/// usual `TokenEvent` SSE.
pub async fn ask_context_stream(
    State(state): State<Arc<AppState>>,
    axum::Json(req): axum::Json<AskRequest>,
) -> std::result::Result<Sse<impl Stream<Item = std::result::Result<Event, Infallible>>>, ApiError>
{
    if req.turns.is_empty() {
        return Err(ApiError::bad_request("turns must not be empty"));
    }
    let last_is_user = matches!(
        req.turns.last(),
        Some(AskTurn {
            role: AskRole::User,
            ..
        })
    );
    if !last_is_user {
        return Err(ApiError::bad_request("turns must end with a user turn"));
    }
    let tweet = state.tweet(&req.tweet_id).await?;
    let cfg = state.filter_config.lock().await.clone();

    let images = if cfg.llm.sees_images().await {
        ask::fetch_images(&tweet).await
    } else {
        Vec::new()
    };
    let ctx = ask::PromptContext {
        ancestors: req.ancestors.into_iter().map(prompt_entry).collect(),
        siblings: req.siblings.into_iter().map(prompt_entry).collect(),
        replies: req.replies.into_iter().map(prompt_entry).collect(),
    };
    let turns: Vec<(ask::Role, String)> = req
        .turns
        .into_iter()
        .map(|t| {
            let role = match t.role {
                AskRole::User => ask::Role::User,
                AskRole::Assistant => ask::Role::Assistant,
            };
            (role, t.text)
        })
        .collect();
    let messages = ask::build_messages(&tweet.author.handle, &tweet.text, &ctx, &turns, images);
    tracing::info!(
        tweet_id = %tweet.rest_id,
        turns = turns.len(),
        ancestors = ctx.ancestors.len(),
        siblings = ctx.siblings.len(),
        replies = ctx.replies.len(),
        "ask context stream start"
    );

    let llm = cfg.llm.clone();
    let req = ChatRequest {
        messages,
        thinking: true,
        temperature: 0.3,
        max_tokens: 2048,
    };
    Ok(stream_body(llm, req, "ask"))
}

fn prompt_entry(e: unrager_model::AskContextEntry) -> ask::PromptEntry {
    ask::PromptEntry {
        handle: e.handle,
        text: e.text,
    }
}

fn parse_preset(s: &str) -> Option<AskPreset> {
    match s.to_ascii_lowercase().as_str() {
        "explain" => Some(AskPreset::Explain),
        "summary" => Some(AskPreset::Summary),
        "counter" => Some(AskPreset::Counter),
        "eli5" => Some(AskPreset::Eli5),
        "entities" => Some(AskPreset::Entities),
        _ => None,
    }
}

#[derive(Debug, Deserialize)]
pub struct BriefQuery {
    pub handle: String,
}

pub async fn brief_stream(
    State(state): State<Arc<AppState>>,
    Query(q): Query<BriefQuery>,
) -> std::result::Result<Sse<impl Stream<Item = std::result::Result<Event, Infallible>>>, ApiError>
{
    let handle = q.handle.trim_start_matches('@').to_string();
    let user_id = state.user_id(&handle).await?;
    let tweets = llm::fetch_tweets_for_brief(&state.gql, &user_id).await?;
    let cfg = state.filter_config.lock().await.clone();
    let user = format!(
        "Handle: @{handle}\n\nTweets:\n{}",
        llm::tweets_as_brief_context(&tweets)
    );

    Ok(stream_tokens(
        cfg.llm.for_quick(),
        llm::brief_system_prompt().to_string(),
        user,
        "brief",
    ))
}

#[derive(Debug, Deserialize)]
pub struct TranslateQuery {
    pub tweet_id: String,
}

pub async fn translate_stream(
    State(state): State<Arc<AppState>>,
    Query(q): Query<TranslateQuery>,
) -> std::result::Result<Sse<impl Stream<Item = std::result::Result<Event, Infallible>>>, ApiError>
{
    let tweet = state.tweet(&q.tweet_id).await?;
    let cfg = state.filter_config.lock().await.clone();

    Ok(stream_tokens(
        cfg.llm.for_quick(),
        llm::translate_system_prompt().to_string(),
        tweet.text.clone(),
        "translate",
    ))
}

/// Characters of an article handed to the model for a summary; longer
/// articles are cut at a paragraph so the prompt fits small local models.
const ARTICLE_SUMMARY_CHARS: usize = 24_000;

/// A short summary of the X Article carried by post `tweet_id`, streamed
/// token by token from the quick model.
pub async fn article_summary_stream(
    State(state): State<Arc<AppState>>,
    Query(q): Query<TranslateQuery>,
) -> std::result::Result<Sse<impl Stream<Item = std::result::Result<Event, Infallible>>>, ApiError>
{
    let view = crate::server::articles::article(&state, &q.tweet_id).await?;
    let cfg = state.filter_config.lock().await.clone();
    let text = crate::parse::article::plain_text(&view.article);
    let user = format!(
        "Author: @{} ({})\n\n{}",
        view.tweet.author.handle,
        view.tweet.author.name,
        llm::cut_at_paragraph(&text, ARTICLE_SUMMARY_CHARS)
    );
    Ok(stream_tokens(
        cfg.llm.for_quick(),
        llm::article_summary_system_prompt().to_string(),
        user,
        "article-summary",
    ))
}

fn stream_tokens(
    llm: LlmConfig,
    system: String,
    user: String,
    label: &'static str,
) -> Sse<impl Stream<Item = std::result::Result<Event, Infallible>>> {
    let req = ChatRequest {
        messages: vec![
            serde_json::json!({ "role": "system", "content": system }),
            serde_json::json!({ "role": "user", "content": user }),
        ],
        thinking: false,
        temperature: 0.0,
        max_tokens: 1024,
    };
    stream_body(llm, req, label)
}

/// Streams a fully-built chat request as a `TokenEvent` SSE response — the
/// shared core of the single-shot streams and the conversational ask.
fn stream_body(
    llm: LlmConfig,
    req: ChatRequest,
    label: &'static str,
) -> Sse<impl Stream<Item = std::result::Result<Event, Infallible>>> {
    let (tx, mut rx) = token_channel();
    let (failure_tx, failure_rx) = tokio::sync::oneshot::channel::<String>();

    tokio::spawn(async move {
        let client = tx.clone();
        let generation = llm.stream_chat(
            req,
            label,
            move |token| {
                let _ = tx.send(token.to_string());
            },
            |_| {},
        );
        let Some(outcome) = unless_client_left(generation, &client, label).await else {
            return;
        };
        if let Err(message) = outcome {
            tracing::warn!(label, "llm stream failed: {message}");
            let _ = failure_tx.send(message);
        }
    });

    let s = stream! {
        while let Some(token) = rx.recv().await {
            let ev = TokenEvent { token, done: false, error: None };
            let data = serde_json::to_string(&ev).unwrap_or_else(|_| "{}".into());
            yield Ok(Event::default().data(data));
        }
        let error = failure_rx.await.ok();
        let ev = TokenEvent { token: String::new(), done: true, error };
        yield Ok(Event::default().data(serde_json::to_string(&ev).unwrap_or_default()));
        yield Ok(Event::default().data("[DONE]"));
    };
    Sse::new(s).keep_alive(KeepAlive::new())
}

/// Runs a generation until it finishes or the SSE client goes away (Stop, or
/// leaving the screen drops the response body and with it the token
/// receiver). Dropping the generation drops its HTTP response, which is what
/// makes Ollama or llama.cpp stop generating, so the GPU is free for the
/// filter again instead of finishing an answer nobody reads.
async fn unless_client_left<T>(
    generation: impl Future<Output = T>,
    client: &mpsc::UnboundedSender<String>,
    label: &'static str,
) -> Option<T> {
    tokio::select! {
        outcome = generation => Some(outcome),
        () = client.closed() => {
            tracing::info!(label, "client left; stream aborted");
            None
        }
    }
}

/// Lossless channel between the sync `stream_chat` token callback and the SSE
/// body. It must be unbounded: the callback can't await, a bounded `try_send`
/// silently drops tokens whenever a slow client stalls the SSE stream, and the
/// backlog is inherently small (`num_predict: 1024` short strings), so every
/// token is buffered until the client catches up instead of being discarded
/// mid-output.
fn token_channel() -> (
    mpsc::UnboundedSender<String>,
    mpsc::UnboundedReceiver<String>,
) {
    mpsc::unbounded_channel()
}

/// Persist a stream-computed verdict only while the live cache still speaks
/// the rubric this stream snapshotted at start. A `PATCH /api/config/filter`
/// arriving mid-stream re-keys the shared cache to the new rubric hash, and
/// storing an old-prompt verdict under it would poison the new rubric's cache
/// for the whole retention window. The SSE event is emitted either way — the
/// client asked under the old rubric and still gets its answer.
fn persist_verdict(cache: &mut FilterCache, rubric_snapshot: &str, id: &str, judged: Judgement) {
    if cache.rubric_hash() == rubric_snapshot {
        cache.put_judgements(&[(id, judged)]);
    } else {
        tracing::debug!(
            id,
            snapshot = rubric_snapshot,
            live = cache.rubric_hash(),
            "rubric changed mid-stream; verdict not cached"
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn token_channel_is_lossless_when_the_consumer_stalls() {
        let (tx, mut rx) = token_channel();
        let total = 4096usize;
        for i in 0..total {
            assert!(tx.send(format!("t{i}")).is_ok());
        }
        drop(tx);
        let mut received = Vec::with_capacity(total);
        while let Some(t) = rx.recv().await {
            received.push(t);
        }
        assert_eq!(received.len(), total);
        assert_eq!(received.first().map(String::as_str), Some("t0"));
        assert_eq!(received.last().map(String::as_str), Some("t4095"));
    }

    #[test]
    fn filter_ids_are_bounded_and_numeric() {
        assert_eq!(
            filter_ids(" 1900000000000000001, ,2 ").unwrap(),
            ["1900000000000000001", "2"]
        );
        assert!(filter_ids("").unwrap().is_empty());
        let hundred = vec!["1"; 100].join(",");
        assert_eq!(filter_ids(&hundred).unwrap().len(), 100);
        let too_many = vec!["1"; 101].join(",");
        assert_eq!(filter_ids(&too_many).unwrap_err().kind, "bad_request");
        assert_eq!(filter_ids("1,abc").unwrap_err().kind, "bad_request");
        assert!(filter_ids("1,-5").is_err());
    }

    #[tokio::test]
    async fn generation_stops_when_the_client_leaves() {
        let (tx, rx) = token_channel();
        let generation = futures::future::pending::<()>();
        let watched = tokio::spawn(async move { unless_client_left(generation, &tx, "ask").await });
        drop(rx);
        let outcome = tokio::time::timeout(std::time::Duration::from_secs(1), watched)
            .await
            .expect("a dropped client ends the generation at once")
            .unwrap();
        assert!(outcome.is_none());
    }

    #[tokio::test]
    async fn generation_finishes_while_the_client_stays() {
        let (tx, _rx) = token_channel();
        let outcome = unless_client_left(async { 7 }, &tx, "ask").await;
        assert_eq!(outcome, Some(7));
    }

    #[test]
    fn verdict_persists_only_under_the_snapshotted_rubric() {
        let tmp = tempfile::NamedTempFile::new().unwrap();
        let mut cache = FilterCache::open(tmp.path(), "old-rubric".into()).unwrap();
        persist_verdict(&mut cache, "old-rubric", "t1", FilterDecision::Hide.into());
        assert_eq!(
            cache.get("t1"),
            Some(FilterDecision::Hide),
            "matching rubric persists normally"
        );
        cache.rekey("new-rubric".into()).unwrap();
        persist_verdict(&mut cache, "old-rubric", "t2", FilterDecision::Hide.into());
        assert_eq!(
            cache.get("t2"),
            None,
            "an old-prompt verdict must not launder into the new rubric's cache"
        );
        let reopened = FilterCache::open(tmp.path(), "new-rubric".into()).unwrap();
        assert!(!reopened.contains("t2"));
    }
}
