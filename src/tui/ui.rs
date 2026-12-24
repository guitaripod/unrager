use crate::model::Tweet;
use crate::parse::notification::RawNotification;
use crate::tui::app::{
    ActivePane, App, DisplayNameStyle, InlineThread, InputMode, MetricsStyle, ReplySortOrder,
    SPINNER_FRAMES, TimestampStyle,
};
use crate::tui::filter::FilterMode;
use crate::tui::focus::FocusEntry;
use crate::tui::media::{self, MediaEntry, MediaRegistry, media_badge_failed, media_badge_loading};
use crate::tui::seen::SeenStore;
use crate::tui::source::PaneState;
use crate::tui::source::{Source, SourceKind};
use crate::tui::theme::{self, Theme};
use crate::util::short_count;
use chrono::{DateTime, Utc};
use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, Paragraph, Wrap};
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};

/// Shorthand for acquiring a read guard on the active theme. Render
/// code is single-threaded, so the only contention is a write from a key
/// handler that swaps the theme — which never races the render loop.
fn th() -> std::sync::RwLockReadGuard<'static, Theme> {
    theme::active()
}

pub struct PaneItem {
    pub lines: Vec<Line<'static>>,
}

impl PaneItem {
    pub fn new(lines: Vec<Line<'static>>) -> Self {
        Self { lines }
    }
}

fn highlight_bg(active: bool) -> Color {
    let t = th();
    if active {
        t.sel_bg_active
    } else {
        t.sel_bg_inactive
    }
}

fn apply_line_bg(line: &mut Line<'static>, bg: Color) {
    line.style = line.style.bg(bg);
    for span in line.spans.iter_mut() {
        if span.style.bg.is_none() {
            span.style = span.style.bg(bg);
        }
    }
}

fn pad_line_to_width(line: &mut Line<'static>, target_width: u16, bg: Color) {
    use unicode_width::UnicodeWidthStr;
    let current: usize = line
        .spans
        .iter()
        .map(|s| UnicodeWidthStr::width(s.content.as_ref()))
        .sum();
    let target = target_width as usize;
    if current < target {
        let pad = " ".repeat(target - current);
        line.spans.push(Span::styled(pad, Style::default().bg(bg)));
    }
}

fn prepend_selection_marker(line: &mut Line<'static>, active: bool, highlight_bg: Color) {
    let marker_fg = {
        let t = th();
        if active {
            t.sel_marker_active
        } else {
            t.sel_marker_inactive
        }
    };
    let marker_style = Style::default().fg(marker_fg).bg(highlight_bg);

    let first_content = line.spans.first().map(|s| s.content.as_ref().to_string());

    if let Some(content) = first_content {
        if content.starts_with('\u{10EEEE}')
            && let Some(second) = line.spans.get_mut(1)
            && second.content.as_ref() == " "
        {
            second.content = Cow::Owned("▌".to_string());
            second.style = marker_style;
            return;
        }
        let len = content.chars().count();
        if len > 2 && content.chars().all(|c| c == ' ') {
            let new_len = len - 1;
            let first = line.spans.first_mut().unwrap();
            first.content = Cow::Owned(" ".repeat(new_len));
            line.spans.insert(1, Span::styled("▌", marker_style));
            return;
        }
    }

    let marker = Span::styled("▌ ", marker_style);
    if let Some(first) = line.spans.first_mut() {
        let content = first.content.as_ref();
        if content.starts_with("  ") {
            let rest: String = content.chars().skip(2).collect();
            first.content = Cow::Owned(rest);
        }
    }
    line.spans.insert(0, marker);
}

/// A scrollable pane's items, built on demand and at most once per frame, so
/// a frame only lays out what it shows (plus what it measures to keep the
/// selection in view) instead of every tweet the feed has ever loaded.
struct LazyItems<F: FnMut(usize) -> PaneItem> {
    build: F,
    count: usize,
    built: HashMap<usize, Vec<Line<'static>>>,
}

impl<F: FnMut(usize) -> PaneItem> LazyItems<F> {
    fn new(count: usize, build: F) -> Self {
        Self {
            build,
            count,
            built: HashMap::new(),
        }
    }

    /// Rows item `i` occupies, counting the divider below all but the last.
    fn block(&mut self, i: usize) -> usize {
        let build = &mut self.build;
        let lines = self.built.entry(i).or_insert_with(|| build(i).lines).len();
        lines + usize::from(i + 1 < self.count)
    }

    fn take(&mut self, i: usize) -> Vec<Line<'static>> {
        match self.built.remove(&i) {
            Some(lines) => lines,
            None => (self.build)(i).lines,
        }
    }
}

/// Where a pane's viewport starts: the first item it shows and how many of
/// that item's rows are scrolled off the top.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Viewport {
    top: usize,
    offset: usize,
}

/// The viewport whose top is `rows` rows above the start of item `anchor`,
/// clamped at the first item.
fn viewport_above(anchor: usize, rows: usize, block: &mut impl FnMut(usize) -> usize) -> Viewport {
    let mut need = rows;
    let mut top = anchor;
    while need > 0 && top > 0 {
        top -= 1;
        let b = block(top);
        if b >= need {
            return Viewport {
                top,
                offset: b - need,
            };
        }
        need -= b;
    }
    Viewport { top, offset: 0 }
}

/// Moves `prev` just enough to keep item `sel` (`sel_h` rows tall) at least a
/// margin away from the pane's edges, then pulls it up if it would leave
/// empty rows below the last item. Only measures items between the old
/// viewport and the selection, and at most a screenful around either, so
/// its cost doesn't grow with the length of the feed.
fn scroll_to_selection(
    count: usize,
    sel: usize,
    sel_h: usize,
    height: usize,
    prev: Viewport,
    block: &mut impl FnMut(usize) -> usize,
) -> Viewport {
    const SCROLL_MARGIN: usize = 8;
    let margin = SCROLL_MARGIN.min(height.saturating_sub(sel_h) / 2);
    let mut view = Viewport {
        top: prev.top.min(count - 1),
        offset: if prev.top < count { prev.offset } else { 0 },
    };

    let rows_above_sel = if sel < view.top {
        None
    } else {
        let mut rows = 0usize;
        let mut i = view.top;
        while i < sel && rows <= height + view.offset {
            rows += block(i);
            i += 1;
        }
        (i == sel).then(|| rows as isize - view.offset as isize)
    };
    match rows_above_sel {
        Some(rows) if rows >= margin as isize && rows as usize + sel_h + margin <= height => {}
        Some(rows) if rows >= margin as isize => {
            view = if sel_h >= height {
                Viewport {
                    top: sel,
                    offset: 0,
                }
            } else {
                viewport_above(sel, height - sel_h - margin, block)
            };
        }
        None if sel >= view.top => {
            view = if sel_h >= height {
                Viewport {
                    top: sel,
                    offset: 0,
                }
            } else {
                viewport_above(sel, height - sel_h - margin, block)
            };
        }
        _ => view = viewport_above(sel, margin, block),
    }

    let mut shown = 0usize;
    let mut i = view.top;
    while i < count && shown < height + view.offset {
        shown += block(i);
        i += 1;
    }
    let shown = shown.saturating_sub(view.offset);
    if i == count && shown < height {
        let deficit = height - shown;
        view = if view.offset >= deficit {
            Viewport {
                top: view.top,
                offset: view.offset - deficit,
            }
        } else {
            viewport_above(view.top, deficit - view.offset, block)
        };
    }
    view
}

fn render_scrollable<F: FnMut(usize) -> PaneItem>(
    frame: &mut Frame,
    area: Rect,
    title: &str,
    mut items: LazyItems<F>,
    state: &mut PaneState,
    selected: Option<usize>,
    active: bool,
) {
    let block = block_with_focus(title, active);
    let inner = block.inner(area);
    let count = items.count;
    if count == 0 {
        frame.render_widget(block, area);
        return;
    }
    let height = inner.height as usize;

    let sel = selected.unwrap_or(0).min(count - 1);
    let sel_h = items.block(sel) - usize::from(sel + 1 < count);
    let view = scroll_to_selection(
        count,
        sel,
        sel_h,
        height,
        Viewport {
            top: state.top,
            offset: state.top_offset,
        },
        &mut |i| items.block(i),
    );
    state.top = view.top;
    state.top_offset = view.offset;

    let hl_bg = highlight_bg(active);
    let row_width = inner.width;
    let mut flat: Vec<Line<'static>> = Vec::with_capacity(height + view.offset);
    let mut i = view.top;
    while i < count && flat.len() < height + view.offset {
        let mut lines = items.take(i);
        if selected == Some(i) {
            for line in lines.iter_mut() {
                apply_line_bg(line, hl_bg);
                prepend_selection_marker(line, active, hl_bg);
                pad_line_to_width(line, row_width, hl_bg);
            }
        }
        flat.extend(lines);
        if i + 1 < count {
            flat.push(Line::from(Span::styled(
                "─".repeat(row_width as usize),
                Style::default().fg(th().divider),
            )));
        }
        i += 1;
    }

    let offset = view.offset.min(u16::MAX as usize) as u16;
    let para = Paragraph::new(flat).block(block).scroll((offset, 0));
    frame.render_widget(para, area);
}

/// [`render_scrollable`] for a pane whose items are already built (the short
/// notification and liker lists).
fn render_scrollable_items(
    frame: &mut Frame,
    area: Rect,
    title: &str,
    items: Vec<PaneItem>,
    state: &mut PaneState,
    selected: Option<usize>,
    active: bool,
) {
    let count = items.len();
    let mut items: Vec<Option<PaneItem>> = items.into_iter().map(Some).collect();
    render_scrollable(
        frame,
        area,
        title,
        LazyItems::new(count, |i| {
            items[i].take().unwrap_or_else(|| PaneItem::new(Vec::new()))
        }),
        state,
        selected,
        active,
    );
}

#[derive(Debug, Clone, Copy)]
pub struct RenderOpts {
    pub timestamps: TimestampStyle,
    pub metrics: MetricsStyle,
    pub display_names: DisplayNameStyle,
    pub media_enabled: bool,
    pub media_auto_expand: bool,
    pub media_max_rows: usize,
    /// When true, reserve a gutter on every tweet row for a square
    /// author-avatar chip and drop the redundant unread-dot column —
    /// the avatar is the read/unread indicator and the bold-on-unread
    /// body weight is the read/unread signal. Suppresses the gutter
    /// when false (toggle off, non-kitty terminal). Independent of
    /// `media_enabled` because the avatar is identity, not content.
    pub feed_avatars: bool,
    /// When true, lines emit kitty Unicode placeholders for avatar
    /// slots so the live TUI can paint images via
    /// `emit_kitty_placement`. When false, the avatar gutter is
    /// reserved as plain spaces — used by the screenshot rasterizer,
    /// which composites avatar pixels separately.
    pub avatars_inline_kitty: bool,
    /// How the country badge next to a handle renders. The live TUI
    /// uses regional-indicator emoji because modern terminals draw
    /// real flag glyphs; the screenshot rasterizer falls back to the
    /// ISO 3166-1 alpha-2 letters since the bundled monospace fonts
    /// don't include flag emoji and would render tofu.
    pub flag_style: FlagStyle,
    /// When true, suppress the reply-count span, the engagement-only
    /// heart, and the extra stats row regardless of `metrics` or the
    /// per-tweet `expanded` flag. The screenshot composer uses this
    /// to honor its 'metrics off' setting even though it forces
    /// `expanded = true` to render full bodies — without this flag,
    /// expansion would re-enable the metrics row through
    /// `effective_expanded`.
    pub suppress_metrics_row: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FlagStyle {
    Emoji,
    Alpha2,
}

pub struct RenderContext<'a> {
    pub opts: RenderOpts,
    pub raw_display_names: DisplayNameStyle,
    pub seen: &'a SeenStore,
    pub expanded: &'a HashSet<String>,
    pub inline_threads: &'a HashMap<String, InlineThread>,
    pub media_reg: &'a MediaRegistry,
    pub youtube: &'a crate::tui::youtube::YoutubeRegistry,
    pub songlink_reg: &'a crate::tui::songlink::SongLinkRegistry,
    pub translations: &'a HashMap<String, String>,
    pub liked_tweet_ids: &'a HashSet<String>,
    pub about_store: &'a crate::store::about::AboutStore,
    pub write_rate_limit: Option<std::time::Duration>,
    pub self_handle: Option<&'a str>,
    /// Overrides the cell pixel size used for sizing the feed-avatar
    /// gutter. Set by the screenshot path to its own grid aspect so the
    /// reserved gutter exactly matches the composited image width.
    /// Live-TUI rendering leaves this `None` and uses
    /// `media_reg.cell_size()`.
    pub cell_size_override: Option<media::CellSize>,
}

pub fn draw(frame: &mut Frame, app: &mut App) {
    let [top, main, bottom] = Layout::vertical([
        Constraint::Length(1),
        Constraint::Min(0),
        Constraint::Length(1),
    ])
    .areas(frame.area());

    let filter_mode = app.filter_mode;
    let filter_pending = app.filter_pending_count();
    let filter_enabled = app.filter_classifier.is_some();

    draw_header(frame, top, app);

    let source_active = app.active == ActivePane::Source;
    let detail_active = app.active == ActivePane::Detail;
    let own_profile = app.is_own_profile();
    let pane_h = frame.area().height.saturating_sub(2) as usize;
    let opts = RenderOpts {
        timestamps: app.timestamps,
        metrics: if own_profile {
            MetricsStyle::Visible
        } else {
            app.metrics
        },
        display_names: if own_profile {
            DisplayNameStyle::Visible
        } else {
            app.display_names
        },
        media_enabled: app.media.supported(),
        media_auto_expand: app.media_auto_expand,
        media_max_rows: (pane_h.saturating_sub(4) / 2).clamp(6, 24),
        feed_avatars: app.feed_avatars && app.media.is_kitty(),
        avatars_inline_kitty: true,
        flag_style: FlagStyle::Emoji,
        suppress_metrics_row: false,
    };
    let filter_ctx = FilterRenderCtx {
        mode: filter_mode,
        pending: filter_pending,
        enabled: filter_enabled,
    };

    let ctx = RenderContext {
        opts,
        raw_display_names: app.display_names,
        seen: &app.seen,
        expanded: &app.expanded_bodies,
        inline_threads: &app.inline_threads,
        media_reg: &app.media,
        youtube: &app.youtube,
        songlink_reg: &app.songlink_reg,
        translations: &app.translations,
        liked_tweet_ids: &app.liked_tweet_ids,
        about_store: &app.about,
        write_rate_limit: app.client.write_rate_limit_remaining(),
        self_handle: app.self_handle.as_deref(),
        cell_size_override: None,
    };

    if app.is_split() {
        let left_pct = app.split_pct;
        let right_pct = 100 - left_pct;
        let [left, right] = Layout::horizontal([
            Constraint::Percentage(left_pct),
            Constraint::Percentage(right_pct),
        ])
        .areas(main);
        draw_source_list(
            frame,
            left,
            &mut app.source,
            &ctx,
            app.error.as_deref(),
            source_active,
            filter_ctx,
        );
        let detail_ctx = RenderContext {
            opts: RenderOpts {
                metrics: MetricsStyle::Visible,
                ..opts
            },
            ..ctx
        };
        draw_detail(
            frame,
            right,
            app.focus_stack.last_mut(),
            &detail_ctx,
            detail_active,
            app.reply_sort,
            &app.notif_seen,
        );
    } else {
        draw_source_list(
            frame,
            main,
            &mut app.source,
            &ctx,
            app.error.as_deref(),
            true,
            filter_ctx,
        );
    }

    draw_footer(frame, bottom, app);

    crate::tui::clock::render(frame, main, &app.app_config.clock);

    if app.mode == InputMode::Help {
        draw_help_overlay(frame, frame.area(), app.help_scroll);
    }
    if app.mode == InputMode::Changelog {
        draw_changelog_overlay(frame, frame.area(), app);
    }
    if app.mode == InputMode::Leader {
        draw_leader_overlay(frame, frame.area(), app);
    }
    if app.mode == InputMode::ScreenshotCompose {
        draw_compose_overlay(frame, frame.area(), app);
    }
    if app.mode == InputMode::Compose {
        draw_compose_tweet_overlay(frame, frame.area(), app);
    }
}

#[derive(Debug, Clone, Copy)]
pub struct FilterRenderCtx {
    pub mode: FilterMode,
    pub pending: usize,
    pub enabled: bool,
}

pub(super) fn format_countdown(remaining: std::time::Duration) -> String {
    let secs = remaining.as_secs();
    if secs < 60 {
        format!("{secs}s")
    } else {
        format!("{}:{:02}", secs / 60, secs % 60)
    }
}

fn draw_header(frame: &mut Frame, area: Rect, app: &App) {
    let t = th();
    let mut spans = vec![
        Span::styled(
            " unrager ",
            Style::default()
                .bg(t.brand_bg)
                .fg(t.brand_fg)
                .add_modifier(Modifier::BOLD),
        ),
        Span::raw(" "),
        Span::styled(app.source.title(), Style::default().fg(t.text)),
    ];
    if app.source.loading {
        let frame = SPINNER_FRAMES[app.spinner_frame % SPINNER_FRAMES.len()];
        spans.push(Span::raw("  "));
        spans.push(Span::styled(
            format!("{frame} loading"),
            Style::default().fg(t.warning),
        ));
    }
    if app.source.exhausted && !app.source.is_empty() {
        spans.push(Span::raw("  "));
        spans.push(Span::styled(
            "[end of timeline]",
            Style::default().fg(t.text_muted),
        ));
    } else if !app.source.is_empty()
        && !app.source.loading
        && app.source.empty_appends >= crate::tui::app::EMPTY_APPEND_LIMIT
    {
        spans.push(Span::raw("  "));
        spans.push(Span::styled(
            "[caught up · scroll to retry]",
            Style::default().fg(t.text_muted),
        ));
    }
    let unread = {
        let ids: Vec<String> = app
            .source
            .tweets
            .iter()
            .map(|t| t.rest_id.clone())
            .collect();
        app.seen.count_unseen(&ids)
    };
    if unread > 0 {
        spans.push(Span::raw("  "));
        spans.push(Span::styled(
            format!("{unread}↑"),
            Style::default().fg(t.success),
        ));
    }
    if app.focus_stack.len() > 1 {
        spans.push(Span::raw("  "));
        spans.push(Span::styled(
            format!("{}◆", app.focus_stack.len()),
            Style::default().fg(t.new_unread),
        ));
    }
    let read_rl = app.client.read_rate_limit_remaining();
    let write_rl = app.client.write_rate_limit_remaining();
    if read_rl.is_some() || write_rl.is_some() {
        spans.push(Span::raw("  "));
        let text = match (read_rl, write_rl) {
            (Some(r), Some(w)) => format!(
                "⊘ X cooldown · reads {} · writes {}",
                format_countdown(r),
                format_countdown(w),
            ),
            (Some(r), None) => format!("⊘ X cooldown · reads {}", format_countdown(r)),
            (None, Some(w)) => format!("⊘ X cooldown · writes {}", format_countdown(w)),
            (None, None) => String::new(),
        };
        spans.push(Span::styled(
            text,
            Style::default().fg(t.error).add_modifier(Modifier::BOLD),
        ));
    }
    if app.filter_classifier.is_some()
        && app.filter_mode == FilterMode::On
        && app.filter_hidden_count > 0
    {
        spans.push(Span::raw("  "));
        spans.push(Span::styled(
            format!("−{}", app.filter_hidden_count),
            Style::default().fg(t.success),
        ));
    } else if app.filter_classifier.is_none() {
        spans.push(Span::raw("  "));
        spans.push(Span::styled(
            "filter off · doctor",
            Style::default().fg(t.text_muted),
        ));
    }
    if matches!(app.feed_mode, crate::tui::app::FeedMode::Originals)
        && matches!(app.source.kind, Some(SourceKind::Home { .. }))
    {
        spans.push(Span::raw("  "));
        spans.push(Span::styled("◇", Style::default().fg(t.accent)));
    }
    if !app.top_is_notifications() && app.notif_unread_badge > 0 {
        spans.push(Span::raw("  "));
        spans.push(Span::styled(
            format!("{}n", app.notif_unread_badge),
            Style::default()
                .fg(t.new_unread)
                .add_modifier(Modifier::BOLD),
        ));
    }
    if !app.whisper.text.is_empty() {
        spans.push(Span::raw("  "));
        let whisper_color = match app.whisper.phase {
            crate::tui::whisper::WhisperPhase::Quiet => t.whisper_quiet,
            crate::tui::whisper::WhisperPhase::Active => t.whisper_active,
            crate::tui::whisper::WhisperPhase::Surge => t.whisper_surge,
            crate::tui::whisper::WhisperPhase::Cooling => t.whisper_cooling,
        };
        spans.push(Span::styled(
            app.whisper.text.clone(),
            Style::default()
                .fg(whisper_color)
                .add_modifier(Modifier::ITALIC),
        ));
    }
    if let Some(version) = &app.update_available {
        spans.push(Span::raw("  "));
        spans.push(Span::styled(
            format!("↑{version}"),
            Style::default().fg(t.update),
        ));
    }
    let clock_cfg = &app.app_config.clock;
    let clock_w = if matches!(clock_cfg.position, crate::config::ClockPosition::Header) {
        crate::tui::clock::inline_width(clock_cfg).saturating_add(2)
    } else {
        0
    };
    let (left, right) = split_right(area, clock_w);
    frame.render_widget(Paragraph::new(Line::from(spans)), left);
    if clock_w > 0 {
        crate::tui::clock::render_inline(frame, right, clock_cfg);
    }
}

fn split_right(area: Rect, right_w: u16) -> (Rect, Rect) {
    let right_w = right_w.min(area.width);
    let left_w = area.width.saturating_sub(right_w);
    let left = Rect {
        x: area.x,
        y: area.y,
        width: left_w,
        height: area.height,
    };
    let right = Rect {
        x: area.x + left_w,
        y: area.y,
        width: right_w,
        height: area.height,
    };
    (left, right)
}

fn block_with_focus(title: &str, active: bool) -> Block<'_> {
    let t = th();
    let border_style = if active {
        Style::default().fg(t.border_active)
    } else {
        Style::default().fg(t.border)
    };
    Block::default()
        .borders(Borders::ALL)
        .border_style(border_style)
        .title(format!(" {title} "))
}

