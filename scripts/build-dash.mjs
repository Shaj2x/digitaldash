// Splits dist/digital-dash.html into a small first load plus files that load when needed.
// public/digital-dash.html stays the single source file; this only rewrites the copy in dist/.
//
// What it does:
//  - The app's script becomes one shared global scope. Code the Focus tab needs ships in "core";
//    feature code (money, health, AI, rooms, cards, silk, sounds, planner, command bar ...) moves to
//    chunk files. In core each moved function is a small stand-in that loads its chunk the first
//    time it's called, then runs the real function. Chunks are preloaded when the page is idle.
//  - A function only moves if every use of it outside its chunk is a plain call whose result isn't
//    used (or an event listener / timer callback), so a stand-in can always answer later.
//    Constants and variables only move if nothing outside the chunk touches them.
//  - CSS: the rules the first screen needs stay inline; the full stylesheet loads without blocking
//    and has to arrive before any script runs, so nothing is ever drawn unstyled after start.
//  - Every file gets a content hash in its name (cached for a year), and the service worker is
//    rewritten to precache exactly this build's files under a new cache name.
import { readFileSync, writeFileSync, mkdirSync, rmSync } from "node:fs";
import { createHash } from "node:crypto";
import * as acorn from "acorn";
import * as walk from "acorn-walk";
import { minify } from "terser";

const DIST = "dist", PAGE = `${DIST}/digital-dash.html`, ASSETS = "digital-dash-assets";
const hash = (s) => createHash("sha256").update(s).digest("hex").slice(0, 10);

/* ---------- which code goes where ---------- */
// Names are matched against these in order; anything unmatched stays in core.
const CHUNKS = [
  ["silk", /^(silk[A-Z]\w*|SILK_\w+|liveScene|LV|SK|liveSize|liveParts|liveDraw|liveFrame|liveStart|liveStop)$/],
  ["music", /^(jb[A-Z]\w*|JB(S|_MIXES)?|PROGS|PENTA|MUS|rnd|mus[A-Z]\w*|noiseBuf|eventBuf|mtof|ienv|iosc|ilp|INST|playMelody|MELO(_IDS)?|tone|tsS|tsPlay|TS_FX|TS_LEN|TSND)$/],
  ["money", /^(totals|fillCats|acctRows|MASK(_SHORT)?|curSymbol|growth|fmtPct|setPrivacy|lastNw|renderMoney|renderChart|drawChart|SPC|SPI|SP_GUESS|spGuess|spWk|spKind|spCat|spCatTouched|spMask|spWeek|spCats|renderSpend|spAlertCheck|spAdd|goalCurrent|renderGoals)$/],
  ["health", /^(gym[A-Z]\w*|GYM_\w+|gymS|hlTab|restT|foodDay|foodEdit|gNum|e1rm|setCounts|fmtW|restStart|restTick|renderGym|MEALS|food[A-Z]\w*|foodS|fNum|r1|mealGuess|renderMeals|MUSCLES|plate[A-Z]\w*|niceTicks|compact|lineChart|ACTS|BMI_CATS|body[A-Z]\w*|kj|SPLIT_\w+|DOW|split[A-Z]\w*|tplById|spDraft|spOpenTpl|spTpl|spNewTpl|setHealthTab|renderHealth)$/],
  ["ai", /^(ai[A-Z]\w*|AI(_\w+)?|hm2|addMin|SPARK_ICON)$/],
  ["rooms", /^(rm[A-Z]\w*|RM(K|_\w+)?|fr[A-Z]\w*|FR(_MSG)?|acProf\w*|acUnCheck)$/],
  ["share", /^(rc[A-Z]\w*|RC(_\w+)?|recapOpen|T_|wkTip|tipTarget|tipAt)$/],
  ["cmd", /^(parseWhen|parseRepeat|addParsedTask|parseTask|fuzzy|IC|whenText|cmd[A-Z]\w*|startAdHoc|WDAYS|MONTHS)$/],
  ["planner", /^(wp[A-Z]\w*|WP_\w+|renderPlan|shop[A-Z]\w*|SHOP_\w+|renderShop|gc[A-Z]\w*|GC_\w+|crsMode|gPct|fmtPctG|gradeCalc|mr[YM]|monthStats|renderMonthRev|renderWeek|focusHeatmap|courseBreakdown|weekStats|deltaHtml|barChart|renderWgrid|wgMin|WG_PX|CAL_SLOTS|calColor|icsUnesc|tzOffset|icsDate|parseICS|expandICS|importICS|importFromUrl)$/],
  ["pad", /^(pad[A-Z]\w*|PAD_\w+|PG|ckm|CK_RE|renderPad|renderPadFloat)$/],
  ["themes", /^(vibe[A-Z]\w*|VIBE_\w+|VP|preset[A-Z]\w*|PRESET_KEYS|copyImg|savePreset|applyPreset|markPresets|FEAT|renderFeat|applyFeat|renderPresets|hvSet|hvSame|renderHover|hvDemoPulse|buildThemes|ensureThemes|themesBuilt|buildSkins|buildSchemeEditor|fitFontPreviews|lookShare|lookCode)$/],
  ["spotify", /^(np[A-Z]\w*|NP(_ICON)?|SP_TOKEN|SPK|SP_SCOPE|b64url|lf[A-Z]\w*|LF|isle[A-Z]\w*|spS|mmss)$/],
  ["tour", /^(TOUR|tourStep|tourOpen|tourRender|tourClose|loadDemo|removeDemo|newsOpen|newsGo)$/],
  ["extras", /^(ctRender|acRenderDlg|renderTimerEdit|renderGoalDlg|archRender|trRender|ddImport|wCfgForm|lookRead)$/],
];
// Loaded in this order when the page is idle
const IDLE_ORDER = ["extras", "pad", "planner", "cmd", "money", "health", "music", "themes", "share", "spotify", "silk", "ai", "rooms", "tour"];
// Tabs whose content a chunk draws: switching to them while it loads shows a skeleton
const chunkOfName = (n) => (CHUNKS.find(([, re]) => re.test(n)) || [])[0];

