import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import vm from "node:vm";

const require = createRequire(import.meta.url);
const { prune, pruneText } = require("../extension/ai-replies.js");
const { extractTweets } = require("../extension/timeline.js");

const BOT = "1998625138548649984";
const fixture = (name) => JSON.parse(readFileSync(new URL(`fixtures/${name}`, import.meta.url), "utf8"));

/// A post as both web apps carry it: rweb under `itemContent`, the new app
/// under `content`.
function tweet(id, author, { parent = null, repostOf = null, shape = "rweb", visibility = false } = {}) {
  let result = {
    __typename: "Tweet",
    rest_id: id,
    core: { user_results: { result: { __typename: "User", rest_id: author } } },
    legacy: { full_text: `post ${id}`, in_reply_to_status_id_str: parent || undefined },
  };
  if (repostOf) result.legacy.retweeted_status_result = { result: repostOf };
  if (visibility) result = { __typename: "TweetWithVisibilityResults", tweet: result };
  const inner = { __typename: "TimelineTweet", itemType: "TimelineTweet", tweet_results: { result } };
  return shape === "rweb" ? { itemContent: inner } : { content: inner };
}

function entry(id, author, options = {}) {
  const shape = options.shape || "rweb";
  const kind = shape === "rweb" ? { entryType: "TimelineTimelineItem" } : { __typename: "TimelineTimelineItem" };
  return { entryId: `tweet-${id}`, content: { ...kind, ...tweet(id, author, options) } };
}

function conversation(name, posts, shape = "rweb") {
  const kind = shape === "rweb" ? { entryType: "TimelineTimelineModule" } : { __typename: "TimelineTimelineModule" };
  return {
    entryId: `conversationthread-${name}`,
    content: { ...kind, items: posts.map(([id, author, parent]) => ({ item: tweet(id, author, { parent, shape }) })) },
  };
}

function tweetDetail(entries) {
  return {
    data: {
      threaded_conversation_with_injections_v2: {
        instructions: [{ type: "TimelineAddEntries", entries }],
      },
    },
  };
}

const ids = (json) =>
  json.data.threaded_conversation_with_injections_v2.instructions[0].entries.map((e) => e.entryId);

for (const shape of ["rweb", "xweb"]) {
  test(`${shape}: a post page loses the bot replies and what answers them, never the post or its parents`, () => {
    const json = tweetDetail([
      entry("10", BOT, { shape }),
      entry("11", "2", { parent: "10", shape }),
      conversation("a", [["12", BOT, "11"], ["13", "3", "12"]], shape),
      conversation("b", [["14", "4", "11"], ["15", BOT, "14"], ["16", "5", "15"], ["17", "6", "14"]], shape),
      { entryId: "cursor-bottom-1", content: { entryType: "TimelineTimelineCursor", value: "c" } },
    ]);

    const removed = prune(json, new Set([BOT]), "11");

    assert.equal(removed, 4);
    assert.deepEqual(ids(json), ["tweet-10", "tweet-11", "conversationthread-b", "cursor-bottom-1"]);
    const kept = json.data.threaded_conversation_with_injections_v2.instructions[0].entries[2].content.items;
    assert.deepEqual(
      kept.map((i) => (i.item.itemContent || i.item.content).tweet_results.result.rest_id),
      ["14", "17"]
    );
  });
}

test("a page of more replies, without the post itself, is all replies", () => {
  const json = tweetDetail([entry("20", BOT), conversation("c", [["21", "2", "20"]]), entry("22", "3")]);
  assert.equal(prune(json, new Set([BOT]), "11"), 2);
  assert.deepEqual(ids(json), ["tweet-22"]);
});

test("a bot's post the reader opened stays", () => {
  const json = tweetDetail([entry("30", BOT), conversation("d", [["31", BOT, "30"]])]);
  assert.equal(prune(json, new Set([BOT]), "30"), 1);
  assert.deepEqual(ids(json), ["tweet-30"]);
});

test("reposts of a bot's post and posts behind a visibility wrapper go", () => {
  const original = tweet("40", BOT).itemContent.tweet_results.result;
  const json = tweetDetail([
    entry("41", "2", { repostOf: original }),
    entry("42", BOT, { visibility: true }),
    entry("43", "3"),
  ]);
  assert.equal(prune(json, new Set([BOT]), null), 2);
  assert.deepEqual(ids(json), ["tweet-43"]);
});