fn draw_source_list(
    frame: &mut Frame,
    area: Rect,
    source: &mut Source,
    ctx: &RenderContext,
    error: Option<&str>,
    active: bool,
    filter_ctx: FilterRenderCtx,
) {
    let base_title = source.title();
    let title = if matches!(filter_ctx.mode, FilterMode::On)
        && filter_ctx.enabled
        && filter_ctx.pending > 0
    {
        format!("{base_title}  ·  filtering {}", filter_ctx.pending)
    } else {
        base_title
    };

    let priming = matches!(source.kind, Some(SourceKind::Home { .. })) && !source.render_floor_met;
    if source.is_empty() || priming {
        let msg = if let Some(err) = error {
            err.to_string()
        } else if priming {
            format!(
                "collecting tweets… {}/{}",
                source.tweets.len(),
                crate::tui::app::INITIAL_RENDER_TARGET
            )
        } else if source.loading {
            "loading timeline…".to_string()
        } else {
            "no tweets".to_string()
        };
        let body = Paragraph::new(msg).block(block_with_focus(&title, active));
        frame.render_widget(body, area);
        return;
    }

    let wrap_width = (area.width as usize).saturating_sub(4);
    let selected = source.selected();

    let header_offset = usize::from(source.profile_user.is_some());
    let count = source.tweets.len() + header_offset;
    let tweets = &source.tweets;
    let profile = source.profile_user.as_ref();
    render_scrollable(
        frame,
        area,
        &title,
        LazyItems::new(count, |i| match (profile, i.checked_sub(header_offset)) {
            (Some(profile), None) => PaneItem::new(profile_header_lines(profile, ctx, wrap_width)),
            (_, index) => {
                let t = &tweets[index.unwrap_or(i)];
                let is_seen = ctx.seen.is_seen(&t.rest_id);
                let is_expanded = ctx.expanded.contains(&t.rest_id);
                PaneItem::new(tweet_lines(t, ctx, is_seen, false, wrap_width, is_expanded))
            }
        }),
        &mut source.state,
        Some(selected + header_offset),
        active,
    );
}

fn profile_header_lines(
    user: &crate::model::User,
    ctx: &RenderContext,
    wrap_width: usize,
) -> Vec<Line<'static>> {
    let theme_guard = th();
    let muted = Style::default().fg(theme_guard.text_muted);
    let name_style = Style::default()
        .fg(theme_guard.text)
        .add_modifier(Modifier::BOLD);
    let handle_style = Style::default()
        .fg(theme::handle_color(&user.handle))
        .add_modifier(Modifier::BOLD);

    const AVATAR_GAP: &str = "  ";

    let avatar_ready = user
        .avatar_url
        .as_deref()
        .and_then(|url| match ctx.media_reg.get(url) {
            Some(MediaEntry::ReadyKitty { id, .. }) => Some(*id),
            _ => None,
        });
    let avatar_loading = user.avatar_url.is_some() && avatar_ready.is_none();

    let mut lines: Vec<Line<'static>> = Vec::with_capacity(AVATAR_ROWS as usize + 2);

    let mut name_line: Vec<Span<'static>> = Vec::new();
    name_line.push(Span::raw("  "));
    if !user.name.is_empty() {
        name_line.push(Span::styled(user.name.clone(), name_style));
        name_line.push(Span::styled("  ·  ", muted));
    }
    name_line.push(Span::styled(format!("@{}", user.handle), handle_style));
    if let Some(flag) = flag_for_user(ctx, &user.rest_id) {
        name_line.push(Span::raw(" "));
        name_line.push(Span::raw(flag));
    }
    if user.verified {
        name_line.push(Span::styled(
            " ✓",
            Style::default().fg(theme_guard.verified),
        ));
    }

    let follow_line = Line::from(vec![
        Span::raw("  "),
        Span::styled(short_count(user.followers), name_style),
        Span::styled(" followers", muted),
        Span::styled("    ", muted),
        Span::styled(short_count(user.following), name_style),
        Span::styled(" following", muted),
    ]);

    if let Some(id) = avatar_ready {
        for row in 0..AVATAR_ROWS as usize {
            let mut spans: Vec<Span<'static>> = vec![Span::raw("  ")];
            spans.push(media::placeholder_row_for(
                id,
                AVATAR_ROWS as usize,
                AVATAR_COLS as usize,
                row,
            ));
            spans.push(Span::raw(AVATAR_GAP));
            match row {
                0 => spans.extend(name_line.iter().skip(1).cloned()),
                1 => spans.extend(follow_line.spans.iter().skip(1).cloned()),
                _ => {}
            }
            let _ = wrap_width;
            lines.push(Line::from(spans));
        }
    } else {
        lines.push(Line::from(name_line));
        lines.push(follow_line);
        if avatar_loading {
            lines.push(Line::from(vec![
                Span::raw("  "),
                Span::styled("loading avatar…", muted),
            ]));
        }
    }

    if let Some(Some(about)) = ctx.about_store.get(&user.rest_id) {
        for line in about_profile_lines(about, muted, name_style) {
            lines.push(line);
        }
    }

    lines.push(Line::from(""));
    lines
}

fn about_profile_lines(
    about: &crate::model::AboutProfile,
    muted: Style,
    value_style: Style,
) -> Vec<Line<'static>> {
    let mut out: Vec<Line<'static>> = Vec::new();

    if let Some(country) = about.account_based_in.as_deref() {
        let mut spans = vec![Span::raw("  "), Span::styled("based in ", muted)];
        if let Some(flag) = crate::flag::emoji_for(country) {
            spans.push(Span::raw(flag));
            spans.push(Span::raw(" "));
        }
        spans.push(Span::styled(country.to_string(), value_style));
        if let Some(src) = about.source.as_deref() {
            spans.push(Span::styled(format!("  ·  via {src}"), muted));
        }
        if about.location_accurate == Some(false) {
            spans.push(Span::styled("  ·  unverified", muted));
        }
        out.push(Line::from(spans));
    } else if let Some(src) = about.source.as_deref() {
        out.push(Line::from(vec![
            Span::raw("  "),
            Span::styled("region source ", muted),
            Span::styled(src.to_string(), value_style),
        ]));
    }

    if let Some(joined) = about.created_at {
        let when = joined.format("%b %Y").to_string();
        let mut spans = vec![
            Span::raw("  "),
            Span::styled("joined ", muted),
            Span::styled(when, value_style),
        ];
        if about.is_blue_verified {
            if let Some(since) = about.verified_since {
                spans.push(Span::styled(
                    format!("  ·  blue since {}", since.format("%b %Y")),
                    muted,
                ));
            } else {
                spans.push(Span::styled("  ·  blue", muted));
            }
        }
        out.push(Line::from(spans));
    } else if about.is_blue_verified
        && let Some(since) = about.verified_since
    {
        out.push(Line::from(vec![
            Span::raw("  "),
            Span::styled("blue since ", muted),
            Span::styled(since.format("%b %Y").to_string(), value_style),
        ]));
    }

    if let Some(affiliate) = about.affiliate_username.as_deref() {
        out.push(Line::from(vec![
            Span::raw("  "),
            Span::styled("affiliated with @", muted),
            Span::styled(affiliate.to_string(), value_style),
        ]));
    }

    if let Some(n) = about.username_changes
        && n > 0
    {
        let label = if n == 1 {
            "1 username change".to_string()
        } else {
            format!("{n} username changes")
        };
        out.push(Line::from(vec![
            Span::raw("  "),
            Span::styled(label, muted),
        ]));
    }

    out
}

fn notification_lines(
    n: &RawNotification,
    seen: bool,
    wrap_width: usize,
    expanded: bool,
    actor_cursor: Option<usize>,
    liked: bool,
    avatars_on: bool,
) -> Vec<Line<'static>> {
    let t = th();
    let mut lines = Vec::with_capacity(2);

    let dim = seen;
    let meta_color = if dim { t.text_faint } else { t.text_muted };

    let (icon, icon_color) = match n.notification_type.as_str() {
        "Like" => ("♥", t.like),
        "Retweet" => ("⟲", t.retweet),
        "Follow" => ("→", t.follow),
        "Reply" => ("↳", t.reply_notif),
        "Quote" => ("❝", t.quote),
        "Mention" => ("@", t.mention),
        "Milestone" => ("★", t.milestone),
        _ => ("·", meta_color),
    };

    let verb = match n.notification_type.as_str() {
        "Like" => "liked",
        "Retweet" => "retweeted",
        "Reply" => "replied",
        "Quote" => "quoted",
        "Mention" => "mentioned you",
        "Follow" => "followed you",
        _ => &n.notification_type.to_lowercase(),
    };

    let mut header: Vec<Span<'static>> = Vec::new();
    if !avatars_on {
        let (bullet, bullet_style) = if dim {
            ("  ", Style::default())
        } else {
            ("● ", Style::default().fg(t.unread_dot))
        };
        header.push(Span::styled(bullet.to_string(), bullet_style));
    }
    let icon_style = if dim {
        Style::default().fg(icon_color)
    } else {
        Style::default().fg(icon_color).add_modifier(Modifier::BOLD)
    };
    header.push(Span::styled(format!("{icon} "), icon_style));

    if !n.actors.is_empty() {
        let first = &n.actors[0];
        let handle_style = Style::default()
            .fg(theme::handle_color(&first.handle))
            .add_modifier(Modifier::BOLD);
        header.push(Span::styled(format!("@{}", first.handle), handle_style));
        if first.verified {
            header.push(Span::styled(" ✓", Style::default().fg(t.verified)));
        }

        let others = n
            .others_count
            .unwrap_or((n.actors.len() as u64).saturating_sub(1));
        if others == 0 {
        } else if n.actors.len() >= 2 && others == 1 {
            header.push(Span::styled(", ", Style::default().fg(meta_color)));
            let second = &n.actors[1];
            let h2_style = Style::default()
                .fg(theme::handle_color(&second.handle))
                .add_modifier(Modifier::BOLD);
            header.push(Span::styled(format!("@{}", second.handle), h2_style));
            if second.verified {
                header.push(Span::styled(" ✓", Style::default().fg(t.verified)));
            }
        } else {
            header.push(Span::styled(
                format!(" +{others}"),
                Style::default().fg(meta_color),
            ));
        }

        let verb_color = if dim { t.text_faint } else { t.text_muted };
        header.push(Span::styled(
            format!(" {verb}"),
            Style::default().fg(verb_color),
        ));
    } else {
        let verb_color = if dim { t.text_faint } else { t.text_muted };
        header.push(Span::styled(
            verb.to_string(),
            Style::default().fg(verb_color),
        ));
    }

    if n.notification_type == "Follow" {
        if let Some(a) = n.actors.first() {
            if a.followers > 0 {
                header.push(Span::styled(
                    format!("  {}", short_count(a.followers)),
                    Style::default().fg(meta_color),
                ));
            }
        }
    }

    header.push(Span::styled(
        format!(" · {}", relative_time(n.timestamp)),
        Style::default().fg(meta_color),
    ));

    if liked {
        header.push(Span::raw("  "));
        header.push(Span::styled(
            GLYPH_LIKES.to_string(),
            engaged_style(t.liked),
        ));
    }

    lines.push(Line::from(header));

    if let Some(snippet) = &n.target_tweet_snippet {
        let snippet_style = if dim {
            Style::default().fg(t.text_dim)
        } else {
            Style::default().fg(t.text)
        };
        let indent = "    ";
        let inner_width = wrap_width.saturating_sub(indent.len() + 2);
        let wrapped = wrap_text(snippet, inner_width);
        let max_lines = if expanded { wrapped.len() } else { 2 };
        let truncated = wrapped.len() > max_lines;
        let display = &wrapped[..max_lines.min(wrapped.len())];
        for (i, line) in display.iter().enumerate() {
            let is_last = i == display.len() - 1;
            let text = if i == 0 && is_last && !truncated {
                format!("{indent}\"{line}\"")
            } else if i == 0 {
                format!("{indent}\"{line}")
            } else if is_last && !truncated {
                format!("{indent} {line}\"")
            } else if is_last && truncated {
                format!("{indent} {line}…\"")
            } else {
                format!("{indent} {line}")
            };
            lines.push(Line::from(Span::styled(text, snippet_style)));
        }
    }

    if expanded && n.notification_type == "Follow" && n.actors.len() > 1 {
        let detail_style = if dim {
            Style::default().fg(t.text_faint)
        } else {
            Style::default().fg(t.text_muted)
        };
        for (i, actor) in n.actors.iter().enumerate() {
            let is_cursor = actor_cursor == Some(i);
            let marker = if is_cursor {
                Span::styled(
                    "  ▶ → ",
                    Style::default().fg(t.accent).add_modifier(Modifier::BOLD),
                )
            } else {
                Span::styled("    → ", Style::default().fg(t.follow))
            };
            let mut row: Vec<Span<'static>> = vec![marker];
            let h_style = Style::default()
                .fg(theme::handle_color(&actor.handle))
                .add_modifier(Modifier::BOLD);
            row.push(Span::styled(format!("@{}", actor.handle), h_style));
            if actor.verified {
                row.push(Span::styled(" ✓", Style::default().fg(t.verified)));
            }
            if !actor.name.is_empty() {
                row.push(Span::styled(format!("  {}", actor.name), detail_style));
            }
            if actor.followers > 0 {
                row.push(Span::styled(
                    format!("  {}", short_count(actor.followers)),
                    Style::default().fg(meta_color),
                ));
            }
            lines.push(Line::from(row));
        }
    }

    lines
}

fn draw_detail(
    frame: &mut Frame,
    area: Rect,
    entry: Option<&mut FocusEntry>,
    ctx: &RenderContext,
    active: bool,
    reply_sort: ReplySortOrder,
    notif_seen: &SeenStore,
) {
    let Some(entry) = entry else {
        return;
    };
    match entry {
        FocusEntry::Tweet(detail) => {
            draw_tweet_detail(frame, area, detail, ctx, active, reply_sort)
        }
        FocusEntry::Likers(view) => draw_likers_detail(frame, area, view, ctx, active),
        FocusEntry::Notifications(view) => {
            draw_notifications_detail(frame, area, view, ctx, notif_seen, active)
        }
        FocusEntry::Ask(view) => draw_ask(frame, area, view, ctx, active),
        FocusEntry::Brief(view) => draw_brief(frame, area, view, active),
    }
}

fn draw_notifications_detail(
    frame: &mut Frame,
    area: Rect,
    view: &mut crate::tui::focus::NotificationsView,
    ctx: &RenderContext,
    notif_seen: &SeenStore,
    active: bool,
) {
    let title = "notifications";
    if view.is_empty() {
        let msg = if view.loading {
            "loading notifications…"
        } else {
            view.error.as_deref().unwrap_or("no notifications")
        };
        let body = Paragraph::new(msg).block(block_with_focus(title, active));
        frame.render_widget(body, area);
        return;
    }
    let avatars_on = ctx.opts.feed_avatars;
    let cell = avatar_cell_for(ctx);
    let wrap_width = {
        let w = (area.width as usize).saturating_sub(4);
        if avatars_on {
            w.saturating_sub(feed_avatar_gutter_cols(cell) as usize)
        } else {
            w
        }
    };
    let selected = view.selected();
    let items: Vec<PaneItem> = view
        .notifications
        .iter()
        .enumerate()
        .map(|(i, n)| {
            let seen = notif_seen.is_seen(&n.id);
            let is_expanded = ctx.expanded.contains(&n.id);
            let actor_cursor = if i == selected {
                view.actor_cursor
            } else {
                None
            };
            let liked = n
                .target_tweet_id
                .as_ref()
                .is_some_and(|tid| ctx.liked_tweet_ids.contains(tid));
            let mut lines = notification_lines(
                n,
                seen,
                wrap_width,
                is_expanded,
                actor_cursor,
                liked,
                avatars_on,
            );
            if avatars_on {
                while lines.len() < FEED_AVATAR_ROWS as usize {
                    lines.push(Line::from(""));
                }
                let kitty_id = if ctx.opts.avatars_inline_kitty {
                    n.actors
                        .first()
                        .and_then(|a| ready_avatar_id(ctx.media_reg, a))
                } else {
                    None
                };
                apply_avatar_gutter(&mut lines, kitty_id, cell);
            }
            PaneItem::new(lines)
        })
        .collect();
    render_scrollable_items(
        frame,
        area,
        title,
        items,
        &mut view.state,
        Some(selected),
        active,
    );
}

fn draw_brief(
    frame: &mut Frame,
    area: Rect,
    view: &mut crate::tui::brief::BriefView,
    active: bool,
) {
    let status = if view.loading_tweets {
        "jacking in"
    } else if view.streaming {
        "cognition pass"
    } else if view.error.is_some() {
        "aborted"
    } else if view.complete {
        "complete"
    } else {
        "standby"
    };
    let mut title = format!("profile · @{}", view.handle);
    if view.sample_count > 0 {
        title.push_str(&format!(" · {}t", view.sample_count));
    }
    if !view.span_label.is_empty() {
        title.push_str(&format!(" · {}", view.span_label));
    }
    title.push_str(" · ");
    title.push_str(status);

    let block = block_with_focus(&title, active);
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let t = th();
    let mut lines: Vec<Line<'static>> = Vec::new();
    if view.loading_tweets {
        let dim = Style::default().fg(t.text_muted);
        lines.push(Line::from(Span::styled(
            format!("jacking into @{}'s timeline · newest-first", view.handle),
            dim,
        )));
        lines.push(Line::from(Span::styled(
            "window: up to 300 authored posts, 15 pages",
            dim,
        )));
        lines.push(Line::from(""));
        let progress = if view.fetch_pages == 0 && view.fetch_authored == 0 {
            "scraping page 1/15 · 0 logged".to_string()
        } else {
            format!(
                "scraping page {}/15 · {} logged",
                view.fetch_pages + 1,
                view.fetch_authored
            )
        };
        lines.push(Line::from(vec![
            Span::styled("▸ ", Style::default().fg(t.accent)),
            Span::styled(progress, Style::default().fg(t.text_muted)),
        ]));
    } else {
        let has_bold = view.text.contains("**");
        let cleaned = sanitize_brief_output(&view.text);
        if !has_bold && view.text.trim().is_empty() && view.streaming {
            let angle = current_brief_angle();
            let dim = Style::default().fg(t.text_muted);
            lines.push(Line::from(Span::styled(
                "cognition pass · reading the sample",
                dim.add_modifier(Modifier::ITALIC),
            )));
            lines.push(Line::from(""));
            lines.push(Line::from(vec![
                Span::styled("▸ ", Style::default().fg(t.accent)),
                Span::styled(angle, Style::default().fg(t.text_muted)),
            ]));
        } else if has_bold {
            lines.extend(render_markdown(cleaned));
        } else {
            lines.push(Line::from(Span::styled(
                "model returned no bold thesis · showing raw output below",
                Style::default()
                    .fg(t.warning)
                    .add_modifier(Modifier::ITALIC),
            )));
            lines.push(Line::from(""));
            lines.extend(render_markdown(view.text.trim()));
        }
    }
    if let Some(err) = &view.error {
        lines.push(Line::from(""));
        lines.push(Line::from(Span::styled(
            format!("aborted: {err}"),
            Style::default().fg(t.error),
        )));
    }
    if view.complete && view.error.is_none() {
        lines.push(Line::from(""));
        lines.push(Line::from(Span::styled(
            "R re-read · Esc close",
            Style::default().fg(t.text_muted),
        )));
    }

    let visual_rows = count_visual_rows(&lines, inner.width);
    let max_scroll = visual_rows.saturating_sub(inner.height);
    if view.scroll > max_scroll {
        view.scroll = max_scroll;
    }
    if max_scroll > 0 {
        let pct = (view.scroll as u32 * 100 / max_scroll as u32) as u16;
        let pos_label = if view.scroll == 0 {
            " · top".to_string()
        } else if view.scroll >= max_scroll {
            " · bot".to_string()
        } else {
            format!(" · {pct}%")
        };
        let title_ext = format!("{title}{pos_label}");
        let block2 = block_with_focus(&title_ext, active);
        frame.render_widget(block2, area);
    }
    let para = Paragraph::new(lines)
        .wrap(Wrap { trim: false })
        .scroll((view.scroll, 0));
    frame.render_widget(para, inner);
}

fn sanitize_brief_output(text: &str) -> &str {
    if let Some(idx) = text.find("**") {
        return &text[idx..];
    }
    ""
}

const BRIEF_ANGLES: &[&str] = &[
    "pattern-matching preoccupations",
    "tracing rhetorical tics",
    "naming observed postures",
    "reading stance and worldview",
    "mapping canonical enemies and heroes",
    "sampling emotional register",
    "indexing posting cadence and rhythm",
    "probing how the mind moves across topics",
    "inferring dominant arguing style",
    "watching attention pattern (what pulls focus, what is ignored)",
    "observing learning behavior under challenge",
    "sensing default affective register",
    "reading social-cognition tells (warmth vs suspicion)",
    "reading status-game posture",
    "locating moral foundations from what is defended and attacked",
    "inferring epistemic posture",
    "flagging contradictions and tensions",
    "noting conspicuous absences in the repertoire",
    "finding the most characteristic post",
];

fn current_brief_angle() -> &'static str {
    let idx = (std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() / 1200)
        .unwrap_or(0) as usize)
        % BRIEF_ANGLES.len();
    BRIEF_ANGLES[idx]
}

fn count_visual_rows(lines: &[Line<'static>], width: u16) -> u16 {
    use unicode_width::UnicodeWidthStr;
    let w = width.max(1) as usize;
    let mut total: u32 = 0;
    for line in lines {
        let line_w: usize = line
            .spans
            .iter()
            .map(|s| UnicodeWidthStr::width(s.content.as_ref()))
            .sum();
        if line_w == 0 {
            total += 1;
        } else {
            total += line_w.div_ceil(w) as u32;
        }
    }
    total.min(u16::MAX as u32) as u16
}

fn draw_likers_detail(
    frame: &mut Frame,
    area: Rect,
    view: &mut crate::tui::focus::LikersView,
    ctx: &RenderContext,
    active: bool,
) {
    let title = if view.loading && view.users.is_empty() {
        format!("{} · loading…", view.title)
    } else {
        format!("{} · {}", view.title, view.users.len())
    };

    if view.users.is_empty() {
        let msg = if view.loading {
            "loading likers…"
        } else if let Some(err) = &view.error {
            err.as_str()
        } else {
            "no likers"
        };
        let body = Paragraph::new(msg).block(block_with_focus(&title, active));
        frame.render_widget(body, area);
        return;
    }

    let display_names = ctx.raw_display_names;
    let avatars_on = ctx.opts.feed_avatars;
    let cell = avatar_cell_for(ctx);
    let selected = view.selected();
    let items: Vec<PaneItem> = view
        .users
        .iter()
        .map(|user| {
            let t = th();
            let mut handle_row: Vec<Span<'static>> = vec![
                Span::raw("  "),
                Span::styled(
                    user.handle.clone(),
                    Style::default()
                        .fg(theme::handle_color(&user.handle))
                        .add_modifier(Modifier::BOLD),
                ),
            ];
            if user.verified {
                handle_row.push(Span::styled(" ✓", Style::default().fg(t.verified)));
            }
            let show_name =
                matches!(display_names, DisplayNameStyle::Visible) && !user.name.is_empty();
            let mut lines: Vec<Line<'static>> = Vec::with_capacity(2);
            if avatars_on {
                if show_name {
                    handle_row.push(Span::styled(
                        format!("  {}", user.name),
                        Style::default().fg(t.text_muted),
                    ));
                }
                lines.push(Line::from(handle_row));
                let mut meta: Vec<Span<'static>> = vec![Span::raw("  ")];
                if user.followers > 0 {
                    meta.push(Span::styled(
                        format!("{} followers", short_count(user.followers)),
                        Style::default().fg(t.text_muted),
                    ));
                }
                lines.push(Line::from(meta));
                let kitty_id = if ctx.opts.avatars_inline_kitty {
                    ready_avatar_id(ctx.media_reg, user)
                } else {
                    None
                };
                apply_avatar_gutter(&mut lines, kitty_id, cell);
            } else {
                if show_name {
                    handle_row.push(Span::styled(
                        format!("  {}", user.name),
                        Style::default().fg(t.text_muted),
                    ));
                }
                if user.followers > 0 {
                    handle_row.push(Span::styled(
                        format!("  {} followers", short_count(user.followers)),
                        Style::default().fg(t.text_muted),
                    ));
                }
                lines.push(Line::from(handle_row));
            }
            PaneItem::new(lines)
        })
        .collect();

    render_scrollable_items(
        frame,
        area,
        &title,
        items,
        &mut view.state,
        Some(selected),
        active,
    );
}

