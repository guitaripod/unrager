use chrono::{DateTime, Duration, DurationRound, SecondsFormat, Utc};
use serde_json::{Value, json};
use unrager_model::ReplySort;

pub fn viewer_variables() -> Value {
    json!({
        "withCommunitiesMemberships": true
    })
}

pub fn viewer_features() -> Value {
    json!({
        "responsive_web_graphql_exclude_directive_enabled": true,
        "verified_phone_label_enabled": false,
        "creator_subscriptions_tweet_preview_api_enabled": true,
        "responsive_web_graphql_skip_user_profile_image_extensions_enabled": false,
        "responsive_web_graphql_timeline_navigation_enabled": true
    })
}

pub fn tweet_by_rest_id_variables(tweet_id: &str) -> Value {
    json!({
        "tweetId": tweet_id,
        "withCommunity": false,
        "includePromotedContent": false,
        "withVoice": false
    })
}

/// The `fieldToggles` that make `TweetResultByRestId` include an article's
/// full body (`content_state`) and its pictures, as X's own reader asks.
pub fn article_field_toggles() -> Value {
    json!({
        "withArticleRichContentState": true,
        "withArticlePlainText": false,
        "withArticleSummaryText": false,
        "withArticleVoiceOver": false,
        "withGrokAnalyze": false,
        "withDisallowedReplyControls": false
    })
}

/// The metrics X's own "Post engagements" view asks for. The web client also
/// asks for `UniqueImpressions`, which X answers for Premium accounts only,
/// and asking for it drops every other total from the answer.
pub const POST_ANALYTICS_METRICS: [&str; 6] = [
    "DetailExpands",
    "Engagements",
    "Follows",
    "Impressions",
    "LinkClicks",
    "ProfileVisits",
];

/// Variables for `TweetActivityQuery`: the window runs from the hour the post
/// went out until `now`, with the first 48 hours also asked for as an hourly
/// series, exactly as the web client does.
pub fn tweet_activity_variables(rest_id: &str, posted: DateTime<Utc>, now: DateTime<Utc>) -> Value {
    let from = posted.duration_trunc(Duration::hours(1)).unwrap_or(posted);
    let iso = |time: DateTime<Utc>| time.to_rfc3339_opts(SecondsFormat::Millis, true);
    let mut promoted: Vec<&str> = POST_ANALYTICS_METRICS.to_vec();
    promoted.push("CostPerFollower");
    json!({
        "restId": rest_id,
        "from_time": iso(from),
        "to_time": iso(now),
        "first_48_hours_time": iso(from + Duration::hours(48)),
        "requested_organic_metrics": POST_ANALYTICS_METRICS,
        "requested_promoted_metrics": promoted,
    })
}

/// The artifact in X's web client lists this one feature switch for
/// `TweetActivityQuery`; without it X answers a cut-down selection that has
/// the impressions total but none of the other metrics.
pub fn tweet_activity_features() -> Value {
    json!({ "responsive_web_tweet_analytics_m3_enabled": true })
}

/// X's name for each order it can rank a conversation's replies in.
fn ranking_mode(sort: ReplySort) -> &'static str {
    match sort {
        ReplySort::Top => "Relevance",
        ReplySort::Newest => "Recency",
        ReplySort::Liked => "Likes",
    }
}

pub fn tweet_detail_variables(
    focal_tweet_id: &str,
    cursor: Option<&str>,
    sort: ReplySort,
) -> Value {
    let mut vars = json!({
        "focalTweetId": focal_tweet_id,
        "rankingMode": ranking_mode(sort),
        "with_rux_injections": false,
        "includePromotedContent": false,
        "withCommunity": true,
        "withQuickPromoteEligibilityTweetFields": false,
        "withBirdwatchNotes": false,
        "withVoice": false,
        "withV2Timeline": true
    });
    if let Some(c) = cursor {
        vars["cursor"] = Value::String(c.to_string());
    }
    vars
}

pub fn user_by_screen_name_variables(screen_name: &str) -> Value {
    json!({
        "screen_name": screen_name,
        "withSafetyModeUserFields": true
    })
}

