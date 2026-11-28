use crate::server::state::AppState;
use axum::Json;
use axum::extract::State;
use serde::Serialize;
use std::sync::Arc;

#[derive(Debug, Serialize)]
pub struct AiRepliesResponse {
    pub enabled: bool,
    /// The listed account ids, as strings since they don't fit a JS number.
    pub ids: Vec<String>,
}

/// `GET /api/ai-replies` — the accounts `[ai_replies] hide` leaves out, for
/// the browser extension to prune x.com's own timelines and replies with.
/// Empty while the list is off.
pub async fn list(State(state): State<Arc<AppState>>) -> Json<AiRepliesResponse> {
    let mut ids: Vec<u64> = if state.ai_replies.enabled() {
        state.ai_replies.snapshot().iter().copied().collect()
    } else {
        Vec::new()
    };
    ids.sort_unstable();
    Json(AiRepliesResponse {
        enabled: state.ai_replies.enabled(),
        ids: ids.into_iter().map(|id| id.to_string()).collect(),
    })
}