/* ---------- read the page ---------- */
let html = readFileSync(PAGE, "utf8");
const MARK = '\n(function(){\n"use strict";';
const sA = html.indexOf(MARK), sOpen = html.lastIndexOf("<script>", sA), sB = html.indexOf("</script>", sA);
if (sA < 0 || sOpen < 0 || sB < 0) throw new Error("build-dash: main script not found");
const src = html.slice(sA, sB);
const ast = acorn.parse(src, { ecmaVersion: "latest" });
const iife = ast.body.find((s) => s.type === "ExpressionStatement");
const body = iife.expression.callee.body.body;
if (body[0].type !== "ExpressionStatement" || body[0].directive !== "use strict") throw new Error("build-dash: expected \"use strict\"");
const stmts = body.slice(1).map((s, i) => {
  const defs = [];
  if (s.type === "FunctionDeclaration" || s.type === "ClassDeclaration") defs.push(s.id.name);
  if (s.type === "VariableDeclaration") s.declarations.forEach((d) => {
    const add = (p) => { if (!p) return; if (p.type === "Identifier") defs.push(p.name); else if (p.type === "ObjectPattern") p.properties.forEach((q) => add(q.value || q.argument)); else if (p.type === "ArrayPattern") p.elements.forEach(add); else if (p.type === "AssignmentPattern") add(p.left); else if (p.type === "RestElement") add(p.argument); };
    add(d.id);
  });
  return { i, s, defs, code: src.slice(s.start, s.end) };
});
const TOP = new Map(); stmts.forEach((o) => o.defs.forEach((n) => TOP.set(n, o)));

/* every reference to a top-level name: who uses it, and how (a call whose result is thrown away,
   a callback handed to the browser, typeof, or anything else) */