pub fn user_by_screen_name_features() -> Value {
    json!({
        "hidden_profile_subscriptions_enabled": true,
        "profile_label_improvements_pcf_label_in_post_enabled": true,
        "rweb_tipjar_consumption_enabled": true,
        "responsive_web_graphql_exclude_directive_enabled": true,
        "verified_phone_label_enabled": false,
        "subscriptions_verification_info_is_identity_verified_enabled": true,
        "subscriptions_verification_info_verified_since_enabled": true,
        "highlights_tweets_tab_ui_enabled": true,
        "responsive_web_twitter_article_notes_tab_enabled": true,
        "subscriptions_feature_can_gift_premium": true,
        "creator_subscriptions_tweet_preview_api_enabled": true,
        "responsive_web_graphql_skip_user_profile_image_extensions_enabled": false,
        "responsive_web_graphql_timeline_navigation_enabled": true
    })
}

pub fn user_tweets_variables(user_id: &str, count: u32, cursor: Option<&str>) -> Value {
    let mut vars = json!({
        "userId": user_id,
        "count": count,
        "includePromotedContent": false,
        "withQuickPromoteEligibilityTweetFields": true,
        "withVoice": true,
        "withV2Timeline": true
    });
    if let Some(c) = cursor {
        vars["cursor"] = Value::String(c.to_string());
    }
    vars
}

pub fn user_tweets_features() -> Value {
    tweet_read_features()
}

pub fn home_timeline_variables(count: u32, cursor: Option<&str>, seen_ids: &[&str]) -> Value {
    let mut vars = json!({
        "count": count,
        "includePromotedContent": false,
        "latestControlAvailable": true,
        "requestContext": "launch",
        "withCommunity": true,
        "seenTweetIds": seen_ids,
    });
    if let Some(c) = cursor {
        vars["cursor"] = Value::String(c.to_string());
    }
    vars
}

pub fn home_timeline_features() -> Value {
    tweet_read_features()
}

pub fn search_timeline_variables(
    query: &str,
    count: u32,
    product: &str,
    cursor: Option<&str>,
) -> Value {
    let mut vars = json!({
        "rawQuery": query,
        "count": count,
        "querySource": "typed_query",
        "product": product
    });
    if let Some(c) = cursor {
        vars["cursor"] = Value::String(c.to_string());
    }
    vars
}

pub fn search_timeline_features() -> Value {
    tweet_read_features()
}

pub fn bookmark_search_variables(query: &str, count: u32, cursor: Option<&str>) -> Value {
    let mut vars = json!({
        "rawQuery": query,
        "count": count,
        "includePromotedContent": false
    });
    if let Some(c) = cursor {
        vars["cursor"] = Value::String(c.to_string());
    }
    vars
}

pub fn bookmark_search_features() -> Value {
    json!({
        "rweb_video_screen_enabled": false,
        "profile_label_improvements_pcf_label_in_post_enabled": true,
        "responsive_web_profile_redirect_enabled": true,
        "rweb_tipjar_consumption_enabled": true,
        "verified_phone_label_enabled": false,
        "creator_subscriptions_tweet_preview_api_enabled": true,
        "responsive_web_graphql_timeline_navigation_enabled": true,
        "responsive_web_graphql_skip_user_profile_image_extensions_enabled": false,
        "premium_content_api_read_enabled": false,
        "communities_web_enable_tweet_community_results_fetch": true,
        "c9s_tweet_anatomy_moderator_badge_enabled": true,
        "responsive_web_grok_analyze_button_fetch_trends_enabled": false,
        "responsive_web_grok_analyze_post_followups_enabled": false,
        "responsive_web_jetfuel_frame": false,
        "responsive_web_grok_share_attachment_enabled": false,
        "responsive_web_grok_annotations_enabled": false,
        "articles_preview_enabled": true,
        "responsive_web_edit_tweet_api_enabled": true,
        "graphql_is_translatable_rweb_tweet_is_translatable_enabled": true,
        "view_counts_everywhere_api_enabled": true,
        "longform_notetweets_consumption_enabled": true,
        "responsive_web_twitter_article_tweet_consumption_enabled": true,
        "content_disclosure_indicator_enabled": false,
        "content_disclosure_ai_generated_indicator_enabled": false,
        "responsive_web_grok_show_grok_translated_post": false,
        "responsive_web_grok_analysis_button_from_backend": false,
        "post_ctas_fetch_enabled": false,
        "freedom_of_speech_not_reach_fetch_enabled": true,
        "standardized_nudges_misinfo": true,
        "tweet_with_visibility_results_prefer_gql_limited_actions_policy_enabled": true,
        "longform_notetweets_rich_text_read_enabled": true,
        "longform_notetweets_inline_media_enabled": true,
        "responsive_web_grok_image_annotation_enabled": false,
        "responsive_web_grok_imagine_annotation_enabled": false,
        "responsive_web_grok_community_note_auto_translation_is_enabled": false,
        "responsive_web_enhance_cards_enabled": false
    })
}