test("more replies added to a conversation lose the bot's", () => {
  const json = {
    data: {
      threaded_conversation_with_injections_v2: {
        instructions: [
          {
            type: "TimelineAddToModule",
            moduleItems: [{ item: tweet("50", BOT) }, { item: tweet("51", "2") }],
          },
        ],
      },
    },
  };
  assert.equal(prune(json, new Set([BOT]), null), 1);
  assert.equal(json.data.threaded_conversation_with_injections_v2.instructions[0].moduleItems.length, 1);
});

test("Home loses the listed author's posts before the filter reads it", () => {
  const json = fixture("rweb-home.json");
  const before = extractTweets(json, null).tweets.map((t) => t.id);
  assert.equal(prune(json, new Set(["100000000000000301"]), null), 1);
  const after = extractTweets(json, null).tweets.map((t) => t.id);
  assert.deepEqual(after, before.filter((id) => id !== "3000000000000000001"));
});

test("a body with nobody listed in it, or that isn't JSON, is handed back as it came", () => {
  const body = JSON.stringify(tweetDetail([entry("60", "2")]));
  assert.equal(pruneText(body, new Set([BOT]), null), null);
  assert.equal(pruneText("<html>", new Set([BOT]), null), null);
  assert.equal(pruneText(body, new Set(), null), null);
});

/// Runs `ai-replies.js` and `page-hook.js` as the browser does, in one page
/// world, with `fetch` answering `body` for every request.
function page(body) {
  const document = new EventTarget();
  document.querySelector = () => null;
  const posted = [];
  document.addEventListener("unrager:HomeTimeline", (e) => posted.push(e.detail));
  class FakeXhr {}
  const world = {
    document,
    location: { href: "https://x.com/home" },
    URL,
    Headers,
    Response,
    CustomEvent,
    Promise,
    setTimeout,
    JSON,
    Set,
    Map,
    WeakMap,
    XMLHttpRequest: FakeXhr,
    MutationObserver: class {
      observe() {}
    },
    fetch: async () => new Response(body, { status: 200, headers: { "content-type": "application/json" } }),
  };
  world.window = world;
  world.addEventListener = () => {};
  vm.createContext(world);
  const run = (file) => vm.runInContext(readFileSync(new URL(`../extension/${file}`, import.meta.url), "utf8"), world);
  run("ai-replies.js");
  run("page-hook.js");
  const list = (listed) =>
    document.dispatchEvent(new CustomEvent("unrager:ai-replies", { detail: JSON.stringify(listed) }));
  return { world, list, posted };
}

test("X's fetch of a post page gets the pruned body once the list is there", async () => {
  const body = JSON.stringify(tweetDetail([entry("70", "2"), conversation("e", [["71", BOT, "70"]])]));
  const { world, list } = page(body);
  list([BOT]);
  const vars = encodeURIComponent(JSON.stringify({ focalTweetId: "70" }));
  const res = await world.fetch(`https://x.com/i/api/graphql/abc/TweetDetail?variables=${vars}`);
  const json = await res.json();
  assert.deepEqual(ids(json), ["tweet-70"]);
  assert.equal(res.status, 200);
});

test("Home's fetch waits for the list, and the filter reads the pruned body", async () => {
  const body = JSON.stringify(fixture("rweb-home.json"));
  const { world, list, posted } = page(body);
  const pending = world.fetch("https://x.com/i/api/graphql/abc/HomeTimeline");
  setTimeout(() => list(["100000000000000301"]), 20);
  const json = await (await pending).json();
  assert.ok(!JSON.stringify(json).includes("3000000000000000001"));
  assert.equal(posted.length, 1);
  assert.ok(!posted[0].includes("3000000000000000001"));
});

test("other requests pass through untouched", async () => {
  const { world, list } = page(JSON.stringify(tweetDetail([entry("80", BOT)])));
  list([BOT]);
  const res = await world.fetch("https://x.com/i/api/graphql/abc/UserTweets");
  assert.deepEqual(ids(await res.json()), ["tweet-80"]);
});
