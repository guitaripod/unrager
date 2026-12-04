pub mod articles;
pub mod error;
pub mod llm;
pub mod notif_sync;
pub mod quotes;
pub mod routes;
pub mod sse;
pub mod state;

use axum::Router;
use axum::extract::{Request, State};
use axum::http::{HeaderValue, StatusCode, Uri, header};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use state::AppState;
use std::net::SocketAddr;
use std::sync::Arc;
use tokio::net::TcpListener;
use tower_http::compression::CompressionLayer;
use tower_http::trace::TraceLayer;

pub use error::ApiError;

const VERSION_HEADER: &str = "x-unrager-version";

pub async fn serve(addr: SocketAddr, filter_only: bool) -> crate::error::Result<()> {
    let state = Arc::new(AppState::build(filter_only).await?);
    if !filter_only {
        let warm_client = state.gql.clone();
        tokio::spawn(async move { warm_client.warm_transaction_key().await });
    }
    write_lockfile(&state)?;
    let (shutdown_tx, shutdown_rx) = tokio::sync::watch::channel(false);
    if state.x_session_loaded {
        spawn_ingest(&state, shutdown_rx);
    } else if !filter_only {
        spawn_ingest_once_signed_in(&state, shutdown_rx);
    }
    spawn_housekeeping(&state);
    let app = router(state.clone());

    if filter_only {
        tracing::info!("unrager filter server listening on http://{addr} (filter only)");
    } else {
        tracing::info!("unrager server listening on http://{addr}");
    }

    let listener = TcpListener::bind(addr)
        .await
        .map_err(|e| crate::error::Error::Config(format!("bind {addr}: {e}")))?;

    let cleanup_state = state.clone();
    let shutdown = async move {
        wait_for_shutdown().await;
        let _ = shutdown_tx.send(true);
        remove_lockfile(&cleanup_state);
    };

    axum::serve(listener, app.into_make_service())
        .with_graceful_shutdown(shutdown)
        .await
        .map_err(|e| crate::error::Error::Config(format!("serve: {e}")))?;

    Ok(())
}

/// Daily pruning for a server that stays up for weeks: `open` only prunes
/// expired filter verdicts and read marks at startup, so without this both
/// tables and their in-memory copies would grow for as long as it runs.
fn spawn_housekeeping(state: &Arc<AppState>) {
    let state = state.clone();
    tokio::spawn(async move {
        let mut daily = tokio::time::interval(std::time::Duration::from_secs(24 * 3600));
        daily.tick().await;
        loop {
            daily.tick().await;
            if let Err(e) = state.filter_cache.lock().await.prune() {
                tracing::warn!("filter cache prune failed: {e}");
            }
            if let Err(e) = state.seen.lock().await.prune() {
                tracing::warn!("seen store prune failed: {e}");
            }
        }
    });
}

/// How often a server that is serving read-only checks whether the process
/// holding the feed-writer lock has let it go.
const WRITER_LOCK_RETRY: std::time::Duration = std::time::Duration::from_secs(60);

/// How long a server that started without X cookies waits before looking
/// for them again, doubling up to `SESSION_RETRY_MAX` while they stay out of
/// reach, so a locked keyring isn't asked every minute.
const SESSION_RETRY: std::time::Duration = std::time::Duration::from_secs(60);
const SESSION_RETRY_MAX: std::time::Duration = std::time::Duration::from_secs(10 * 60);

/// Starts the ingest worker once there is an X session to fetch with. A
/// server started at boot, before the desktop session unlocked the keyring,
/// has none; the first request that needs X re-extracts it, and this looks
/// for it (the session cache first, then the browser) meanwhile, so the feed
/// fills without a restart.
fn spawn_ingest_once_signed_in(
    state: &Arc<AppState>,
    mut shutdown_rx: tokio::sync::watch::Receiver<bool>,
) {
    let state = state.clone();
    tokio::spawn(async move {
        let mut wait = SESSION_RETRY;
        while !state.gql.has_session() {
            tokio::select! {
                _ = tokio::time::sleep(wait) => {}
                res = shutdown_rx.changed() => if res.is_err() || *shutdown_rx.borrow() { return; },
            }
            wait = (wait * 2).min(SESSION_RETRY_MAX);
            if state.gql.has_session() {
                break;
            }
            match crate::auth::chromium::load_session().await {
                Ok(session) => state.gql.adopt_session(session),
                Err(e) => tracing::debug!("still no X session: {e}"),
            }
        }
        tracing::info!("X session available; starting feed ingest");
        spawn_ingest(&state, shutdown_rx);
    });
}