pub fn tweet_read_features() -> Value {
    json!({
        "creator_subscriptions_tweet_preview_api_enabled": true,
        "communities_web_enable_tweet_community_results_fetch": true,
        "c9s_tweet_anatomy_moderator_badge_enabled": true,
        "articles_preview_enabled": true,
        "responsive_web_edit_tweet_api_enabled": true,
        "graphql_is_translatable_rweb_tweet_is_translatable_enabled": true,
        "view_counts_everywhere_api_enabled": true,
        "longform_notetweets_consumption_enabled": true,
        "responsive_web_twitter_article_tweet_consumption_enabled": true,
        "tweet_awards_web_tipping_enabled": false,
        "creator_subscriptions_quote_tweet_preview_enabled": false,
        "freedom_of_speech_not_reach_fetch_enabled": true,
        "standardized_nudges_misinfo": true,
        "tweet_with_visibility_results_prefer_gql_limited_actions_policy_enabled": true,
        "rweb_video_timestamps_enabled": true,
        "longform_notetweets_rich_text_read_enabled": true,
        "longform_notetweets_inline_media_enabled": true,
        "profile_label_improvements_pcf_label_in_post_enabled": true,
        "rweb_tipjar_consumption_enabled": true,
        "responsive_web_graphql_exclude_directive_enabled": true,
        "verified_phone_label_enabled": false,
        "responsive_web_graphql_skip_user_profile_image_extensions_enabled": false,
        "responsive_web_graphql_timeline_navigation_enabled": true,
        "responsive_web_enhance_cards_enabled": false
    })
}

pub fn notifications_timeline_variables(count: u32, cursor: Option<&str>) -> Value {
    let mut vars = json!({
        "timeline_type": "All",
        "count": count,
    });
    if let Some(c) = cursor {
        vars["cursor"] = Value::String(c.to_string());
    }
    vars
}

pub fn notifications_timeline_features() -> Value {
    json!({
        "rweb_video_screen_enabled": false,
        "payments_enabled": false,
        "rweb_xchat_enabled": false,
        "profile_label_improvements_pcf_label_in_post_enabled": true,
        "rweb_tipjar_consumption_enabled": true,
        "verified_phone_label_enabled": false,
        "creator_subscriptions_tweet_preview_api_enabled": true,
        "responsive_web_graphql_timeline_navigation_enabled": true,
        "responsive_web_graphql_skip_user_profile_image_extensions_enabled": false,
        "premium_content_api_read_enabled": false,
        "communities_web_enable_tweet_community_results_fetch": true,
        "c9s_tweet_anatomy_moderator_badge_enabled": true,
        "responsive_web_grok_analyze_button_fetch_trends_enabled": false,
        "responsive_web_grok_analyze_post_followups_enabled": true,
        "responsive_web_jetfuel_frame": true,
        "responsive_web_grok_share_attachment_enabled": true,
        "articles_preview_enabled": true,
        "responsive_web_edit_tweet_api_enabled": true,
        "graphql_is_translatable_rweb_tweet_is_translatable_enabled": true,
        "view_counts_everywhere_api_enabled": true,
        "longform_notetweets_consumption_enabled": true,
        "responsive_web_twitter_article_tweet_consumption_enabled": true,
        "tweet_awards_web_tipping_enabled": false,
        "responsive_web_grok_show_grok_translated_post": false,
        "responsive_web_grok_analysis_button_from_backend": true,
        "creator_subscriptions_quote_tweet_preview_enabled": false,
        "freedom_of_speech_not_reach_fetch_enabled": true,
        "standardized_nudges_misinfo": true,
        "tweet_with_visibility_results_prefer_gql_limited_actions_policy_enabled": true,
        "longform_notetweets_rich_text_read_enabled": true,
        "longform_notetweets_inline_media_enabled": true,
        "responsive_web_grok_image_annotation_enabled": true,
        "responsive_web_grok_imagine_annotation_enabled": true,
        "responsive_web_grok_community_note_auto_translation_is_enabled": false,
        "responsive_web_enhance_cards_enabled": false
    })
}