fn draw_ask(
    frame: &mut Frame,
    area: Rect,
    view: &mut crate::tui::ask::AskView,
    ctx: &RenderContext,
    active: bool,
) {
    use crate::tui::app::SPINNER_FRAMES;

    let status_suffix = if view.streaming {
        "streaming…"
    } else if view.error.is_some() {
        "error"
    } else {
        "ready"
    };
    let mut title = format!("ask · @{}", view.tweet.author.handle);
    let imgs = view.image_count();
    if imgs > 0 {
        title.push_str(&format!(" · {imgs} img"));
        if imgs > 1 {
            title.push('s');
        }
    }
    if view.thread_loading {
        title.push_str(" · loading thread…");
    } else {
        let ancestors = view.ancestor_count();
        if ancestors > 0 {
            title.push_str(&format!(" · thread of {}", ancestors + 1));
        }
    }
    if view.replies_loading {
        title.push_str(" · loading replies…");
    } else {
        let replies = view.reply_count();
        if replies > 0 {
            title.push_str(&format!(" · {replies} replies"));
        }
    }
    title.push_str(" · ");
    title.push_str(status_suffix);

    let block = block_with_focus(&title, active);
    let inner = block.inner(area);
    frame.render_widget(block, area);

    if inner.height < 5 {
        return;
    }

    let chip_rows = ask_chip_rows(view, inner.width);
    let input_h: u16 = 3 + chip_rows;
    let tweet_preview_h = inner.height.min(5);
    let conv_h = inner
        .height
        .saturating_sub(tweet_preview_h.saturating_add(input_h));

    let [tweet_area, conv_area, input_area] = Layout::vertical([
        Constraint::Length(tweet_preview_h),
        Constraint::Length(conv_h),
        Constraint::Length(input_h),
    ])
    .areas(inner);

    draw_ask_tweet_header(frame, tweet_area, &view.tweet, ctx);
    draw_ask_conversation(
        frame,
        conv_area,
        &view.messages,
        view.error.as_deref(),
        view.streaming,
        &mut view.state,
        view.auto_follow,
    );
    draw_ask_input(frame, input_area, view, active, SPINNER_FRAMES, chip_rows);
}

fn ask_chip_rows(view: &crate::tui::ask::AskView, width: u16) -> u16 {
    use unicode_width::UnicodeWidthStr;
    let total: usize = view
        .available_presets()
        .iter()
        .map(|(idx, p)| {
            let s = format!("[{idx}] {}", p.label);
            UnicodeWidthStr::width(s.as_str())
        })
        .sum::<usize>()
        + view.available_presets().len().saturating_sub(1) * 2;
    if total <= width as usize { 1 } else { 2 }
}

fn draw_ask_tweet_header(frame: &mut Frame, area: Rect, tweet: &Tweet, ctx: &RenderContext) {
    let t = th();
    let wrap_width = (area.width as usize).saturating_sub(2);
    let handle_line = Line::from(vec![
        Span::styled(
            format!("@{}", tweet.author.handle),
            Style::default()
                .fg(theme::handle_color(&tweet.author.handle))
                .add_modifier(Modifier::BOLD),
        ),
        Span::raw("  "),
        Span::styled(
            format_timestamp(tweet.created_at, ctx.opts.timestamps),
            Style::default().fg(t.text_muted),
        ),
    ]);
    let mut body_lines: Vec<Line<'static>> = vec![handle_line];
    let text = tweet.text.as_str();
    let max_body_lines = area.height.saturating_sub(2) as usize;
    let mut count = 0;
    for raw_line in text.lines() {
        for wrapped in wrap_text(raw_line, wrap_width) {
            if count >= max_body_lines {
                break;
            }
            body_lines.push(Line::from(Span::raw(wrapped)));
            count += 1;
        }
        if count >= max_body_lines {
            break;
        }
    }
    let separator = "─".repeat(wrap_width);
    body_lines.push(Line::from(Span::styled(
        separator,
        Style::default().fg(t.text_muted),
    )));

    let para = Paragraph::new(body_lines).wrap(Wrap { trim: false });
    frame.render_widget(para, area);
}

fn draw_ask_conversation(
    frame: &mut Frame,
    area: Rect,
    messages: &[crate::tui::ask::AskMessage],
    error: Option<&str>,
    streaming: bool,
    state: &mut PaneState,
    auto_follow: bool,
) {
    use crate::tui::ask::AskMessage;

    let t = th();
    let mut lines: Vec<Line<'static>> = Vec::new();
    if messages.is_empty() {
        lines.push(Line::from(Span::styled(
            "Ask anything about this post (answered by local gemma).",
            Style::default().fg(t.text_muted),
        )));
        lines.push(Line::from(Span::styled(
            "Press Enter to send; empty prompt uses 'Explain this post'.",
            Style::default().fg(t.text_muted),
        )));
    }
    for (idx, msg) in messages.iter().enumerate() {
        if idx > 0 {
            lines.push(Line::from(""));
        }
        match msg {
            AskMessage::User(text) => {
                lines.push(Line::from(Span::styled(
                    "you",
                    Style::default().fg(t.ask_user).add_modifier(Modifier::BOLD),
                )));
                for raw_line in text.lines() {
                    lines.push(Line::from(Span::raw(raw_line.to_string())));
                }
            }
            AskMessage::Assistant(m) => {
                let header_style = Style::default()
                    .fg(t.ask_assistant)
                    .add_modifier(Modifier::BOLD);
                let mut header_spans = vec![Span::styled("gemma", header_style)];
                if !m.complete && streaming && idx + 1 == messages.len() {
                    header_spans.push(Span::styled(" …", Style::default().fg(t.text_muted)));
                }
                lines.push(Line::from(header_spans));
                if m.text.is_empty() && !m.complete {
                    lines.push(Line::from(Span::styled(
                        "thinking…",
                        Style::default()
                            .fg(t.text_muted)
                            .add_modifier(Modifier::ITALIC),
                    )));
                }
                lines.extend(render_markdown(&m.text));
            }
        }
    }
    if let Some(err) = error {
        lines.push(Line::from(""));
        lines.push(Line::from(Span::styled(
            format!("error: {err}"),
            Style::default().fg(t.error),
        )));
    }

    let wrap_width = area.width as usize;
    let visual_lines: u16 = if wrap_width > 0 {
        lines
            .iter()
            .map(|line| {
                let w: usize = line
                    .spans
                    .iter()
                    .map(|s| unicode_width::UnicodeWidthStr::width(s.content.as_ref()))
                    .sum();
                w.max(1).div_ceil(wrap_width) as u16
            })
            .sum()
    } else {
        lines.len() as u16
    };
    let max_scroll = visual_lines.saturating_sub(area.height);
    if auto_follow || state.scroll > max_scroll {
        state.scroll = max_scroll;
    }

    let para = Paragraph::new(lines)
        .wrap(Wrap { trim: false })
        .scroll((state.scroll, 0));
    frame.render_widget(para, area);
}

fn draw_ask_input(
    frame: &mut Frame,
    area: Rect,
    view: &crate::tui::ask::AskView,
    active: bool,
    spinner: &[&str],
    chip_rows: u16,
) {
    let t = th();
    let streaming = view.streaming;
    let input = view.editor.input.as_str();

    let separator = "─".repeat(area.width as usize);
    let sep_line = Line::from(Span::styled(separator, Style::default().fg(t.text_muted)));

    let prompt_style = if active {
        Style::default().fg(t.accent).add_modifier(Modifier::BOLD)
    } else {
        Style::default().fg(t.text_muted)
    };
    let mut input_spans: Vec<Span<'static>> = vec![Span::styled("> ", prompt_style)];
    if streaming {
        let idx = (std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() / 120)
            .unwrap_or(0) as usize)
            % spinner.len().max(1);
        let frame_str = spinner.get(idx).copied().unwrap_or("·").to_string();
        input_spans.push(Span::styled(
            format!("{frame_str} thinking…"),
            Style::default().fg(t.text_muted),
        ));
    } else if input.is_empty() {
        input_spans.push(Span::styled(
            "type or [1–5] preset",
            Style::default().fg(t.text_muted),
        ));
    } else {
        input_spans.push(Span::raw(input.to_string()));
        if active {
            input_spans.push(Span::styled(
                "▏",
                Style::default().fg(t.accent).add_modifier(Modifier::BOLD),
            ));
        }
    }
    let input_line = Line::from(input_spans);

    let chips_active = active && !streaming && input.is_empty();
    let mut chip_spans: Vec<Span<'static>> = Vec::new();
    for (idx, preset) in view.available_presets() {
        if !chip_spans.is_empty() {
            chip_spans.push(Span::styled("  ", Style::default().fg(t.text_muted)));
        }
        let enabled = view.preset_enabled(preset) && chips_active;
        let (num_style, label_style) = if enabled {
            (
                Style::default().fg(t.accent).add_modifier(Modifier::BOLD),
                Style::default().fg(t.text),
            )
        } else {
            let dim = Style::default().fg(t.text_muted);
            (dim, dim)
        };
        chip_spans.push(Span::styled(format!("[{idx}] "), num_style));
        chip_spans.push(Span::styled(preset.label.to_string(), label_style));
    }
    let chip_line = Line::from(chip_spans);

    let mode_tag = match view.editor.mode {
        crate::tui::editor::VimMode::Insert => "INSERT",
        crate::tui::editor::VimMode::Normal => "NORMAL",
    };
    let mode_style = match view.editor.mode {
        crate::tui::editor::VimMode::Insert => Style::default().fg(t.mode_vim_insert),
        crate::tui::editor::VimMode::Normal => Style::default().fg(t.mode_vim_normal),
    };
    let mode_line = Line::from(Span::styled(format!("-- {mode_tag} --"), mode_style));

    let mut lines = vec![sep_line, mode_line, input_line, chip_line];
    if chip_rows == 2 {
        lines.push(Line::from(""));
    }
    let para = Paragraph::new(lines).wrap(Wrap { trim: false });
    frame.render_widget(para, area);
}

fn reply_wrap_input(
    prompt: &str,
    text: &str,
    cursor_byte_pos: usize,
    width: usize,
) -> (Vec<String>, usize, usize) {
    use unicode_width::UnicodeWidthChar;

    let target_byte = prompt.len() + cursor_byte_pos;
    let full = format!("{prompt}{text}");

    let mut result_lines: Vec<String> = Vec::new();
    let mut current = String::new();
    let mut col = 0usize;
    let mut cursor_col = 0usize;
    let mut cursor_row = 0usize;
    let mut byte_offset = 0usize;
    let mut found_cursor = false;
    let mut trailing_newline = false;

    for ch in full.chars() {
        if byte_offset == target_byte && !found_cursor {
            cursor_col = col;
            cursor_row = result_lines.len();
            found_cursor = true;
        }

        if ch == '\n' {
            result_lines.push(std::mem::take(&mut current));
            col = 0;
            byte_offset += ch.len_utf8();
            trailing_newline = true;
            continue;
        }
        trailing_newline = false;

        let w = UnicodeWidthChar::width(ch).unwrap_or(1);

        if width > 0 && col + w > width {
            result_lines.push(std::mem::take(&mut current));
            col = 0;
        }

        current.push(ch);
        col += w;
        byte_offset += ch.len_utf8();
    }

    if !found_cursor {
        if width > 0 && col >= width {
            cursor_col = 0;
            cursor_row = result_lines.len() + 1;
        } else {
            cursor_col = col;
            cursor_row = result_lines.len();
        }
    }

    if !current.is_empty() || result_lines.is_empty() || trailing_newline {
        result_lines.push(current);
    }

    (result_lines, cursor_col, cursor_row)
}

fn render_markdown(text: &str) -> Vec<Line<'static>> {
    let t = th();
    let mut out: Vec<Line<'static>> = Vec::new();
    let mut in_code_fence = false;
    for raw in text.split('\n') {
        let line = raw.trim_end_matches('\r');
        if line.trim_start().starts_with("```") {
            in_code_fence = !in_code_fence;
            continue;
        }
        if in_code_fence {
            out.push(Line::from(vec![
                Span::styled("  ", Style::default()),
                Span::styled(line.to_string(), Style::default().fg(t.code)),
            ]));
            continue;
        }
        if let Some((level, rest)) = strip_heading(line) {
            let spans = parse_md_inline(&rest, Modifier::BOLD);
            let mut prefixed = vec![Span::styled(
                "#".repeat(level as usize) + " ",
                Style::default()
                    .fg(t.text_muted)
                    .add_modifier(Modifier::BOLD),
            )];
            prefixed.extend(spans);
            out.push(Line::from(prefixed));
            continue;
        }
        if let Some(quote) = strip_blockquote(line) {
            let gutter = Span::styled(
                "│ ",
                Style::default()
                    .fg(t.quote_block)
                    .add_modifier(Modifier::BOLD),
            );
            let mut spans: Vec<Span<'static>> = vec![gutter];
            spans.extend(parse_md_inline(&quote, Modifier::ITALIC));
            out.push(Line::from(spans));
            continue;
        }
        if let Some((indent, rest)) = strip_bullet(line) {
            let mut spans: Vec<Span<'static>> = Vec::with_capacity(3);
            if indent > 0 {
                spans.push(Span::raw(" ".repeat(indent)));
            }
            spans.push(Span::styled("• ", Style::default().fg(t.text_muted)));
            spans.extend(parse_md_inline(&rest, Modifier::empty()));
            out.push(Line::from(spans));
            continue;
        }
        if line.is_empty() {
            out.push(Line::from(""));
            continue;
        }
        let spans = parse_md_inline(line, Modifier::empty());
        out.push(Line::from(spans));
    }
    out
}

fn strip_heading(line: &str) -> Option<(u8, String)> {
    let trimmed = line.trim_start();
    let hashes = trimmed.chars().take_while(|c| *c == '#').count();
    if hashes == 0 || hashes > 6 {
        return None;
    }
    let after = &trimmed[hashes..];
    let rest = after.strip_prefix(' ')?;
    Some((hashes as u8, rest.to_string()))
}

fn strip_blockquote(line: &str) -> Option<String> {
    let trimmed = line.trim_start();
    if let Some(rest) = trimmed.strip_prefix("> ") {
        return Some(rest.to_string());
    }
    if trimmed == ">" {
        return Some(String::new());
    }
    None
}

fn strip_bullet(line: &str) -> Option<(usize, String)> {
    let leading = line.chars().take_while(|c| *c == ' ').count();
    let rest = &line[leading..];
    if let Some(after) = rest.strip_prefix("- ") {
        return Some((leading, after.to_string()));
    }
    if let Some(after) = rest.strip_prefix("* ")
        && !after.starts_with('*')
    {
        return Some((leading, after.to_string()));
    }
    None
}

fn parse_md_inline(text: &str, base_modifier: Modifier) -> Vec<Span<'static>> {
    let chars: Vec<char> = text.chars().collect();
    let mut spans: Vec<Span<'static>> = Vec::new();
    let mut buf = String::new();
    let mut bold = false;
    let mut italic = false;
    let mut code = false;
    let mut i = 0;

    while i < chars.len() {
        let ch = chars[i];

        if ch == '`' {
            flush_md_span(&mut buf, &mut spans, base_modifier, bold, italic, code);
            code = !code;
            i += 1;
            continue;
        }
        if code {
            buf.push(ch);
            i += 1;
            continue;
        }
        if ch == '*' && i + 1 < chars.len() && chars[i + 1] == '*' {
            let ok_toggle = if !bold {
                i + 2 < chars.len() && !chars[i + 2].is_whitespace()
            } else {
                !buf.is_empty() && !buf.ends_with(char::is_whitespace)
            };
            if ok_toggle {
                flush_md_span(&mut buf, &mut spans, base_modifier, bold, italic, code);
                bold = !bold;
                i += 2;
                continue;
            }
        }
        if ch == '*' {
            let prev_is_space = if buf.is_empty() {
                spans.last().and_then(|s| s.content.chars().last())
            } else {
                buf.chars().last()
            }
            .map(|c| c.is_whitespace())
            .unwrap_or(true);
            let next_ch = chars.get(i + 1).copied();
            let ok_toggle = if !italic {
                next_ch.is_some_and(|c| !c.is_whitespace() && c != '*')
            } else {
                !buf.is_empty() && !buf.ends_with(char::is_whitespace)
            };
            if ok_toggle && (italic || prev_is_space || spans.is_empty() && buf.is_empty()) {
                flush_md_span(&mut buf, &mut spans, base_modifier, bold, italic, code);
                italic = !italic;
                i += 1;
                continue;
            }
        }
        buf.push(ch);
        i += 1;
    }

    flush_md_span(&mut buf, &mut spans, base_modifier, bold, italic, code);
    spans
}

fn flush_md_span(
    buf: &mut String,
    spans: &mut Vec<Span<'static>>,
    base_modifier: Modifier,
    bold: bool,
    italic: bool,
    code: bool,
) {
    if buf.is_empty() {
        return;
    }
    let mut style = Style::default();
    let mut modifier = base_modifier;
    if bold {
        modifier = modifier.union(Modifier::BOLD);
    }
    if italic {
        modifier = modifier.union(Modifier::ITALIC);
    }
    if !modifier.is_empty() {
        style = style.add_modifier(modifier);
    }
    if code {
        style = style.fg(th().code);
    }
    spans.push(Span::styled(std::mem::take(buf), style));
}

fn draw_tweet_detail(
    frame: &mut Frame,
    area: Rect,
    detail: &mut crate::tui::focus::TweetDetail,
    ctx: &RenderContext,
    active: bool,
    reply_sort: ReplySortOrder,
) {
    let bar_height: u16 = if let Some(bar) = &detail.reply_bar {
        let wrap_width = area.width as usize;
        let (wrapped, _, _) =
            reply_wrap_input("> ", &bar.editor.input, bar.editor.cursor_pos, wrap_width);
        let input_lines = wrapped.len().max(1) as u16;
        let desired = (input_lines + 2).min(10);
        desired.min(area.height.saturating_sub(4)).max(3)
    } else {
        0
    };
    let (thread_area, bar_area) = if bar_height > 0 && area.height > bar_height {
        let [top, bot] =
            Layout::vertical([Constraint::Min(0), Constraint::Length(bar_height)]).areas(area);
        (top, Some(bot))
    } else {
        (area, None)
    };

    let reply_suffix = if detail.loading {
        " [loading replies…]".to_string()
    } else if detail.replies.is_empty() && detail.error.is_none() {
        " · no replies".to_string()
    } else if detail.replies.is_empty() {
        String::new()
    } else {
        let new_count = detail.new_reply_ids.len();
        let sort_label = if matches!(reply_sort, ReplySortOrder::Newest) {
            String::new()
        } else {
            format!(" by {}", reply_sort.label())
        };
        let new_label = if new_count > 0 {
            format!(" · {new_count} new")
        } else {
            String::new()
        };
        format!(
            " · {} replies{}{}",
            detail.replies.len(),
            sort_label,
            new_label
        )
    };
    let title = format!("tweet @{}{}", detail.tweet.author.handle, reply_suffix);

    let wrap_width = (thread_area.width as usize).saturating_sub(4);

    let selected = detail.selected();
    let mut focal_lines = tweet_lines(&detail.tweet, ctx, false, false, wrap_width, true);
    let is_own_tweet = ctx
        .self_handle
        .is_some_and(|h| h.eq_ignore_ascii_case(&detail.tweet.author.handle));
    if is_own_tweet {
        focal_lines.push(Line::from(""));
        focal_lines.extend(analytics_lines(&detail.tweet));
    }
    let replies = &detail.replies;
    let new_reply_ids = &detail.new_reply_ids;
    let loading_row = replies.is_empty() && detail.loading;
    let error = detail.error.as_deref();
    let count = 1 + replies.len() + usize::from(loading_row) + usize::from(error.is_some());
    let mut focal_lines = Some(focal_lines);
    render_scrollable(
        frame,
        thread_area,
        &title,
        LazyItems::new(count, |i| {
            if i == 0 {
                return PaneItem::new(focal_lines.take().unwrap_or_default());
            }
            if let Some(tw) = replies.get(i - 1) {
                let is_seen = ctx.seen.is_seen(&tw.rest_id);
                let is_expanded = ctx.expanded.contains(&tw.rest_id);
                let mut lines = tweet_lines(tw, ctx, is_seen, true, wrap_width, is_expanded);
                if new_reply_ids.contains(&tw.rest_id) {
                    if let Some(first) = lines.first_mut() {
                        first
                            .spans
                            .insert(0, Span::styled("● ", Style::default().fg(th().success)));
                    }
                }
                if let Some(thread) = ctx.inline_threads.get(&tw.rest_id) {
                    append_inline_thread(&mut lines, thread, ctx, wrap_width);
                }
                return PaneItem::new(lines);
            }
            if loading_row && i == replies.len() + 1 {
                return PaneItem::new(vec![Line::from(Span::styled(
                    "  loading replies…",
                    Style::default().fg(th().warning),
                ))]);
            }
            PaneItem::new(vec![Line::from(Span::styled(
                format!("  error: {}", error.unwrap_or_default()),
                Style::default().fg(th().error),
            ))])
        }),
        &mut detail.state,
        Some(selected),
        active,
    );

    if let Some(bar_area) = bar_area {
        if let Some(bar) = &detail.reply_bar {
            draw_reply_bar(frame, bar_area, bar, active);
        }
    }
}