const CB_FNS = /^(addEventListener|removeEventListener|setTimeout|setInterval|requestAnimationFrame|requestIdleCallback|queueMicrotask|forEach)$/;
function useKind(anc) {
  const n = anc[anc.length - 1], p = anc[anc.length - 2];
  if (p && p.type === "UnaryExpression" && p.operator === "typeof") return "typeof";
  if (p && p.type === "CallExpression" && p.arguments.includes(n)) {
    const c = p.callee, nm = c.type === "MemberExpression" ? (!c.computed && c.property.name) : c.type === "Identifier" ? c.name : "";
    if (nm && CB_FNS.test(nm)) return "cb";
    return "value";
  }
  if (p && p.type === "CallExpression" && p.callee === n) {
    // walk up through places where the call's value is thrown away
    let k = anc.length - 2;
    for (;;) {
      const cur = anc[k], up = anc[k - 1];
      if (!up) return "used";
      if (up.type === "ExpressionStatement") return "call";
      if (up.type === "LogicalExpression" && up.right === cur) { k--; continue; }
      if (up.type === "ConditionalExpression" && up.test !== cur) { k--; continue; }
      if (up.type === "SequenceExpression") { if (up.expressions[up.expressions.length - 1] !== cur) return "call"; k--; continue; }
      if (up.type === "UnaryExpression" && up.operator === "void") return "call";
      if (up.type === "ArrowFunctionExpression" && up.body === cur) {
        const call = anc[k - 2];
        if (call && call.type === "CallExpression" && call.arguments.includes(up)) {
          const c = call.callee, nm = c.type === "MemberExpression" ? (!c.computed && c.property.name) : c.type === "Identifier" ? c.name : "";
          if (nm && CB_FNS.test(nm)) return "call";
        }
        return "used";
      }
      return "used";
    }
  }
  return "value";
}
stmts.forEach((o) => {
  o.refs = []; // {name, kind, now}
  const root = o.s.type === "FunctionDeclaration" ? o.s.body : o.s;
  walk.fullAncestor(root, (n, _st, anc) => {
    if (n.type !== "Identifier" || !TOP.has(n.name)) return;
    const p = anc[anc.length - 2];
    if (p && p.type === "MemberExpression" && p.property === n && !p.computed) return;
    if (p && (p.type === "Property" || p.type === "PropertyDefinition" || p.type === "MethodDefinition") && p.key === n && !p.computed && !p.shorthand) return;
    if (p && (p.type === "LabeledStatement" || p.type === "BreakStatement" || p.type === "ContinueStatement")) return;
    const inFn = anc.slice(0, -1).some((x) => /Function/.test(x.type));
    o.refs.push({ name: n.name, kind: useKind(anc), now: !inFn && o.s.type !== "FunctionDeclaration" });
  });
});

/* ---------- assign, then pull back into core whatever isn't safe to load late ---------- */
const unit = new Map(); // stmt index -> chunk name | "core"
stmts.forEach((o) => {
  let u = "core";
  if (o.s.type === "FunctionDeclaration") u = chunkOfName(o.defs[0]) || "core";
  else if (o.s.type === "VariableDeclaration" && o.defs.length) {
    const cs = new Set(o.defs.map((n) => chunkOfName(n) || "core"));
    u = cs.size === 1 ? [...cs][0] : "core";
  }
  unit.set(o.i, u);
});
const why = new Map();
const deps = new Map(); // chunk -> chunks it calls into and needs answers from (loaded before it)
for (let changed = true; changed;) {
  deps.clear();
  changed = false;
  const unitOf = (name) => unit.get(TOP.get(name).i);
  stmts.forEach((o) => {
    const u = unit.get(o.i);
    if (u === "core") return;
    const isFn = o.s.type === "FunctionDeclaration";
    // uses from other units
    for (const t of stmts) {
      const tu = unit.get(t.i);
      if (tu === u) continue;
      for (const r of t.refs) {
        if (!o.defs.includes(r.name)) continue;
        const ok = isFn && (r.kind === "call" || r.kind === "cb" || r.kind === "typeof");
        if (!ok && tu !== "core" && !r.now) { if (!deps.has(tu)) deps.set(tu, new Set()); deps.get(tu).add(u); continue; }
        if (!ok) { unit.set(o.i, "core"); why.set(o.defs[0], `${r.kind} use in ${tu}:${t.defs[0] || "(statement)"}`); changed = true; return; }
      }
    }
    // a chunk's own load-time code may only touch core or itself
    if (!isFn) for (const r of o.refs) if (r.now && unitOf(r.name) !== "core" && unitOf(r.name) !== u) { unit.set(o.i, "core"); why.set(o.defs[0], `needs ${r.name} at load`); changed = true; return; }
  });
}