pub fn favorite_variables(tweet_id: &str) -> Value {
    json!({ "tweet_id": tweet_id })
}

pub fn create_retweet_variables(tweet_id: &str) -> Value {
    json!({ "tweet_id": tweet_id, "dark_request": false })
}

pub fn delete_retweet_variables(tweet_id: &str) -> Value {
    json!({ "source_tweet_id": tweet_id, "dark_request": false })
}

pub fn delete_tweet_variables(tweet_id: &str) -> Value {
    json!({ "tweet_id": tweet_id, "dark_request": false })
}

pub fn bookmark_variables(tweet_id: &str) -> Value {
    json!({ "tweet_id": tweet_id })
}

pub fn bookmarks_timeline_variables(count: u32, cursor: Option<&str>) -> Value {
    let mut vars = json!({
        "count": count,
        "includePromotedContent": false
    });
    if let Some(c) = cursor {
        vars["cursor"] = Value::String(c.to_string());
    }
    vars
}

pub fn bookmarks_timeline_features() -> Value {
    full_switch_timeline_features()
}

pub fn user_list_variables(user_id: &str, count: u32, cursor: Option<&str>) -> Value {
    let mut vars = json!({
        "userId": user_id,
        "count": count,
        "includePromotedContent": false
    });
    if let Some(c) = cursor {
        vars["cursor"] = Value::String(c.to_string());
    }
    vars
}

pub fn user_list_features() -> Value {
    full_switch_timeline_features()
}

/// The full 39-switch feature set the current web bundle sends with its
/// lazy-loaded timeline queries (`Bookmarks`, `Followers`, `Following`).
/// Values mirror what x.com sends for a logged-in web session.
fn full_switch_timeline_features() -> Value {
    json!({
        "rweb_video_screen_enabled": false,
        "rweb_cashtags_enabled": false,
        "profile_label_improvements_pcf_label_in_post_enabled": true,
        "responsive_web_profile_redirect_enabled": true,
        "rweb_tipjar_consumption_enabled": true,
        "verified_phone_label_enabled": false,
        "creator_subscriptions_tweet_preview_api_enabled": true,
        "responsive_web_graphql_timeline_navigation_enabled": true,
        "responsive_web_graphql_skip_user_profile_image_extensions_enabled": false,
        "premium_content_api_read_enabled": false,
        "communities_web_enable_tweet_community_results_fetch": true,
        "c9s_tweet_anatomy_moderator_badge_enabled": true,
        "responsive_web_grok_analyze_button_fetch_trends_enabled": false,
        "responsive_web_grok_analyze_post_followups_enabled": false,
        "rweb_cashtags_composer_attachment_enabled": false,
        "responsive_web_jetfuel_frame": false,
        "responsive_web_grok_share_attachment_enabled": false,
        "responsive_web_grok_annotations_enabled": false,
        "articles_preview_enabled": true,
        "responsive_web_edit_tweet_api_enabled": true,
        "rweb_conversational_replies_downvote_enabled": false,
        "graphql_is_translatable_rweb_tweet_is_translatable_enabled": true,
        "view_counts_everywhere_api_enabled": true,
        "longform_notetweets_consumption_enabled": true,
        "responsive_web_twitter_article_tweet_consumption_enabled": true,
        "content_disclosure_indicator_enabled": false,
        "content_disclosure_ai_generated_indicator_enabled": false,
        "responsive_web_grok_show_grok_translated_post": false,
        "responsive_web_grok_analysis_button_from_backend": false,
        "post_ctas_fetch_enabled": false,
        "freedom_of_speech_not_reach_fetch_enabled": true,
        "standardized_nudges_misinfo": true,
        "tweet_with_visibility_results_prefer_gql_limited_actions_policy_enabled": true,
        "longform_notetweets_rich_text_read_enabled": true,
        "longform_notetweets_inline_media_enabled": true,
        "responsive_web_grok_image_annotation_enabled": false,
        "responsive_web_grok_imagine_annotation_enabled": false,
        "responsive_web_grok_community_note_auto_translation_is_enabled": false,
        "responsive_web_enhance_cards_enabled": false
    })
}

