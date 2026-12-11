/// Runs in the page's own JS world (manifest `"world": "MAIN"`), so its
/// patches are the fetch/XMLHttpRequest X's bundle actually calls. It reads
/// the Home timelines X consumes, takes the AI reply list's accounts out of
/// Home, search and a post's replies (`ai-replies.js`) before X sees them,
/// and puts back the height of a row the content script hides after X
/// measured it.
(() => {
  /// X's Home timelines by the names this hook reports them under. The web
  /// app has called them `HomeTimeline`, `HomeTimelineQuery` and
  /// `HomeLatestTimelineQuery`, on x.com/i/api and on api.x.com.
  const OP = /\/graphql\/[^/?]+\/(Home(?:Latest)?Timeline)(?:Query)?(?:[/?#]|$)/;

  const opFor = (url) => {
    const m = OP.exec(String(url || ""));
    return m ? m[1] : null;
  };

  /// The timelines the AI reply list prunes.
  const PRUNED = /\/graphql\/[^/?]+\/(?:Home(?:Latest)?Timeline(?:Query)?|TweetDetail|SearchTimeline)(?:[/?#]|$)/;
  /// How long a response waits for the list on a fresh page, before the
  /// content script has handed it over.
  const LIST_WAIT_MS = 1500;
  const ai = { listed: new Set(), arrived: null };
  const listArrived = new Promise((resolve) => {
    ai.arrived = resolve;
  });

  /// The content script hands the list over as a JSON array of account ids
  /// as soon as it has read it from storage, and again when it changes.
  function hookList() {
    document.addEventListener("unrager:ai-replies", (e) => {
      if (typeof e.detail !== "string") return;
      try {
        const ids = JSON.parse(e.detail);
        if (Array.isArray(ids)) ai.listed = new Set(ids.map(String));
      } catch (_) {}
      ai.arrived();
    });
  }

  const listReady = () =>
    Promise.race([listArrived, new Promise((resolve) => setTimeout(resolve, LIST_WAIT_MS))]);

  const prunes = (url) => PRUNED.test(String(url || ""));

  /// The post a post page is about, from TweetDetail's `variables`, which
  /// stays even when its author is listed: the reader opened it.
  function focalOf(url) {
    try {
      const variables = new URL(String(url), location.href).searchParams.get("variables");
      const id = variables && JSON.parse(variables).focalTweetId;
      return id ? String(id) : null;
    } catch (_) {
      return null;
    }
  }

  /// The body X gets for a pruned timeline: the listed accounts' posts
  /// taken out, or the body as it came when none were in it.
  function pruned(url, body) {
    if (!body || !ai.listed.size || typeof unragerAiReplies === "undefined") return body;
    try {
      return unragerAiReplies.pruneText(body, ai.listed, focalOf(url)) || body;
    } catch (_) {
      return body;
    }
  }

  /// Hands a timeline body to the isolated-world content script. A DOM
  /// event runs every world's listeners before `dispatchEvent` returns, so
  /// the content script knows the posts before React paints them; a posted
  /// message could arrive a frame after they're already on screen. A string
  /// `detail` crosses worlds as is.
  const post = (op, body) =>
    document.dispatchEvent(new CustomEvent(`unrager:${op}`, { detail: body }));

  /// Tells the content script a timeline is on its way, so the model can
  /// load while X waits for it.
  const loading = (op) => document.dispatchEvent(new CustomEvent("unrager:loading", { detail: op }));

  /// Kept alongside the fetch hook so a transport switch on X's side doesn't
  /// silently turn the filter off.
  function hookXhr() {
    const xhrOps = new WeakMap();
    const { open, send } = XMLHttpRequest.prototype;
    const xhrUrls = new WeakMap();
    XMLHttpRequest.prototype.open = function (_method, url) {
      const op = opFor(url);
      if (op) xhrOps.set(this, op);
      else xhrOps.delete(this);
      if (prunes(url)) xhrUrls.set(this, String(url));
      else xhrUrls.delete(this);
      return open.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function () {
      const url = xhrUrls.get(this);
      if (url) prunesXhr(this, url);
      const op = xhrOps.get(this);
      if (op) {
        loading(op);
        this.addEventListener(
          "load",
          () => {
            if (this.status < 200 || this.status >= 300) return;
            let body = null;
            try {
              if (this.responseType === "" || this.responseType === "text") body = this.responseText;
              else if (this.responseType === "json") body = JSON.stringify(this.response);
            } catch (_) {
              body = null;
            }
            if (body) post(op, body);
          },
          { once: true }
        );
      }
      return send.apply(this, arguments);
    };
  }

  /// Serves a finished request's text pruned, read once per request, through
  /// the instance's own `responseText`/`response`. A list that hasn't
  /// arrived yet leaves the request as it came: XHR can't wait for it.
  function prunesXhr(xhr, url) {
    const proto = XMLHttpRequest.prototype;
    const text = Object.getOwnPropertyDescriptor(proto, "responseText");
    const response = Object.getOwnPropertyDescriptor(proto, "response");
    if (!text || !text.get || !response || !response.get) return;
    let memo = null;
    const finished = () => {
      if (xhr.readyState !== 4 || xhr.status < 200 || xhr.status >= 300) return null;
      if (memo === null) {
        let raw = null;
        try {
          raw = text.get.call(xhr);
        } catch (_) {
          raw = null;
        }
        memo = { raw, body: raw ? pruned(url, raw) : raw };
      }
      return memo;
    };
    Object.defineProperty(xhr, "responseText", {
      configurable: true,
      get() {
        const done = (xhr.responseType === "" || xhr.responseType === "text") && finished();
        return done ? done.body : text.get.call(xhr);
      },
    });
    Object.defineProperty(xhr, "response", {
      configurable: true,
      get() {
        const type = xhr.responseType;
        if (type !== "" && type !== "text" && type !== "json") return response.get.call(xhr);
        if (type === "json") {
          const original = response.get.call(xhr);
          if (xhr.readyState !== 4 || !original || !ai.listed.size) return original;
          if (memo === null) {
            const input = JSON.stringify(original);
            const body = pruned(url, input);
            memo = { json: body !== input ? JSON.parse(body) : original };
          }
          return memo.json;
        }
        const done = finished();
        return done ? done.body : response.get.call(xhr);
      },
    });
  }

  /// A response carrying `body` in place of the one X fetched, with the same
  /// status and headers, less those that described the original bytes.
  function rebuilt(res, body) {
    const headers = new Headers(res.headers);
    headers.delete("content-length");
    headers.delete("content-encoding");
    return new Response(body, { status: res.status, statusText: res.statusText, headers });
  }

  /// X's web app fetches its timelines. A JSON timeline reaches X only once
  /// its body has been read here and handed on, so its posts are known
  /// before X can render them; X reads the whole body before parsing it
  /// anyway. Anything streamed is only watched, never held back.
  function hookFetch() {
    const origFetch = window.fetch;
    window.fetch = function (input) {
      const url =
        typeof input === "string" ? input : input instanceof URL ? input.href : input && input.url;
      const op = opFor(url);
      if (op) loading(op);
      const pending = origFetch.apply(this, arguments);
      const pruning = prunes(url);
      if (!op && !pruning) return pending;
      return pending.then((res) => {
        const json = /json/i.test(res.headers.get("content-type") || "");
        let read = null;
        try {
          if (res.ok) {
            const listed = pruning && json ? listReady() : Promise.resolve();
            read = Promise.all([res.clone().text(), listed])
              .then(([raw]) => {
                const body = pruning ? pruned(url, raw) : raw;
                if (op && body) post(op, body);
                return body !== raw ? rebuilt(res, body) : res;
              })
              .catch(() => res);
          }
        } catch (_) {
          read = null;
        }
        return read && json ? read : res;
      });
    };
  }

  /// `window.__unrager_status()` in the page console shows what the filter
  /// did on this tab.
  function exposeStatus() {
    let status = { loaded: false };
    window.addEventListener("message", (e) => {
      const d = e.data;
      if (e.source === window && d && d.source === "unrager-content" && d.type === "status") {
        status = d.status;
      }
    });
    window.__unrager_status = () => status;
  }

  /// The rows of X's virtualized timeline list. X measures a row in the
  /// commit that adds it and keeps that height, so a post the content script
  /// hides after that measurement, and whose row leaves view before X looks
  /// again, leaves a blank stretch. The content script asks for the row to be
  /// measured again once it hides or shows a post, and X's own measurement is
  /// corrected when the row is already marked.
  const ROW = "main li[data-index]";
  const ROW_ITEM = "li[data-index]";
  const POST = ':is([role="link"], [role="article"])[data-href*="/status/"]';
  const MAX_KEYS = 4000;
  const bound = { list: null, virt: null };
  const keys = new Map();

  function postsOf(row) {
    return [...row.querySelectorAll(POST)].filter((post) => !post.parentElement.closest(POST));
  }

  function postId(post) {
    const m = /\/status\/(\d+)/.exec(post.dataset.href || "");
    return m ? m[1] : null;
  }

  function rowAt(index) {
    if (!bound.list) return null;
    return bound.list.querySelector(`:scope > li[data-index="${index}"]`);
  }

  function itemKey(virt, index) {
    try {
      return String(virt.options.getItemKey(index));
    } catch (_) {
      return null;
    }
  }

  /// Remembers which list item a post's row is, so a verdict that arrives
  /// after the row has been unmounted can still correct its height.
  function learn(row, virt) {
    const key = itemKey(virt, Number(row.dataset.index));
    if (!key) return;
    for (const post of postsOf(row)) {
      const id = postId(post);
      if (!id) continue;
      keys.delete(id);
      keys.set(id, key);
    }
    while (keys.size > MAX_KEYS) keys.delete(keys.keys().next().value);
  }

  function learnAll() {
    if (!bound.list || !bound.virt) return;
    for (const row of bound.list.children) {
      if (row instanceof Element && row.matches(ROW_ITEM)) learn(row, bound.virt);
    }
  }

  /// Finds X's virtualizer through the list's React fiber. X's list is a
  /// fork of TanStack Virtual, whose `resizeItem(index, height)` is what a
  /// measurement ends in; wrapping it keeps a marked row from being cached
  /// at its unmarked height even when X measured it first.
  function virtualizerOf(list) {
    const fiberKey = Object.keys(list).find((k) => k.startsWith("__reactFiber$"));
    let fiber = fiberKey && list[fiberKey];
    while (fiber && !(fiber.memoizedProps && fiber.memoizedProps.virtualizer)) fiber = fiber.return;
    return fiber ? fiber.memoizedProps.virtualizer : null;
  }

  function wrap(virt, list) {
    if (!virt || virt.__unragerList === list) return;
    virt.__unragerList = list;
    const resize = virt.resizeItem;
    if (typeof resize !== "function") return;
    virt.resizeItem = function (index, size) {
      const row = rowAt(index);
      if (row && !row.hasAttribute("data-unrager-folding")) {
        const marked =
          row.matches('[data-unrager="hidden"], [data-unrager="held"]') ||
          !!row.querySelector('[data-unrager="hidden"], [data-unrager="held"]');
        if (marked) size = row.offsetHeight;
      }
      return resize.apply(this, arguments);
    };
  }

  function bind(refresh = false) {
    if (bound.list && bound.virt && bound.list.isConnected) {
      if (!refresh) return bound.virt;
      const virt = virtualizerOf(bound.list);
      if (virt && virt !== bound.virt) {
        bound.virt = virt;
        wrap(virt, bound.list);
        learnAll();
      }
      return bound.virt;
    }
    const first = document.querySelector(ROW);
    const list = first && first.parentElement;
    if (!list) return null;
    const virt = virtualizerOf(list);
    if (!virt) return null;
    bound.list = list;
    bound.virt = virt;
    wrap(virt, list);
    learnAll();
    return virt;
  }

  /// Puts one row's real height back into X's list. `index` is the row the
  /// content script saw; without one, the post's last row is looked up by its
  /// item key, which survives rows unmounting and the list reordering.
  function resizeRow(request) {
    const virt = bind(true);
    if (!virt) return;
    let index = Number.isInteger(request.index) ? request.index : -1;
    if (index < 0) {
      const id = request.id === null || request.id === undefined ? null : String(request.id);
      if (!id) return;
      learnAll();
      const key = keys.get(id);
      const measurements = virt.getMeasurements();
      const match = key === undefined
        ? measurements.find((m) => m && String(m.key).includes(id))
        : measurements.find((m) => m && String(m.key) === key);
      if (!match) return;
      index = match.index;
    }
    const row = rowAt(index);
    const height = row
      ? row.offsetHeight
      : Number.isFinite(request.height)
        ? request.height
        : request.hidden
          ? 1
          : null;
    if (height === null) return;
    try {
      virt.resizeItem(index, height);
    } catch (_) {}
  }

  function onRowSize(e) {
    if (typeof e.detail !== "string") return;
    let request;
    try {
      request = JSON.parse(e.detail);
    } catch (_) {
      return;
    }
    if (request && typeof request === "object") resizeRow(request);
  }

  /// Learns each row as X adds or fills it, then answers the content script's
  /// `unrager:rowsize` events.
  function hookRows() {
    new MutationObserver((mutations) => {
      for (const m of mutations) {
        for (const node of m.addedNodes) {
          if (!(node instanceof Element)) continue;
          const row = node.matches(ROW_ITEM) ? node : node.closest(ROW_ITEM);
          const rows = row ? [row] : [...node.querySelectorAll(ROW_ITEM)];
          if (!rows.length) continue;
          const virt = bind();
          if (!virt || !bound.list) continue;
          for (const added of rows) if (bound.list.contains(added)) learn(added, virt);
        }
      }
    }).observe(document, { childList: true, subtree: true });
    document.addEventListener("unrager:rowsize", onRowSize);
  }

  hookList();
  hookXhr();
  hookFetch();
  exposeStatus();
  hookRows();
})();