fn draw_reply_bar(
    frame: &mut Frame,
    area: Rect,
    bar: &crate::tui::compose::ReplyBar,
    active: bool,
) {
    let t = th();
    let wrap_width = area.width as usize;

    let label = format!(" replying to @{} ", bar.target.author_handle);
    let label_w = label.chars().count();
    let lead = "── ";
    let lead_w = lead.chars().count();
    let trail_w = wrap_width.saturating_sub(lead_w + label_w);
    let sep_line = Line::from(vec![
        Span::styled(lead.to_string(), Style::default().fg(t.text_muted)),
        Span::styled(
            label,
            Style::default().fg(t.accent).add_modifier(Modifier::BOLD),
        ),
        Span::styled("─".repeat(trail_w), Style::default().fg(t.text_muted)),
    ]);

    let prompt_style = if active {
        Style::default().fg(t.accent).add_modifier(Modifier::BOLD)
    } else {
        Style::default().fg(t.text_muted)
    };

    let mut lines: Vec<Line<'static>> = vec![sep_line];

    let (cursor_col, cursor_row) = if bar.editor.input.is_empty() {
        let spans: Vec<Span<'static>> = vec![
            Span::styled("> ", prompt_style),
            Span::styled("type your reply…", Style::default().fg(t.text_muted)),
        ];
        lines.push(Line::from(spans));
        (2usize, 0usize)
    } else {
        let (wrapped, c_col, c_row) =
            reply_wrap_input("> ", &bar.editor.input, bar.editor.cursor_pos, wrap_width);
        for (i, visual_line) in wrapped.into_iter().enumerate() {
            if i == 0 && visual_line.len() >= 2 {
                let rest = visual_line[2..].to_string();
                lines.push(Line::from(vec![
                    Span::styled("> ", prompt_style),
                    Span::raw(rest),
                ]));
            } else {
                lines.push(Line::from(Span::raw(visual_line)));
            }
        }
        (c_col, c_row)
    };

    let char_count = bar.editor.char_count();
    let count_style = if char_count > 280 {
        Style::default().fg(t.error)
    } else {
        Style::default().fg(t.text_muted)
    };
    let mode_tag = match bar.editor.mode {
        crate::tui::editor::VimMode::Insert => "INSERT",
        crate::tui::editor::VimMode::Normal => "NORMAL",
    };
    let mode_style = match bar.editor.mode {
        crate::tui::editor::VimMode::Insert => Style::default().fg(t.mode_vim_insert),
        crate::tui::editor::VimMode::Normal => Style::default().fg(t.mode_vim_normal),
    };
    lines.push(Line::from(vec![
        Span::styled(format!("-- {mode_tag} -- "), mode_style),
        Span::styled(format!("{char_count}/280"), count_style),
        Span::styled(
            "  Enter copy+open · Esc Esc close (draft kept)",
            Style::default().fg(t.text_muted),
        ),
    ]));

    let para = Paragraph::new(lines);
    frame.render_widget(para, area);

    if active {
        let cursor_x = area.x + cursor_col as u16;
        let cursor_y = area.y + 1 + cursor_row as u16;
        if cursor_x < area.right() && cursor_y < area.bottom() {
            frame.set_cursor_position((cursor_x, cursor_y));
        }
    }
}

fn draw_compose_tweet_overlay(frame: &mut Frame, area: Rect, app: &App) {
    let Some(bar) = app.tweet_compose_bar.as_ref() else {
        return;
    };

    let w = area.width.clamp(40, 72);
    let inner_w = w.saturating_sub(2) as usize;
    let (wrapped_input, c_col, c_row) = if bar.editor.input.is_empty() {
        (Vec::new(), 0usize, 0usize)
    } else {
        reply_wrap_input("", &bar.editor.input, bar.editor.cursor_pos, inner_w)
    };
    let body_lines = wrapped_input.len().max(4) as u16;
    let max_h = area.height.saturating_sub(2);
    let h: u16 = (body_lines + 4).clamp(8, max_h.max(8));
    let x = (area.width.saturating_sub(w)) / 2;
    let y = (area.height.saturating_sub(h)) / 2;
    let popup = Rect {
        x,
        y,
        width: w,
        height: h,
    };

    frame.render_widget(Clear, popup);

    let t = th();
    let block = Block::default()
        .borders(Borders::ALL)
        .border_style(Style::default().fg(t.accent))
        .title(Span::styled(
            " compose · new tweet ",
            Style::default().fg(t.heading).add_modifier(Modifier::BOLD),
        ));
    let inner = block.inner(popup);
    frame.render_widget(block, popup);

    let wrap_width = inner.width as usize;
    let mut lines: Vec<Line<'static>> = Vec::new();
    let (cursor_col, cursor_row) = if bar.editor.input.is_empty() {
        lines.push(Line::from(Span::styled(
            "type your tweet…",
            Style::default().fg(t.text_muted),
        )));
        (0usize, 0usize)
    } else {
        for visual_line in wrapped_input {
            lines.push(Line::from(Span::raw(visual_line)));
        }
        (c_col, c_row)
    };

    let body_height = inner.height.saturating_sub(2) as usize;
    while lines.len() < body_height {
        lines.push(Line::from(""));
    }

    let char_count = bar.editor.char_count();
    let count_style = if char_count > 280 {
        Style::default().fg(t.error)
    } else {
        Style::default().fg(t.text_muted)
    };
    let mode_tag = match bar.editor.mode {
        crate::tui::editor::VimMode::Insert => "INSERT",
        crate::tui::editor::VimMode::Normal => "NORMAL",
    };
    let mode_style = match bar.editor.mode {
        crate::tui::editor::VimMode::Insert => Style::default().fg(t.mode_vim_insert),
        crate::tui::editor::VimMode::Normal => Style::default().fg(t.mode_vim_normal),
    };
    lines.push(Line::from(Span::styled(
        "─".repeat(wrap_width),
        Style::default().fg(t.text_muted),
    )));
    lines.push(Line::from(vec![
        Span::styled(format!("-- {mode_tag} -- "), mode_style),
        Span::styled(format!("{char_count}/280"), count_style),
        Span::styled(
            "  Enter send · Shift+Enter newline · Esc Esc close",
            Style::default().fg(t.text_muted),
        ),
    ]));

    let para = Paragraph::new(lines);
    frame.render_widget(para, inner);

    let cursor_x = inner.x + cursor_col as u16;
    let cursor_y = inner.y + cursor_row as u16;
    if cursor_x < inner.right() && cursor_y < inner.bottom() {
        frame.set_cursor_position((cursor_x, cursor_y));
    }
}

fn author_spans(
    handle: &str,
    verified: bool,
    name: &str,
    show_name: bool,
    flag: Option<&str>,
) -> Vec<Span<'static>> {
    let t = th();
    let color = theme::handle_color(handle);
    let mut spans = vec![Span::styled(
        format!("@{handle}"),
        Style::default().fg(color).add_modifier(Modifier::BOLD),
    )];
    if let Some(f) = flag {
        spans.push(Span::raw(" "));
        spans.push(Span::raw(f.to_string()));
    }
    if verified {
        spans.push(Span::styled(" ✓", Style::default().fg(t.verified)));
    }
    if show_name && !name.is_empty() {
        spans.push(Span::raw("  "));
        spans.push(Span::styled(
            name.to_string(),
            Style::default().fg(t.text_muted),
        ));
    }
    spans
}

fn flag_for_user(ctx: &RenderContext, rest_id: &str) -> Option<String> {
    let country = ctx
        .about_store
        .get(rest_id)?
        .as_ref()?
        .account_based_in
        .as_deref()?;
    match ctx.opts.flag_style {
        FlagStyle::Emoji => crate::flag::emoji_for(country),
        FlagStyle::Alpha2 => crate::flag::alpha2_for(country).map(str::to_string),
    }
}

const TEXT_LINES_IN_CARD: usize = 3;

pub fn zebra_bg() -> Color {
    th().zebra_bg
}
const GLYPH_REPLIES: &str = "↳";
const GLYPH_RETWEETS: &str = "⟲";
const GLYPH_LIKES: &str = "♥";
const GLYPH_VIEWS: &str = "◉";
const GLYPH_QUOTES: &str = "❝";
const GLYPH_BOOKMARKS: &str = "🔖";

const AVATAR_ROWS: u32 = 4;
const AVATAR_COLS: u32 = 8;
/// Inline feed-avatar chip: 2 rows tall, width computed at runtime so
/// `cols * cell_w ≈ rows * cell_h` — i.e. the on-screen pixels stay
/// square no matter the terminal's cell aspect. Twitter avatars are
/// 1:1, so any non-square cell footprint would stretch them. The 2-row
/// height fits inside the 2-row minimum tweet card (header + first
/// body line), so the chip never bleeds into the next row. Body lines
/// 0 and 1 prefix with `placeholder_row_for(id, row, …)`; line 2+ uses
/// plain spaces. A 1-cell gap separates the chip from the rest of the
/// card. The gutter width is reserved on every row of every tweet so
/// layout stays uniform whether the avatar is loaded, missing, or the
/// author has none.
const FEED_AVATAR_ROWS: u32 = 2;
const FEED_AVATAR_FALLBACK_COLS: u32 = 4;

fn feed_avatar_cols(cell: media::CellSize) -> u32 {
    if cell.w == 0 {
        return FEED_AVATAR_FALLBACK_COLS;
    }
    ((FEED_AVATAR_ROWS as u64 * cell.h as u64).div_ceil(cell.w as u64) as u32).clamp(2, 8)
}

fn feed_avatar_gutter_cols(cell: media::CellSize) -> u32 {
    feed_avatar_cols(cell) + 1
}
const GLYPH_IS_REPLY: &str = "⮎";
const GLYPH_PHOTO: &str = "▣";
const GLYPH_VIDEO: &str = "▶";
const GLYPH_GIF: &str = "↻";
const GLYPH_YOUTUBE: &str = "▶";
const GLYPH_ARTICLE: &str = "❏";
const GLYPH_LINK: &str = "🔗";
const GLYPH_POLL: &str = "▥";
const GLYPH_BROADCAST: &str = "◉";

/// The line under a repost's header naming who reposted it, indented like
/// the body so it reads as part of the post.
fn repost_line(reposter: &crate::model::User, avatars_on: bool, style: Style) -> Line<'static> {
    let indent = if avatars_on { "" } else { "  " };
    Line::from(Span::styled(
        format!("{indent}↻ reposted by @{}", reposter.handle),
        style,
    ))
}

pub(super) fn tweet_lines(
    t: &Tweet,
    ctx: &RenderContext,
    seen: bool,
    in_reply_context: bool,
    wrap_width: usize,
    expanded: bool,
) -> Vec<Line<'static>> {
    let opts = ctx.opts;
    let avatars_on = opts.feed_avatars;
    let avatar_cell = ctx
        .cell_size_override
        .or_else(|| ctx.media_reg.cell_size())
        .unwrap_or(media::CellSize { w: 1, h: 2 });
    let wrap_width = if avatars_on {
        wrap_width.saturating_sub(feed_avatar_gutter_cols(avatar_cell) as usize)
    } else {
        wrap_width
    };
    let translated_text = ctx.translations.get(&t.rest_id);
    let photo_count = t
        .media
        .iter()
        .filter(|m| {
            matches!(
                m.kind,
                crate::model::MediaKind::Photo
                    | crate::model::MediaKind::Video
                    | crate::model::MediaKind::AnimatedGif
            )
        })
        .count();
    let has_photo_media = photo_count > 0;
    let first_media_kind = t.media.first().map(|m| &m.kind);

    let effective_expanded = expanded || opts.media_auto_expand;

    let theme_guard = th();
    // The unread-dot column is redundant when the avatar gutter is on:
    // the avatar chip is the read/unread indicator and the body's
    // bold-on-unread weight already conveys read state. Skip the dot
    // span entirely so the header sits flush against the chip+gap.
    let mut header: Vec<Span<'static>> = if avatars_on {
        Vec::new()
    } else if seen {
        vec![Span::raw("  ")]
    } else {
        vec![Span::styled(
            "● ",
            Style::default().fg(theme_guard.unread_dot),
        )]
    };
    if t.in_reply_to_tweet_id.is_some() && !in_reply_context {
        header.push(Span::styled(
            format!("{GLYPH_IS_REPLY} "),
            Style::default().fg(theme_guard.text_muted),
        ));
    }
    let show_name = matches!(opts.display_names, DisplayNameStyle::Visible);
    let flag = flag_for_user(ctx, &t.author.rest_id);
    header.extend(author_spans(
        &t.author.handle,
        t.author.verified,
        &t.author.name,
        show_name,
        flag.as_deref(),
    ));
    header.push(Span::styled(
        "  ·  ",
        Style::default().fg(theme_guard.text_muted),
    ));
    header.push(Span::styled(
        format_timestamp(t.created_at, opts.timestamps),
        Style::default().fg(theme_guard.text_muted),
    ));
    if translated_text.is_some() {
        header.push(Span::raw("  "));
        header.push(Span::styled(
            "[EN]",
            Style::default().fg(theme_guard.translation),
        ));
    }
    if let Some(kind) = first_media_kind {
        let (glyph, color) = media_kind_badge(kind, &theme_guard);
        header.push(Span::raw("  "));
        let label = if photo_count > 1 {
            format!("{glyph}×{photo_count}")
        } else {
            glyph.to_string()
        };
        header.push(Span::styled(label, Style::default().fg(color)));
    }
    let show_extra = !opts.suppress_metrics_row
        && (effective_expanded || matches!(opts.metrics, MetricsStyle::Visible));
    let extras = if opts.suppress_metrics_row {
        Vec::new()
    } else if show_extra {
        extra_stats_spans(t)
    } else {
        engagement_only_spans(t)
    };
    if !opts.suppress_metrics_row
        && let Some(reply_span) = reply_count_span(t)
    {
        header.push(Span::raw("    "));
        header.push(reply_span);
    }
    if !extras.is_empty() {
        header.push(Span::raw("    "));
        header.extend(extras);
    }

    let mut lines: Vec<Line<'static>> = vec![Line::from(header)];
    if let Some(reposter) = &t.retweeted_by {
        lines.push(repost_line(
            reposter,
            avatars_on,
            Style::default().fg(theme_guard.text_muted),
        ));
    }

    let body_base_style = if seen {
        Style::default().fg(theme_guard.text_dim)
    } else {
        Style::default()
            .fg(theme_guard.text)
            .add_modifier(Modifier::BOLD)
    };

    let raw_body_text: &str = if let Some(tr) = translated_text {
        tr
    } else if in_reply_context && t.in_reply_to_tweet_id.is_some() {
        strip_leading_mentions(&t.text)
    } else {
        &t.text
    };
    let music_display_urls: Vec<&str> = t
        .urls
        .iter()
        .filter(|u| crate::tui::songlink::is_music_url(&u.expanded_url))
        .map(|u| u.display_url.as_str())
        .filter(|d| !d.is_empty())
        .collect();
    let stripped_body: Option<String> = if music_display_urls.is_empty() {
        None
    } else {
        let mut s = raw_body_text.to_string();
        for d in &music_display_urls {
            s = strip_substring(&s, d);
        }
        Some(s)
    };
    let body_text: &str = stripped_body.as_deref().unwrap_or(raw_body_text);

    // When the avatar gutter is on, the leading 2-cell body indent
    // would push body text one column past the @handle. Drop it so
    // body and header both start flush against the avatar+gap.
    let indent: Span<'static> = if avatars_on {
        Span::raw("")
    } else {
        Span::raw("  ")
    };
    let text_width = if avatars_on {
        wrap_width.max(1)
    } else {
        wrap_width.saturating_sub(2).max(1)
    };

    let mut wrapped: Vec<String> = Vec::new();
    for text_line in body_text.lines() {
        wrapped.extend(wrap_text(text_line, text_width));
    }
    let total_text_lines = wrapped.len();

    let render_body_line = |wline: &str| -> Vec<Span<'static>> {
        let mut word_spans = highlight_text(wline);
        for s in word_spans.iter_mut() {
            if seen || s.style.fg.is_none() {
                s.style = body_base_style;
            }
        }
        word_spans
    };

    let cap = if effective_expanded {
        total_text_lines
    } else {
        TEXT_LINES_IN_CARD
    };
    for wline in wrapped.iter().take(cap) {
        let mut spans = vec![indent.clone()];
        spans.extend(render_body_line(wline));
        lines.push(Line::from(spans));
    }
    if !effective_expanded && total_text_lines > cap {
        lines.push(Line::from(vec![
            indent.clone(),
            Span::styled(
                format!("… +{} more  (press x to expand)", total_text_lines - cap),
                Style::default().fg(theme_guard.text_muted),
            ),
        ]));
    }

    if let Some(qt) = &t.quoted_tweet {
        let qt_wrap = wrap_width.saturating_sub(6);
        let qt_style = Style::default().fg(theme_guard.text_muted);
        let qt_handle_color = theme::handle_color(&qt.author.handle);
        let gutter_top = Span::styled("┌ ", qt_style);
        let gutter_mid = Span::styled("│ ", qt_style);
        let gutter_bot = Span::styled("└", qt_style);

        let mut header_spans = vec![
            Span::raw("  "),
            gutter_top,
            Span::styled(
                format!("@{}", qt.author.handle),
                Style::default()
                    .fg(qt_handle_color)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::styled(
                format!("  ·  {}", format_timestamp(qt.created_at, opts.timestamps)),
                qt_style,
            ),
        ];
        if let Some(first_media) = qt.media.first() {
            let (glyph, color) = media_kind_badge(&first_media.kind, &theme_guard);
            header_spans.push(Span::raw("  "));
            header_spans.push(Span::styled(glyph.to_string(), Style::default().fg(color)));
        }
        lines.push(Line::from(header_spans));

        let qt_body = &qt.text;
        let qt_cap = if effective_expanded { usize::MAX } else { 2 };
        let mut qt_wrapped: Vec<String> = Vec::new();
        for text_line in qt_body.lines() {
            qt_wrapped.extend(wrap_text(text_line, qt_wrap));
        }
        let qt_total = qt_wrapped.len();
        for wline in qt_wrapped.iter().take(qt_cap) {
            lines.push(Line::from(vec![
                Span::raw("  "),
                gutter_mid.clone(),
                Span::styled(wline.to_string(), qt_style),
            ]));
        }
        if qt_total > qt_cap {
            lines.push(Line::from(vec![
                Span::raw("  "),
                gutter_mid.clone(),
                Span::styled(format!("… +{} more", qt_total - qt_cap), qt_style),
            ]));
        }

        if effective_expanded && opts.media_enabled {
            let qt_visuals: Vec<&crate::model::Media> = qt
                .media
                .iter()
                .filter(|m| {
                    matches!(
                        m.kind,
                        crate::model::MediaKind::Photo
                            | crate::model::MediaKind::Video
                            | crate::model::MediaKind::AnimatedGif
                    )
                })
                .collect();
            let qt_indent = Span::styled("  │ ", Style::default().fg(theme_guard.text_muted));
            let qt_max_cols = image_max_cols(qt_wrap);
            for m in &qt_visuals {
                let url = m.url.as_str();
                match render_image_lines(
                    ctx.media_reg,
                    url,
                    qt_max_cols,
                    ctx.opts.media_max_rows,
                    &qt_indent,
                ) {
                    Some(img_lines) => lines.extend(img_lines),
                    None => match ctx.media_reg.get(url) {
                        Some(MediaEntry::Failed(_)) => lines.push(media_badge_failed()),
                        _ => lines.push(media_badge_loading()),
                    },
                }
                if let Some(cap) = motion_caption_with_indent(&m.kind, &qt_indent) {
                    lines.push(cap);
                }
            }
        }

        lines.push(Line::from(vec![Span::raw("  "), gutter_bot]));
    }

    if effective_expanded && opts.media_enabled && has_photo_media {
        let visuals: Vec<&crate::model::Media> = t
            .media
            .iter()
            .filter(|m| {
                matches!(
                    m.kind,
                    crate::model::MediaKind::Photo
                        | crate::model::MediaKind::Video
                        | crate::model::MediaKind::AnimatedGif
                )
            })
            .collect();
        let visible_count = visuals.len().min(4);
        let overflow = visuals.len().saturating_sub(visible_count);
        let max_cols = image_max_cols(wrap_width);
        for m in &visuals[..visible_count] {
            let url = m.url.as_str();
            match render_image_lines(
                ctx.media_reg,
                url,
                max_cols,
                ctx.opts.media_max_rows,
                &indent,
            ) {
                Some(img_lines) => lines.extend(img_lines),
                None => match ctx.media_reg.get(url) {
                    Some(MediaEntry::Failed(_)) => lines.push(media_badge_failed()),
                    _ => lines.push(media_badge_loading()),
                },
            }
            if let Some(cap) = motion_caption(&m.kind) {
                lines.push(cap);
            }
        }
        if overflow > 0 {
            lines.push(Line::from(vec![
                indent.clone(),
                Span::styled(
                    format!("[+{overflow} more]"),
                    Style::default().fg(theme_guard.text_muted),
                ),
            ]));
        }
    }

    if opts.media_enabled {
        for m in &t.media {
            match &m.kind {
                crate::model::MediaKind::YouTube { video_id } => {
                    lines.extend(render_youtube_card(
                        ctx,
                        video_id,
                        &m.url,
                        image_max_cols(wrap_width),
                        ctx.opts.media_max_rows,
                        &indent,
                    ));
                }
                crate::model::MediaKind::Article {
                    title,
                    preview_text,
                    ..
                } => {
                    lines.extend(render_article_card(
                        ctx,
                        title,
                        preview_text,
                        &m.url,
                        card_image_max_cols(wrap_width),
                        card_image_max_rows(ctx.opts.media_max_rows),
                        &indent,
                    ));
                }
                crate::model::MediaKind::LinkCard {
                    title,
                    description,
                    domain,
                    ..
                } => {
                    lines.extend(render_link_card(
                        ctx,
                        title,
                        description,
                        domain,
                        &m.url,
                        card_image_max_cols(wrap_width),
                        card_image_max_rows(ctx.opts.media_max_rows),
                        &indent,
                    ));
                }
                crate::model::MediaKind::Broadcast {
                    title,
                    broadcaster_name,
                    is_live,
                    ..
                } => {
                    lines.extend(render_broadcast_card(
                        ctx,
                        title,
                        broadcaster_name,
                        *is_live,
                        &m.url,
                        image_max_cols(wrap_width),
                        ctx.opts.media_max_rows,
                        &indent,
                    ));
                }
                crate::model::MediaKind::Space { space_id } => {
                    lines.push(render_space_line(space_id, &indent));
                }
                crate::model::MediaKind::Poll {
                    options,
                    ends_at,
                    counts_final,
                } => {
                    lines.extend(render_poll_card(
                        options,
                        *ends_at,
                        *counts_final,
                        image_max_cols(wrap_width),
                        &indent,
                    ));
                }
                _ => {}
            }
        }
        for u in &t.urls {
            if !crate::tui::songlink::is_music_url(&u.expanded_url) {
                continue;
            }
            lines.extend(render_songlink_card(
                ctx,
                &u.expanded_url,
                card_image_max_cols(wrap_width),
                card_image_max_rows(ctx.opts.media_max_rows),
                &indent,
            ));
        }
    }

    if avatars_on {
        apply_feed_avatar_gutter(&mut lines, &t.author, ctx, avatar_cell);
    }

    lines
}

/// Pin a square avatar chip on the header line and the first body line
/// and reserve a fixed gutter on every subsequent line so the rest of
/// the card visually hangs under the chip. Falls back to plain-space
/// gutter cells when the avatar isn't loaded as `ReadyKitty`, keeping
/// layout uniform across "ready", "loading", and "no avatar" tweets.
fn apply_feed_avatar_gutter(
    lines: &mut Vec<Line<'static>>,
    author: &crate::model::User,
    ctx: &RenderContext,
    cell: media::CellSize,
) {
    let kitty_id = if ctx.opts.avatars_inline_kitty {
        ready_avatar_id(ctx.media_reg, author)
    } else {
        None
    };
    apply_avatar_gutter(lines, kitty_id, cell);
}