/* chunks that need each other are merged, so every chunk's dependencies can load before it */
{
  const names = [...new Set([...unit.values()].filter((u) => u !== "core"))];
  const reach = (a) => { const seen = new Set(), q = [a]; while (q.length) { const x = q.pop(); for (const y of deps.get(x) || []) if (!seen.has(y)) { seen.add(y); q.push(y); } } return seen; };
  const R = new Map(names.map((n) => [n, reach(n)]));
  const rename = new Map();
  for (const a of names) for (const b of names) if (a < b && R.get(a).has(b) && R.get(b).has(a)) {
    const ra = rename.get(a) || a, rb = rename.get(b) || b;
    if (ra !== rb) { const m = [ra, rb].sort().join("-"); for (const [k, v] of [...rename]) if (v === ra || v === rb) rename.set(k, m); rename.set(a, m); rename.set(b, m); }
  }
  if (rename.size) {
    unit.forEach((u, i) => { if (rename.has(u)) unit.set(i, rename.get(u)); });
    const nd = new Map();
    deps.forEach((set, k) => { const kk = rename.get(k) || k; if (!nd.has(kk)) nd.set(kk, new Set()); set.forEach((v) => { const vv = rename.get(v) || v; if (vv !== kk) nd.get(kk).add(vv); }); });
    deps.clear(); nd.forEach((v, k) => deps.set(k, v));
  }
}

/* ---------- emit JS ---------- */
const chunkNames = [...new Set([...unit.values()].filter((u) => u !== "core"))];
const stubs = [];
stmts.forEach((o) => { const u = unit.get(o.i); if (u !== "core" && o.s.type === "FunctionDeclaration") stubs.push(`function ${o.defs[0]}(){return __dd.run(${JSON.stringify(u)},${JSON.stringify(o.defs[0])},this,arguments)}`); });
const RUNTIME = readFileSync(new URL("./dash-runtime.js", import.meta.url), "utf8");
const coreSrc = `"use strict";\n${RUNTIME}\n${stubs.join("\n")}\n` + stmts.filter((o) => unit.get(o.i) === "core").map((o) => o.code).join("\n") +
  /* reveal the Focus page in its final layout: after this turn's timers (the install card) and once the
     theme's fonts are in (capped), so nothing moves after it's shown */
  `\nsetTimeout(()=>{const go=()=>document.documentElement.classList.add("dd-ready");Promise.race([Promise.all([...fontCss.values()]).then(()=>document.fonts.ready),new Promise(r=>setTimeout(r,1500))]).then(()=>setTimeout(go,0),go);},0);`;
const chunkSrc = Object.fromEntries(chunkNames.map((c) => [c, `"use strict";\n` + stmts.filter((o) => unit.get(o.i) === c).map((o) => o.code).join("\n")]));

const TERSER = { ecma: 2020, compress: { passes: 1 }, mangle: true, format: { comments: false } };
async function min(code, name) {
  const r = await minify(code, TERSER);
  if (!r.code) throw new Error("build-dash: minify failed for " + name);
  return r.code;
}
rmSync(`${DIST}/${ASSETS}`, { recursive: true, force: true });
mkdirSync(`${DIST}/${ASSETS}`, { recursive: true });
const files = {}; // logical name -> public path
const sizes = {};
function emit(name, ext, code) {
  const p = `/${ASSETS}/${name}.${hash(code)}.${ext}`;
  writeFileSync(DIST + p, code);
  files[name + "." + ext] = p; sizes[name + "." + ext] = code.length;
  return p;
}
const chunkPaths = {};
for (const c of chunkNames) chunkPaths[c] = emit(c, "js", await min(chunkSrc[c], c));
const corePath = emit("core", "js", await min(coreSrc, "core"));

