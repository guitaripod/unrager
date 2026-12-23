# Development

## Build

```sh
cargo build --release
cargo install --path .   # installs to ~/.cargo/bin/unrager
```

Nightly rustc may SIGILL during release LTO. `.cargo/config.toml` sets `RUST_MIN_STACK=128M` to work around it. Stable toolchain doesn't need it.

## CI gate

GitHub runs nothing for this repo; the scripts in `ci/` do, on arch, with the Mac over ssh for what needs macOS. Run before committing:

```sh
cargo fmt --all -- --check
cargo clippy --all-targets -- -D warnings
cargo test
```

Then `ci/check.sh` on the commit before pushing: every feature flavor (`tui`, and plain `--no-default-features`), the extension's and UnragerKit's tests, the Mac, and what crates.io would receive. Code or tests that need `axum` or another server-only dependency must be gated on `feature = "server"`, or the tui and cli flavors stop compiling. `--no-mac` skips the Mac when it is off. A pull request from someone else is not checked by anything until you run `ci/check.sh` on its commit; read its changes first, because the check runs its code.

Always run the CI gate after making changes, without waiting to be asked. Then `cargo install --path .` so the user can immediately run the updated binary.

`unrager-query-ids.timer` (systemd --user on arch, units in `ci/systemd/`) runs `ci/query-ids.sh` every Monday and opens an issue when X's query IDs have moved away from the fallbacks.

## Releasing a new version