/// Where a post sits in a thread, as X's composer marks it: a thread goes up
/// one post at a time, each a reply to the one before.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BatchCompose {
    Single,
    First,
    Subsequent,
}

/// Variables for `CreateTweet`, shaped like the web composer's.
pub fn create_tweet_variables(
    text: &str,
    reply_to: Option<&str>,
    media_ids: &[String],
    batch: BatchCompose,
) -> Value {
    let media_entities: Vec<Value> = media_ids
        .iter()
        .map(|id| json!({ "media_id": id, "tagged_users": [] }))
        .collect();
    let mut vars = json!({
        "tweet_text": text,
        "media": { "media_entities": media_entities, "possibly_sensitive": false },
        "semantic_annotation_ids": [],
        "disallowed_reply_options": null,
    });
    if let Some(id) = reply_to {
        vars["reply"] = json!({ "in_reply_to_tweet_id": id, "exclude_reply_user_ids": [] });
    }
    match batch {
        BatchCompose::Single => {}
        BatchCompose::First => vars["batch_compose"] = json!("BatchFirst"),
        BatchCompose::Subsequent => vars["batch_compose"] = json!("BatchSubsequent"),
    }
    vars
}

/// The feature switches `CreateTweet` declares in X's bundle, with the
/// values the web shell serves.
pub fn create_tweet_features() -> Value {
    json!({
        "premium_content_api_read_enabled": false,
        "communities_web_enable_tweet_community_results_fetch": true,
        "c9s_tweet_anatomy_moderator_badge_enabled": true,
        "responsive_web_grok_analyze_button_fetch_trends_enabled": false,
        "responsive_web_grok_analyze_post_followups_enabled": false,
        "rweb_cashtags_composer_attachment_enabled": true,
        "responsive_web_jetfuel_frame": true,
        "rweb_sports_post_context_enabled": true,
        "x_elections_post_context_enabled": true,
        "responsive_web_grok_share_attachment_enabled": true,
        "responsive_web_grok_annotations_enabled": true,
        "responsive_web_edit_tweet_api_enabled": true,
        "rweb_conversational_replies_downvote_enabled": false,
        "graphql_is_translatable_rweb_tweet_is_translatable_enabled": true,
        "view_counts_everywhere_api_enabled": true,
        "longform_notetweets_consumption_enabled": true,
        "responsive_web_twitter_article_tweet_consumption_enabled": true,
        "content_disclosure_indicator_enabled": true,
        "content_disclosure_ai_generated_indicator_enabled": true,
        "responsive_web_grok_show_grok_translated_post": true,
        "responsive_web_grok_analysis_button_from_backend": true,
        "post_ctas_fetch_enabled": false,
        "longform_notetweets_rich_text_read_enabled": true,
        "longform_notetweets_inline_media_enabled": false,
        "profile_label_improvements_pcf_label_in_post_enabled": true,
        "responsive_web_profile_redirect_enabled": true,
        "rweb_tipjar_consumption_enabled": false,
        "verified_phone_label_enabled": false,
        "responsive_web_nested_quote_preview_enabled": true,
        "articles_preview_enabled": true,
        "rweb_cashtags_enabled": true,
        "responsive_web_grok_community_note_auto_translation_is_enabled": true,
        "freedom_of_speech_not_reach_fetch_enabled": true,
        "standardized_nudges_misinfo": true,
        "tweet_with_visibility_results_prefer_gql_limited_actions_policy_enabled": true,
        "responsive_web_grok_image_annotation_enabled": true,
        "responsive_web_grok_imagine_annotation_enabled": true,
        "responsive_web_made_on_x_label_enabled": false,
        "responsive_web_graphql_timeline_navigation_enabled": true
    })
}