/// Take the feed-writer lock and launch the background ingest worker. While
/// another process (a second serve, or a TUI) owns the lock, this process
/// serves read-only from the shared `feed.db` and keeps trying, so it takes
/// over the moment that process exits.
fn spawn_ingest(state: &Arc<AppState>, mut shutdown_rx: tokio::sync::watch::Receiver<bool>) {
    let state = state.clone();
    tokio::spawn(async move {
        let mut said_read_only = false;
        let store = loop {
            match crate::store::feed::FeedStore::open_writer(&state.feed_db_path) {
                Ok(Some(store)) => break store,
                Ok(None) if !said_read_only => {
                    said_read_only = true;
                    tracing::info!(
                        "feed writer lock held elsewhere; serving read-only from feed.db until it is free"
                    );
                }
                Ok(None) => {}
                Err(e) => tracing::warn!("failed to open feed store for writing: {e}"),
            }
            tokio::select! {
                _ = tokio::time::sleep(WRITER_LOCK_RETRY) => {}
                res = shutdown_rx.changed() => if res.is_err() || *shutdown_rx.borrow() { return; },
            }
        };
        let classifier = state.classifier.lock().await.handle();
        tracing::info!("feed ingest worker owns the writer lock");
        crate::store::ingest::run(
            state.gql.clone(),
            classifier,
            state.filter_cache.clone(),
            store,
            state.feed_cfg.clone(),
            state.activity.clone(),
            shutdown_rx,
        )
        .await;
    });
}

/// Everything the browser extension needs. Always served, including under
/// `--filter-only`.
fn filter_routes() -> Router<Arc<AppState>> {
    Router::new()
        .route("/health", get(routes::health::health))
        .route("/ai-replies", get(routes::ai_replies::list))
        .route("/classify", post(routes::classify::classify))
        .route("/filter/status", get(routes::classify::status))
        .route("/filter/warm", post(routes::classify::warm))
        .route("/filter/stats", get(routes::filter::stats))
        .route("/filter/overrides", post(routes::filter::set_overrides))
        .route(
            "/config/filter",
            get(routes::config::get_filter).patch(routes::config::patch_filter),
        )
}

async fn reject_when_filter_only(
    State(state): State<Arc<AppState>>,
    request: Request,
    next: Next,
) -> Response {
    if state.filter_only {
        return ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "filter_only",
            "this unrager server runs with --filter-only (all the browser extension needs); \
             run `unrager setup --apps` to serve the iPhone app too",
        )
        .into_response();
    }
    next.run(request).await
}

/// Browsers attach `Origin` to every cross-site request and to any
/// non-GET same-site one. The browser extension's requests carry its own
/// extension origin and the native apps send none, so anything else is a web
/// page trying to drive this server through its visitor's browser (post as
/// them, rewrite their rules) and is refused.
///
/// A page can also make itself same-site by pointing its own name's DNS at
/// this machine (DNS rebinding); its reads then carry no `Origin`, but their
/// `Host` is that public name. So a request without the extension's origin
/// (an app's, or a rebound page's) is only answered at a host no one can
/// register publicly; the extension may use any address it was given.
async fn reject_web_origins(request: Request, next: Next) -> Response {
    let headers = request.headers();
    let refusal = match headers.get(header::ORIGIN) {
        Some(origin) if is_extension_origin(origin) => None,
        Some(_) => Some("unrager only answers its browser extension and apps, not web pages"),
        None if headers.get(header::HOST).is_none_or(is_private_host) => None,
        None => Some(
            "unrager answers its apps at localhost, an IP address, or a local or Tailscale \
             name (.local, .lan, .home.arpa, .ts.net), not at a public name",
        ),
    };
    match refusal {
        Some(message) => {
            ApiError::new(StatusCode::FORBIDDEN, "forbidden_origin", message).into_response()
        }
        None => next.run(request).await,
    }
}

/// Whether a `Host` header names this machine in a way a web page can't
/// borrow: an IP address, a single-label name (`localhost`, a bare hostname),
/// or a name under a suffix that never resolves on the public internet,
/// Tailscale's `ts.net` included.
fn is_private_host(host: &HeaderValue) -> bool {
    const PRIVATE_SUFFIXES: [&str; 11] = [
        ".localhost",
        ".local",
        ".lan",
        ".home",
        ".internal",
        ".intranet",
        ".corp",
        ".private",
        ".home.arpa",
        ".localdomain",
        ".ts.net",
    ];
    let Ok(host) = host.to_str() else {
        return false;
    };
    let name = match host.strip_prefix('[') {
        Some(bracketed) => {
            return bracketed
                .split(']')
                .next()
                .is_some_and(|ip| ip.parse::<std::net::Ipv6Addr>().is_ok());
        }
        None => host.rsplit_once(':').map_or(host, |(name, _port)| name),
    };
    let name = name.trim_end_matches('.').to_ascii_lowercase();
    !name.is_empty()
        && (name.parse::<std::net::IpAddr>().is_ok()
            || !name.contains('.')
            || PRIVATE_SUFFIXES.iter().any(|suffix| name.ends_with(suffix)))
}

