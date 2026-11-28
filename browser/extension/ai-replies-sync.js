/// Hands the AI reply list to `page-hook.js` in the page's world as soon as
/// a page starts, from what the extension last fetched, and asks the
/// background worker for a fresh copy when that is older than `STALE_MS`.
(() => {
  const KEY = "aiReplies";
  const STALE_MS = 30 * 60 * 1000;

  const idsOf = (saved) => (saved && Array.isArray(saved.ids) ? saved.ids : []);

  const handOver = (ids) =>
    document.dispatchEvent(new CustomEvent("unrager:ai-replies", { detail: JSON.stringify(ids) }));

  chrome.storage.local.get(KEY).then(
    (stored) => {
      const saved = stored[KEY];
      handOver(idsOf(saved));
      if (!saved || !(Date.now() - saved.fetchedAt < STALE_MS)) {
        chrome.runtime.sendMessage({ type: "aiReplies" }).catch(() => {});
      }
    },
    () => handOver([])
  );

  chrome.storage.onChanged.addListener((changes, area) => {
    if (area === "local" && changes[KEY]) handOver(idsOf(changes[KEY].newValue));
  });
})();