1. Roll the `## [Unreleased]` section in `CHANGELOG.md` into a new `## [X.Y.Z] — YYYY-MM-DD` entry, add a fresh empty `[Unreleased]`, and update the link refs at the bottom of the file
2. Bump `version` in `Cargo.toml` **and** in `browser/extension/manifest.json` (a test fails when they differ; the extension's version is the crate version without any pre-release suffix)
3. `cargo check` to update `Cargo.lock`
4. Commit: `chore: bump version to X.Y.Z` (include the CHANGELOG edit in the same commit)
5. Tag (no `v` prefix): `git tag X.Y.Z`
6. `ci/release.sh X.Y.Z` on arch, with the Mac on. It checks the tag, builds and tries the twelve downloads, and only then pushes master and the tag, makes the GitHub release with the CHANGELOG section as its text, and publishes `unrager-model` + `unrager` to crates.io. **Never do those by hand** (`gh release create`, `cargo publish`); if it stops part way, run it again and it skips what is out. `--build-only` stops before anything is public.

Do NOT force-push tags that already have a release. If post-release fixes are needed, they go into the next version.

crates.io uses cargo's own login (`~/.cargo/credentials.toml`).

## Architecture

- `src/main.rs` — clap dispatch: bare `unrager` → TUI, subcommands → one-shot CLI
- `src/tui/` — the TUI (ratatui + crossterm + tokio async event loop)
  - `app.rs` — App struct, construction, `handle_event` dispatch, core utilities
  - `app_keys.rs` — all key handlers (main dispatch, source/detail/command/ask/brief panes)
  - `app_fetch.rs` — async fetch dispatch + result handling (timelines, threads, notifications, likers)
  - `app_llm.rs` — filter classification, translate, ask view, brief/profile view
  - `app_nav.rs` — source switching, history, browser/clipboard, engagement, feed toggles
  - `ui.rs` — all rendering (draw functions, tweet_lines, help overlay)
  - `filter.rs` — rage filter (Ollama classifier, sqlite cache, rubric parsing, shared Ollama helpers)
  - `media.rs` — kitty graphics (transmit, placeholders, registry)
  - `source.rs` — Source struct, fetch_page dispatchers for all feed types
  - `focus.rs` — TweetDetail for the detail pane (focal + replies)
  - `event.rs` — Event enum, event loop with tick/render/key/resize
  - `seen.rs` — read-tracking sqlite (2-day retention)
  - `session.rs` — session persistence (json)
  - `test_util.rs` — test-only App factory and tweet/page builders
- `src/cli/` — one module per subcommand (whoami, home, read, etc.)
  - `eval.rs` — `unrager eval`: runs the configured model over `tui::eval`'s bundled made-up posts with the default rules, or with `--posts <file>` over the user's own labelled posts (same JSONL; `about`, `rule` (number or list), `source`, `lang` optional) with their own rules, through `ClassifierHandle::classify_scored` (the filter's exact request via `verdict_request`, plus `logprobs` for `hide_probability`). Reports wrongly hidden / rage caught with Wilson intervals, unreadable answers, P(HIDE) AUC and rage caught at 2%/5% good posts hidden, right-rule rate and wrong hides per rule, source/language slices, p50/p95 latency; `--repeat N` majority-votes and counts flips, `--save`/`--against` write and compare per-post runs keyed by a text hash (exact McNemar). The pass/fail line only passes or fails when the intervals clear the limits (`--strictness`, `--model`, `--mistakes`)
  - `setup.rs` — `unrager setup`: runs `checks::llm`, installs the background service (systemd user unit / launchd agent; only files carrying `MANAGED_MARKER` are ever rewritten, a hand-written unit is just restarted), writes the extension embedded via `include_bytes!` (`EXTENSION_FILES`; tests fail if a file in `browser/extension/` or one the manifest/popup references isn't listed) to `data_dir/browser-extension`, and remembers `--apps`/`--bind` in `data_dir/setup.json`. `--refresh` (hidden) is what `unrager update` runs from the new binary: restart the installed service, rewrite an already-unpacked extension, change nothing else.
  - `checks.rs` — the ✓/!/✗ checks shared by `doctor` and `setup`: model reachability + a real generation for OpenAI-compatible servers, probing common local model-server ports for a paste-ready `[llm]` snippet, `/api/health` of the running server, the unpacked extension's version
- `src/auth/` — chromium cookie extraction + OAuth 2.0 PKCE
- `src/gql/` — GraphQL client, query ID scraper, endpoint builders
- `src/parse/` — response → Tweet/User structs
- `src/store/` — materialized Home buffer + shared caches (gated `any(tui, server)`)
  - `feed.rs` — `FeedStore` over `feed.db`: capped per-variant ring buffer (For You = `ingest_seq DESC`, Following = `created_at DESC`), keyset pagination, `fs2` flock writer lock (`open_writer`/`open_reader`), verdict column, freshness `feed_meta`
  - `about.rs` — `AboutStore` (`about.db`, shared TUI+server) + `AboutFetcher` (single-flight `AboutAccountQuery`, only `Ok` outcomes cached); backs the TUI flag column and `GET /api/about/{rest_id}` (`src/server/routes/about.rs` → `unrager_model::AboutView`, status resolved/none/deferred)
  - `community.rs` — `CommunityCache`: opt-in (`[about] community_cache`, server only) batched `GET /lookup?users=a,b` against the X-Posed community cache (`x-posed-cache.xaitax.workers.dev`), consulted by `AboutFetcher::resolve` after `about.db` and before X, ahead of the rate-limit check. Lookups within 150 ms share a request (100 handles max); a record is used only when its `id` equals the author's rest_id and its `t` is under 60 days old; a failed request pauses it for 60 s, an unknown handle for 10 min. Results land in `about.db` as `AboutProfile { community: true }` (no verification, empty name) and expire after 14 days; nothing is ever contributed back
  - `ai_replies.rs` — `AiReplies`: opt-in (`[ai_replies] hide`) Blocked for AI Reply list, account ids from `blockedforaireply.com/api/ids.txt` refreshed every 30 min with `If-None-Match` and saved to `ai-replies.txt` in the cache dir (a body with anything but ids is rejected whole). `drop_posts` removes listed authors' posts and reposts plus the replies that follow them in the list, keeping an opened post; `lists_all` says a notification only listed people are in. Applied by the server to Home, search and mentions (`serve_pruned`), thread replies and notifications, and by the TUI in `handle_timeline_loaded` (Home/Search/Mentions) and `without_listed_accounts` (thread pages after the focal, notifications); never profiles or bookmarks. `GET /api/ai-replies` (a filter route) hands the ids to the extension
  - `ingest.rs` — background worker (`run`) + `Activity` gate: poll → parse → classify (reusing `FilterCache`/`ClassifierHandle`) → upsert → trim. Parks on **buffer saturation, not idle time** (`buffer_saturated`): it keeps topping the buffer up in the background until For You hits the cap and Following hits the cap or goes "dry" (a poll surfaces nothing new), then parks (no fetching/GPU) until a client wakes it — so the buffer is already large when the app opens. Polls briskly (`active_poll_secs`) only while a client is active (`ACTIVE_WINDOW_SECS`), otherwise the slower `recent_poll_secs` while still filling. (There is no longer an `idle_after_secs` time-based park.)
- `src/model.rs` — Tweet, User, Media, MediaKind
- `src/util.rs` — shared utilities (short_count, parse_tweet_ref)

## Guides by folder

Read the one for the part you are changing; each is the only home of its rules.

- `ios/CLAUDE.md`: the iPhone and iPad app, and `UnragerKit/`.
- `browser/CLAUDE.md`: the browser extension.
- `demos/CLAUDE.md`: the films and picture sets made for X.
- `brand/README.md`: the icon.

Every icon (extension, iOS, site, README) is drawn by `./brand/make.py` from `brand/geometry.py`; never edit one by hand. `brand/README.md` lists the files and what to refresh after a change.

## Server API

API errors answer `{error, kind}` plus `retry_after_secs` and `reason` where they apply: 404 `not_found`, 410 `unavailable` (reason `suspended`, `protected`, `deleted`), 429 `rate_limited` (and a `Retry-After` header), 503 `offline`, 402 `credits`, 401 `auth`, 400 `bad_request` (also for every axum extractor rejection); `UnragerKit`'s `APIError.from` maps them. A repost reaches clients as the ORIGINAL post with `retweeted_by` set (`parse_tweet_node` reads `retweeted_status_result`). A notification's `others_count` is the people beyond those in `actors` (X lists everyone it counts in "and N others", so `RawNotification::people_count` takes the larger of the two), groups about one post that X sent apart are folded into the newest (`merge_repeated_groups`), a "New post notifications for …" row is type `Post` and gets its post from `GET /i/api/2/notifications/device_follow.json` (`whisper::attach_followed_posts`, re-read when a row is newer than the last read or one is still missing after 5 min; `GqlClient::get_rest`), and a Community Note carries its text as the snippet and its page as `url` (X never says which post it is about). `unrager notifs --raw [--cursor C | --posts]` and `unrager home --raw` dump what X sent. A quote X named without sending is `quoted_tweet_id`; `server/quotes.rs` fetches it on its own task (a page waits `PAGE_WAIT`, a late answer is remembered) and what stays unfetched reaches the app, which shows `QuotedPostView.configureMissing`. Long posts keep their links in `note_tweet…entity_set`, merged into `entities.urls` by `with_note_links`. Notifications read state follows X's own marker, which is the one x.com's badge uses: a first page carries it as the `TimelineMarkEntriesUnreadGreaterThanSortIndex` instruction (`NotificationPage::unread_after_ms`, a notification is unread when its time is above it) and `POST /i/api/2/notifications/all/last_seen_cursor.json` with the page's `Top` cursor moves it (`whisper::mark_notifications_seen`). `src/server/notif_sync.rs` folds X's marker into the shared `/api/notifications/seen` marker on every first page (and refreshes it when a `GET` finds it older than 20 s), and passes a client's `PUT` on to X only when it covers the page's newest notification, since X can only be told "read up to the top". `src/tui/notif_sync.rs` does the same for the TUI's per-id seen store: ids X has read are marked read, and once every id on the first page is read X is told once. Replies, mentions and quotes carry `target_tweet_favorited` so the iPhone app's `NotificationLikes` can offer a heart; a likes row's swipe opens `LikersViewController` for the post (`NotificationPresentation.likedPostID`), not the row's few named actors.

The stats on the user's own posts are served cache-first from `insights.db` (`src/store/insights.rs`: per post and part (analytics, likers, reposters, quotes' first page), when X answered, the like/repost count the client saw then, the page size; fresh for 60 s on a post under 2 h old, 3 min under a day, 15 min under a week, 2 h after, quotes four times as long, and stale at once when the client's count rose past the one seen; pruned to 30 days and 8,000 rows). `GET /api/tweets/{id}/insights?parts=&count=&likes=&reposts=&wait=` and `POST /api/insights` (`{posts: [{id, likes, reposts}], parts, count}` → `unrager_model::InsightsBatch`, at most 60 posts) answer from it (`src/server/routes/insights.rs`): a fresh part as is, a stale one at once with a refresh started behind the answer (`refreshing`), a missing one waited for (`wait`, the GET default) or, for the batch, which never waits, asked of X behind the answer, likers for every post first, then analytics, then reposters. Fetches are single-flight per post and part (`AppState::insight_lock`, a part fetched under 5 s ago is taken as is), at most 3 of those fetched behind an answer reach X at once (`insight_fetches`; one a client waits for skips the queue) and 36 wait their turn (`begin_refresh`); a part whose operation is cooling down or has no more than a tenth of X's window left (`GqlClient::spare_budget_wait`) is `deferred` with `retry_after_secs`, and a failure or hold-back is answered as such for 60 s (`note_setback`) rather than asked again; a client count of 0 answers likers/reposters as empty without X; only all parts failing is an error. `GET /api/tweets/{id}/quotes`' first page and `GET /api/tweets/{id}/reposters` (`focus::fetch_engagers`, `Favoriters`/`Retweeters`) page the lists. `POST /api/flags` (`{users: [{rest_id, handle}]}`, ≤ 200, → `unrager_model::FlagsResponse`) resolves countries from `about.db` and the community cache only (`AboutFetcher::resolve_known`), never X's 50-a-quarter-hour about lookups. `GET /api/whoami` is kept 10 min per `twid`. Besides the read routes the app uses `DELETE /api/tweets/{id}`, `POST|DELETE /api/users/{id}/mute` and `/block`, `GET /api/tweets/{id}/quotes`, and `GET /api/profile/{handle}?tweets=false` (the header alone; a pinned post comes as `pinned`, never inside `tweets`). Posting never starts an OAuth login on the server: `oauth::load_or_refresh` answers 401 `auth` instead.

Server side: `POST /api/classify` (`src/server/routes/classify.rs`, batch ≤100, shared `FilterCache` + `ClassifierHandle`, omits posts the model failed on; `cached_only: true` answers from the cache alone; each verdict carries the rule behind a hide as `reason` and `overridden` for the user's own call), `GET /api/filter/status` (model state: `ready`/`model_missing`/`unreachable`), `POST /api/filter/warm` (202 at once; `ClassifierHandle::warm` sends the filter's prompt with a one-token answer, skipped when the model answered within `WARM_FOR` = 60 s or a warm-up is running), `POST /api/filter/overrides` and `GET /api/filter/stats` (`src/server/routes/filter.rs`). Every response carries `x-unrager-version`. `unrager serve --filter-only` (what setup installs) loads no X session and answers only the filter routes; every other route returns 503 `filter_only`. A middleware refuses any request whose `Origin` isn't a browser-extension origin, so web pages can't drive the server (native clients send no `Origin`). Tampermonkey was tried first and abandoned: its userScripts gating silently never injected in Vivaldi.

When changing the server's `/api/*` contract, update the matching `UnragerKit` model/`APIClient` and the decoding tests in `UnragerKit/Tests/`.

## Key patterns

**Async events**: background work (fetches, media downloads, filter classification) spawns via `tokio::spawn`, sends results back through `EventTx` as typed `Event` variants. App handles them in `handle_event`. Never block the render loop.

**Semaphores**: media downloads use `Semaphore(4)`, filter classification uses `Semaphore(8)` (shared by every `ClassifierHandle`). Prevents hammering the model server or the CDN.

**Physical removal**: filtered tweets are removed from `source.tweets` on Hide verdict, not hidden via a visibility projection. Keeps cursor math simple.

**Render-time overrides**: the `p` (profile) key doesn't mutate global toggles. `is_own_profile()` is checked when building `RenderOpts` so metrics/names are forced visible only for that source.

**Materialized Home feed**: standing Home feeds (For You + Following) are served from `feed.db` instead of fetched live. The ingest worker (`src/store/ingest.rs`) runs in whichever process holds `feed.db.writer.lock` — `unrager serve` (spawned in `serve()`) or the TUI when no serve is up (`spawn_self_ingest` in `app.rs`); everyone else reads. The TUI fast-path is `App::try_fetch_from_store` in `app_fetch.rs`: it reads a keyset page, **seeds the in-memory `FilterCache` with each row's stored verdict**, and routes the page through the normal `handle_timeline_loaded` — so the existing classification gate treats every row as a cache hit (no Ollama) and shows it instantly, dropping Hide rows and only live-classifying genuinely-unclassified ones. On-demand sources (search/profile/thread/etc.) and a cold buffer fall back to the live path. Rate limits are tracked per budget in `GqlClient`'s `cooldowns` map (one budget per GraphQL operation, per legacy REST path, and one for background ingest): a 429 on search or Home can't freeze likes or follows, and background ingest reads (`GqlClient::post_background`) never freeze interactive reads/writes. `GqlClient` also keeps each operation's last `x-rate-limit-*` headers (`RateWindow`, recorded in `parse` for every answer, 429s included), served with the interactive cooldown at `GET /api/rate-limits` (`routes/limits.rs` → `unrager_model::RateLimitsResponse`) so a poller outside the server (rounds' `buyers` routine) can stop before it spends a budget the apps need. Freshness is exposed via `GET /api/feed/status` (`src/server/routes/feed.rs` → `unrager_model::FeedStatus`); every client renders an "updated Nm ago" indicator from it (the TUI reads `FeedStore::meta` in-process instead). `buffer_cap` is floored at 1 in both `FeedConfig::load` and `trim_to_cap` so it can never wipe the buffer.

## Logging

Daily rolling log file at `~/.cache/unrager/unrager.log.YYYY-MM-DD` via `tracing-appender`, keeping the `LOG_FILES_KEPT` (14) most recent files. Default level is `info` for the file (captures notification fetch lifecycle, filter decisions, milestone crossings); `--debug` upgrades file output to `debug`. Stderr stays at `warn`.

When debugging a silent failure — a fetch that seems stuck, missing data, a TUI action that does nothing — check the log file first: `tail -f ~/.cache/unrager/unrager.log.$(date +%Y-%m-%d)`. Add `tracing::info!`/`tracing::debug!` calls around any new async work you introduce. Events that deserve logging: spawn start, completion with counts, error paths, silent "skip" branches (loading locks, stale guards). Never use `println!`/`eprintln!` from within the TUI loop — it corrupts the render.

## Config and data paths

- `~/.config/unrager/session.json` — TUI state
- `~/.config/unrager/tokens.json` — OAuth tokens (0600)
- `~/.config/unrager/config.toml` — general settings (browser command, `cookie_browser` pin, query ID overrides)
- `~/.config/unrager/filter.toml` — rage filter rubric, `strictness` and `[llm]` model settings (`filter_model` gives the filter its own model) (auto-created from `src/tui/filter_default.toml`; rule edits over the API go through `FilterConfig::write_rules_into`, which keeps comments)
- `~/.local/share/unrager/browser-extension/` — the unpacked extension `unrager setup` writes; `setup.json` beside it remembers setup's `--apps`/`--bind`
- `~/.config/systemd/user/unrager-serve.service` (macOS: `~/Library/LaunchAgents/com.unrager.serve.plist`, log `~/Library/Logs/unrager-serve.log`) — the background server `unrager setup` installs
- `~/.cache/unrager/unrager.log.YYYY-MM-DD` — rolling log file (14 most recent kept)
- `~/.cache/unrager/seen.db` — read tracking (auto-pruned to 2 days)
- `~/.cache/unrager/filter.db` — filter verdict cache with the rule behind each hide (auto-pruned to 7 days; rubric-hash invalidates the rest) and the user's per-post overrides (kept 90 days)
- `~/.cache/unrager/insights.db` — the server's cache of X's analytics, likers, reposters and quotes for the user's own posts (30 days, 8,000 rows)
- `~/.cache/unrager/feed.db` — materialized Home buffer (capped ring, `[feed] buffer_cap` default 200/variant); `feed.db.writer.lock` is the `fs2` flock for the single ingest writer
- `~/.cache/unrager/query-ids.json` — scraped GraphQL query ID cache
- `~/.cache/unrager/media/<tweet_id>/` — downloaded attachments for external viewer (`m` key) and screenshot embeds; one subdir per tweet so Linux image viewers can arrow through siblings; whole subdirs LRU-pruned to 512 MB in the background at TUI startup (`external::prune_downloads`)
- `~/.cache/unrager/avatars/<sha256(url)>.bin` — author-avatar disk cache; LRU-pruned to 50 MB on startup; URL-keyed so X's per-upload URL rotation self-invalidates
- `~/.cache/unrager/emoji/<stem>.png` — color emoji PNGs (Twemoji) composited into screenshots; keyed by Twemoji filename stem, cached forever (tiny files)

## Emoji in screenshots

`src/tui/emoji_cache.rs` is the general color-emoji cache for the screenshot rasterizer (`ab_glyph` only draws monochrome outlines, so emoji must be image-composited). `screenshot.rs::paint_buffer` detects any emoji grapheme via `emoji_cache::is_emoji_grapheme` (an exact `emojis`-crate lookup — false-positive-safe against bare digits/`#`/`*`/CJK), maps it to a Twemoji filename stem via `twemoji_stem` (grabTheRightIcon rule: ZWJ present → keep all codepoints, else strip U+FE0F; then lowercase-hex join with `-`), and composites the cached PNG over the cell(s) at `UnicodeWidthStr::width`-many cells. On a miss it falls through to the outline font.

PNGs come from the maintained `jdecked/twemoji` fork (the original `twitter/twemoji` is frozen at Emoji 14.0). The version is **resolved at runtime** once per process via jsDelivr's data API (`resolve-then-pin`), falling back to `FALLBACK_TWEMOJI_VERSION` offline — so the latest emoji render without a rebuild. The only build-time-bound piece is detection: bump the `emojis` crate (and `FALLBACK_TWEMOJI_VERSION`) together when a new Emoji release lands. Flags are no longer special-cased — a flag is just an emoji whose stem is two regional indicators.

## Keeping README in sync

When adding or changing key bindings, features, CLI commands, or config paths, update `README.md` to match. The key bindings table, features section, and config table must stay current.

## Keeping the CHANGELOG in sync

Every user-facing commit (anything a user can notice — key bindings, fetch paths, rendering, CLI commands, defaults, error messages) appends a bullet to `## [Unreleased]` in `CHANGELOG.md` in the same commit, newest at the top of the section. Pure refactors, test changes, dependency bumps, and CI/build-hygiene commits don't need entries.

Match the existing style:

- Lead with a **bolded one-line user-facing claim** — the sentence you'd put in the commit subject — then a body explaining what the user can now do and what was broken if it's a fix.
- No first-person voice. Never write "I", "we", "myself", "us" as the author. The codebase is the subject, not the author. "users" is fine.
- Mechanism detail is welcome in the body when it earns its place, but the body must *support* the user-facing claim — don't open the body with internal symbol names (`submit_reply was reading detail.tweet`); open with what the user sees, then say *why* if it sharpens the picture.
- Don't summarize the diff. Summarize the change in behavior.

If you write a commit and find no `[Unreleased]` bullet matches it, that is the signal to write one — not a signal that the commit is somehow exempt.

## Adding a new key binding

1. Add the match arm in `handle_key` (global) or `handle_key_source`/`handle_key_detail` (pane-specific) in `app_keys.rs`
2. Add a help entry in `draw_help_overlay` in `ui.rs`
3. Bump the help popup height cap in `draw_help_overlay` if the content grows past it

## Adding a new source type

1. Add a variant to `SourceKind` in `source.rs` (with serde)
2. Add a fetch function and wire it into `fetch_page`
3. Add a command parser branch in `command.rs`
4. Classification and media queueing happen automatically via `handle_timeline_loaded`

## Feed modes

`V` toggles between All and Originals on Home feeds. Originals mode filters out replies (`in_reply_to_tweet_id.is_some()`), quote tweets (`quoted_tweet.is_some()`), and reposts (`Tweet::is_repost`: `retweeted_by` is set, since a repost is parsed as its original, or the `RT @` text of posts stored before that). Filtering happens in `handle_timeline_loaded` at load time — toggling reloads the source. Persisted in session as `feed_mode`.

## Translation

`T` translates the selected tweet to English via the filter's LLM backend (same `[llm]` config). Translations are ephemeral (in-memory HashMap, cleared on source switch). Press `T` again to revert. The prompt is a zero-temperature `max_tokens: 512` generation with a simple "translate to English" instruction. No caching, no semaphore — it's user-initiated and one-at-a-time.

## LLM backend infrastructure (Ollama + OpenAI-compatible)

`LlmConfig` in `filter.rs` (TOML table `[llm]`; `[ollama]` still loads via a serde alias) is the central type for every LLM call — filter, translate, ask, brief, whisper. `backend = "ollama"` (default) or `"openai"` (any OpenAI-compatible `/v1/chat/completions` server: LM Studio, vLLM, llama-server, SGLang, llama-swap), with an optional `api_key` sent as a bearer token and redacted from `Debug`. It provides:
- `ChatRequest { messages, thinking, temperature, max_tokens }` — backend-neutral; `build_body` translates it (`think`/`options.num_predict` for Ollama, top-level `chat_template_kwargs.enable_thinking`/`max_tokens` for OpenAI-compatible servers — confirmed live on SGLang that `extra_body` nesting is an SDK convention, not wire format)
- `chat()` / `chat_with_client()` — one-shot, parses `{message:{content}}` vs `{choices:[{message}]}`
- `stream_chat()` — dispatches to NDJSON (Ollama) or SSE `data:`/`[DONE]` (parsed by the pure, tested `parse_sse_data_line`)
- `list_models()` / `list_models_within()` (`/api/tags` vs `/v1/models`), `is_served_by()` (Ollama names without a tag mean `:latest`), `sees_images()` (Ollama models whose `/api/show` lists `vision`; an Ollama too old to list capabilities is trusted — ask skips image attach otherwise), `build_client()`/`build_streaming_client()`
- `for_filter()` — the config with `filter_model` swapped in: the filter (`Classifier::new`, `unrager eval`, doctor's first check) runs on it, while translate, ask, brief and whisper use `model`. The default Ollama model is `DEFAULT_OLLAMA_MODEL` (`qwen3:4b-instruct`, kept loaded 30 min by the default `keep_alive`); a configured model that isn't pulled falls back to it, then to any `gemma4` (`pick_fallback_model`).
- `for_quick()` — the config with `quick_model` swapped in as `model` (blank means `model`): translate and brief (the TUI's `T` and profile view, the server's `/sse/brief` and `/sse/translate` streams) run on it so they can use the small, always-loaded filter model, while ask stays on `model` (the 4B matches the 27B on translate and brief but is worse at open-ended ask, and its thinking mode returns nothing). Not part of `rubric_hash`; `unrager doctor` checks it when it names a model the others don't.

`rubric_hash` folds in the backend and the filter's model, so switching either invalidates cached verdicts (changing only `model` while `filter_model` is set doesn't). Ollama-only residency calls (`ask::preload`/`unload`, `keep_alive`) are no-ops on OpenAI-compatible servers. New LLM features must go through `ChatRequest` + these helpers, never hand-built JSON bodies.

## Filter

One-shot classifier (`thinking: false`, `temperature: 0`, `max_tokens: 8`) built from `filter.toml` by `Rubric`: the topics numbered 1..n, then (unless relaxed) the five built-in `RAGE_BAIT_RULES`, answered as `KEEP` or `HIDE <n>`. `Rubric::judge` maps the number back to the rule's label (a topic's own text, or a built-in's short name), which is the verdict's `reason` (`Judgement`). `strictness` (`Strictness`: relaxed, balanced by default, strict) changes the prompt: relaxed and balanced keep short or unclear posts and say "When in doubt, KEEP", strict judges authors too and says "When in doubt, HIDE". Verdicts cache to sqlite keyed by `(tweet_id, rubric_hash)` with a nullable `reason` column (added in place to older files) — editing the rubric (or strictness, backend, model) invalidates automatically. `classify_once` returns `None` when the backend never answered (unreachable, timeout, malformed reply): every caller shows the tweet but must NOT cache anything, or a cold-loading model pins fake KEEPs for the 7-day retention window. If the backend is down, the filter silently fails open.

Measure every change to the prompt, the built-in rules, the defaults or the recommended model with `unrager eval` (`src/cli/eval.rs` over `src/tui/eval.rs` and `src/tui/filter_eval.jsonl`: made-up posts labelled `hide`/`keep`/`either` against the default rules — never add real posts) and put the before/after numbers in the commit. Wrongly hidden good posts decide first, rage caught second: a wrongly hidden post is one the user never sees. Made-up posts flatter models: on 1,049 real posts from the user's feed, labelled against his rules (`unrager eval --posts`), every model did worse, and the large ones (the 27B, a 9B) hid a quarter to a third of good posts. Check a candidate on real posts too before recommending it; they never go in the repo.

The default model is `unrager-4b` (`hf.co/guitaripod/unrager-4b:Q4_K_M`, `DEFAULT_OLLAMA_MODEL`), Qwen3.5-4B fine-tuned on the exact default prompt that `Rubric::new` builds from `filter_default.toml`: the model learned those rule numbers and wording. Changing the default topics, the built-in `RAGE_BAIT_RULES` or the prompt text means retraining it (pipeline: `~/Dev/python-unrager-4b`, `prompts/default.txt` is the prompt it trained on) before shipping, or the rule named on a hidden post comes out wrong.

`FilterCache::get`/`lookup` answer, in order: the user's own posts (`exempt`, keyed from the `twid` cookie via `XSession::user_id`; always Keep, never judged or stored — the TUI's `prepare_filter_cache`, the ingest worker and the SSE stream mark them), the user's per-post overrides (`overrides` table, set by `POST /api/filter/overrides`, outrank the model in every client, survive rubric changes, pruned after 90 days; another process's overrides arrive through `refresh_overrides`, which rereads them when `PRAGMA data_version` moves), then the model's verdict under the current rubric. `seed` fills memory from `feed.db` rows without writing back. `stats` (behind `GET /api/filter/stats`) counts hides per rule under the current rubric.

## Media

Kitty graphics via Unicode virtual placements. Images downscaled to 400px max before transmit. Placement commands emitted per-frame with current pane width. `UNRAGER_DISABLE_KITTY=1` env var disables detection for testing/recording.

## Sound

`src/tui/sound.rs` supports two user-supplied sources, tried in order: (1) `[sound] source = "..."` in `config.toml` — slices/fades/downmixes/encodes via `ffmpeg` to a hash-cached Opus file (`~/.cache/unrager/mordor-user-<hash>.opus`), hash keyed on `(source, mtime, start, duration, fade_ms, volume)` so edits invalidate automatically; (2) a pre-encoded file the user drops at `config_dir/mordor-sound.{opus,ogg,oga,flac,mp3,wav}` — used raw. No built-in synthesized fallback: if no source is configured, Mordor mode is silent. Opt-in via `UNRAGER_SOUND=1`. Six stacked layers: (1) A1 + E♭2 tritone + detuned A1 drone cluster whose 0.125 Hz beating period equals the loop length so the pulse phase-locks; (2) A2 + D♯3 + F3 breathing chant with 5 Hz tremolo, windowed by `sin²(π·t/4)` for two swells per loop; (3) war drums — "great drum" on beats 1/5 (80→30 Hz pitch sweep, 200 ms decay), "kick" on beats 4/8 (150→45 Hz, 120 ms decay); (4) two-octave descending chromatic-ish dirge E3 → D3 → C3 → B2 → A2 → G2 → F♯2 → E2 (one note per beat, 200 ms fades); (5) Nazgûl screech at t=5.5 s — fundamental + octave harmonic square waves with 8 Hz vibrato and noise hiss, quadratic fade; (6) very quiet pink-ish noise wash windowed once per loop for dread texture. Continuous-layer frequencies are integer multiples of `1 / DURATION_SECS = 0.125 Hz` for seamless phase wrap; enveloped layers fade to zero at their boundaries. Backend detection is format-aware (`Backend::supports(AudioFormat)`): `ffplay`/`mpv` play anything, `paplay` speaks WAV/FLAC/Ogg via libsndfile, `aplay`/`pw-play` are WAV-only, `afplay` (macOS) handles WAV/MP3/FLAC. The first backend on `$PATH` that decodes the chosen file wins. Prefers `ffplay -loop 0` / `mpv --loop=inf` for gapless playback; falls back to a `sh -c 'while :; do …; done'` wrapper around the WAV-capable players. No Rust audio dep is linked — ALSA stays out of the build graph, shipped binaries don't pull `libasound` at load time. `App::sync_mordor_sound` fires on the edge transitions of `mordor_active()` (`start_loop` on false→true, `stop_loop` on true→false) at the end of every `handle_event` tick. `Player` implements `Drop` so the child process dies when `App` goes out of scope. Bump `SOUND_VERSION` when the loop changes so existing cached WAVs get regenerated.

## Query IDs

GraphQL operations require query IDs that X rotates on deploy. The `scraper` module extracts them from the main.js bundle. Fallback IDs are hardcoded in `FALLBACK_QUERY_IDS`. When the scraper fails (X obfuscates the bundle), the client falls back to cached or hardcoded IDs, which may go stale.

Manual overrides via `config.toml`:
```toml
[query_ids]
HomeTimeline = "abc123"
SearchTimeline = "def456"
```

`unrager doctor` reports cache age, scraper health, and active overrides.

## App module structure

`App` state lives in `app.rs`. Methods are split across sibling files by responsibility:
- `app_keys.rs` — key input handling (add new key bindings here)
- `app_fetch.rs` — data fetching + result handling (add new fetch/load cycles here)
- `app_llm.rs` — LLM features: ask, brief, translate, filter classification
- `app_nav.rs` — source switching, history, browser actions, engagement, toggles

Each file does `impl App { ... }` — Rust allows splitting impl blocks across modules. Methods use `pub(super)` visibility for cross-module calls within `tui/`.

## Testing

Integration tests for App state transitions use `tui/test_util.rs` which provides `dummy_app()` (constructs an App with dummy GqlClient and channels), `make_tweet()`, and `make_page()`. Tests that trigger `tokio::spawn` (switch_source, push_tweet, engage, etc.) need `#[tokio::test]`. Pure state-mutation tests can use `#[test]`.

## Landing page and README images

The public landing page is https://midgarcorp.cc/unrager/, built from the midgarcorp site repo (`~/Dev/web/midgarcorp`, `src/pages/unrager.astro` and `src/components/landing/Unrager*.astro`; it deploys on push to that repo's master). `site/` here is unrager.com, deployed with `ci/deploy-site.sh` after its changes are pushed; it serves `install.sh`, the download badge and counts (`/api/*`) and an older copy of the landing page; product changes a visitor would notice belong on the midgarcorp page.

Device-framed images of the iPhone app go through `frames` (see `ios/CLAUDE.md`); the README images below are the exception because they are rendered from the landing page's mocks.

README images (`assets/extension.png`, `popup.png`, `terminal.png`) are rendered from the landing page's mocks, with mocked posts rather than real accounts: `python3 site/og/assets.py` (Playwright). `site/og/render.py` renders the Open Graph card from `site/og/template.html`; `ci/deploy-site.sh` reruns it.