/// Underlying gutter applier — resolves the kitty id elsewhere so
/// non-tweet panes (notifications, likers) can reuse the same chip
/// geometry without going through `RenderContext`.
fn apply_avatar_gutter(
    lines: &mut Vec<Line<'static>>,
    kitty_id: Option<u32>,
    cell: media::CellSize,
) {
    if lines.is_empty() {
        return;
    }
    let cols = feed_avatar_cols(cell) as usize;
    let rows = FEED_AVATAR_ROWS as usize;
    let blank_gutter = Span::raw(" ".repeat(cols + 1));

    while lines.len() < rows {
        lines.push(Line::from(Vec::<Span<'static>>::new()));
    }

    for (i, line) in lines.iter_mut().enumerate() {
        let prefix: Vec<Span<'static>> = match (i < rows, kitty_id) {
            (true, Some(id)) => vec![
                media::placeholder_row_for(id, rows, cols, i),
                Span::raw(" "),
            ],
            _ => vec![blank_gutter.clone()],
        };
        let mut spans = prefix;
        spans.append(&mut line.spans);
        line.spans = spans;
    }
}

fn avatar_cell_for(ctx: &RenderContext) -> media::CellSize {
    ctx.cell_size_override
        .or_else(|| ctx.media_reg.cell_size())
        .unwrap_or(media::CellSize { w: 1, h: 2 })
}

fn image_max_cols(wrap_width: usize) -> usize {
    wrap_width.saturating_sub(4).clamp(10, 80)
}

fn card_image_max_cols(wrap_width: usize) -> usize {
    image_max_cols(wrap_width).min(50)
}

fn card_image_max_rows(media_max_rows: usize) -> usize {
    media_max_rows.min(8)
}

/// Maps a `MediaKind` to its header-row glyph and accent color from
/// the active theme. Centralised so the source-list, quote-tweet, and
/// motion-caption sites can't drift.
fn media_kind_badge(kind: &crate::model::MediaKind, t: &Theme) -> (&'static str, Color) {
    match kind {
        crate::model::MediaKind::Photo => (GLYPH_PHOTO, t.media_photo),
        crate::model::MediaKind::Video => (GLYPH_VIDEO, t.media_video),
        crate::model::MediaKind::AnimatedGif => (GLYPH_GIF, t.media_gif),
        crate::model::MediaKind::YouTube { .. } => (GLYPH_YOUTUBE, t.youtube_red),
        crate::model::MediaKind::Article { .. } => (GLYPH_ARTICLE, t.media_article),
        crate::model::MediaKind::LinkCard { .. } => (GLYPH_LINK, t.media_link),
        crate::model::MediaKind::Broadcast { is_live, .. } => {
            let color = if *is_live {
                t.youtube_red
            } else {
                t.media_link
            };
            (GLYPH_BROADCAST, color)
        }
        crate::model::MediaKind::Space { .. } => (GLYPH_BROADCAST, t.media_link),
        crate::model::MediaKind::Poll { .. } => (GLYPH_POLL, t.media_poll),
    }
}

/// Caption row shown under a video/gif thumbnail so the user knows the
/// visual is playable (press `m` to open externally).
fn motion_caption(kind: &crate::model::MediaKind) -> Option<Line<'static>> {
    motion_caption_with_indent(kind, &Span::raw("  "))
}

fn motion_caption_with_indent(
    kind: &crate::model::MediaKind,
    indent: &Span<'static>,
) -> Option<Line<'static>> {
    let t = th();
    let (glyph, label, color) = match kind {
        crate::model::MediaKind::Video => (GLYPH_VIDEO, "video", t.media_video),
        crate::model::MediaKind::AnimatedGif => (GLYPH_GIF, "gif", t.media_gif),
        _ => return None,
    };
    Some(Line::from(vec![
        indent.clone(),
        Span::styled(
            format!("{glyph} {label}"),
            Style::default().fg(color).add_modifier(Modifier::ITALIC),
        ),
    ]))
}

fn render_youtube_card(
    ctx: &RenderContext,
    video_id: &str,
    thumbnail_url: &str,
    max_cols: usize,
    max_rows: usize,
    indent: &Span<'static>,
) -> Vec<Line<'static>> {
    use crate::tui::youtube::MetaState;
    use unicode_width::UnicodeWidthStr;

    let t = th();
    let border_style = Style::default().fg(t.card_border);
    let play_style = Style::default()
        .fg(t.youtube_red)
        .add_modifier(Modifier::BOLD);
    let brand_style = Style::default()
        .fg(t.card_title)
        .add_modifier(Modifier::BOLD);
    let title_style = Style::default().fg(t.card_title);
    let meta_style = Style::default().fg(t.card_meta);

    let (title, author) = match ctx.youtube.get(video_id) {
        Some(MetaState::Ready(m)) => (m.title.clone(), m.author_name.clone()),
        Some(MetaState::Failed) => (String::new(), String::new()),
        Some(MetaState::Loading) | None => ("loading…".to_string(), String::new()),
    };

    let image_cells = image_cells_for_card(ctx.media_reg, thumbnail_url, max_cols, max_rows);
    let inner_w: usize = match image_cells {
        Some((c, _)) => c as usize,
        None => max_cols.saturating_sub(2).max(20),
    };

    let mut lines: Vec<Line<'static>> = Vec::new();

    let label = "  ▶ YouTube ";
    let label_w = UnicodeWidthStr::width(label);
    let top_right_dashes = inner_w.saturating_sub(label_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("┌", border_style),
        Span::styled("  ", border_style),
        Span::styled("▶", play_style),
        Span::styled(" YouTube ", brand_style),
        Span::styled("─".repeat(top_right_dashes), border_style),
        Span::styled("┐", border_style),
    ]));

    match image_cells {
        Some((nc, nr)) => {
            if let Some(MediaEntry::ReadyKitty { id, .. }) = ctx.media_reg.get(thumbnail_url) {
                for row in 0..nr as usize {
                    let placeholder = placeholder_row_span(*id, nr as usize, nc as usize, row);
                    lines.push(Line::from(vec![
                        indent.clone(),
                        Span::styled("│", border_style),
                        placeholder,
                        Span::styled("│", border_style),
                    ]));
                }
            } else if let Some(MediaEntry::ReadyPixels { pixels, w, h }) =
                ctx.media_reg.get(thumbnail_url)
            {
                let empty_indent = Span::raw("");
                let sextants =
                    media::render_sextants(pixels, *w, *h, nc as usize, nr as usize, &empty_indent);
                for row in sextants {
                    lines.push(wrap_row_in_border(indent, row, inner_w, &border_style));
                }
            } else {
                for _ in 0..nr as usize {
                    lines.push(blank_body_row(indent, inner_w, &border_style));
                }
            }
        }
        None => {
            for _ in 0..4 {
                lines.push(blank_body_row(indent, inner_w, &border_style));
            }
        }
    }

    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("├", border_style),
        Span::styled("─".repeat(inner_w), border_style),
        Span::styled("┤", border_style),
    ]));

    let title_pad = " ".to_string();
    let title_body_w = inner_w.saturating_sub(2).max(1);
    let title_display = truncate_to_width(&title, title_body_w);
    let title_padded = pad_to_width(&title_display, title_body_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("│", border_style),
        Span::raw(title_pad.clone()),
        Span::styled(title_padded, title_style.add_modifier(Modifier::BOLD)),
        Span::raw(title_pad.clone()),
        Span::styled("│", border_style),
    ]));

    let author_line = if author.is_empty() {
        "youtube.com".to_string()
    } else {
        format!("by {author} · youtube.com")
    };
    let author_display = truncate_to_width(&author_line, title_body_w);
    let author_padded = pad_to_width(&author_display, title_body_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("│", border_style),
        Span::raw(title_pad.clone()),
        Span::styled(author_padded, meta_style),
        Span::raw(title_pad),
        Span::styled("│", border_style),
    ]));

    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("└", border_style),
        Span::styled("─".repeat(inner_w), border_style),
        Span::styled("┘", border_style),
    ]));

    lines
}

/// The one line a linked X Space gets: the terminal has nothing but the link
/// to show, and `M` opens it.
fn render_space_line(space_id: &str, indent: &Span<'static>) -> Line<'static> {
    let t = th();
    Line::from(vec![
        indent.clone(),
        Span::styled(
            format!("{GLYPH_BROADCAST} Space "),
            Style::default()
                .fg(t.card_title)
                .add_modifier(Modifier::BOLD),
        ),
        Span::styled(
            format!("x.com/i/spaces/{space_id}"),
            Style::default().fg(t.card_meta),
        ),
    ])
}

/// Broadcast embed card. Visually mirrors the YouTube card (top border with
/// status badge, thumbnail body, divider, title + broadcaster subtitle) so
/// the two read at a glance. The badge swaps between a red "● LIVE
/// Broadcast" while the stream is running and a muted "Broadcast" once it
/// has ended.
#[allow(clippy::too_many_arguments)]
fn render_broadcast_card(
    ctx: &RenderContext,
    title: &str,
    broadcaster_name: &str,
    is_live: bool,
    thumbnail_url: &str,
    max_cols: usize,
    max_rows: usize,
    indent: &Span<'static>,
) -> Vec<Line<'static>> {
    use unicode_width::UnicodeWidthStr;

    let t = th();
    let border_style = Style::default().fg(t.card_border);
    let live_style = Style::default()
        .fg(t.youtube_red)
        .add_modifier(Modifier::BOLD);
    let brand_style = Style::default()
        .fg(t.card_title)
        .add_modifier(Modifier::BOLD);
    let title_style = Style::default().fg(t.card_title);
    let meta_style = Style::default().fg(t.card_meta);

    let image_cells = if thumbnail_url.is_empty() {
        None
    } else {
        image_cells_for_card(ctx.media_reg, thumbnail_url, max_cols, max_rows)
    };
    let inner_w: usize = match image_cells {
        Some((c, _)) => c as usize,
        None => max_cols.saturating_sub(2).max(20),
    };

    let mut lines: Vec<Line<'static>> = Vec::new();

    let (badge_text, badge_style, brand_text) = if is_live {
        ("  ● LIVE ", live_style, "Broadcast ")
    } else {
        ("  ◉ ", brand_style, "Broadcast ")
    };
    let label_w = UnicodeWidthStr::width(badge_text) + UnicodeWidthStr::width(brand_text);
    let top_right_dashes = inner_w.saturating_sub(label_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("┌", border_style),
        Span::styled(badge_text, badge_style),
        Span::styled(brand_text, brand_style),
        Span::styled("─".repeat(top_right_dashes), border_style),
        Span::styled("┐", border_style),
    ]));

    match image_cells {
        Some((nc, nr)) => {
            if let Some(MediaEntry::ReadyKitty { id, .. }) = ctx.media_reg.get(thumbnail_url) {
                for row in 0..nr as usize {
                    let placeholder = placeholder_row_span(*id, nr as usize, nc as usize, row);
                    lines.push(Line::from(vec![
                        indent.clone(),
                        Span::styled("│", border_style),
                        placeholder,
                        Span::styled("│", border_style),
                    ]));
                }
            } else if let Some(MediaEntry::ReadyPixels { pixels, w, h }) =
                ctx.media_reg.get(thumbnail_url)
            {
                let empty_indent = Span::raw("");
                let sextants =
                    media::render_sextants(pixels, *w, *h, nc as usize, nr as usize, &empty_indent);
                for row in sextants {
                    lines.push(wrap_row_in_border(indent, row, inner_w, &border_style));
                }
            } else {
                for _ in 0..nr as usize {
                    lines.push(blank_body_row(indent, inner_w, &border_style));
                }
            }
        }
        None => {
            for _ in 0..2 {
                lines.push(blank_body_row(indent, inner_w, &border_style));
            }
        }
    }

    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("├", border_style),
        Span::styled("─".repeat(inner_w), border_style),
        Span::styled("┤", border_style),
    ]));

    let title_pad = " ".to_string();
    let title_body_w = inner_w.saturating_sub(2).max(1);
    let title_text = if title.is_empty() {
        "Broadcast".to_string()
    } else {
        title.to_string()
    };
    let title_display = truncate_to_width(&title_text, title_body_w);
    let title_padded = pad_to_width(&title_display, title_body_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("│", border_style),
        Span::raw(title_pad.clone()),
        Span::styled(title_padded, title_style.add_modifier(Modifier::BOLD)),
        Span::raw(title_pad.clone()),
        Span::styled("│", border_style),
    ]));

    let meta_line = if broadcaster_name.is_empty() {
        "x.com".to_string()
    } else {
        format!("by {broadcaster_name} · x.com")
    };
    let meta_display = truncate_to_width(&meta_line, title_body_w);
    let meta_padded = pad_to_width(&meta_display, title_body_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("│", border_style),
        Span::raw(title_pad.clone()),
        Span::styled(meta_padded, meta_style),
        Span::raw(title_pad),
        Span::styled("│", border_style),
    ]));

    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("└", border_style),
        Span::styled("─".repeat(inner_w), border_style),
        Span::styled("┘", border_style),
    ]));

    lines
}

const SONGLINK_THUMB_ROWS: usize = 2;

/// Returns the (cols, rows) of the inline song.link thumbnail in terminal
/// cells given the current cell pixel aspect. Shared between rendering
/// (placeholder cells) and placement emission (kitty `a=p,c=…,r=…`) so
/// both stay in lockstep.
pub(super) fn songlink_thumb_cells(cell: media::CellSize) -> (usize, usize) {
    let cols = if cell.w == 0 {
        4
    } else {
        ((SONGLINK_THUMB_ROWS as u64 * cell.h as u64).div_ceil(cell.w as u64) as usize).clamp(3, 8)
    };
    (cols, SONGLINK_THUMB_ROWS)
}

/// Inline song.link embed. Compact horizontal layout: small square thumbnail
/// on the left, track title + artist stacked to its right. Two body rows
/// total — total card height is four lines (top border + 2 body + bottom
/// border).
fn render_songlink_card(
    ctx: &RenderContext,
    source_url: &str,
    max_cols: usize,
    _max_rows: usize,
    indent: &Span<'static>,
) -> Vec<Line<'static>> {
    use crate::tui::songlink::MetaState;
    use unicode_width::UnicodeWidthStr;

    let t = th();
    let border_style = Style::default().fg(t.card_border);
    let badge_style = Style::default()
        .fg(t.media_link)
        .add_modifier(Modifier::BOLD);
    let brand_style = Style::default()
        .fg(t.card_title)
        .add_modifier(Modifier::BOLD);
    let title_style = Style::default()
        .fg(t.card_title)
        .add_modifier(Modifier::BOLD);
    let meta_style = Style::default().fg(t.card_meta);

    let (title, artist_line, thumbnail_url) = match ctx.songlink_reg.get(source_url) {
        Some(MetaState::Ready(m)) => {
            let artist = if m.artist_name.is_empty() {
                "song.link".to_string()
            } else {
                format!("{} · song.link", m.artist_name)
            };
            (m.title.clone(), artist, m.thumbnail_url.clone())
        }
        Some(MetaState::Failed) => (
            domain_from_url(source_url).to_string(),
            "song.link".to_string(),
            String::new(),
        ),
        Some(MetaState::Loading) | None => (
            "resolving…".to_string(),
            "song.link".to_string(),
            String::new(),
        ),
    };

    let cell = ctx
        .cell_size_override
        .or_else(|| ctx.media_reg.cell_size())
        .unwrap_or(media::CellSize { w: 1, h: 2 });
    let (img_cols, img_rows) = songlink_thumb_cells(cell);

    let inner_w = max_cols.saturating_sub(2).max(img_cols + 14);
    let gap = "  ";
    let text_w = inner_w.saturating_sub(1 + img_cols + gap.len() + 1).max(1);

    let mut lines: Vec<Line<'static>> = Vec::new();

    let label = "  🎵 song.link ";
    let label_w = UnicodeWidthStr::width(label);
    let top_right_dashes = inner_w.saturating_sub(label_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("┌", border_style),
        Span::styled("  ", border_style),
        Span::styled("🎵", badge_style),
        Span::styled(" song.link ", brand_style),
        Span::styled("─".repeat(top_right_dashes), border_style),
        Span::styled("┐", border_style),
    ]));

    let image_spans_for_row = |row: usize| -> Vec<Span<'static>> {
        match ctx.media_reg.get(&thumbnail_url) {
            Some(MediaEntry::ReadyKitty { id, .. }) => {
                vec![placeholder_row_span(*id, img_rows, img_cols, row)]
            }
            Some(MediaEntry::ReadyPixels { pixels, w, h }) => {
                let empty_indent = Span::raw("");
                let mut rows =
                    media::render_sextants(pixels, *w, *h, img_cols, img_rows, &empty_indent);
                if let Some(line) = rows.get_mut(row) {
                    std::mem::take(&mut line.spans)
                } else {
                    vec![Span::raw(" ".repeat(img_cols))]
                }
            }
            _ => vec![Span::raw(" ".repeat(img_cols))],
        }
    };

    let texts = [(title, title_style), (artist_line, meta_style)];
    for (row, (text, style)) in texts.into_iter().enumerate() {
        let display = truncate_to_width(&text, text_w);
        let padded = pad_to_width(&display, text_w);
        let mut spans: Vec<Span<'static>> = vec![indent.clone(), Span::styled("│", border_style)];
        spans.extend(image_spans_for_row(row));
        spans.push(Span::raw(gap.to_string()));
        spans.push(Span::styled(padded, style));
        spans.push(Span::raw(" "));
        spans.push(Span::styled("│", border_style));
        lines.push(Line::from(spans));
    }

    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("└", border_style),
        Span::styled("─".repeat(inner_w), border_style),
        Span::styled("┘", border_style),
    ]));

    lines
}

fn domain_from_url(url: &str) -> &str {
    let rest = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("http://"))
        .unwrap_or(url);
    let end = rest.find('/').unwrap_or(rest.len());
    rest[..end].strip_prefix("www.").unwrap_or(&rest[..end])
}

#[allow(clippy::too_many_arguments)]
fn render_article_card(
    ctx: &RenderContext,
    title: &str,
    preview_text: &str,
    cover_url: &str,
    max_cols: usize,
    max_rows: usize,
    indent: &Span<'static>,
) -> Vec<Line<'static>> {
    use unicode_width::UnicodeWidthStr;

    let t = th();
    let border_style = Style::default().fg(t.card_border);
    let badge_style = Style::default()
        .fg(t.media_article)
        .add_modifier(Modifier::BOLD);
    let title_style = Style::default()
        .fg(t.card_title)
        .add_modifier(Modifier::BOLD);
    let preview_style = Style::default().fg(t.card_body);
    let meta_style = Style::default().fg(t.card_meta);

    let has_cover = !cover_url.is_empty();
    let image_cells = if has_cover {
        image_cells_for_card(ctx.media_reg, cover_url, max_cols, max_rows)
    } else {
        None
    };
    let inner_w: usize = match image_cells {
        Some((c, _)) => c as usize,
        None => max_cols.saturating_sub(2).max(20),
    };

    let mut lines: Vec<Line<'static>> = Vec::new();

    let label = "  ❏ Article ";
    let label_w = UnicodeWidthStr::width(label);
    let top_right_dashes = inner_w.saturating_sub(label_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("┌", border_style),
        Span::styled("  ", border_style),
        Span::styled("❏", badge_style),
        Span::styled(
            " Article ",
            Style::default()
                .fg(t.card_title)
                .add_modifier(Modifier::BOLD),
        ),
        Span::styled("─".repeat(top_right_dashes), border_style),
        Span::styled("┐", border_style),
    ]));

    if has_cover {
        match image_cells {
            Some((nc, nr)) => {
                if let Some(MediaEntry::ReadyKitty { id, .. }) = ctx.media_reg.get(cover_url) {
                    for row in 0..nr as usize {
                        let placeholder = placeholder_row_span(*id, nr as usize, nc as usize, row);
                        lines.push(Line::from(vec![
                            indent.clone(),
                            Span::styled("│", border_style),
                            placeholder,
                            Span::styled("│", border_style),
                        ]));
                    }
                } else if let Some(MediaEntry::ReadyPixels { pixels, w, h }) =
                    ctx.media_reg.get(cover_url)
                {
                    let empty_indent = Span::raw("");
                    let sextants = media::render_sextants(
                        pixels,
                        *w,
                        *h,
                        nc as usize,
                        nr as usize,
                        &empty_indent,
                    );
                    for row in sextants {
                        lines.push(wrap_row_in_border(indent, row, inner_w, &border_style));
                    }
                } else {
                    for _ in 0..nr as usize {
                        lines.push(blank_body_row(indent, inner_w, &border_style));
                    }
                }
            }
            None => {
                for _ in 0..4 {
                    lines.push(blank_body_row(indent, inner_w, &border_style));
                }
            }
        }

        lines.push(Line::from(vec![
            indent.clone(),
            Span::styled("├", border_style),
            Span::styled("─".repeat(inner_w), border_style),
            Span::styled("┤", border_style),
        ]));
    }

    let body_w = inner_w.saturating_sub(2).max(1);
    let pad = " ".to_string();

    if title.is_empty() && preview_text.is_empty() {
        let fallback = pad_to_width(&truncate_to_width("x.com/i/article/…", body_w), body_w);
        lines.push(Line::from(vec![
            indent.clone(),
            Span::styled("│", border_style),
            Span::raw(pad.clone()),
            Span::styled(fallback, meta_style),
            Span::raw(pad.clone()),
            Span::styled("│", border_style),
        ]));
    } else {
        if !title.is_empty() {
            for wline in wrap_text(title, body_w).into_iter().take(2) {
                let padded = pad_to_width(&wline, body_w);
                lines.push(Line::from(vec![
                    indent.clone(),
                    Span::styled("│", border_style),
                    Span::raw(pad.clone()),
                    Span::styled(padded, title_style),
                    Span::raw(pad.clone()),
                    Span::styled("│", border_style),
                ]));
            }
        }
        if !preview_text.is_empty() {
            for wline in wrap_text(preview_text, body_w).into_iter().take(2) {
                let padded = pad_to_width(&wline, body_w);
                lines.push(Line::from(vec![
                    indent.clone(),
                    Span::styled("│", border_style),
                    Span::raw(pad.clone()),
                    Span::styled(padded, preview_style),
                    Span::raw(pad.clone()),
                    Span::styled("│", border_style),
                ]));
            }
        }
        let domain = pad_to_width(&truncate_to_width("x.com", body_w), body_w);
        lines.push(Line::from(vec![
            indent.clone(),
            Span::styled("│", border_style),
            Span::raw(pad.clone()),
            Span::styled(domain, meta_style),
            Span::raw(pad.clone()),
            Span::styled("│", border_style),
        ]));
    }

    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("└", border_style),
        Span::styled("─".repeat(inner_w), border_style),
        Span::styled("┘", border_style),
    ]));

    lines
}

