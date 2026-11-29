/// Takes the posts of accounts on the AI reply list (the server's
/// `GET /api/ai-replies`, from blockedforaireply.com) out of an x.com
/// GraphQL timeline body before X renders it: Home, search and the replies
/// under a post. Works on both web apps' shapes (rweb's `itemContent`, the
/// new app's `content`), and on any `instructions` array in the body, so a
/// field X moves doesn't turn it off. Runs in the page's world, beside
/// `page-hook.js`; pure, so `browser/test/ai-replies.test.mjs` runs it on
/// node.
const unragerAiReplies = (() => {
  const MAX_DEPTH = 8;

  function unwrap(result) {
    if (result && result.__typename === "TweetWithVisibilityResults") return result.tweet;
    return result;
  }

  function tweetOf(content) {
    if (!content) return null;
    const inner = content.itemContent || content.content || content;
    const results = inner && inner.tweet_results;
    const tweet = unwrap(results && results.result);
    return tweet && tweet.rest_id ? tweet : null;
  }

  function authorId(tweet) {
    const user = tweet && tweet.core && tweet.core.user_results && tweet.core.user_results.result;
    return user && user.rest_id ? String(user.rest_id) : null;
  }

  function repostOf(tweet) {
    const legacy = tweet.legacy || {};
    const wrapped =
      tweet.retweeted_status_results ||
      tweet.retweeted_status_result ||
      legacy.retweeted_status_results ||
      legacy.retweeted_status_result;
    const original = unwrap(wrapped && wrapped.result);
    return original && original.rest_id ? original : null;
  }

  function parentId(tweet) {
    const legacy = tweet.legacy || {};
    return legacy.in_reply_to_status_id_str || tweet.in_reply_to_status_id_str || null;
  }

  /// Decides post by post, remembering what went so a reply to a removed
  /// post goes too; `keep` (the post a page is about) always stays.
  function judge(listed, keep) {
    const removed = new Set();
    return (tweet) => {
      if (!tweet) return false;
      const id = String(tweet.rest_id);
      if (keep && id === keep) return false;
      const original = repostOf(tweet);
      const out =
        listed.has(authorId(tweet)) ||
        (original && listed.has(authorId(original))) ||
        removed.has(parentId(tweet));
      if (out) removed.add(id);
      return !!out;
    };
  }

  function moduleItems(content) {
    return Array.isArray(content.items) ? content.items : null;
  }

  function itemTweet(item) {
    return tweetOf(item && item.item);
  }

  /// A conversation module goes whole when the post it opens with goes,
  /// since the rest of it answers that post; otherwise only its listed
  /// posts leave it.
  function pruneModule(content, out) {
    const items = moduleItems(content);
    if (!items || !items.length) return { gone: false, removed: 0 };
    if (out(itemTweet(items[0]))) {
      const rest = items.slice(1).filter((item) => itemTweet(item));
      for (const item of rest) out(itemTweet(item));
      return { gone: true, removed: 1 + rest.length };
    }
    const kept = items.filter((item) => !out(itemTweet(item)));
    const removed = items.length - kept.length;
    if (removed) content.items = kept;
    return { gone: false, removed };
  }

  function entryHolds(entry, id) {
    const content = entry && entry.content;
    if (!content) return false;
    const tweet = tweetOf(content);
    if (tweet && String(tweet.rest_id) === id) return true;
    const items = moduleItems(content);
    return !!items && items.some((item) => {
      const t = itemTweet(item);
      return t && String(t.rest_id) === id;
    });
  }

  /// Prunes one `instructions` array. With `keep`, the entries up to the
  /// one holding that post (what it answers, and the post itself) stay;
  /// a page without it (more replies) is all replies.
  function pruneInstructions(instructions, out, keep) {
    let removed = 0;
    for (const block of instructions) {
      if (!block || typeof block !== "object") continue;
      if (Array.isArray(block.entries)) {
        const holdsKeep = !!keep && block.entries.some((e) => entryHolds(e, keep));
        let pastKeep = !holdsKeep;
        const kept = [];
        for (const entry of block.entries) {
          if (!pastKeep) {
            if (entryHolds(entry, keep)) pastKeep = true;
            kept.push(entry);
            continue;
          }
          const content = entry && entry.content;
          if (!content) {
            kept.push(entry);
            continue;
          }
          if (moduleItems(content)) {
            const result = pruneModule(content, out);
            removed += result.removed;
            if (!result.gone) kept.push(entry);
            continue;
          }
          if (out(tweetOf(content))) removed += 1;
          else kept.push(entry);
        }
        if (kept.length !== block.entries.length) block.entries = kept;
      }
      for (const field of ["module_items", "moduleItems"]) {
        const items = block[field];
        if (!Array.isArray(items)) continue;
        const kept = items.filter((item) => !out(tweetOf(item && item.item)));
        removed += items.length - kept.length;
        if (kept.length !== items.length) block[field] = kept;
      }
    }
    return removed;
  }

  function eachInstructions(node, depth, visit) {
    if (!node || typeof node !== "object" || depth > MAX_DEPTH) return;
    if (Array.isArray(node)) return;
    for (const [key, value] of Object.entries(node)) {
      if (key === "instructions" && Array.isArray(value)) visit(value);
      else if (value && typeof value === "object" && !Array.isArray(value)) {
        eachInstructions(value, depth + 1, visit);
      }
    }
  }

  /// Removes the listed accounts' posts from `json` in place and returns
  /// how many went. `listed` is a Set of account id strings; `keep` the id
  /// of a post that must stay (the one a post page is about), or null.
  function prune(json, listed, keep) {
    if (!listed || !listed.size) return 0;
    const out = judge(listed, keep ? String(keep) : null);
    let removed = 0;
    eachInstructions(json, 0, (instructions) => {
      removed += pruneInstructions(instructions, out, keep ? String(keep) : null);
    });
    return removed;
  }

  /// `prune` over a body as text: the pruned text, or null when nothing
  /// went (or the body isn't JSON), so the caller hands X its own response.
  function pruneText(text, listed, keep) {
    if (!listed || !listed.size || !text) return null;
    let json;
    try {
      json = JSON.parse(text);
    } catch (_) {
      return null;
    }
    return prune(json, listed, keep) ? JSON.stringify(json) : null;
  }

  return { prune, pruneText };
})();

if (typeof module !== "undefined" && module.exports) module.exports = unragerAiReplies;
