/* Chunk loader for the split build (scripts/build-dash.mjs puts this at the top of core).
   A moved function's stand-in calls __dd.run(chunk, name, this, args): if the chunk has run, the
   real function (which replaced the stand-in globally) is called right away; otherwise the chunk is
   loaded and the call runs as soon as it arrives, in the order calls were made. A tab that's waiting
   on a chunk shows a small skeleton instead of a blank page. Chunks also load one by one when the
   page is idle, so later tabs open instantly. */
const __dd = (() => {
  const A = window.__ddA || { chunks: {}, idle: [] };
  A.calls = []; // which stand-ins had to load their chunk (handy when checking what the first load pulls in)
  const st = {};
  const css = () => A.cssReady || Promise.resolve();
  function inject(n, tries) {
    return new Promise((res, rej) => {
      const s = document.createElement("script");
      s.src = A.chunks[n]; s.async = false;
      s.onload = res;
      s.onerror = () => { s.remove(); if (tries > 0) setTimeout(() => inject(n, tries - 1).then(res, rej), 800); else rej(new Error("Digital Dash couldn't load " + n)); };
      document.head.appendChild(s);
    });
  }
  function load(n) {
    let c = st[n];
    if (!c) {
      c = st[n] = { done: false };
      c.p = Promise.all([css(), ...((A.deps || {})[n] || []).map(load)]).then(() => inject(n, 1)).then(() => { c.done = true; }, (e) => {
        delete st[n];
        /* a new version was deployed while this page was open and its old files are gone: reload once */
        try { const t = +sessionStorage.getItem("dd.reloaded") || 0; if (navigator.onLine && Date.now() - t > 60000) { sessionStorage.setItem("dd.reloaded", String(Date.now())); location.reload(); } } catch (x) {}
        throw e;
      });
    }
    return c.p;
  }
  let waiting = 0;
  function busy(p) {
    const v = document.querySelector(".view.on");
    if (v && v.id !== "v-focus") v.classList.add("dd-wait");
    waiting++;
    const end = () => { if (--waiting <= 0) { waiting = 0; document.querySelectorAll(".dd-wait").forEach((x) => x.classList.remove("dd-wait")); } };
    p.then(end, end);
  }
  function run(n, name, self, args) {
    const c = st[n];
    if (c && c.done) return window[name].apply(self, args);
    const p = load(n);
    if (A.calls.length < 50) A.calls.push(name);
    busy(p);
    p.then(() => window[name].apply(self, args)).catch((e) => console.error(e));
  }
  /* idle preload, one chunk at a time */
  const idle = window.requestIdleCallback ? (f) => requestIdleCallback(f, { timeout: 3000 }) : (f) => setTimeout(f, 200);
  function next(i) { if (i >= A.idle.length) return; idle(() => load(A.idle[i]).catch(() => {}).then(() => next(i + 1))); }
  const startIdle = () => setTimeout(() => next(0), 1500);
  if (document.readyState === "complete") startIdle(); else addEventListener("load", startIdle, { once: true });
  return { run, load, loaded: (n) => !!(st[n] && st[n].done) };
})();