/* ---------- CSS: critical inline, full sheet deferred ---------- */
const stA = html.indexOf("<style>"), stB = html.indexOf("</style>", stA);
const css = html.slice(stA + 7, stB);
const cssPath = emit("app", "css", css);
// Critical CSS only has to draw the page before any script runs (scripts start once the full sheet
// has loaded, and the inline copy is removed then). So it's the rules for the static markup of the
// first screen, plus classes the theme snapshot can put on <html>.
const bodyA = html.indexOf("<body>"), markup = html.slice(bodyA, sOpen);
const DEFER_VIEWS = ["v-friends", "v-tasks", "v-calendar", "v-money", "v-health", "v-themes", "v-settings"];
function ranges(re, tag) {
  const out = [];
  for (const m of markup.matchAll(re)) {
    let depth = 0, k = m.index;
    const tre = new RegExp(`<(/?)${tag}\\b`, "g"); tre.lastIndex = k;
    for (let t; (t = tre.exec(markup));) { depth += t[1] ? -1 : 1; if (!depth) { out.push([k, t.index]); break; } }
  }
  return out;
}
const hidden = [
  ...ranges(new RegExp(`<section[^>]*id="(${DEFER_VIEWS.join("|")})"`, "g"), "section"),
  ...ranges(/<dialog\b(?![^>]*id="tour")/g, "dialog"), // the welcome tour can open before any script, so it's styled up front
].sort((a, b) => a[0] - b[0]);
let visibleMarkup = "", at = 0;
for (const [a, b] of hidden) { if (a < at) continue; visibleMarkup += markup.slice(at, a); at = b; }
visibleMarkup += markup.slice(at);
const firstTokens = new Set();
const addWords = (t) => { for (const m of t.matchAll(/[A-Za-z_][\w-]*/g)) firstTokens.add(m[0]); };
for (const m of visibleMarkup.matchAll(/\b(?:class|id)="([^"]*)"/g)) m[1].split(/\s+/).forEach((x) => x && firstTokens.add(x));
for (const m of coreSrc.matchAll(/classList\.(?:add|toggle)\("([\w-]+)"/g)) firstTokens.add(m[1]);
// tiny CSS reader: top-level rules and @-blocks, recursing into @media/@supports/@container/@layer
function parseCss(t) {
  const out = []; let i = 0;
  const skipWs = () => { for (;;) { while (i < t.length && /\s/.test(t[i])) i++; if (t.startsWith("/*", i)) { const e = t.indexOf("*/", i + 2); i = e < 0 ? t.length : e + 2; } else break; } };
  const block = () => { // t[i] === "{": returns [start,end) of the contents
    let d = 0, s = i + 1;
    for (; i < t.length; i++) {
      const ch = t[i];
      if (ch === '"' || ch === "'") { const q = ch; i++; while (i < t.length && t[i] !== q) { if (t[i] === "\\") i++; i++; } continue; }
      if (t.startsWith("/*", i)) { const e = t.indexOf("*/", i + 2); i = e < 0 ? t.length : e + 1; continue; }
      if (ch === "{") d++; else if (ch === "}") { d--; if (!d) { i++; return [s, i - 1]; } }
    }
    throw new Error("build-dash: unbalanced CSS");
  };
  while (skipWs(), i < t.length) {
    const s = i;
    while (i < t.length && t[i] !== "{" && t[i] !== ";") { if (t.startsWith("/*", i)) { const e = t.indexOf("*/", i + 2); i = e + 2; continue; } if (t[i] === '"' || t[i] === "'") { const q = t[i]; i++; while (t[i] !== q) { if (t[i] === "\\") i++; i++; } } i++; }
    const pre = t.slice(s, i).trim();
    if (t[i] === ";") { i++; out.push({ raw: pre + ";" }); continue; }
    const [a, b] = block();
    if (/^@(media|supports|container|layer)\b/.test(pre)) out.push({ at: pre, kids: parseCss(t.slice(a, b)) });
    else if (pre.startsWith("@")) out.push({ raw: `${pre}{${t.slice(a, b)}}` });
    else out.push({ sel: pre, body: t.slice(a, b) });
  }
  return out;
}
function needed(sel) {
  // drop functional pseudo-classes (their insides don't have to exist), then every class/id left must be able to show up
  const s = sel.replace(/:(not|is|where|has|nth-[a-z-]+)\((?:[^()]|\([^()]*\))*\)/g, "").replace(/\[[^\]]*\]/g, "");
  const toks = [...s.matchAll(/[.#](-?[A-Za-z_][\w-]*)/g)].map((m) => m[1]);
  return toks.every((x) => firstTokens.has(x));
}
function emitCss(list) {
  let o = "";
  for (const r of list) {
    if (r.raw) { o += r.raw; continue; }
    if (r.kids) { const k = emitCss(r.kids); if (k) o += `${r.at}{${k}}`; continue; }
    const sels = r.sel.split(/,(?![^()]*\))/).map((x) => x.trim()).filter(needed);
    if (sels.length) o += `${sels.join(",")}{${r.body.trim()}}`;
  }
  return o;
}
const critical = emitCss(parseCss(css)).replace(/\s*\n\s*/g, "\n");

/* ---------- write the page ---------- */
const i18n = readFileSync(`${DIST}/i18n/i18n.js`, "utf8");
const idleOrder = [...new Set(IDLE_ORDER.map((c) => chunkNames.find((n) => n.split("-").includes(c))).filter(Boolean))];
const A = { css: cssPath, chunks: chunkPaths, deps: Object.fromEntries([...deps].filter(([k, v]) => chunkPaths[k] && v.size).map(([k, v]) => [k, [...v]])), idle: idleOrder };
const SKELETON = `html:not(.dd-ready) #v-focus>:not(#greet):not(.dd-sk-stage){visibility:hidden}html:not(.dd-ready) #v-focus{position:relative}html:not(.dd-ready) #v-focus>.dd-sk-stage{display:block;visibility:visible;position:absolute;left:0;right:0;margin-top:24px;height:min(50vh,430px);padding-inline:inherit;box-sizing:border-box}html:not(.dd-ready) #v-focus>.dd-sk-stage::before{content:"";display:block;height:100%;border-radius:22px;background:linear-gradient(90deg,transparent 0 35%,color-mix(in srgb,var(--card-ink,#fff) 6%,transparent) 50%,transparent 65% 100%) 0 0/300% 100% no-repeat,var(--card,#111);animation:dd-sk1 1.2s linear infinite}@keyframes dd-sk1{from{background-position:100% 0,0 0}to{background-position:0 0,0 0}}@media (prefers-reduced-motion:reduce){html:not(.dd-ready) #v-focus>.dd-sk-stage::before{animation:none}}.view.dd-wait{position:relative;min-height:240px}.view.dd-wait>*{opacity:0;transition:opacity 0s .12s}.view.dd-wait::before{content:"";position:absolute;left:0;right:0;top:4px;height:200px;opacity:0;animation:dd-sk-in .2s .12s forwards,dd-sk 1.2s .12s linear infinite;border-radius:var(--r,14px);background:linear-gradient(90deg,transparent 0 35%,color-mix(in srgb,var(--ink,#fff) 9%,transparent) 50%,transparent 65% 100%) 0 0/300% 100% no-repeat,linear-gradient(color-mix(in srgb,var(--ink,#fff) 8%,transparent) 0 0) 0 0/38% 30px no-repeat,linear-gradient(color-mix(in srgb,var(--ink,#fff) 6%,transparent) 0 0) 0 52px/100% 56px no-repeat,linear-gradient(color-mix(in srgb,var(--ink,#fff) 6%,transparent) 0 0) 0 120px/100% 56px no-repeat}@keyframes dd-sk-in{to{opacity:1}}@keyframes dd-sk{from{background-position:100% 0,0 0,0 52px,0 120px}to{background-position:0 0,0 0,0 52px,0 120px}}@media (prefers-reduced-motion:reduce){.view.dd-wait::before{animation:dd-sk-in .2s .12s forwards}}`;
// The full stylesheet and core start downloading right after the first paint (and, on a first visit,
// once the welcome logo is in), so the first screen never shares a slow connection with script.
const head = `<script>window.__ddA=${JSON.stringify(A)};(function(A){var done;A.cssReady=new Promise(function(r){done=r});A.start=function(){if(A.started)return;A.started=1;var l=document.createElement("link");l.rel="stylesheet";l.href=A.css;l.onload=function(){var c=document.getElementById("dd-critical");if(c)c.remove();done()};l.onerror=done;setTimeout(done,8000);document.head.appendChild(l)}})(__ddA)</script>`;
let out = html.slice(0, sOpen) + `<script>(function(A){A.cssReady.then(function(){var s=document.createElement("script");s.src=${JSON.stringify(corePath)};s.async=false;document.body.appendChild(s)});var go=function(){setTimeout(A.start,0)};setTimeout(A.start,1500);var P=window.PerformanceObserver;if(P&&(P.supportedEntryTypes||[]).indexOf("largest-contentful-paint")>=0)new P(function(l){l.getEntries().forEach(function(e){if(!window.__ddTourEarly||(e.element&&e.element.classList.contains("tour-logo")))go()})}).observe({type:"largest-contentful-paint",buffered:true});else requestAnimationFrame(function(){requestAnimationFrame(go)})})(__ddA)</script>` + html.slice(sB + "</script>".length);
out = out.replace(html.slice(stA, stB + 8), `<style id="dd-critical">${critical}</style>\n<style>${SKELETON}</style>\n${head}\n<noscript><link rel="stylesheet" href="${cssPath}"></noscript>`);
{ const fa = out.indexOf("<script>/* fonts for the saved theme only"), fb = out.indexOf("</script>", fa);
  if (fa < 0) throw new Error("build-dash: fonts script not found");
  out = out.slice(0, fa) + out.slice(fb + 9); }
if (!out.includes('<script src="/i18n/i18n.js"></script>')) throw new Error("build-dash: i18n tag not found");
out = out.replace('<script src="/i18n/i18n.js"></script>', () => `<script>${i18n.replace(/<\/script/gi, "<\\/script")}</script>`);
writeFileSync(PAGE, out);
sizes["page.html"] = out.length;

/* ---------- service worker: precache this build, new cache name ---------- */
const swPath = `${DIST}/digital-dash-sw.js`;
let sw = readFileSync(swPath, "utf8");
const buildId = hash(Object.values(files).join() + out);
if (!/const CACHE = "digital-dash-v\d+";/.test(sw) || !sw.includes("/* BUILD_ASSETS */")) throw new Error("build-dash: service worker markers missing");
sw = sw.replace(/const CACHE = "(digital-dash-v\d+)";/, (_m, v) => `const CACHE = "${v}-${buildId}";`)
  .replace("/* BUILD_ASSETS */", Object.values(files).map((p) => JSON.stringify(p) + ",").join("\n  "));
writeFileSync(swPath, sw);

/* ---------- report ---------- */
const kb = (n) => (n / 1024).toFixed(0) + " KB";
console.log("Digital Dash split:", Object.entries(sizes).map(([k, v]) => `${k} ${kb(v)}`).join(", "));
if (process.env.DASH_SPLIT_REPORT) {
  const pulled = [...why].filter(([n]) => chunkOfName(n));
  console.log("kept in core:", pulled.map(([n, w]) => `${n} (${w})`).join("; "));
  const loadCalls = new Set();
  stmts.forEach((o) => { if (unit.get(o.i) === "core") o.refs.forEach((r) => { if (r.now && unit.get(TOP.get(r.name).i) !== "core") loadCalls.add(`${r.name}[${unit.get(TOP.get(r.name).i)}]`); }); });
  console.log("core calls into chunks at load:", [...loadCalls].join(", "));
  console.log("deps:", JSON.stringify(A.deps));
  for (const c of chunkNames) console.log(c, stmts.filter((o) => unit.get(o.i) === c).flatMap((o) => o.defs).join(" "));
}