pub fn mutation_features() -> Value {
    json!({})
}

pub fn about_account_variables(screen_name: &str) -> Value {
    json!({ "screenName": screen_name })
}

pub fn about_account_features() -> Value {
    json!({})
}

/// Variables for the lists of people who engaged with one post, `Favoriters`
/// (liked it) and `Retweeters` (reposted it), which X asks for alike.
pub fn engagers_variables(tweet_id: &str, count: u32, cursor: Option<&str>) -> Value {
    let mut vars = json!({
        "tweetId": tweet_id,
        "count": count,
        "includePromotedContent": false,
    });
    if let Some(c) = cursor {
        vars["cursor"] = Value::String(c.to_string());
    }
    vars
}

pub fn engagers_features() -> Value {
    json!({
        "rweb_video_screen_enabled": false,
        "profile_label_improvements_pcf_label_in_post_enabled": true,
        "rweb_tipjar_consumption_enabled": true,
        "responsive_web_graphql_exclude_directive_enabled": true,
        "verified_phone_label_enabled": false,
        "creator_subscriptions_tweet_preview_api_enabled": true,
        "responsive_web_graphql_timeline_navigation_enabled": true,
        "responsive_web_graphql_skip_user_profile_image_extensions_enabled": false,
        "premium_content_api_read_enabled": false,
        "communities_web_enable_tweet_community_results_fetch": true,
        "c9s_tweet_anatomy_moderator_badge_enabled": true,
        "responsive_web_grok_analyze_button_fetch_trends_enabled": false,
        "responsive_web_grok_analyze_post_followups_enabled": false,
        "responsive_web_jetfuel_frame": false,
        "responsive_web_grok_share_attachment_enabled": false,
        "responsive_web_grok_analysis_button_from_backend": false,
        "responsive_web_grok_image_annotation_enabled": false,
        "responsive_web_grok_imagine_annotation_enabled": false,
        "responsive_web_grok_community_note_auto_translation_is_enabled": false,
        "responsive_web_grok_show_grok_translated_post": false,
        "articles_preview_enabled": true,
        "responsive_web_edit_tweet_api_enabled": true,
        "graphql_is_translatable_rweb_tweet_is_translatable_enabled": true,
        "view_counts_everywhere_api_enabled": true,
        "longform_notetweets_consumption_enabled": true,
        "responsive_web_twitter_article_tweet_consumption_enabled": true,
        "post_ctas_fetch_enabled": false,
        "freedom_of_speech_not_reach_fetch_enabled": true,
        "standardized_nudges_misinfo": true,
        "tweet_with_visibility_results_prefer_gql_limited_actions_policy_enabled": true,
        "longform_notetweets_rich_text_read_enabled": true,
        "longform_notetweets_inline_media_enabled": true,
        "responsive_web_enhance_cards_enabled": false,
        "content_disclosure_indicator_enabled": false,
        "content_disclosure_ai_generated_indicator_enabled": false
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_thread_asks_x_for_the_order_it_was_opened_in() {
        let mode = |sort| tweet_detail_variables("1", None, sort)["rankingMode"].clone();
        assert_eq!(mode(ReplySort::Top), "Relevance");
        assert_eq!(mode(ReplySort::Newest), "Recency");
        assert_eq!(mode(ReplySort::Liked), "Likes");
    }
}