#[allow(clippy::too_many_arguments)]
fn render_link_card(
    ctx: &RenderContext,
    title: &str,
    description: &str,
    domain: &str,
    cover_url: &str,
    max_cols: usize,
    max_rows: usize,
    indent: &Span<'static>,
) -> Vec<Line<'static>> {
    use unicode_width::UnicodeWidthStr;

    let t = th();
    let border_style = Style::default().fg(t.card_border);
    let badge_style = Style::default()
        .fg(t.media_link)
        .add_modifier(Modifier::BOLD);
    let label_style = Style::default()
        .fg(t.card_title)
        .add_modifier(Modifier::BOLD);
    let title_style = Style::default()
        .fg(t.card_title)
        .add_modifier(Modifier::BOLD);
    let body_style = Style::default().fg(t.card_body);
    let meta_style = Style::default().fg(t.card_meta);

    let has_cover = !cover_url.is_empty();
    let image_cells = if has_cover {
        image_cells_for_card(ctx.media_reg, cover_url, max_cols, max_rows)
    } else {
        None
    };
    let inner_w: usize = match image_cells {
        Some((c, _)) => c as usize,
        None => max_cols.saturating_sub(2).max(20),
    };

    let mut lines: Vec<Line<'static>> = Vec::new();

    let label = "  🔗 Link ";
    let label_w = UnicodeWidthStr::width(label);
    let top_right_dashes = inner_w.saturating_sub(label_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("┌", border_style),
        Span::styled("  ", border_style),
        Span::styled("🔗", badge_style),
        Span::styled(" Link ", label_style),
        Span::styled("─".repeat(top_right_dashes), border_style),
        Span::styled("┐", border_style),
    ]));

    if has_cover {
        match image_cells {
            Some((nc, nr)) => {
                if let Some(MediaEntry::ReadyKitty { id, .. }) = ctx.media_reg.get(cover_url) {
                    for row in 0..nr as usize {
                        let placeholder = placeholder_row_span(*id, nr as usize, nc as usize, row);
                        lines.push(Line::from(vec![
                            indent.clone(),
                            Span::styled("│", border_style),
                            placeholder,
                            Span::styled("│", border_style),
                        ]));
                    }
                } else if let Some(MediaEntry::ReadyPixels { pixels, w, h }) =
                    ctx.media_reg.get(cover_url)
                {
                    let empty_indent = Span::raw("");
                    let sextants = media::render_sextants(
                        pixels,
                        *w,
                        *h,
                        nc as usize,
                        nr as usize,
                        &empty_indent,
                    );
                    for row in sextants {
                        lines.push(wrap_row_in_border(indent, row, inner_w, &border_style));
                    }
                } else {
                    for _ in 0..nr as usize {
                        lines.push(blank_body_row(indent, inner_w, &border_style));
                    }
                }
            }
            None => {
                for _ in 0..4 {
                    lines.push(blank_body_row(indent, inner_w, &border_style));
                }
            }
        }

        lines.push(Line::from(vec![
            indent.clone(),
            Span::styled("├", border_style),
            Span::styled("─".repeat(inner_w), border_style),
            Span::styled("┤", border_style),
        ]));
    }

    let body_w = inner_w.saturating_sub(2).max(1);
    let pad = " ".to_string();

    if !title.is_empty() {
        for wline in wrap_text(title, body_w).into_iter().take(2) {
            let padded = pad_to_width(&wline, body_w);
            lines.push(Line::from(vec![
                indent.clone(),
                Span::styled("│", border_style),
                Span::raw(pad.clone()),
                Span::styled(padded, title_style),
                Span::raw(pad.clone()),
                Span::styled("│", border_style),
            ]));
        }
    }
    if !description.is_empty() {
        for wline in wrap_text(description, body_w).into_iter().take(2) {
            let padded = pad_to_width(&wline, body_w);
            lines.push(Line::from(vec![
                indent.clone(),
                Span::styled("│", border_style),
                Span::raw(pad.clone()),
                Span::styled(padded, body_style),
                Span::raw(pad.clone()),
                Span::styled("│", border_style),
            ]));
        }
    }
    let footer = if domain.is_empty() { "link" } else { domain };
    let footer_padded = pad_to_width(&truncate_to_width(footer, body_w), body_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("│", border_style),
        Span::raw(pad.clone()),
        Span::styled(footer_padded, meta_style),
        Span::raw(pad.clone()),
        Span::styled("│", border_style),
    ]));

    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("└", border_style),
        Span::styled("─".repeat(inner_w), border_style),
        Span::styled("┘", border_style),
    ]));

    lines
}

fn render_poll_card(
    options: &[crate::model::PollOption],
    ends_at: Option<chrono::DateTime<chrono::Utc>>,
    counts_final: bool,
    max_cols: usize,
    indent: &Span<'static>,
) -> Vec<Line<'static>> {
    use unicode_width::UnicodeWidthStr;

    let t = th();
    let border_style = Style::default().fg(t.card_border);
    let badge_style = Style::default()
        .fg(t.media_poll)
        .add_modifier(Modifier::BOLD);
    let label_style = Style::default()
        .fg(t.card_title)
        .add_modifier(Modifier::BOLD);
    let label_text_style = Style::default().fg(t.card_title);
    let bar_lead_style = Style::default()
        .fg(t.media_poll)
        .add_modifier(Modifier::BOLD);
    let bar_style = Style::default().fg(t.card_border);
    let meta_style = Style::default().fg(t.card_meta);
    let pct_style = Style::default()
        .fg(t.card_title)
        .add_modifier(Modifier::BOLD);

    let inner_w = max_cols.saturating_sub(2).max(20);
    let total_votes: u64 = options.iter().map(|o| o.count).sum();
    let leader_idx = options
        .iter()
        .enumerate()
        .max_by_key(|(_, o)| o.count)
        .map(|(i, _)| i);

    let mut lines: Vec<Line<'static>> = Vec::new();

    let header_label = "  ▥ Poll ";
    let header_w = UnicodeWidthStr::width(header_label);
    let top_dashes = inner_w.saturating_sub(header_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("┌", border_style),
        Span::styled("  ", border_style),
        Span::styled("▥", badge_style),
        Span::styled(" Poll ", label_style),
        Span::styled("─".repeat(top_dashes), border_style),
        Span::styled("┐", border_style),
    ]));

    let body_w = inner_w.saturating_sub(2).max(1);
    let pad = " ".to_string();

    for (i, opt) in options.iter().enumerate() {
        let pct = if total_votes > 0 {
            (opt.count as f64 * 100.0 / total_votes as f64).round() as u64
        } else {
            0
        };
        let is_leader = leader_idx == Some(i) && total_votes > 0;

        let pct_text = format!("{pct:>3}%");
        let label_cap = body_w.saturating_sub(pct_text.len() + 1).max(1);
        let label_display = truncate_to_width(&opt.label, label_cap);
        let label_width = UnicodeWidthStr::width(label_display.as_str());
        let spacer = body_w.saturating_sub(label_width + pct_text.len());
        let mut row_spans = vec![
            indent.clone(),
            Span::styled("│", border_style),
            Span::raw(pad.clone()),
            Span::styled(
                label_display,
                if is_leader {
                    label_text_style.add_modifier(Modifier::BOLD)
                } else {
                    label_text_style
                },
            ),
            Span::raw(" ".repeat(spacer)),
            Span::styled(pct_text, pct_style),
            Span::raw(pad.clone()),
            Span::styled("│", border_style),
        ];
        lines.push(Line::from(row_spans.split_off(0)));

        let bar_w = body_w;
        let filled = ((bar_w as u64 * opt.count) / total_votes.max(1)) as usize;
        let filled = filled.min(bar_w);
        let empty = bar_w - filled;
        let filled_str = "█".repeat(filled);
        let empty_str = "░".repeat(empty);
        lines.push(Line::from(vec![
            indent.clone(),
            Span::styled("│", border_style),
            Span::raw(pad.clone()),
            Span::styled(
                filled_str,
                if is_leader { bar_lead_style } else { bar_style },
            ),
            Span::styled(empty_str, bar_style),
            Span::raw(pad.clone()),
            Span::styled("│", border_style),
        ]));
    }

    let footer = poll_footer(total_votes, ends_at, counts_final);
    let footer_padded = pad_to_width(&truncate_to_width(&footer, body_w), body_w);
    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("│", border_style),
        Span::raw(pad.clone()),
        Span::styled(footer_padded, meta_style),
        Span::raw(pad.clone()),
        Span::styled("│", border_style),
    ]));

    lines.push(Line::from(vec![
        indent.clone(),
        Span::styled("└", border_style),
        Span::styled("─".repeat(inner_w), border_style),
        Span::styled("┘", border_style),
    ]));

    lines
}

fn poll_footer(
    total: u64,
    ends_at: Option<chrono::DateTime<chrono::Utc>>,
    counts_final: bool,
) -> String {
    let votes = format!(
        "{} vote{}",
        crate::util::short_count(total),
        if total == 1 { "" } else { "s" }
    );
    if counts_final {
        return format!("{votes} · final");
    }
    if let Some(end) = ends_at {
        let now = chrono::Utc::now();
        if end <= now {
            return format!("{votes} · ended");
        }
        let remaining = end - now;
        let mins = remaining.num_minutes().max(0);
        let human = if mins >= 24 * 60 {
            format!("{}d left", mins / (24 * 60))
        } else if mins >= 60 {
            format!("{}h left", mins / 60)
        } else {
            format!("{mins}m left")
        };
        return format!("{votes} · {human}");
    }
    votes
}

fn image_cells_for_card(
    registry: &MediaRegistry,
    url: &str,
    max_cols: usize,
    max_rows: usize,
) -> Option<(u32, u32)> {
    let entry = registry.get(url)?;
    let inner_cols = (max_cols.saturating_sub(2)).max(10) as u32;
    match entry {
        MediaEntry::ReadyKitty { w, h, .. } => {
            let cell = registry.cell_size()?;
            let (nc, nr) = media::kitty_image_cells(cell, *w, *h, inner_cols);
            let (c, r) = media::fit_cells_to_pane(nc, nr, inner_cols, max_rows as u32);
            if c == 0 || r == 0 { None } else { Some((c, r)) }
        }
        MediaEntry::ReadyPixels { w, h, .. } => {
            let (nc, nr) =
                media::kitty_image_cells(media::CellSize { w: 10, h: 20 }, *w, *h, inner_cols);
            let (c, r) = media::fit_cells_to_pane(nc, nr, inner_cols, max_rows as u32);
            if c == 0 || r == 0 { None } else { Some((c, r)) }
        }
        _ => None,
    }
}

fn blank_body_row(indent: &Span<'static>, inner_w: usize, border_style: &Style) -> Line<'static> {
    Line::from(vec![
        indent.clone(),
        Span::styled("│", *border_style),
        Span::raw(" ".repeat(inner_w)),
        Span::styled("│", *border_style),
    ])
}

fn wrap_row_in_border(
    indent: &Span<'static>,
    mut row: Line<'static>,
    inner_w: usize,
    border_style: &Style,
) -> Line<'static> {
    use unicode_width::UnicodeWidthStr;
    let row_w: usize = row
        .spans
        .iter()
        .map(|s| UnicodeWidthStr::width(s.content.as_ref()))
        .sum();
    let pad = inner_w.saturating_sub(row_w);
    let mut spans = vec![indent.clone(), Span::styled("│", *border_style)];
    spans.append(&mut row.spans);
    if pad > 0 {
        spans.push(Span::raw(" ".repeat(pad)));
    }
    spans.push(Span::styled("│", *border_style));
    Line::from(spans)
}

fn placeholder_row_span(
    id: u32,
    total_rows: usize,
    total_cols: usize,
    row: usize,
) -> Span<'static> {
    media::placeholder_row_for(id, total_rows, total_cols, row)
}

fn truncate_to_width(s: &str, w: usize) -> String {
    use unicode_width::UnicodeWidthChar;
    let mut out = String::new();
    let mut width = 0;
    for c in s.chars() {
        let cw = UnicodeWidthChar::width(c).unwrap_or(0);
        if width + cw > w {
            if w >= 1 && width < w {
                out.push('…');
            }
            return out;
        }
        out.push(c);
        width += cw;
    }
    out
}

fn pad_to_width(s: &str, w: usize) -> String {
    use unicode_width::UnicodeWidthStr;
    let cur = UnicodeWidthStr::width(s);
    if cur >= w {
        return s.to_string();
    }
    let mut out = s.to_string();
    out.push_str(&" ".repeat(w - cur));
    out
}

fn render_image_lines(
    registry: &MediaRegistry,
    url: &str,
    max_cols: usize,
    max_rows: usize,
    indent: &Span<'static>,
) -> Option<Vec<Line<'static>>> {
    match registry.get(url)? {
        MediaEntry::ReadyKitty { id, w, h } => {
            let cell = registry.cell_size()?;
            let (nc, nr) = media::kitty_image_cells(cell, *w, *h, max_cols as u32);
            let (c, r) = media::fit_cells_to_pane(nc, nr, max_cols as u32, max_rows as u32);
            if c == 0 || r == 0 {
                return None;
            }
            Some(media::placeholder_lines(*id, r, c, indent))
        }
        MediaEntry::ReadyPixels { pixels, w, h } => Some(media::render_sextants(
            pixels, *w, *h, max_cols, max_rows, indent,
        )),
        _ => None,
    }
}

/// Drives the For You background wallpaper. Called AFTER `terminal.draw()`
/// so its cursor home-jump (needed for kitty direct-placement) never races
/// ratatui's diff writes for the current frame — ratatui always emits CUP
/// for the first cell of the next frame, so the cursor side-effect of our
/// DECRC is self-correcting.
///
/// Returns `true` when a placement was created or removed, so the caller can
/// force-invalidate ratatui's previous buffer if it needs a clean full
/// redraw on the next frame.
pub fn update_background(app: &mut App, terminal_width: u16, terminal_height: u16) -> bool {
    if app.mordor_active() {
        if !app.background.enabled() {
            if !app.media.is_kitty() {
                return false;
            }
            app.background.enable_and_prime();
        }
        app.background.show(terminal_width, terminal_height)
    } else if app.background.enabled() {
        app.background.hide()
    } else {
        false
    }
}

pub fn emit_media_placements(app: &mut App, terminal_width: u16) {
    if !app.media.is_kitty() {
        return;
    }
    let Some(cell) = app.media.cell_size() else {
        return;
    };

    let terminal_h = ratatui::crossterm::terminal::size()
        .map(|(_, h)| h)
        .unwrap_or(40);
    let pane_h = terminal_h.saturating_sub(2) as usize;
    let max_rows = (pane_h.saturating_sub(4) / 2).clamp(6, 24);

    let (source_wrap, detail_wrap) = if app.is_split() {
        let left = (terminal_width as u32 * app.split_pct as u32 / 100) as u16;
        let right = terminal_width.saturating_sub(left);
        ((left as usize), Some(right as usize))
    } else {
        (terminal_width as usize, None)
    };

    let mut to_place: Vec<(u32, u32, u32)> = Vec::new();

    if let Some(profile) = app.source.profile_user.as_ref()
        && let Some(url) = profile.avatar_url.as_deref()
        && let Some(MediaEntry::ReadyKitty { id, .. }) = app.media.get(url)
    {
        to_place.push((*id, AVATAR_COLS, AVATAR_ROWS));
    }

    let feed_avatars_on = app.feed_avatars && app.media.is_kitty();
    let avatar_cols = feed_avatar_cols(cell);

    for tweet in visible_window(&app.source.tweets, app.source.selected(), pane_h) {
        if feed_avatars_on && let Some(id) = ready_avatar_id(&app.media, &tweet.author) {
            to_place.push((id, avatar_cols, FEED_AVATAR_ROWS));
        }
        collect_placements_for_tweet(
            &app.media,
            &app.songlink_reg,
            cell,
            tweet,
            source_wrap,
            max_rows,
            &mut to_place,
        );
        if let Some(thread) = app.inline_threads.get(&tweet.rest_id) {
            for (depth, reply) in &thread.replies {
                if feed_avatars_on && let Some(id) = ready_avatar_id(&app.media, &reply.author) {
                    to_place.push((id, avatar_cols, FEED_AVATAR_ROWS));
                }
                let child_wrap = source_wrap.saturating_sub(4 + depth * 2);
                collect_placements_for_tweet(
                    &app.media,
                    &app.songlink_reg,
                    cell,
                    reply,
                    child_wrap,
                    max_rows,
                    &mut to_place,
                );
            }
        }
    }

    if let Some(FocusEntry::Tweet(detail)) = app.focus_stack.last() {
        let wrap = detail_wrap.unwrap_or(source_wrap);
        if feed_avatars_on && let Some(id) = ready_avatar_id(&app.media, &detail.tweet.author) {
            to_place.push((id, avatar_cols, FEED_AVATAR_ROWS));
        }
        collect_placements_for_tweet(
            &app.media,
            &app.songlink_reg,
            cell,
            &detail.tweet,
            wrap,
            max_rows,
            &mut to_place,
        );
        let selected_reply = detail.selected().saturating_sub(1);
        for reply in visible_window(&detail.replies, selected_reply, pane_h) {
            if feed_avatars_on && let Some(id) = ready_avatar_id(&app.media, &reply.author) {
                to_place.push((id, avatar_cols, FEED_AVATAR_ROWS));
            }
            collect_placements_for_tweet(
                &app.media,
                &app.songlink_reg,
                cell,
                reply,
                wrap,
                max_rows,
                &mut to_place,
            );
            if let Some(thread) = app.inline_threads.get(&reply.rest_id) {
                for (depth, child) in &thread.replies {
                    if feed_avatars_on && let Some(id) = ready_avatar_id(&app.media, &child.author)
                    {
                        to_place.push((id, avatar_cols, FEED_AVATAR_ROWS));
                    }
                    let child_wrap = wrap.saturating_sub(4 + depth * 2);
                    collect_placements_for_tweet(
                        &app.media,
                        &app.songlink_reg,
                        cell,
                        child,
                        child_wrap,
                        max_rows,
                        &mut to_place,
                    );
                }
            }
        }
    }

    if feed_avatars_on {
        match app.focus_stack.last() {
            Some(FocusEntry::Notifications(view)) => {
                for n in &view.notifications {
                    if let Some(actor) = n.actors.first()
                        && let Some(id) = ready_avatar_id(&app.media, actor)
                    {
                        to_place.push((id, avatar_cols, FEED_AVATAR_ROWS));
                    }
                }
            }
            Some(FocusEntry::Likers(view)) => {
                for user in &view.users {
                    if let Some(id) = ready_avatar_id(&app.media, user) {
                        to_place.push((id, avatar_cols, FEED_AVATAR_ROWS));
                    }
                }
            }
            _ => {}
        }
    }

    for (id, cols, rows) in to_place {
        app.media.place(id, cols, rows);
    }
}

/// The items that can be on screen in a pane `rows` tall with `selected`
/// in view: every item takes at least a row, so none further than that from
/// the selection can show. Placing media for these alone keeps the per-frame
/// work independent of how long the feed has grown.
fn visible_window<T>(items: &[T], selected: usize, rows: usize) -> &[T] {
    let start = selected.saturating_sub(rows).min(items.len());
    let end = selected.saturating_add(rows + 1).min(items.len());
    &items[start..end]
}

fn ready_avatar_id(registry: &MediaRegistry, author: &crate::model::User) -> Option<u32> {
    let url = author.avatar_url.as_deref()?;
    if url.is_empty() {
        return None;
    }
    match registry.get(url) {
        Some(MediaEntry::ReadyKitty { id, .. }) => Some(*id),
        _ => None,
    }
}

/// Collects the kitty image placements (`(image_id, cols, rows)`) for one
/// tweet's media.
///
/// Each card kind must size its placement through the *same* path its
/// renderer uses: the kitty placement_id is derived from `(cols, rows)` and
/// encoded into the placeholder cells, so a placement emitted at different
/// dimensions than the cells were drawn at leaves the terminal with no
/// placement for those cells — the image silently fails to appear.
/// YouTube/Broadcast render at `image_max_cols`/`media_max_rows`;
/// Article/LinkCard render at the narrower `card_image_*` caps. Both go
/// through [`image_cells_for_card`] here so they can never drift from the
/// renderer.
fn collect_placements_for_tweet(
    registry: &MediaRegistry,
    songlink_reg: &crate::tui::songlink::SongLinkRegistry,
    cell: media::CellSize,
    tweet: &Tweet,
    wrap_width: usize,
    max_rows: usize,
    out: &mut Vec<(u32, u32, u32)>,
) {
    let max_cols = image_max_cols(wrap_width);
    for media_item in tweet.media.iter().take(4) {
        match &media_item.kind {
            crate::model::MediaKind::Photo
            | crate::model::MediaKind::Video
            | crate::model::MediaKind::AnimatedGif => {
                if let Some(MediaEntry::ReadyKitty { id, w, h }) = registry.get(&media_item.url) {
                    let (nc, nr) = media::kitty_image_cells(cell, *w, *h, max_cols as u32);
                    let (c, r) = media::fit_cells_to_pane(nc, nr, max_cols as u32, max_rows as u32);
                    if c > 0 && r > 0 {
                        out.push((*id, c, r));
                    }
                }
            }
            crate::model::MediaKind::YouTube { .. } | crate::model::MediaKind::Broadcast { .. } => {
                if let Some(MediaEntry::ReadyKitty { id, .. }) = registry.get(&media_item.url) {
                    if let Some((c, r)) =
                        image_cells_for_card(registry, &media_item.url, max_cols, max_rows)
                    {
                        out.push((*id, c, r));
                    }
                }
            }
            crate::model::MediaKind::Article { .. } | crate::model::MediaKind::LinkCard { .. } => {
                if let Some(MediaEntry::ReadyKitty { id, .. }) = registry.get(&media_item.url) {
                    if let Some((c, r)) = image_cells_for_card(
                        registry,
                        &media_item.url,
                        card_image_max_cols(wrap_width),
                        card_image_max_rows(max_rows),
                    ) {
                        out.push((*id, c, r));
                    }
                }
            }
            _ => {}
        }
    }
    let (thumb_cols, thumb_rows) = songlink_thumb_cells(cell);
    for u in &tweet.urls {
        if !crate::tui::songlink::is_music_url(&u.expanded_url) {
            continue;
        }
        let Some(crate::tui::songlink::MetaState::Ready(meta)) = songlink_reg.get(&u.expanded_url)
        else {
            continue;
        };
        if meta.thumbnail_url.is_empty() {
            continue;
        }
        if let Some(MediaEntry::ReadyKitty { id, .. }) = registry.get(&meta.thumbnail_url) {
            out.push((*id, thumb_cols as u32, thumb_rows as u32));
        }
    }
    if let Some(qt) = &tweet.quoted_tweet {
        let qt_wrap = wrap_width.saturating_sub(4);
        collect_placements_for_tweet(registry, songlink_reg, cell, qt, qt_wrap, max_rows, out);
    }
}

