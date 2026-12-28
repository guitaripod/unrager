use crate::error::Error;
use crate::gql::endpoints;
use crate::gql::query_ids::Operation;
use crate::parse::activity as parse_activity;
use crate::parse::timeline;
use crate::server::error::ApiError;
use crate::server::state::AppState;
use axum::Json;
use axum::extract::{Path, Query, State};
use serde::Deserialize;
use std::sync::Arc;
use unrager_model::{ArticleView, PostAnalytics, ReplySort, ThreadView, Tweet};

pub async fn single(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> std::result::Result<Json<Tweet>, ApiError> {
    let mut tweet = crate::server::state::fetch_tweet(&state.gql, &id).await?;
    state.hydrate_quotes(std::slice::from_mut(&mut tweet)).await;
    state.remember([&tweet]);
    Ok(Json(tweet))
}

/// The X Article carried by a post, read in full: its blocks, pictures and
/// embedded posts. 404 when the post carries no article.
pub async fn article(
    State(state): State<Arc<AppState>>,
    Path(tweet_id): Path<String>,
) -> std::result::Result<Json<ArticleView>, ApiError> {
    Ok(Json(
        crate::server::articles::article(&state, &tweet_id).await?,
    ))
}

/// X's own analytics for one of the signed-in account's posts: impressions,
/// engagements, detail expands, profile visits, link clicks and follows. X
/// sends nothing for anyone else's post, which answers 404.
pub async fn analytics(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> std::result::Result<Json<PostAnalytics>, ApiError> {
    fetch_analytics(&state, &id)
        .await?
        .map(Json)
        .ok_or_else(|| ApiError::not_found("no analytics for this post"))
}

/// X's analytics for one post, or `None` when X has none for it: it isn't
/// the signed-in account's, or it's too new to have any.
pub(super) async fn fetch_analytics(
    state: &AppState,
    id: &str,
) -> std::result::Result<Option<PostAnalytics>, ApiError> {
    let posted =
        parse_activity::posted_at(id).ok_or_else(|| ApiError::bad_request("not a post id"))?;
    let response = state
        .gql
        .get(
            Operation::TweetActivityQuery,
            &endpoints::tweet_activity_variables(id, posted, chrono::Utc::now()),
            &endpoints::tweet_activity_features(),
        )
        .await;
    match response {
        Ok(response) => {
            let analytics = parse_activity::parse_post_analytics(&response);
            if analytics.is_none() {
                tracing::info!(
                    post = %id,
                    shape = %parse_activity::describe(&response),
                    "post analytics: X sent no metrics"
                );
            }
            Ok(analytics)
        }
        Err(error @ Error::GraphqlApi { .. }) if !error.is_automation_block() => Ok(None),
        Err(error) => Err(error.into()),
    }
}

#[derive(Debug, Deserialize, Default)]
pub struct ThreadQuery {
    #[serde(default)]
    pub cursor: Option<String>,
    #[serde(default)]
    pub sort: ReplySort,
}

/// One page of the conversation around a post, its replies in the order asked
/// for. A cursor belongs to the order it was handed out under.
pub async fn thread(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Query(q): Query<ThreadQuery>,
) -> std::result::Result<Json<ThreadView>, ApiError> {
    let response = state
        .gql
        .get(
            Operation::TweetDetail,
            &endpoints::tweet_detail_variables(&id, q.cursor.as_deref(), q.sort),
            &endpoints::tweet_read_features(),
        )
        .await?;
    let instructions = timeline::extract_instructions(
        &response,
        "/data/threaded_conversation_with_injections_v2/instructions",
    )?;
    let page = timeline::walk(instructions);
    let continuation = q.cursor.is_some();
    let (mut focal, mut ancestors, mut replies) = split_thread(page.tweets, &id, continuation);
    state.ai_replies.drop_posts(&mut replies, None);

    if focal.is_none() && !continuation {
        return Err(ApiError::not_found("focal tweet not in thread"));
    }

    tokio::join!(
        state.hydrate_quotes(focal.as_mut().map_or(&mut [], std::slice::from_mut)),
        state.hydrate_quotes(&mut ancestors),
        state.hydrate_quotes(&mut replies),
    );
    state.remember(focal.iter().chain(&ancestors).chain(&replies));
    Ok(Json(ThreadView {
        focal,
        ancestors,
        replies,
        cursor: page.next_cursor,
        sort: Some(q.sort),
    }))
}

/// Partition a TweetDetail page around the focal tweet. On the first page,
/// entries before the focal are ancestors, put root first by
/// [`root_first`], and entries after it are replies.
/// A cursor continuation page carries only additional reply entries — X omits
/// the focal — so everything is a reply and `focal` stays `None`; the response
/// omits it rather than spending an extra upstream fetch on a tweet no client
/// reads on continuations (and whose deletion would otherwise dead-end
/// pagination).
fn split_thread(
    tweets: Vec<Tweet>,
    id: &str,
    continuation: bool,
) -> (Option<Tweet>, Vec<Tweet>, Vec<Tweet>) {
    let mut focal: Option<Tweet> = None;
    let mut ancestors: Vec<Tweet> = Vec::new();
    let mut replies: Vec<Tweet> = Vec::new();

    for t in tweets.into_iter() {
        if t.rest_id == id {
            focal = Some(t);
        } else if focal.is_none() && !continuation {
            ancestors.push(t);
        } else {
            replies.push(t);
        }
    }

    if let Some(focal) = &focal {
        ancestors = root_first(ancestors, focal);
    }
    (focal, ancestors, replies)
}

/// The posts above `focal` from the root down to the one it answers. X ranks
/// them along with the replies, so its Most liked order hands them over
/// backwards. The order is read from who answers whom; posts cut off from the
/// focal by one X left out (deleted, or from a protected account) come first,
/// oldest on top.
fn root_first(mut above: Vec<Tweet>, focal: &Tweet) -> Vec<Tweet> {
    let mut chain: Vec<Tweet> = Vec::with_capacity(above.len());
    let mut parent = focal.in_reply_to_tweet_id.clone();
    while let Some(at) = parent
        .as_deref()
        .and_then(|id| above.iter().position(|t| t.rest_id == id))
    {
        let post = above.remove(at);
        parent = post.in_reply_to_tweet_id.clone();
        chain.push(post);
    }
    above.sort_by(|a, b| {
        (a.rest_id.len(), a.rest_id.as_str()).cmp(&(b.rest_id.len(), b.rest_id.as_str()))
    });
    above.extend(chain.into_iter().rev());
    above
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tui::test_util::make_tweet;

    fn tweets(ids: &[&str]) -> Vec<Tweet> {
        ids.iter().map(|id| make_tweet(id, "text")).collect()
    }

    fn ids(v: &[Tweet]) -> Vec<&str> {
        v.iter().map(|t| t.rest_id.as_str()).collect()
    }

    #[test]
    fn first_page_splits_around_focal() {
        let (focal, ancestors, replies) = split_thread(tweets(&["1", "2", "3", "4"]), "2", false);
        assert_eq!(focal.map(|t| t.rest_id).as_deref(), Some("2"));
        assert_eq!(ids(&ancestors), ["1"]);
        assert_eq!(ids(&replies), ["3", "4"]);
    }

    /// Posts given as (id, the id it answers).
    fn answering(posts: &[(&str, &str)]) -> Vec<Tweet> {
        posts
            .iter()
            .map(|(id, parent)| {
                let mut tweet = make_tweet(id, "text");
                tweet.in_reply_to_tweet_id = (!parent.is_empty()).then(|| parent.to_string());
                tweet
            })
            .collect()
    }

    #[test]
    fn ancestors_read_root_first_when_x_sends_them_backwards() {
        let page = answering(&[("3", "2"), ("2", "1"), ("1", ""), ("4", "3"), ("5", "4")]);
        let (focal, ancestors, replies) = split_thread(page, "4", false);
        assert_eq!(focal.map(|t| t.rest_id).as_deref(), Some("4"));
        assert_eq!(ids(&ancestors), ["1", "2", "3"]);
        assert_eq!(ids(&replies), ["5"]);
    }

    #[test]
    fn ancestors_above_a_missing_post_stay_on_top_oldest_first() {
        let page = answering(&[("12", "11"), ("10", "9"), ("9", ""), ("13", "12")]);
        let (_, ancestors, _) = split_thread(page, "13", false);
        assert_eq!(ids(&ancestors), ["9", "10", "12"]);
    }

    #[test]
    fn ancestors_answering_each_other_in_a_circle_are_kept_once() {
        let page = answering(&[("1", "2"), ("2", "1"), ("3", "2")]);
        let (_, ancestors, _) = split_thread(page, "3", false);
        assert_eq!(ids(&ancestors), ["1", "2"]);
    }

    #[test]
    fn first_page_without_focal_yields_none() {
        let (focal, ancestors, replies) = split_thread(tweets(&["1", "2"]), "9", false);
        assert!(focal.is_none());
        assert_eq!(ids(&ancestors), ["1", "2"]);
        assert!(replies.is_empty());
    }

    #[test]
    fn continuation_page_treats_all_tweets_as_replies() {
        let (focal, ancestors, replies) = split_thread(tweets(&["5", "6", "7"]), "9", true);
        assert!(focal.is_none());
        assert!(ancestors.is_empty());
        assert_eq!(ids(&replies), ["5", "6", "7"]);
    }

    #[test]
    fn continuation_page_containing_focal_still_splits_it_out() {
        let (focal, ancestors, replies) = split_thread(tweets(&["5", "9", "6"]), "9", true);
        assert_eq!(focal.map(|t| t.rest_id).as_deref(), Some("9"));
        assert!(ancestors.is_empty());
        assert_eq!(ids(&replies), ["5", "6"]);
    }

    #[test]
    fn thread_view_omits_focal_key_on_continuations() {
        let view = ThreadView {
            focal: None,
            ancestors: Vec::new(),
            replies: tweets(&["5", "6"]),
            cursor: Some("next".to_string()),
            sort: Some(ReplySort::Newest),
        };
        let json = serde_json::to_value(&view).unwrap();
        assert!(json.get("focal").is_none());
        assert_eq!(json["replies"].as_array().unwrap().len(), 2);
        assert_eq!(json["sort"], "newest");
    }

    #[test]
    fn thread_view_serializes_focal_on_first_pages() {
        let view = ThreadView {
            focal: Some(make_tweet("2", "focal")),
            ancestors: tweets(&["1"]),
            replies: tweets(&["3"]),
            cursor: None,
            sort: None,
        };
        let json = serde_json::to_value(&view).unwrap();
        assert_eq!(json["focal"]["rest_id"], "2");
        assert!(json.get("sort").is_none());
    }

    #[test]
    fn thread_view_decodes_without_focal() {
        let view: ThreadView = serde_json::from_str(r#"{"replies":[],"cursor":"c"}"#).unwrap();
        assert!(view.focal.is_none());
        assert_eq!(view.cursor.as_deref(), Some("c"));
        assert!(view.sort.is_none());
    }

    #[test]
    fn thread_query_reads_a_sort_and_defaults_to_top() {
        let sort = |uri: &str| {
            Query::<ThreadQuery>::try_from_uri(&uri.parse().unwrap()).map(|Query(q)| q.sort)
        };
        assert_eq!(sort("/thread/1").unwrap(), ReplySort::Top);
        assert_eq!(sort("/thread/1?sort=newest").unwrap(), ReplySort::Newest);
        assert_eq!(
            sort("/thread/1?cursor=c&sort=liked").unwrap(),
            ReplySort::Liked
        );
        assert!(sort("/thread/1?sort=loudest").is_err());
    }
}