/// Tells every client which unrager answered, so the browser extension can
/// flag a version it no longer matches without polling for it.
async fn stamp_version(mut response: Response) -> Response {
    response.headers_mut().insert(
        VERSION_HEADER,
        HeaderValue::from_static(env!("CARGO_PKG_VERSION")),
    );
    response
}

fn is_extension_origin(origin: &HeaderValue) -> bool {
    let origin = origin.to_str().unwrap_or_default();
    [
        "chrome-extension://",
        "moz-extension://",
        "safari-web-extension://",
    ]
    .iter()
    .any(|scheme| origin.starts_with(scheme))
}

fn router(state: Arc<AppState>) -> Router {
    let app_routes = app_routes().route_layer(middleware::from_fn_with_state(
        state.clone(),
        reject_when_filter_only,
    ));
    let api = filter_routes().merge(app_routes);

    Router::new()
        .nest("/api", api)
        .fallback(fallback)
        .layer(middleware::from_fn(error::json_errors))
        .layer(axum::extract::DefaultBodyLimit::max(64 * 1024 * 1024))
        .layer(CompressionLayer::new())
        .layer(middleware::from_fn(reject_web_origins))
        .layer(middleware::map_response(stamp_version))
        .layer(TraceLayer::new_for_http())
        .with_state(state)
}

/// Everything the iPhone app uses beyond the filter; `router` closes it to
/// `--filter-only` servers.
fn app_routes() -> Router<Arc<AppState>> {
    Router::new()
        .route("/whoami", get(routes::whoami::whoami))
        .route("/sources/home", get(routes::timeline::home))
        .route("/sources/user/{handle}", get(routes::timeline::user))
        .route(
            "/sources/user/{handle}/replies",
            get(routes::timeline::user_replies),
        )
        .route("/sources/search", get(routes::timeline::search))
        .route(
            "/sources/search/people",
            get(routes::timeline::search_people),
        )
        .route("/sources/mentions", get(routes::timeline::mentions))
        .route("/sources/bookmarks", get(routes::timeline::bookmarks))
        .route(
            "/sources/notifications",
            get(routes::timeline::notifications),
        )
        .route("/feed/status", get(routes::feed::status))
        .route("/rate-limits", get(routes::limits::rate_limits))
        .route("/tweet/{id}", get(routes::tweet::single))
        .route(
            "/tweets/{tweet_id}/analytics",
            get(routes::tweet::analytics),
        )
        .route("/tweets/{tweet_id}", delete(routes::posts::delete))
        .route("/tweets/{tweet_id}/quotes", get(routes::posts::quotes))
        .route(
            "/tweets/{tweet_id}/insights",
            get(routes::insights::insights),
        )
        .route(
            "/tweets/{tweet_id}/reposters",
            get(routes::insights::reposters),
        )
        .route("/insights", post(routes::insights::batch))
        .route("/flags", post(routes::flags::flags))
        .route("/thread/{id}", get(routes::tweet::thread))
        .route("/article/{tweet_id}", get(routes::tweet::article))
        .route("/about/{rest_id}", get(routes::about::about))
        .route("/profile/{handle}", get(routes::profile::profile))
        .route("/likers/{tweet_id}", get(routes::profile::likers))
        .route("/engage/{tweet_id}/like", post(routes::engage::like))
        .route("/engage/{tweet_id}/unlike", post(routes::engage::unlike))
        .route(
            "/tweets/{tweet_id}/retweet",
            post(routes::engage::retweet).delete(routes::engage::unretweet),
        )
        .route(
            "/tweets/{tweet_id}/bookmark",
            post(routes::engage::bookmark).delete(routes::engage::unbookmark),
        )
        .route(
            "/users/{user_id}/follow",
            post(routes::users::follow).delete(routes::users::unfollow),
        )
        .route(
            "/users/{user_id}/mute",
            post(routes::moderation::mute).delete(routes::moderation::unmute),
        )
        .route(
            "/users/{user_id}/block",
            post(routes::moderation::block).delete(routes::moderation::unblock),
        )
        .route("/users/{user_id}/followers", get(routes::users::followers))
        .route("/users/{user_id}/following", get(routes::users::following))
        .route("/compose", post(routes::compose::compose))
        .route("/reply/{tweet_id}", post(routes::compose::reply))
        .route("/media/upload", post(routes::media::upload))
        .route(
            "/seen",
            get(routes::seen::list)
                .post(routes::seen::mark)
                .delete(routes::seen::clear),
        )
        .route("/seen/{id}", get(routes::seen::check))
        .route(
            "/notifications/seen",
            get(routes::seen::notifications_seen_get).put(routes::seen::notifications_seen_put),
        )
        .route(
            "/session",
            get(routes::session::get).patch(routes::session::patch),
        )
        .route("/media/{tweet_id}/{index}", get(routes::media::proxy))
        .route("/sse/filter", get(sse::filter_stream))
        .route(
            "/sse/ask",
            get(sse::ask_stream).post(sse::ask_context_stream),
        )
        .route("/sse/brief", get(sse::brief_stream))
        .route("/sse/translate", get(sse::translate_stream))
        .route("/sse/article-summary", get(sse::article_summary_stream))
}