fn append_inline_thread(
    lines: &mut Vec<Line<'static>>,
    thread: &InlineThread,
    ctx: &RenderContext,
    wrap_width: usize,
) {
    let t = th();
    lines.push(Line::from(Span::styled(
        "  ── replies ──",
        Style::default().fg(t.text_muted),
    )));
    if thread.loading {
        lines.push(Line::from(Span::styled(
            "    loading thread…",
            Style::default().fg(t.warning),
        )));
        return;
    }
    if let Some(err) = &thread.error {
        lines.push(Line::from(Span::styled(
            format!("    error: {err}"),
            Style::default().fg(t.error),
        )));
        return;
    }
    if thread.replies.is_empty() {
        lines.push(Line::from(Span::styled(
            "    no replies",
            Style::default().fg(t.text_muted),
        )));
        return;
    }
    for (depth, reply) in &thread.replies {
        let indent_cols = 4 + depth * 2;
        let child_wrap = wrap_width.saturating_sub(indent_cols);
        let reply_lines = tweet_lines(reply, ctx, false, true, child_wrap, true);
        let gutter_str: String = format!("  {:>width$}│ ", "", width = depth * 2);
        for mut line in reply_lines {
            let gutter = Span::styled(gutter_str.clone(), Style::default().fg(t.text_muted));
            let mut new_spans = vec![gutter];
            new_spans.append(&mut line.spans);
            lines.push(Line::from(new_spans));
        }
    }
}

fn wrap_text(text: &str, width: usize) -> Vec<String> {
    use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};
    if text.is_empty() {
        return vec![String::new()];
    }
    let mut lines: Vec<String> = Vec::new();
    let mut current = String::new();
    let mut current_w = 0usize;
    let push_word = |w: &str, lines: &mut Vec<String>| {
        let mut buf = String::new();
        let mut buf_w = 0usize;
        for ch in w.chars() {
            let cw = UnicodeWidthChar::width(ch).unwrap_or(0);
            if buf_w + cw > width && !buf.is_empty() {
                lines.push(std::mem::take(&mut buf));
                buf_w = 0;
            }
            buf.push(ch);
            buf_w += cw;
        }
        if !buf.is_empty() {
            lines.push(buf);
        }
    };
    for word in text.split(' ') {
        let w = UnicodeWidthStr::width(word);
        if current.is_empty() {
            if w > width {
                push_word(word, &mut lines);
                if let Some(last) = lines.pop() {
                    current_w = UnicodeWidthStr::width(last.as_str());
                    current = last;
                }
            } else {
                current.push_str(word);
                current_w = w;
            }
        } else if current_w + 1 + w <= width {
            current.push(' ');
            current.push_str(word);
            current_w += 1 + w;
        } else {
            lines.push(std::mem::take(&mut current));
            current_w = 0;
            if w > width {
                push_word(word, &mut lines);
                if let Some(last) = lines.pop() {
                    current_w = UnicodeWidthStr::width(last.as_str());
                    current = last;
                }
            } else {
                current.push_str(word);
                current_w = w;
            }
        }
    }
    if !current.is_empty() {
        lines.push(current);
    }
    if lines.is_empty() {
        lines.push(String::new());
    }
    lines
}

/// Removes every occurrence of `needle` from `text`, collapsing whitespace
/// around each removal so consecutive spaces and orphaned separators don't
/// leak into the rendered body. Mirrors the parser's `strip_url`.
fn strip_substring(text: &str, needle: &str) -> String {
    if needle.is_empty() {
        return text.to_string();
    }
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(idx) = rest.find(needle) {
        let before = &rest[..idx];
        let after = &rest[idx + needle.len()..];
        out.push_str(before.trim_end_matches(|c: char| c.is_whitespace()));
        let trimmed_after = after.trim_start_matches(|c: char| c.is_whitespace());
        let had_leading_ws = before.ends_with(|c: char| c.is_whitespace());
        if !out.is_empty() && !trimmed_after.is_empty() && had_leading_ws {
            out.push(' ');
        }
        rest = trimmed_after;
    }
    out.push_str(rest);
    out.trim().to_string()
}

fn strip_leading_mentions(text: &str) -> &str {
    let mut s = text.trim_start();
    while s.starts_with('@') {
        let rest = &s[1..];
        let end = rest
            .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
            .unwrap_or(rest.len());
        if end == 0 {
            return s;
        }
        s = rest[end..].trim_start();
    }
    s
}

fn reply_count_span(t: &Tweet) -> Option<Span<'static>> {
    if t.reply_count == 0 {
        return None;
    }
    Some(Span::styled(
        format!("{GLYPH_REPLIES} {}", short_count(t.reply_count)),
        Style::default().fg(th().text_muted),
    ))
}

fn engaged_style(color: Color) -> Style {
    Style::default().fg(color).add_modifier(Modifier::BOLD)
}

fn extra_stats_spans(t: &Tweet) -> Vec<Span<'static>> {
    let theme_guard = th();
    let dim = Style::default().fg(theme_guard.text_muted);
    let mut parts: Vec<Span<'static>> = Vec::new();
    let push = |span: Span<'static>, parts: &mut Vec<Span<'static>>| {
        if !parts.is_empty() {
            parts.push(Span::raw("  "));
        }
        parts.push(span);
    };
    if t.retweet_count > 0 {
        push(
            Span::styled(
                format!("{GLYPH_RETWEETS} {}", short_count(t.retweet_count)),
                dim,
            ),
            &mut parts,
        );
    }
    if t.like_count > 0 || t.favorited {
        let style = if t.favorited {
            engaged_style(theme_guard.liked)
        } else {
            dim
        };
        push(
            Span::styled(
                format!("{GLYPH_LIKES} {}", short_count(t.like_count)),
                style,
            ),
            &mut parts,
        );
    }
    if let Some(v) = t.view_count
        && v > 0
    {
        push(
            Span::styled(format!("{GLYPH_VIEWS} {}", short_count(v)), dim),
            &mut parts,
        );
    }
    parts
}

fn engagement_only_spans(t: &Tweet) -> Vec<Span<'static>> {
    if !t.favorited {
        return Vec::new();
    }
    vec![Span::styled(
        GLYPH_LIKES.to_string(),
        engaged_style(th().liked),
    )]
}

fn analytics_lines(t: &Tweet) -> Vec<Line<'static>> {
    let theme_guard = th();
    let label_style = Style::default()
        .fg(theme_guard.text_muted)
        .add_modifier(Modifier::BOLD);
    let value_style = Style::default()
        .fg(theme_guard.text)
        .add_modifier(Modifier::BOLD);
    let dim = Style::default().fg(theme_guard.text_muted);

    let total_engagements = t
        .like_count
        .saturating_add(t.retweet_count)
        .saturating_add(t.reply_count)
        .saturating_add(t.quote_count)
        .saturating_add(t.bookmark_count);

    let mut rows: Vec<Line<'static>> = Vec::new();

    rows.push(Line::from(vec![
        Span::raw("  "),
        Span::styled("◆ post analytics", label_style),
    ]));

    let mut stats_row: Vec<Span<'static>> = vec![Span::raw("    ")];
    let push_stat = |glyph: &str, count: u64, color: Color, parts: &mut Vec<Span<'static>>| {
        if parts.len() > 1 {
            parts.push(Span::styled("   ", dim));
        }
        parts.push(Span::styled(
            format!("{glyph} "),
            Style::default().fg(color),
        ));
        parts.push(Span::styled(short_count(count), value_style));
    };

    if let Some(v) = t.view_count {
        push_stat(GLYPH_VIEWS, v, theme_guard.text_muted, &mut stats_row);
    }
    push_stat(GLYPH_LIKES, t.like_count, theme_guard.like, &mut stats_row);
    push_stat(
        GLYPH_RETWEETS,
        t.retweet_count,
        theme_guard.retweet,
        &mut stats_row,
    );
    push_stat(
        GLYPH_REPLIES,
        t.reply_count,
        theme_guard.reply_notif,
        &mut stats_row,
    );
    push_stat(
        GLYPH_QUOTES,
        t.quote_count,
        theme_guard.quote,
        &mut stats_row,
    );
    push_stat(
        GLYPH_BOOKMARKS,
        t.bookmark_count,
        theme_guard.text_muted,
        &mut stats_row,
    );
    rows.push(Line::from(stats_row));

    if let Some(v) = t.view_count
        && v > 0
    {
        let rate = (total_engagements as f64 / v as f64) * 100.0;
        let formatted = if rate >= 10.0 {
            format!("{rate:.1}%")
        } else {
            format!("{rate:.2}%")
        };
        rows.push(Line::from(vec![
            Span::raw("    "),
            Span::styled("engagement rate  ", dim),
            Span::styled(formatted, value_style),
            Span::styled(
                format!(
                    "  ({} / {} views)",
                    short_count(total_engagements),
                    short_count(v)
                ),
                dim,
            ),
        ]));
    } else if total_engagements > 0 {
        rows.push(Line::from(vec![
            Span::raw("    "),
            Span::styled("total engagements  ", dim),
            Span::styled(short_count(total_engagements), value_style),
        ]));
    }

    rows.push(Line::from(""));
    rows
}

fn highlight_text(text: &str) -> Vec<Span<'static>> {
    let mut spans: Vec<Span<'static>> = Vec::new();
    let mut word_start = 0usize;
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b' ' || bytes[i] == b'\t' {
            if word_start < i {
                push_word(&text[word_start..i], &mut spans);
            }
            spans.push(Span::raw(text[i..=i].to_string()));
            word_start = i + 1;
        }
        i += 1;
    }
    if word_start < bytes.len() {
        push_word(&text[word_start..], &mut spans);
    }
    if spans.is_empty() {
        spans.push(Span::raw(String::new()));
    }
    spans
}

fn push_word(word: &str, spans: &mut Vec<Span<'static>>) {
    if word.starts_with('@') && word.len() > 1 {
        let handle = word[1..].trim_end_matches(|c: char| !(c.is_ascii_alphanumeric() || c == '_'));
        let color = if handle.is_empty() {
            th().accent
        } else {
            theme::handle_color(handle)
        };
        spans.push(Span::styled(word.to_string(), Style::default().fg(color)));
    } else if word.starts_with('#') && word.len() > 1 {
        spans.push(Span::styled(
            word.to_string(),
            Style::default().fg(th().hashtag),
        ));
    } else if word.starts_with("http://") || word.starts_with("https://") {
        spans.push(Span::styled(
            word.to_string(),
            Style::default().fg(th().url),
        ));
    } else {
        spans.push(Span::raw(word.to_string()));
    }
}

fn format_timestamp(dt: DateTime<Utc>, style: TimestampStyle) -> String {
    match style {
        TimestampStyle::Absolute => dt.format("%Y-%m-%d %H:%M UTC").to_string(),
        TimestampStyle::Relative => relative_time(dt),
    }
}

fn relative_time(dt: DateTime<Utc>) -> String {
    let delta = Utc::now().signed_duration_since(dt);
    let secs = delta.num_seconds();
    if secs < 0 {
        return "now".into();
    }
    if secs < 60 {
        return format!("{secs}s");
    }
    let mins = secs / 60;
    if mins < 60 {
        return format!("{mins}m");
    }
    let hours = mins / 60;
    if hours < 24 {
        return format!("{hours}h");
    }
    let days = hours / 24;
    if days < 30 {
        return format!("{days}d");
    }
    let months = days / 30;
    if months < 12 {
        return format!("{months}mo");
    }
    // Derive years from months so 360–364-day posts (months == 12, but
    // days / 365 == 0) read "1y" instead of "0y".
    let years = months / 12;
    format!("{years}y")
}

/// "updated Nm ago" for a store-backed Home feed, from `feed.db`'s last ingest
/// stamp — so the TUI shows how fresh the materialized buffer is. `None` for
/// non-Home sources, a cold buffer, or when no store is attached.
fn store_freshness_suffix(app: &App) -> Option<String> {
    let following = match app.source.kind {
        Some(SourceKind::Home { following }) => following,
        _ => return None,
    };
    let store = app.feed_store.as_ref()?;
    let variant = crate::store::feed::FeedVariant::from_following(following);
    let meta = store.meta(variant)?;
    if meta.last_poll_at <= 0 {
        return None;
    }
    let dt = DateTime::from_timestamp(meta.last_poll_at, 0)?;
    Some(format!("updated {} ago", relative_time(dt)))
}

fn draw_footer(frame: &mut Frame, area: Rect, app: &App) {
    let clock_cfg = &app.app_config.clock;
    let clock_w = if matches!(clock_cfg.position, crate::config::ClockPosition::Footer) {
        crate::tui::clock::inline_width(clock_cfg).saturating_add(2)
    } else {
        0
    };
    let (left, right) = split_right(area, clock_w);

    let t = th();
    if app.mode == InputMode::Command {
        let spans = vec![
            Span::styled(
                "CMD ",
                Style::default()
                    .fg(t.mode_cmd_fg)
                    .bg(t.mode_cmd_bg)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw("  :"),
            Span::styled(app.command_buffer.clone(), Style::default().fg(t.text)),
            Span::styled("▎", Style::default().fg(t.mode_cmd_cursor)),
        ];
        frame.render_widget(Paragraph::new(Line::from(spans)), left);
        if clock_w > 0 {
            crate::tui::clock::render_inline(frame, right, clock_cfg);
        }
        return;
    }

    let mut spans = vec![
        Span::styled(
            "NORMAL ",
            Style::default()
                .fg(t.mode_normal_fg)
                .bg(t.mode_normal_bg)
                .add_modifier(Modifier::BOLD),
        ),
        Span::raw("  "),
    ];
    if let Some(err) = &app.error {
        spans.push(Span::styled(
            format!(" error: {err} "),
            Style::default()
                .fg(t.brand_fg)
                .bg(t.error)
                .add_modifier(Modifier::BOLD),
        ));
    } else {
        let count = app.source.len();
        let sel = if count > 0 {
            app.source.selected() + 1
        } else {
            0
        };
        spans.push(Span::styled(
            format!("{sel}/{count}"),
            Style::default().fg(t.text_muted),
        ));
        spans.push(Span::raw("   "));
        spans.push(Span::styled(
            app.status.clone(),
            Style::default().fg(t.text_muted),
        ));
        if let Some(freshness) = store_freshness_suffix(app) {
            spans.push(Span::styled(
                format!("   · {freshness}"),
                Style::default().fg(t.text_muted),
            ));
        }
    }
    frame.render_widget(Paragraph::new(Line::from(spans)), left);
    if clock_w > 0 {
        crate::tui::clock::render_inline(frame, right, clock_cfg);
    }
}

fn draw_help_overlay(frame: &mut Frame, area: Rect, scroll: u16) {
    let w = area.width.min(72);
    let h = area.height.saturating_sub(2);
    let x = (area.width.saturating_sub(w)) / 2;
    let y = (area.height.saturating_sub(h)) / 2;
    let popup = Rect {
        x,
        y,
        width: w,
        height: h,
    };

    frame.render_widget(Clear, popup);

    let t = th();
    let dim = Style::default().fg(t.text_muted);
    let heading = Style::default().fg(t.heading).add_modifier(Modifier::BOLD);
    let icon_style = Style::default().fg(t.warning);

    let lines = vec![
        Line::from(Span::styled("unrager", heading)),
        Line::from(""),
        Line::from(Span::styled("NAVIGATION", heading)),
        Line::from("  j / k / ↓ ↑    move selection"),
        Line::from("  g / G          top / bottom of the list"),
        Line::from("  Tab            swap active pane (when split)"),
        Line::from("  , / .          narrow / widen the source pane split"),
        Line::from("  Enter / l      open selected tweet into detail pane"),
        Line::from(
            "  Esc / q        back out (detail → history → home); q quits on home:following",
        ),
        Line::from(""),
        Line::from(Span::styled("LEADER  <space>", heading)),
        Line::from("  <space> o      toggle all / originals on home"),
        Line::from("  <space> f      toggle For You / Following on home"),
        Line::from("  <space> m      toggle metric counts"),
        Line::from("  <space> n      toggle display names"),
        Line::from("  <space> d      toggle relative / absolute timestamps"),
        Line::from("  <space> t      cycle x-dark / x-light theme"),
        Line::from("  <space> i      toggle media auto-expand"),
        Line::from("  <space> a      toggle author-avatar chips in feeds"),
        Line::from("  <space> r      toggle rage filter"),
        Line::from(""),
        Line::from(Span::styled("SOURCES", heading)),
        Line::from("  R              toggle tweets / replies on profile"),
        Line::from("  L              who liked this tweet (own tweets only)"),
        Line::from("  :home [following]           home feed"),
        Line::from("  :user <handle>              user timeline"),
        Line::from("  :search <query> [!top|...]  live search"),
        Line::from("  :mentions [@handle]         mentions feed"),
        Line::from("  :notifs                     notifications"),
        Line::from("  :bookmarks <query>          bookmark search"),
        Line::from("  :read / :thread <id|url>    open a tweet"),
        Line::from("  :theme <auto|x-dark|x-light> swap theme live"),
        Line::from("  ] / [                       history fwd / back"),
        Line::from(""),
        Line::from(Span::styled("READ TRACKING", heading)),
        Line::from("  u              jump to next unread"),
        Line::from("  U              mark all loaded as read"),
        Line::from(""),
        Line::from(Span::styled("ACTIONS", heading)),
        Line::from("  Ctrl-r         reload (Home reads the local buffer; live for other feeds)"),
        Line::from("  y              yank fixupx URL to clipboard"),
        Line::from("  Y              yank selected tweet JSON"),
        Line::from("  n              open notifications as detail pane"),
        Line::from("  o              open tweet in browser (auto-likes)"),
        Line::from("  O              open author profile in browser"),
        Line::from("  m              open all attachments in native viewer"),
        Line::from("  M              open URLs in tweet body (song.link for music)"),
        Line::from("  S              open Postcard composer (theme picker, save to PNG)"),
        Line::from("  C              open Postcard composer (default action: copy to clipboard)"),
        Line::from("                   · 1-7 pick preset, t tune custom colors, T thread chain"),
        Line::from("                   · n toggle display name (default: handle only)"),
        Line::from("                   · s save, y copy clipboard"),
        Line::from("  p              open profile of selected tweet's author"),
        Line::from("  P              open own profile in browser"),
        Line::from("  T              translate tweet to English (toggle)"),
        Line::from("  A              ask gemma (digit = preset, thread context if in detail)"),
        Line::from("  B              run a profile on the selected author (R re-read)"),
        Line::from("  c              compose new tweet (Enter copies text + opens browser)"),
        Line::from(
            "  r              reply to tweet (Enter copies + opens parent, auto-likes others)",
        ),
        Line::from("  f              like / unlike"),
        Line::from("  s              cycle post sort (profile) / reply sort (detail)"),
        Line::from("  x              expand / collapse tweet body"),
        Line::from("  X              toggle inline thread replies"),
        Line::from("  Ctrl-d / Ctrl-u  half-page down / up"),
        Line::from("  Ctrl-c           quit immediately"),
        Line::from("  W                changelog (release history)"),
        Line::from("  ?                toggle this help"),
        Line::from(""),
        Line::from(Span::styled("ICONOGRAPHY", heading)),
        Line::from(""),
        Line::from(vec![
            Span::styled("  ●  ", icon_style),
            Span::raw("unread tweet"),
        ]),
        Line::from(vec![
            Span::styled("  ⮎  ", icon_style),
            Span::raw("tweet is a reply"),
        ]),
        Line::from(vec![
            Span::styled("  ↳  ", icon_style),
            Span::raw("replies"),
        ]),
        Line::from(vec![
            Span::styled("  ⟲  ", icon_style),
            Span::raw("retweets"),
        ]),
        Line::from(vec![
            Span::styled("  ♥  ", icon_style),
            Span::raw("likes ("),
            Span::styled("red", Style::default().fg(t.liked)),
            Span::raw(" = you liked)"),
        ]),
        Line::from(vec![Span::styled("  ◉  ", icon_style), Span::raw("views")]),
        Line::from(vec![
            Span::styled("  ▣  ", icon_style),
            Span::raw("photo attached"),
        ]),
        Line::from(vec![
            Span::styled("  ▶  ", icon_style),
            Span::raw("video attached"),
        ]),
        Line::from(vec![
            Span::styled("  ↻  ", icon_style),
            Span::raw("gif attached"),
        ]),
        Line::from(""),
        Line::from(Span::styled("  status bar", heading)),
        Line::from(vec![
            Span::styled("  N↑ ", Style::default().fg(t.success)),
            Span::raw("N unread tweets loaded"),
        ]),
        Line::from(vec![
            Span::styled("  −N ", Style::default().fg(t.success)),
            Span::raw("N tweets hidden by rage filter"),
        ]),
        Line::from(vec![
            Span::styled("  filter off · doctor ", Style::default().fg(t.text_muted)),
            Span::raw("filter disabled — run `unrager doctor` to set up the LLM backend"),
        ]),
        Line::from(vec![
            Span::styled("  ◇  ", Style::default().fg(t.accent)),
            Span::raw("originals-only mode active"),
        ]),
        Line::from(vec![
            Span::styled("  N◆ ", Style::default().fg(t.new_unread)),
            Span::raw("N detail panes stacked"),
        ]),
        Line::from(vec![
            Span::styled("  ↑X.Y.Z ", Style::default().fg(t.update)),
            Span::raw("newer version available (`unrager update`)"),
        ]),
        Line::from(""),
        Line::from(Span::styled("j/k scroll  ·  any other key to close", dim)),
    ];

    let help = Paragraph::new(lines)
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(t.accent))
                .title(" ? "),
        )
        .scroll((scroll, 0))
        .wrap(Wrap { trim: false });
    frame.render_widget(help, popup);
}

fn draw_changelog_overlay(frame: &mut Frame, area: Rect, app: &App) {
    let w = area.width.min(76);
    let h = area.height.saturating_sub(2);
    let x = (area.width.saturating_sub(w)) / 2;
    let y = (area.height.saturating_sub(h)) / 2;
    let popup = Rect {
        x,
        y,
        width: w,
        height: h,
    };

    frame.render_widget(Clear, popup);

    let t = th();
    let dim = Style::default().fg(t.text_muted);
    let version_style = Style::default().fg(t.update).add_modifier(Modifier::BOLD);
    let current_style = Style::default().fg(t.success).add_modifier(Modifier::BOLD);
    let heading_style = Style::default().fg(t.heading).add_modifier(Modifier::BOLD);

    let mut lines: Vec<Line> = Vec::new();

    match &app.changelog {
        None => {
            lines.push(Line::from(Span::styled("loading changelog...", dim)));
        }
        Some(releases) if releases.is_empty() => {
            lines.push(Line::from(Span::styled("could not fetch releases", dim)));
        }
        Some(releases) => {
            for (i, release) in releases.iter().enumerate() {
                if i > 0 {
                    lines.push(Line::from(Span::styled(
                        "─".repeat((w as usize).saturating_sub(4)),
                        dim,
                    )));
                    lines.push(Line::from(""));
                }

                let tag_style = if release.is_current {
                    current_style
                } else {
                    version_style
                };
                let mut version_spans = vec![Span::styled(&release.version, tag_style)];
                if release.is_current {
                    version_spans.push(Span::styled(" (current)", current_style));
                }
                lines.push(Line::from(version_spans));
                lines.push(Line::from(""));

                for raw_line in release.body.lines() {
                    let trimmed = raw_line.trim();
                    if let Some(section) = trimmed.strip_prefix("## ") {
                        if section.eq_ignore_ascii_case("install flavors") {
                            break;
                        }
                        lines.push(Line::from(Span::styled(section.to_string(), heading_style)));
                    } else if trimmed.starts_with("- ") {
                        let mut spans = vec![Span::raw("  ")];
                        spans.extend(render_changelog_inline(trimmed, Style::default()));
                        lines.push(Line::from(spans));
                    } else if trimmed.to_lowercase().starts_with("**full changelog**") {
                        continue;
                    } else if !trimmed.is_empty() {
                        lines.push(Line::from(render_changelog_inline(
                            trimmed,
                            Style::default(),
                        )));
                    }
                }
                lines.push(Line::from(""));
            }
        }
    }

    lines.push(Line::from(Span::styled(
        "j/k scroll  ·  any other key to close",
        dim,
    )));

    let changelog = Paragraph::new(lines)
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(t.accent))
                .title(" changelog "),
        )
        .scroll((app.changelog_scroll, 0))
        .wrap(Wrap { trim: false });
    frame.render_widget(changelog, popup);
}