async fn fallback(uri: Uri) -> impl IntoResponse {
    (
        StatusCode::NOT_FOUND,
        format!(
            "unrager is an API-only server — no route for {}. The API lives under /api.",
            uri.path()
        ),
    )
}

fn write_lockfile(state: &AppState) -> crate::error::Result<()> {
    let path = state.lock_path.clone();
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    std::fs::write(&path, std::process::id().to_string()).map_err(|e| {
        crate::error::Error::Config(format!("write lockfile {}: {e}", path.display()))
    })?;
    Ok(())
}

fn remove_lockfile(state: &AppState) {
    let _ = std::fs::remove_file(&state.lock_path);
}

async fn wait_for_shutdown() {
    use tokio::signal;
    let ctrl_c = async {
        let _ = signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let term = async {
        let _ = signal::unix::signal(signal::unix::SignalKind::terminate())
            .expect("sigterm handler")
            .recv()
            .await;
    };
    #[cfg(not(unix))]
    let term = std::future::pending::<()>();
    tokio::select! {
        _ = ctrl_c => {}
        _ = term => {}
    }
    tracing::info!("shutdown signal received");
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::Body;
    use tower::Service;

    async fn status_for(origin: Option<&str>) -> StatusCode {
        status_for_host(origin, None).await
    }

    async fn status_for_host(origin: Option<&str>, host: Option<&str>) -> StatusCode {
        let mut app = Router::new()
            .route("/api/health", get(|| async { "ok" }))
            .layer(middleware::from_fn(reject_web_origins));
        let mut request = axum::http::Request::builder().uri("/api/health");
        if let Some(origin) = origin {
            request = request.header(header::ORIGIN, origin);
        }
        if let Some(host) = host {
            request = request.header(header::HOST, host);
        }
        app.call(request.body(Body::empty()).unwrap())
            .await
            .unwrap()
            .status()
    }

    #[test]
    fn every_route_registers_without_a_conflict() {
        let _ = filter_routes().merge(app_routes());
    }

    #[tokio::test]
    async fn web_pages_are_refused_but_the_extension_and_apps_are_not() {
        assert_eq!(status_for(None).await, StatusCode::OK);
        assert_eq!(
            status_for(Some("chrome-extension://abcdefghijklmnopabcdefghijklmnop")).await,
            StatusCode::OK
        );
        assert_eq!(
            status_for(Some("moz-extension://1234")).await,
            StatusCode::OK
        );
        for origin in ["https://evil.example", "null", "http://localhost:7777"] {
            assert_eq!(
                status_for(Some(origin)).await,
                StatusCode::FORBIDDEN,
                "{origin}"
            );
        }
    }

    #[tokio::test]
    async fn a_rebound_public_name_is_refused_but_local_names_and_addresses_are_not() {
        for host in [
            "localhost:7777",
            "127.0.0.1:7777",
            "[::1]:7777",
            "100.127.250.64:7777",
            "192.168.1.20",
            "arch:7777",
            "macbook.taila1a09.ts.net:7777",
            "studio.local",
            "nas.home.arpa:7777",
            "dev.localhost:7777",
        ] {
            assert_eq!(
                status_for_host(None, Some(host)).await,
                StatusCode::OK,
                "{host}"
            );
        }
        for host in [
            "evil.example:7777",
            "attacker.com",
            "rebind.it.:7777",
            "[evil]:7777",
            "",
        ] {
            assert_eq!(
                status_for_host(None, Some(host)).await,
                StatusCode::FORBIDDEN,
                "{host}"
            );
        }
        assert_eq!(
            status_for_host(
                Some("chrome-extension://abcdefghijklmnopabcdefghijklmnop"),
                Some("unrager.example.com:7777")
            )
            .await,
            StatusCode::OK,
            "the extension may be pointed at any address"
        );
        assert_eq!(
            status_for_host(Some("https://evil.example"), Some("localhost:7777")).await,
            StatusCode::FORBIDDEN
        );
    }
}