/// Render a single line of GitHub-flavored markdown with inline `**bold**` and
/// `` `code` `` spans honored. Unclosed delimiters are emitted as literal
/// characters so we don't swallow stray asterisks or backticks in prose.
fn render_changelog_inline(text: &str, base: Style) -> Vec<Span<'static>> {
    let t = th();
    let bold = base.add_modifier(Modifier::BOLD);
    let code = Style::default().fg(t.accent);

    let mut spans: Vec<Span<'static>> = Vec::new();
    let mut buf = String::new();
    let mut rest = text;

    let flush = |buf: &mut String, spans: &mut Vec<Span<'static>>, style: Style| {
        if !buf.is_empty() {
            spans.push(Span::styled(std::mem::take(buf), style));
        }
    };

    while !rest.is_empty() {
        if let Some(after) = rest.strip_prefix("**") {
            if let Some(end) = after.find("**") {
                flush(&mut buf, &mut spans, base);
                spans.push(Span::styled(after[..end].to_string(), bold));
                rest = &after[end + 2..];
                continue;
            }
        }
        if let Some(after) = rest.strip_prefix('`') {
            if let Some(end) = after.find('`') {
                flush(&mut buf, &mut spans, base);
                spans.push(Span::styled(after[..end].to_string(), code));
                rest = &after[end + 1..];
                continue;
            }
        }
        let ch = rest.chars().next().unwrap();
        buf.push(ch);
        rest = &rest[ch.len_utf8()..];
    }

    flush(&mut buf, &mut spans, base);
    spans
}

fn draw_leader_overlay(frame: &mut Frame, area: Rect, app: &App) {
    let t = th();
    let dim = Style::default().fg(t.text_muted);
    let key_style = Style::default().fg(t.accent).add_modifier(Modifier::BOLD);
    let on_style = Style::default().fg(t.success);
    let off_style = Style::default().fg(t.text_muted);

    let on_off = |on: bool| -> Span<'static> {
        if on {
            Span::styled(" on", on_style)
        } else {
            Span::styled(" off", off_style)
        }
    };

    let originals_on = matches!(app.feed_mode, crate::tui::app::FeedMode::Originals);
    let following_on = matches!(
        app.source.kind,
        Some(crate::tui::source::SourceKind::Home { following: true })
    );
    let metrics_on = matches!(app.metrics, crate::tui::app::MetricsStyle::Visible);
    let names_on = matches!(
        app.display_names,
        crate::tui::app::DisplayNameStyle::Visible
    );
    let absolute_on = matches!(app.timestamps, crate::tui::app::TimestampStyle::Absolute);
    let images_on = app.media_auto_expand;
    let avatars_on = app.feed_avatars;
    let filter_on = matches!(app.filter_mode, crate::tui::filter::FilterMode::On);

    let rows: Vec<(&str, &str, Option<Span>)> = vec![
        ("o", "originals only", Some(on_off(originals_on))),
        (
            "f",
            "feed",
            Some(Span::styled(
                if following_on {
                    " following"
                } else {
                    " for you"
                },
                on_style,
            )),
        ),
        ("m", "metrics", Some(on_off(metrics_on))),
        ("n", "display names", Some(on_off(names_on))),
        (
            "d",
            "date format",
            Some(Span::styled(
                if absolute_on {
                    " absolute"
                } else {
                    " relative"
                },
                on_style,
            )),
        ),
        (
            "t",
            "theme",
            Some(Span::styled(
                format!(" {}", app.theme_name),
                Style::default().fg(t.success),
            )),
        ),
        ("i", "images auto-expand", Some(on_off(images_on))),
        ("a", "feed avatars", Some(on_off(avatars_on))),
        ("r", "rage filter", Some(on_off(filter_on))),
    ];

    let mut lines: Vec<Line> = Vec::with_capacity(rows.len() + 3);
    lines.push(Line::from(Span::styled(
        "leader — pick a toggle",
        Style::default().fg(t.heading).add_modifier(Modifier::BOLD),
    )));
    lines.push(Line::from(""));
    for (k, label, suffix) in rows {
        let mut spans = vec![
            Span::raw(" "),
            Span::styled(k.to_string(), key_style),
            Span::raw("  "),
            Span::raw(label.to_string()),
        ];
        if let Some(s) = suffix {
            spans.push(s);
        }
        lines.push(Line::from(spans));
    }
    lines.push(Line::from(""));
    lines.push(Line::from(Span::styled(" Esc  cancel", dim)));

    let w: u16 = 34;
    let h: u16 = (lines.len() as u16).saturating_add(2).min(area.height);
    let x = area.width.saturating_sub(w + 2);
    let y = area.height.saturating_sub(h + 2);
    let popup = Rect {
        x,
        y,
        width: w,
        height: h,
    };
    frame.render_widget(Clear, popup);
    let popup_widget = Paragraph::new(lines).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(Style::default().fg(t.accent))
            .title(" <space> "),
    );
    frame.render_widget(popup_widget, popup);
}

fn draw_compose_overlay(frame: &mut Frame, area: Rect, app: &App) {
    use crate::tui::app_screenshot::{Destination, ThemeSlot};
    use crate::tui::screenshot::{
        PRESET_ARCADE, PRESET_BLUEPRINT, PRESET_CUTOUT, PRESET_GLASS, PRESET_MOSS,
        PRESET_SYNTHWAVE, ShotTheme,
    };

    let Some(compose) = app.compose.as_ref() else {
        return;
    };

    let t = th();
    let dim = Style::default().fg(t.text_muted);
    let key_style = Style::default().fg(t.accent).add_modifier(Modifier::BOLD);
    let heading = Style::default().fg(t.heading).add_modifier(Modifier::BOLD);

    let tui_snapshot = ShotTheme::from_tui(&t);

    let row_theme = |slot: ThemeSlot| -> ShotTheme {
        match slot {
            ThemeSlot::Glass => PRESET_GLASS,
            ThemeSlot::Synthwave => PRESET_SYNTHWAVE,
            ThemeSlot::Cutout => PRESET_CUTOUT,
            ThemeSlot::Moss => PRESET_MOSS,
            ThemeSlot::Blueprint => PRESET_BLUEPRINT,
            ThemeSlot::Arcade => PRESET_ARCADE,
            ThemeSlot::Match => tui_snapshot,
            ThemeSlot::Custom => compose.custom.unwrap_or(tui_snapshot),
        }
    };

    let rgb_span = |rgb: [u8; 3]| -> Span<'static> {
        Span::styled(
            "██ ",
            Style::default().fg(ratatui::style::Color::Rgb(rgb[0], rgb[1], rgb[2])),
        )
    };
    let hex = |rgb: [u8; 3]| format!("#{:02x}{:02x}{:02x}", rgb[0], rgb[1], rgb[2]);

    let mut lines: Vec<Line<'static>> = Vec::new();

    let dest_label = match compose.destination {
        Destination::Disk => "save",
        Destination::Clipboard => "clipboard",
    };
    lines.push(Line::from(Span::styled(
        "screenshot · theme picker",
        heading,
    )));
    lines.push(Line::from(vec![Span::styled(
        format!("destination: {dest_label} (override with s / y)"),
        dim,
    )]));
    let has_parent = compose.tweet.in_reply_to_tweet_id.is_some();
    let thread_label = if !has_parent {
        "thread:      n/a (focal tweet has no parent)".to_string()
    } else if compose.include_thread {
        "thread:      on  (T to capture single tweet)".to_string()
    } else {
        "thread:      off (T to include ancestor chain)".to_string()
    };
    lines.push(Line::from(Span::styled(thread_label, dim)));
    let names_label = if app.screenshot_show_display_names {
        "names:       show display name (n to hide)"
    } else {
        "names:       handle only (n to show display name)"
    };
    lines.push(Line::from(Span::styled(names_label.to_string(), dim)));
    let metrics_label = if app.screenshot_show_metrics {
        "metrics:     on  (m to hide replies / RTs / likes / views)"
    } else {
        "metrics:     off (m to show replies / RTs / likes / views)"
    };
    lines.push(Line::from(Span::styled(metrics_label.to_string(), dim)));
    lines.push(Line::from(""));

    if let Some(buf) = compose.tune_buffer.as_ref() {
        lines.push(Line::from(Span::styled(
            "tune: enter two hex colors (bg, accent)",
            Style::default().fg(t.text).add_modifier(Modifier::BOLD),
        )));
        lines.push(Line::from(Span::styled("  e.g.  #fdf6e3 #1d9bf0", dim)));
        lines.push(Line::from(""));
        let mut spans = vec![Span::styled("  > ", dim)];
        spans.push(Span::styled(buf.clone(), Style::default().fg(t.text)));
        spans.push(Span::styled(
            "█",
            Style::default().fg(t.accent).add_modifier(Modifier::BOLD),
        ));
        lines.push(Line::from(spans));
        if let Some(err) = compose.tune_error.as_ref() {
            lines.push(Line::from(""));
            lines.push(Line::from(Span::styled(
                format!("  ✗ {err}"),
                Style::default().fg(t.error),
            )));
        }
        lines.push(Line::from(""));
        lines.push(Line::from(vec![
            Span::styled(" Enter", key_style),
            Span::raw("  apply    "),
            Span::styled("Esc", key_style),
            Span::raw("  cancel"),
        ]));
    } else {
        for slot in ThemeSlot::ORDER {
            let selected = compose.selected == slot;
            let marker = if selected { "►" } else { " " };
            let shot = row_theme(slot);
            let label_style = if selected {
                Style::default().fg(t.text).add_modifier(Modifier::BOLD)
            } else {
                Style::default().fg(t.text)
            };
            let digit_span = match slot.digit() {
                Some(d) => Span::styled(d.to_string(), key_style),
                None => Span::styled("t", key_style),
            };
            let hex_line = match slot {
                ThemeSlot::Custom => match compose.custom {
                    Some(c) => format!("{} / {}", hex(c.bg), hex(c.accent)),
                    None => "press  t  to set two colors".to_string(),
                },
                _ => format!("{} / {}", hex(shot.bg), hex(shot.accent)),
            };
            lines.push(Line::from(vec![
                Span::styled(marker, Style::default().fg(t.accent)),
                Span::raw(" "),
                digit_span,
                Span::raw("  "),
                rgb_span(shot.bg),
                rgb_span(shot.accent),
                Span::styled(format!("{:<10}", slot.label()), label_style),
                Span::raw("  "),
                Span::styled(hex_line, dim),
            ]));
        }
        lines.push(Line::from(""));
        lines.push(Line::from(vec![
            Span::styled(" 1-7", key_style),
            Span::raw(" theme    "),
            Span::styled("t", key_style),
            Span::raw(" tune    "),
            Span::styled("T", key_style),
            Span::raw(" thread"),
        ]));
        lines.push(Line::from(vec![
            Span::styled(" n", key_style),
            Span::raw(" names    "),
            Span::styled("m", key_style),
            Span::raw(" metrics"),
        ]));
        lines.push(Line::from(vec![
            Span::styled(" s", key_style),
            Span::raw(" save    "),
            Span::styled("y", key_style),
            Span::raw(" clipboard    "),
            Span::styled("Enter", key_style),
            Span::raw(" commit    "),
            Span::styled("Esc", key_style),
            Span::raw(" cancel"),
        ]));
    }

    let w: u16 = 64;
    let h: u16 = (lines.len() as u16 + 2).min(area.height);
    let x = (area.width.saturating_sub(w)) / 2;
    let y = (area.height.saturating_sub(h)) / 2;
    let popup = Rect {
        x,
        y,
        width: w,
        height: h,
    };
    frame.render_widget(Clear, popup);
    let widget = Paragraph::new(lines).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(Style::default().fg(t.accent))
            .title(" screenshot "),
    );
    frame.render_widget(widget, popup);
}

#[cfg(test)]
mod tests {
    use super::{
        Viewport, card_image_max_cols, card_image_max_rows, collect_placements_for_tweet,
        image_cells_for_card, image_max_cols, render_changelog_inline, scroll_to_selection,
        strip_leading_mentions, wrap_text,
    };
    use ratatui::style::Style;

    /// The absolute-row scrolling `render_scrollable` used before it went
    /// lazy: every item's height known, the selection kept a margin from the
    /// edges, the viewport clamped so no empty rows show below the last item.
    fn eager_scroll(heights: &[usize], sel: usize, inner_h: usize, prev: usize) -> usize {
        let mut starts = Vec::new();
        let mut cursor = 0;
        for (i, h) in heights.iter().enumerate() {
            starts.push(cursor);
            cursor += h + usize::from(i + 1 < heights.len());
        }
        let (sel_start, sel_h) = (starts[sel], heights[sel]);
        let margin = 8usize.min(inner_h.saturating_sub(sel_h) / 2);
        let mut scroll = prev;
        let desired_top = sel_start.saturating_sub(margin);
        let desired_bottom = sel_start + sel_h + margin;
        if desired_top < scroll {
            scroll = desired_top;
        }
        if desired_bottom > scroll + inner_h {
            scroll = if sel_h >= inner_h {
                sel_start
            } else {
                desired_bottom - inner_h
            };
        }
        scroll.min(cursor.saturating_sub(inner_h))
    }

    fn absolute(heights: &[usize], view: Viewport) -> usize {
        (0..view.top)
            .map(|i| heights[i] + usize::from(i + 1 < heights.len()))
            .sum::<usize>()
            + view.offset
    }

    #[test]
    fn lazy_scrolling_lands_where_eager_scrolling_did() {
        let mut seed = 0x2545_f491_4f6c_dd1du64;
        let mut next = move |bound: usize| {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            (seed % bound as u64) as usize
        };
        for _ in 0..200 {
            let count = 1 + next(60);
            let heights: Vec<usize> = (0..count).map(|_| 1 + next(14)).collect();
            let inner_h = 3 + next(45);
            let mut eager = 0;
            let mut view = Viewport { top: 0, offset: 0 };
            let mut sel = 0;
            for _ in 0..80 {
                sel = match next(4) {
                    0 => next(count),
                    1 => (sel + 1).min(count - 1),
                    2 => sel.saturating_sub(1),
                    _ => count - 1,
                };
                eager = eager_scroll(&heights, sel, inner_h, eager);
                let block = |i: usize| heights[i] + usize::from(i + 1 < count);
                view = scroll_to_selection(count, sel, heights[sel], inner_h, view, &mut { block });
                assert_eq!(
                    absolute(&heights, view),
                    eager,
                    "heights {heights:?}, pane {inner_h}, selection {sel}"
                );
            }
        }
    }

    #[test]
    fn the_feed_scrolls_to_a_selection_deep_in_a_long_feed() {
        use crate::tui::test_util::{dummy_app, make_tweet};
        let (mut app, _rx, _dir) = dummy_app();
        app.source.tweets = (0..500)
            .map(|i| make_tweet(&i.to_string(), &format!("post number {i:03}")))
            .collect();
        app.source.render_floor_met = true;
        app.source.state.selected = 420;
        let mut terminal =
            ratatui::Terminal::new(ratatui::backend::TestBackend::new(120, 40)).unwrap();
        terminal.draw(|f| super::draw(f, &mut app)).unwrap();
        let screen: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|cell| cell.symbol())
            .collect();
        assert!(screen.contains("post number 420"));
        assert!(!screen.contains("post number 000"));
        assert!(app.source.state.top > 400 && app.source.state.top <= 420);
    }

    #[test]
    fn lazy_scrolling_measures_only_around_the_viewport() {
        let count = 100_000;
        let mut measured = std::collections::HashSet::new();
        let mut block = |i: usize| {
            measured.insert(i);
            4
        };
        let view = scroll_to_selection(
            count,
            count - 1,
            3,
            40,
            Viewport { top: 0, offset: 0 },
            &mut block,
        );
        assert!(view.top > count - 20);
        assert!(measured.len() < 40, "measured {} items", measured.len());
    }

    /// Regression: a card's kitty placement must be sized through the same
    /// path its renderer uses. Article/LinkCard render at the narrower
    /// `card_image_*` caps; emitting the placement at the wider
    /// `image_max_*` sizing produced a placement_id that didn't match the
    /// placeholder cells, so the terminal drew nothing (blank cover).
    #[test]
    fn article_card_placement_matches_card_render_sizing() {
        use crate::model::{Media, MediaKind};
        use crate::tui::media::{CellSize, MediaRegistry};
        use crate::tui::songlink::SongLinkRegistry;
        use crate::tui::test_util::make_tweet;

        let cell = CellSize { w: 9, h: 17 };
        let mut reg = MediaRegistry::with_kitty_cell(cell);
        let cover = "https://pbs.twimg.com/media/HLCuDlba8AEGRVw.jpg";
        reg.insert_loading(cover);
        reg.mark_ready_kitty(cover, 7, 680, 272);

        let mut tweet = make_tweet("1", "body");
        tweet.media = vec![Media {
            kind: MediaKind::Article {
                article_id: "a".into(),
                title: "t".into(),
                preview_text: "p".into(),
            },
            url: cover.into(),
            video_url: None,
            alt_text: None,
            width: None,
            height: None,
        }];

        let songlink = SongLinkRegistry::new();
        // Wide pane: image_max_cols(90)=80 > the 50-col card cap, so the two
        // sizing formulas genuinely diverge here.
        let wrap_width = 90;
        let max_rows = 12;

        let mut out: Vec<(u32, u32, u32)> = Vec::new();
        collect_placements_for_tweet(
            &reg, &songlink, cell, &tweet, wrap_width, max_rows, &mut out,
        );
        assert_eq!(out.len(), 1, "one placement for the article cover");
        let (_id, c, r) = out[0];

        let card_dims = image_cells_for_card(
            &reg,
            cover,
            card_image_max_cols(wrap_width),
            card_image_max_rows(max_rows),
        )
        .expect("card render dims");
        assert_eq!(
            (c, r),
            card_dims,
            "placement matches the card renderer sizing"
        );

        let buggy_dims = image_cells_for_card(&reg, cover, image_max_cols(wrap_width), max_rows)
            .expect("image_max dims");
        assert_ne!(
            (c, r),
            buggy_dims,
            "card sizing must differ from the old image_max sizing on a wide pane"
        );
    }

    fn span_text(text: &str) -> Vec<String> {
        render_changelog_inline(text, Style::default())
            .into_iter()
            .map(|s| s.content.into_owned())
            .collect()
    }

    #[test]
    fn changelog_inline_renders_plain_text_as_single_span() {
        assert_eq!(span_text("hello world"), vec!["hello world"]);
    }

    #[test]
    fn changelog_inline_splits_bold_marker_into_three_spans() {
        assert_eq!(
            span_text("- **Brave Origin is now auto-detected.** rest of bullet"),
            vec![
                "- ",
                "Brave Origin is now auto-detected.",
                " rest of bullet",
            ]
        );
    }

    #[test]
    fn changelog_inline_splits_inline_code_into_three_spans() {
        assert_eq!(
            span_text("path is `~/.config/foo` here"),
            vec!["path is ", "~/.config/foo", " here"]
        );
    }

    #[test]
    fn changelog_inline_treats_unclosed_bold_as_literal() {
        assert_eq!(
            span_text("plain **dangling text"),
            vec!["plain **dangling text"]
        );
    }

    #[test]
    fn changelog_inline_treats_unclosed_code_as_literal() {
        assert_eq!(
            span_text("plain `dangling text"),
            vec!["plain `dangling text"]
        );
    }

    #[test]
    fn changelog_inline_handles_bold_and_code_in_same_line() {
        assert_eq!(
            span_text("**title** body `path` rest"),
            vec!["title", " body ", "path", " rest"]
        );
    }

    #[test]
    fn strips_single_mention() {
        assert_eq!(strip_leading_mentions("@jack hello"), "hello");
    }

    #[test]
    fn strips_multiple_mentions() {
        assert_eq!(
            strip_leading_mentions("@jack @alice @bob great point!"),
            "great point!"
        );
    }

    #[test]
    fn leaves_mid_body_mentions_alone() {
        assert_eq!(
            strip_leading_mentions("thanks @jack for the reply"),
            "thanks @jack for the reply"
        );
    }

    #[test]
    fn empty_input() {
        assert_eq!(strip_leading_mentions(""), "");
    }

    #[test]
    fn only_mentions() {
        assert_eq!(strip_leading_mentions("@jack @alice"), "");
    }

    #[test]
    fn handles_underscore_in_handle() {
        assert_eq!(strip_leading_mentions("@some_user hi there"), "hi there");
    }

    #[test]
    fn wrap_empty_string() {
        assert_eq!(wrap_text("", 40), vec![""]);
    }

    #[test]
    fn wrap_short_line_unchanged() {
        assert_eq!(wrap_text("hello world", 40), vec!["hello world"]);
    }

    #[test]
    fn wrap_breaks_at_word_boundary() {
        assert_eq!(wrap_text("hello world foo", 11), vec!["hello world", "foo"]);
    }

    #[test]
    fn wrap_word_exactly_at_width() {
        assert_eq!(wrap_text("abcde fghij", 5), vec!["abcde", "fghij"]);
    }

    #[test]
    fn wrap_word_wider_than_width() {
        assert_eq!(wrap_text("abcdefghij", 4), vec!["abcd", "efgh", "ij"]);
    }

    #[test]
    fn wrap_mixed_long_and_short() {
        assert_eq!(
            wrap_text("hi abcdefghij bye", 5),
            vec!["hi", "abcde", "fghij", "bye"]
        );
    }

    #[test]
    fn wrap_cjk_double_width() {
        assert_eq!(wrap_text("你好世界", 4), vec!["你好", "世界"]);
    }

    #[test]
    fn wrap_cjk_odd_boundary() {
        assert_eq!(wrap_text("a你好b", 3), vec!["a你", "好b"]);
    }

    #[test]
    fn wrap_preserves_multiple_words() {
        let result = wrap_text("the quick brown fox jumps over the lazy dog", 15);
        assert_eq!(
            result,
            vec!["the quick brown", "fox jumps over", "the lazy dog"]
        );
    }
}
