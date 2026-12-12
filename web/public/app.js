// magit-review web client.  Plain JS, no build step.
"use strict";

// ---------------------------------------------------------------- helpers

const $ = (sel, root = document) => root.querySelector(sel);
const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];

/** Create an element.  `attrs` may hold class, text, html-free props, on* handlers, dataset. */
function el(tag, attrs = {}, ...children) {
  const node = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (v === undefined || v === null || v === false) continue;
    if (k === "class") node.className = v;
    else if (k === "text") node.textContent = v;
    else if (k === "dataset") Object.assign(node.dataset, v);
    else if (k.startsWith("on")) node.addEventListener(k.slice(2), v);
    else if (k in node && typeof v !== "string") node[k] = v;
    else node.setAttribute(k, v === true ? "" : v);
  }
  for (const c of children.flat()) if (c !== null && c !== undefined && c !== false)
    node.append(c instanceof Node ? c : document.createTextNode(String(c)));
  return node;
}

async function api(path, { method = "GET", body } = {}) {
  const headers = {};
  if (method !== "GET") headers["X-Magit-Review"] = "1";
  if (body !== undefined) headers["Content-Type"] = "application/json";
  const res = await fetch("/api" + path, {
    method, headers, body: body === undefined ? undefined : JSON.stringify(body),
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `${res.status} ${res.statusText}`);
  return data;
}

function ago(iso) {
  if (!iso) return "";
  const s = (Date.now() - new Date(iso).getTime()) / 1000;
  if (s < 60) return "just now";
  if (s < 3600) return `${Math.floor(s / 60)}m ago`;
  if (s < 86400) return `${Math.floor(s / 3600)}h ago`;
  if (s < 14 * 86400) return `${Math.floor(s / 86400)}d ago`;
  return new Date(iso).toLocaleDateString();
}

let toastTimer;
function toast(text, ms = 4000) {
  const t = $("#toast");
  t.textContent = text;
  t.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => (t.hidden = true), ms);
}

/** Inline Markdown-ish text: `code`, **bold**, and clickable URLs; everything else escaped. */
function inline(text) {
  const frag = document.createDocumentFragment();
  const re = /(`[^`\n]+`)|(\*\*[^*\n]+\*\*)|((?:https?|file):\/\/[^\s<>"'`(){}\[\]|]+)/g;
  let last = 0, m;
  while ((m = re.exec(text))) {
    if (m.index > last) frag.append(text.slice(last, m.index));
    if (m[1]) frag.append(el("code", { text: m[1].slice(1, -1) }));
    else if (m[2]) frag.append(el("strong", { text: m[2].slice(2, -2) }));
    else {
      let url = m[3];
      const trail = url.match(/[.,;:!?]+$/);
      if (trail) url = url.slice(0, -trail[0].length);
      frag.append(el("a", { href: url, text: url, target: "_blank", rel: "noopener noreferrer" }));
      if (trail) frag.append(trail[0]);
    }
    last = m.index + m[0].length;
  }
  if (last < text.length) frag.append(text.slice(last));
  return frag;
}

/** Render a comment body: fenced code and tables verbatim, prose with line breaks. */
function renderBody(text) {
  const out = el("div", { class: "c-body" });
  const lines = (text || "").split("\n");
  let i = 0;
  while (i < lines.length) {
    const fence = lines[i].match(/^\s*(```+|~~~+)/);
    if (fence) {
      const buf = [];
      i++;
      while (i < lines.length && !lines[i].trim().startsWith(fence[1])) buf.push(lines[i++]);
      i++;
      out.append(el("pre", {}, el("code", { text: buf.join("\n") })));
      continue;
    }
    if (/^\s*\|/.test(lines[i]) || /^( {4}|\t)/.test(lines[i])) {
      const buf = [];
      while (i < lines.length && (/^\s*\|/.test(lines[i]) || /^( {4}|\t)/.test(lines[i]))) buf.push(lines[i++]);
      out.append(el("pre", {}, el("code", { text: buf.join("\n") })));
      continue;
    }
    const para = [];
    while (i < lines.length && lines[i].trim() !== "" && !/^\s*(```|~~~|\|)/.test(lines[i])) para.push(lines[i++]);
    if (para.length) {
      const p = el("p");
      para.forEach((l, j) => {
        if (j) p.append(el("br"));
        p.append(inline(l));
      });
      out.append(p);
    }
    while (i < lines.length && lines[i].trim() === "") i++;
  }
  return out;
}

// ---------------------------------------------------------------- state

const state = {
  repos: null,
  repo: null,          // current repo id
  stack: null,         // commits list response for state.repo
  stackKey: null,
  view: null,          // commit view response
  scope: localStorage.getItem("mr.scope") || "all",
  filter: localStorage.getItem("mr.filter") || "all",
  limit: 60,
  expanded: new Set(), // resolved threads the user expanded
  collapsed: new Set(),// open threads the user collapsed
  collapsedFiles: new Set(),
  selection: null,     // {file, a, b} line indices into the file's flat lines
  pending: null,       // {dir, sha} cross-commit jump awaiting a repeated tap
  composer: null,      // {key, title, submit}
  events: null,
  client: null,        // version of this page's code, from the server
  stale: false,        // the server now serves a different client
};

const SCOPES = { all: "All", open: "Open", needs: "Needs my reply" };

function inScope(thread, me, scope = state.scope) {
  if (scope === "all") return true;
  if (thread.status === "resolved") return false;
  return scope === "open" || awaiting(thread, me);
}

function awaiting(thread, me) {
  const last = thread.comments?.[thread.comments.length - 1]?.author || "";
  return last.toLowerCase() !== (me || "").toLowerCase();
}

function badges(counts) {
  const span = el("span", { class: "badges" });
  if (!counts) return span;
  const parts = [];
  if (counts.awaiting) parts.push(el("span", { class: "b-awaiting", text: `●${counts.awaiting}` }));
  if (counts.waiting) parts.push(el("span", { class: "b-waiting", text: `○${counts.waiting}` }));
  if (!parts.length && counts.resolved) parts.push(el("span", { class: "b-resolved", text: "✓" }));
  parts.forEach((p, i) => span.append(i ? " " : "", p));
  span.title = `${counts.awaiting} awaiting your reply, ${counts.waiting} waiting on others, ${counts.resolved} resolved`;
  return span;
}

function commitInScope(c, scope = state.scope) {
  const n = c.counts;
  if (!n) return false;
  if (scope === "all") return true;
  if (scope === "open") return n.awaiting + n.waiting > 0;
  return n.awaiting > 0;
}

// ---------------------------------------------------------------- routing

function parseHash() {
  const [path, query = ""] = location.hash.replace(/^#/, "").split("?");
  const parts = path.split("/").filter(Boolean).map(decodeURIComponent);
  return { parts, params: new URLSearchParams(query) };
}

function setTitle(main, sub = "", back = null) {
  $("#title-main").textContent = main;
  $("#title-sub").textContent = sub;
  $("#back").hidden = !back;
  if (back) $("#back").href = back;
  document.title = main === "magit-review" ? main : `${main} · magit-review`;
}

async function route({ live = false } = {}) {
  // Never reload under an open composer; its draft is saved, but the sheet would close.
  if (state.stale && !state.composer) return location.reload();
  const { parts, params } = parseHash();
  if (!live) {
    clearSelection();
    state.pending = null;
  }
  try {
    if (!state.repos) state.repos = (await api("/repos")).repos;
    if (parts[0] === "r" && parts[1]) {
      state.repo = parts[1];
      connectEvents(state.repo);
      if (parts[2] === "c" && parts[3]) return await showCommit(parts[3], params, live);
      return await showStack(live);
    }
    if (state.repos.length === 1) {
      location.replace(`#/r/${encodeURIComponent(state.repos[0].id)}`);
      return;
    }
    showRepos();
  } catch (e) {
    $("#view").replaceChildren(el("div", { class: "empty error", text: e.message }));
  }
}

// ---------------------------------------------------------------- repos

function showRepos() {
  setTitle("magit-review", "Repositories");
  $("#nav").hidden = true;
  $("#view").replaceChildren(
    el("ul", { class: "list card" },
      state.repos.map((r) => el("li", {},
        el("a", { class: "row", href: `#/r/${encodeURIComponent(r.id)}` },
          el("div", { class: "row-top" }, el("span", { class: "row-title", text: r.name })),
          el("div", { class: "row-sub", text: r.path }))))));
}

// ---------------------------------------------------------------- commit stack

async function loadStack(force = false) {
  const key = `${state.repo}:${state.limit}`;
  if (force || !state.stack || state.stackKey !== key) {
    state.stack = await api(`/repos/${encodeURIComponent(state.repo)}/commits?limit=${state.limit}`);
    state.stackKey = key;
  }
  return state.stack;
}

/** How the branch stands against its remote counterpart, in words. */
function syncStatus({ branch, upstream: u }) {
  if (!u) return branch ? "no upstream" : "detached";
  if (u.ahead && u.behind) return `diverged: ${u.ahead} ahead, ${u.behind} behind ${u.name}`;
  if (u.ahead) return `${u.ahead} ahead of ${u.name}`;
  if (u.behind) return `${u.behind} behind ${u.name}`;
  return `up to date with ${u.name}`;
}

async function showStack(live) {
  const stack = await loadStack(true);
  const repoName = stack.repo.name;
  setTitle(repoName, `${stack.branch || "HEAD"} · ${syncStatus(stack)}`, state.repos.length > 1 ? "#/" : null);
  $("#nav").hidden = true;
  const scrollY = window.scrollY;

  const chips = el("div", { class: "filters" },
    Object.entries(SCOPES).map(([k, label]) =>
      el("button", {
        class: "chip", text: label, "aria-pressed": String(state.filter === k),
        onclick: () => {
          state.filter = k;
          localStorage.setItem("mr.filter", k);
          showStack();
        },
      })));
  const commits = stack.commits.filter((c) => state.filter === "all" || commitInScope(c, state.filter));
  // Rows above the origin label are unpushed by implication: tag only the rest.
  const labelAt = commits.findIndex((c) => c.sha === stack.upstream?.sha);
  const list = commits.length
    ? el("ul", { class: "list card" }, commits.map((c, i) => el("li", {},
        el("a", { class: "row", href: `#/r/${encodeURIComponent(state.repo)}/c/${c.sha}` },
          el("div", { class: "row-top" },
            el("span", { class: "sha", text: c.short }),
            i === labelAt
              ? el("span", { class: "pill remote", text: stack.upstream.name,
                             title: `${stack.upstream.name} is at this commit` })
              : null,
            el("span", { class: "row-title", text: c.subject }),
            badges(c.counts)),
          el("div", { class: "row-sub" },
            el("span", { text: `${c.author} · ${ago(c.date)}` }),
            c.unpushed && i > labelAt ? el("span", { class: "pill unpushed", text: "unpushed" }) : null,
            c.parents.length > 1 ? el("span", { class: "pill", text: "merge" }) : null)))))
    : el("div", { class: "empty", text: state.filter === "all" ? "No commits." : "No commits match this filter." });
  const more = stack.commits.length >= state.limit
    ? el("button", { class: "more", text: "Load more", onclick: () => { state.limit += 60; showStack(); } })
    : null;
  $("#view").replaceChildren(chips, list, more || "");
  if (live) window.scrollTo(0, scrollY);
}

// ---------------------------------------------------------------- commit view

function inAnchor(anchor, line) {
  const inRange = (r, x) => r && x != null && r.start <= x && x <= r.end;
  if (line.kind === "+") return inRange(anchor.new, line.new);
  if (line.kind === "-") return inRange(anchor.old, line.old);
  return inRange(anchor.new, line.new) || inRange(anchor.old, line.old);
}

function lineLabel(anchor) {
  if (anchor.kind === "commit") return "commit";
  if (anchor.kind === "file") return anchor.path;
  const fmt = (r) => (r.start === r.end ? `${r.start}` : `${r.start}-${r.end}`);
  return `${anchor.path}:${anchor.new ? fmt(anchor.new) : "old " + fmt(anchor.old)}`;
}

/** Remember which element is at the top of the screen, to restore after re-rendering. */
function scrollAnchor() {
  const top = $("#topbar").offsetHeight + 4;
  for (const node of $$("[data-key]")) {
    const r = node.getBoundingClientRect();
    if (r.bottom > top) return { key: node.dataset.key, offset: r.top };
  }
  return null;
}

function restoreScroll(anchor) {
  if (!anchor) return;
  const node = document.querySelector(`[data-key="${CSS.escape(anchor.key)}"]`);
  if (node) window.scrollBy(0, node.getBoundingClientRect().top - anchor.offset);
}

async function showCommit(sha, params, live) {
  const anchor = live ? scrollAnchor() : null;
  const view = await api(`/repos/${encodeURIComponent(state.repo)}/commits/${sha}`);
  state.view = view;
  loadStack().catch(() => {}); // for badges in cross-commit navigation
  const c = view.commit;
  setTitle(c.short, c.message.split("\n")[0], `#/r/${encodeURIComponent(state.repo)}`);

  const me = view.me;
  const placed = new Set();
  const fileNodes = view.files.map((f, fi) => renderFile(f, fi, view, placed));
  const commitThreads = view.threads.filter((t) => !placed.has(t.id));

  const [subject, ...bodyLines] = c.message.split("\n");
  const commitCard = el("section", { class: "card commit-card", dataset: { key: "commit" } },
    el("h1", { text: subject }),
    bodyLines.join("\n").trim() ? el("div", { class: "commit-body", text: bodyLines.join("\n").trim() }) : null,
    el("div", { class: "commit-meta" },
      el("span", { class: "sha", text: c.short }),
      el("span", { text: `${c.author} · ${ago(c.date)}` }),
      c.parents.length > 1 ? el("span", { class: "pill", text: "merge" }) : null),
    el("div", { class: "commit-actions" },
      el("button", { text: "💬 Comment on commit", onclick: () => openComposer({
        key: `c:${c.sha}`, title: `Comment on commit ${c.short}`,
        submit: (body) => api(`/repos/${encodeURIComponent(state.repo)}/comments`, {
          method: "POST", body: { rev: c.sha, body } }),
      }) })),
    el("div", {}, commitThreads.map((t) => renderThread(t, me, placementNote(t, view)))));

  const totals = view.files.reduce((a, f) => [a[0] + (f.added || 0), a[1] + (f.deleted || 0)], [0, 0]);
  const summary = el("details", { class: "card files-summary", open: view.files.length <= 8 },
    el("summary", {},
      el("span", { text: `${view.files.length} file${view.files.length === 1 ? "" : "s"} changed` }),
      el("span", { class: "stat-add", text: `+${totals[0]}` }),
      el("span", { class: "stat-del", text: `−${totals[1]}` })),
    el("ul", { class: "list" }, view.files.map((f, fi) => el("li", {},
      el("a", { href: `#file-${fi}`, onclick: (e) => {
        e.preventDefault();
        state.collapsedFiles.delete(f.path);
        $(`#file-${fi}`)?.classList.remove("collapsed");
        scrollToEl($(`#file-${fi}`));
      } },
        el("span", { class: "status", text: (f.status || "m")[0].toUpperCase() }),
        el("span", { class: "path", text: f.path }),
        f.binary ? el("span", { class: "muted", text: "binary" })
          : [el("span", { class: "stat-add", text: `+${f.added}` }), el("span", { class: "stat-del", text: `−${f.deleted}` })])))));

  $("#view").replaceChildren(commitCard, summary, ...fileNodes);
  sizePanes();
  $("#nav").hidden = false;
  updateScopeChip();
  if (state.selection) applySelection();

  if (live) restoreScroll(anchor);
  else {
    const focus = params.get("focus");
    if (focus === "first" || focus === "last") {
      const nodes = threadNodes();
      const node = focus === "first" ? nodes[0] : nodes[nodes.length - 1];
      if (node) scrollToEl(node, true); else window.scrollTo(0, 0);
    } else if (focus) {
      const node = document.querySelector(`.thread[data-id="${CSS.escape(focus)}"]`);
      if (node) scrollToEl(node, true);
    } else window.scrollTo(0, 0);
  }
}

function placementNote(thread, view) {
  const a = thread.anchor;
  if (a.kind === "commit") return null;
  return view.files.some((f) => f.path === a.path || f.old_path === (a.old_path || a.path))
    ? `${lineLabel(a)}, not in the diff` : `${lineLabel(a)}`;
}

function renderFile(f, fi, view, placed) {
  const me = view.me;
  const lines = [];
  const hunks = f.hunks || [];
  hunks.forEach((h) => h.lines.forEach((l) => lines.push(l)));
  const mine = view.threads.filter((t) => t.anchor.kind !== "commit" &&
    (t.anchor.path === f.path || (f.old_path && t.anchor.old_path === f.old_path && t.anchor.path === f.old_path)));

  // Where each line thread goes: below the last line it covers.
  const after = new Map();
  const anchored = new Set();
  const fileLevel = [];
  for (const t of mine) {
    if (t.anchor.kind === "line") {
      const idx = [];
      lines.forEach((l, i) => inAnchor(t.anchor, l) && idx.push(i));
      if (idx.length) {
        idx.forEach((i) => anchored.add(i));
        const last = idx[idx.length - 1];
        after.set(last, [...(after.get(last) || []), t]);
        placed.add(t.id);
        continue;
      }
    }
    fileLevel.push(t);
    placed.add(t.id);
  }

  const collapsed = state.collapsedFiles.has(f.path) || (f.binary && !mine.length);
  const section = el("section", { class: `card file${collapsed ? " collapsed" : ""}`, id: `file-${fi}`,
                                  dataset: { key: `file:${f.path}` } });
  const head = el("div", { class: "file-head", onclick: (e) => {
    if (e.target.closest("button")) return;
    section.classList.toggle("collapsed");
    if (section.classList.contains("collapsed")) state.collapsedFiles.add(f.path);
    else state.collapsedFiles.delete(f.path);
    sizePanes();
  } },
    el("span", { class: "chev", text: "▾" }),
    el("span", { class: "path", text: f.old_path && f.old_path !== f.path ? `${f.old_path} → ${f.path}` : f.path }),
    f.binary ? el("span", { class: "muted", text: "binary" })
      : [el("span", { class: "stat-add", text: `+${f.added}` }), el("span", { class: "stat-del", text: `−${f.deleted}` })],
    el("button", { class: "icon", title: "Comment on file", "aria-label": "Comment on file", text: "💬",
                   onclick: () => openComposer({
                     key: `f:${view.commit.sha}:${f.path}`, title: `Comment on ${f.path}`,
                     submit: (body) => api(`/repos/${encodeURIComponent(state.repo)}/comments`, {
                       method: "POST", body: { rev: view.commit.sha, file: f.path, body } }),
                   }) }));
  const fileThreads = el("div", { class: "file-threads" },
    fileLevel.map((t) => renderThread(t, me, t.anchor.kind === "line" ? `${lineLabel(t.anchor)}, not in the diff` : null)));

  const code = el("div", { class: "code" });
  let i = 0;
  for (const h of hunks) {
    code.append(el("div", { class: "hunk-head", text: h.header }));
    for (const l of h.lines) {
      const idx = i++;
      const kind = l.kind === "+" ? "add" : l.kind === "-" ? "del" : "ctx";
      code.append(el("div", {
        class: `ln ${kind}${anchored.has(idx) ? " anchored" : ""}`,
        dataset: { file: fi, idx, key: `L:${f.path}:${l.old ?? ""}:${l.new ?? ""}` },
        onclick: () => tapLine(fi, idx),
      },
        el("span", { class: "gut" }, el("span", { text: l.old ?? "" }), el("span", { text: l.new ?? "" })),
        el("span", { class: "txt", text: `${l.kind}${l.text}` })));
      for (const t of after.get(idx) || []) code.append(el("div", { class: "tw" }, renderThread(t, me)));
    }
  }
  section.append(head, fileThreads, hunks.length ? el("div", { class: "scroller" }, code) : "");
  return section;
}

/** Each diff pane scrolls sideways; threads inside are as wide as the visible pane. */
const paneObserver = new ResizeObserver((entries) => {
  for (const e of entries) e.target.style.setProperty("--pane-w", `${e.target.clientWidth}px`);
});
function sizePanes() {
  paneObserver.disconnect();
  for (const s of $$(".scroller")) {
    s.style.setProperty("--pane-w", `${s.clientWidth}px`);
    paneObserver.observe(s);
  }
}

// ---------------------------------------------------------------- threads

function renderThread(t, me, note = null) {
  const resolved = t.status === "resolved";
  const open = resolved ? state.expanded.has(t.id) : !state.collapsed.has(t.id);
  const comments = t.comments || [];
  const node = el("div", {
    class: `thread${resolved ? " resolved" : ""}`,
    dataset: { id: t.id, status: t.status, awaiting: String(awaiting(t, me)), key: `T:${t.id}` },
  });
  const head = el("div", { class: "th-head", onclick: () => {
    const set = resolved ? state.expanded : state.collapsed;
    if (set.has(t.id)) set.delete(t.id); else set.add(t.id);
    node.replaceWith(renderThread(t, me, note));
  } },
    el("span", { class: "th-status", text: resolved ? "✓ resolved" : "● open" }),
    t.outdated ? el("span", { class: "pill outdated", text: "outdated" }) : null,
    el("span", { class: "sha", text: t.id }),
    note ? el("span", { class: "th-where", text: note }) : null,
    el("span", { class: "muted", text: open ? "" : `${comments.length} comment${comments.length === 1 ? "" : "s"} ▸` }));
  node.append(head);
  if (!open) {
    const c = comments[0];
    node.append(el("div", { class: "th-summary", text: `${c?.author}: ${(c?.body || "").split("\n")[0]}` }));
    return node;
  }
  if (t.outdated && t.snippet?.length)
    node.append(el("details", { class: "orig" },
      el("summary", { text: "Originally commented code" }),
      el("pre", {}, el("code", { text: t.snippet.join("\n") }))));
  for (const c of comments) {
    node.append(el("div", { class: "c", dataset: { comment: c.id } },
      el("div", { class: "c-meta" },
        el("span", { class: `c-author${c.author?.toLowerCase() === me.toLowerCase() ? " me" : ""}`, text: c.author }),
        el("span", { class: "muted", text: `${ago(c.created_at)}${c.edited_at ? " (edited)" : ""}` }),
        el("span", { class: "grow" }),
        el("button", { text: "⋯", "aria-label": "Comment actions", onclick: () => commentMenu(t, c) })),
      renderBody(c.body)));
  }
  const repo = encodeURIComponent(state.repo);
  node.append(el("div", { class: "th-actions" },
    el("button", { text: "Reply", onclick: () => openComposer({
      key: `r:${t.id}`, title: `Reply to ${t.id} · ${lineLabel(t.anchor)}`,
      submit: (body) => api(`/repos/${repo}/threads/${t.id}/replies`, { method: "POST", body: { body } }),
    }) }),
    el("button", { text: resolved ? "Reopen" : "Resolve", onclick: async () => {
      try {
        await api(`/repos/${repo}/threads/${t.id}/${resolved ? "reopen" : "resolve"}`, { method: "POST", body: {} });
        state.expanded.delete(t.id);
        toast(resolved ? "Thread reopened" : "Thread resolved", 2000);
        await refresh();
      } catch (e) { toast(e.message); }
    } })));
  return node;
}

function commentMenu(t, c) {
  const repo = encodeURIComponent(state.repo);
  const close = () => { $("#menu").hidden = true; syncBackdrop(); };
  const item = (label, fn, cls) => el("button", { text: label, class: cls, onclick: async () => {
    close();
    try { await fn(); } catch (e) { toast(e.message); }
  } });
  const only = (t.comments || []).length === 1;
  $("#menu").replaceChildren(...[
    el("div", { class: "sheet-grip" }),
    item("Edit comment", () => openComposer({
      key: `e:${c.id}`, title: `Edit comment by ${c.author}`, initial: c.body,
      submit: (body) => api(`/repos/${repo}/comments/${c.id}`, { method: "PUT", body: { body } }),
    })),
    item("Copy text", async () => {
      await navigator.clipboard.writeText(c.body);
      toast("Copied", 1500);
    }),
    only ? null : item("Delete comment", async () => {
      if (!confirm("Delete this comment?")) return;
      await api(`/repos/${repo}/comments/${c.id}`, { method: "DELETE" });
      await refresh();
    }, "danger"),
    item("Delete thread", async () => {
      if (!confirm("Delete the whole thread?")) return;
      await api(`/repos/${repo}/threads/${t.id}`, { method: "DELETE" });
      await refresh();
    }, "danger"),
    el("button", { text: "Cancel", onclick: close })].filter(Boolean));
  $("#menu").hidden = false;
  syncBackdrop();
}

// ---------------------------------------------------------------- selection

function tapLine(fi, idx) {
  const sel = state.selection;
  if (!sel || sel.file !== fi) state.selection = { file: fi, a: idx, b: idx };
  else if (sel.a === idx && sel.b === idx) state.selection = null;
  else if (sel.a === sel.b) state.selection = { file: fi, a: Math.min(sel.a, idx), b: Math.max(sel.a, idx) };
  else state.selection = { file: fi, a: idx, b: idx };
  applySelection();
}

function clearSelection() {
  state.selection = null;
  applySelection();
}

function applySelection() {
  $$(".ln.selected").forEach((n) => n.classList.remove("selected"));
  const sel = state.selection;
  const bar = $("#selbar");
  if (!sel || !state.view) { bar.hidden = true; return; }
  const f = state.view.files[sel.file];
  const lines = f.hunks.flatMap((h) => h.lines);
  for (let i = sel.a; i <= sel.b; i++)
    document.querySelector(`.ln[data-file="${sel.file}"][data-idx="${i}"]`)?.classList.add("selected");
  const start = lines[sel.a], end = lines[sel.b];
  const pos = (l) => (l.kind === "-" ? { side: "old", n: l.old, label: `−${l.old}` } : { side: "new", n: l.new, label: `${l.new}` });
  const s = pos(start), e = pos(end);
  const label = sel.a === sel.b ? `line ${s.label}` : `lines ${s.label}–${e.label}`;
  $("#sel-label").textContent = `${f.path} ${label}${sel.a === sel.b ? " · tap another line for a range" : ""}`;
  bar.hidden = !$("#composer").hidden;
  $("#sel-comment").onclick = () => openComposer({
    key: `l:${state.view.commit.sha}:${f.path}:${s.side}${s.n}-${e.side}${e.n}`,
    title: `Comment on ${f.path} ${label}`,
    submit: async (body) => {
      const r = await api(`/repos/${encodeURIComponent(state.repo)}/comments`, { method: "POST", body: {
        rev: state.view.commit.sha, file: f.path, start: s.n, startSide: s.side, end: e.n, endSide: e.side, body } });
      state.selection = null;
      return r;
    },
  });
}

// ---------------------------------------------------------------- composer

function syncBackdrop() {
  const open = !$("#composer").hidden || !$("#menu").hidden;
  $("#backdrop").hidden = !open;
  if (state.selection) $("#selbar").hidden = open;
}

function openComposer({ key, title, initial = "", submit }) {
  const text = $("#composer-text");
  // A draft for another target stays saved; this one is restored.
  if (state.composer && state.composer.key !== key) saveDraft();
  state.composer = { key, submit };
  $("#composer-title").textContent = title;
  text.value = localStorage.getItem(`mr.draft:${key}`) ?? initial;
  $("#composer-error").hidden = true;
  $("#composer").hidden = false;
  syncBackdrop();
  text.focus();
}

function saveDraft() {
  const c = state.composer;
  if (!c) return;
  const value = $("#composer-text").value;
  if (value.trim()) localStorage.setItem(`mr.draft:${c.key}`, value);
  else localStorage.removeItem(`mr.draft:${c.key}`);
}

function closeComposer({ discard = false } = {}) {
  if (state.composer) {
    if (discard) localStorage.removeItem(`mr.draft:${state.composer.key}`);
    else saveDraft();
  }
  state.composer = null;
  $("#composer").hidden = true;
  syncBackdrop();
}

async function submitComposer() {
  const c = state.composer;
  const body = $("#composer-text").value;
  if (!c || !body.trim()) return;
  const btn = $("#composer-submit");
  btn.disabled = true;
  try {
    await c.submit(body);
    closeComposer({ discard: true });
    await refresh();
  } catch (e) {
    $("#composer-error").textContent = e.message;
    $("#composer-error").hidden = false;
  } finally {
    btn.disabled = false;
  }
}

// ---------------------------------------------------------------- navigation

function threadNodes(scope = state.scope) {
  return $$(".thread").filter((n) => {
    if (scope === "all") return true;
    if (n.dataset.status === "resolved") return false;
    return scope === "open" || n.dataset.awaiting === "true";
  });
}

function scrollToEl(node, flash = false) {
  const top = node.getBoundingClientRect().top + window.scrollY - $("#topbar").offsetHeight - 50;
  window.scrollTo({ top, behavior: "smooth" });
  if (flash) {
    $$(".thread.focus").forEach((n) => n.classList.remove("focus"));
    const thread = node.classList.contains("thread") ? node : node.querySelector(".thread");
    thread?.classList.add("focus");
  }
}

function updateScopeChip() {
  $("#nav-scope").textContent = SCOPES[state.scope];
}

async function navigate(dir) {
  const nodes = threadNodes();
  const line = $("#topbar").offsetHeight + 60;
  // Step from the focused thread while it is on screen (near the end of
  // the page the next thread cannot scroll up to the reading line), else
  // from the reading line.
  const cur = $(".thread.focus");
  const r = cur?.getBoundingClientRect();
  const visible = r && r.bottom > $("#topbar").offsetHeight && r.top < innerHeight;
  let target;
  if (visible && nodes.includes(cur)) {
    target = nodes[nodes.indexOf(cur) + (dir === "next" ? 1 : -1)];
  } else {
    const ref = visible ? r.top : line;
    target = dir === "next"
      ? nodes.find((n) => n.getBoundingClientRect().top > ref + 2)
      : [...nodes].reverse().find((n) => n.getBoundingClientRect().top < ref - 2);
  }
  if (target) {
    state.pending = null;
    return scrollToEl(target, true);
  }
  const sha = state.view?.commit.sha;
  if (state.pending && state.pending.dir === dir) {
    const { sha: to } = state.pending;
    state.pending = null;
    location.hash = `#/r/${encodeURIComponent(state.repo)}/c/${to}?focus=${dir === "next" ? "first" : "last"}`;
    return;
  }
  const stack = await loadStack().catch(() => null);
  const commits = stack?.commits || [];
  const here = commits.findIndex((c) => c.sha === sha);
  if (here < 0) return toast(`No ${dir} thread (${SCOPES[state.scope]}).`);
  const seq = dir === "next" ? commits.slice(here + 1) : commits.slice(0, here).reverse();
  const hit = seq.find((c) => commitInScope(c));
  if (!hit) {
    state.pending = null;
    return toast(`No ${dir} thread or reviewed commit (${SCOPES[state.scope]}).`);
  }
  state.pending = { dir, sha: hit.sha };
  const b = hit.counts;
  const badge = [b.awaiting && `●${b.awaiting}`, b.waiting && `○${b.waiting}`].filter(Boolean).join(" ") || "✓";
  toast(`No ${dir} thread here. ${dir === "next" ? "Older" : "Newer"}: ${hit.short} ${badge} ${hit.subject} — tap ${dir === "next" ? "▼" : "▲"} again to open it`, 6000);
}

// ---------------------------------------------------------------- live refresh

let refreshTimer;
async function refresh() {
  await route({ live: true });
}

function connectEvents(repo) {
  if (state.events?.repo === repo) return;
  state.events?.source.close();
  const source = new EventSource(`/api/events?repo=${encodeURIComponent(repo)}`);
  // A restarted server may serve a newer client: reload to match its API.
  source.addEventListener("hello", (e) => {
    const { client } = JSON.parse(e.data);
    state.client ??= client;
    if (client !== state.client) {
      state.stale = true;
      refresh().catch(() => {});
    }
  });
  source.addEventListener("change", () => {
    clearTimeout(refreshTimer);
    refreshTimer = setTimeout(() => refresh().catch(() => {}), 250);
  });
  state.events = { repo, source };
}

// ---------------------------------------------------------------- wiring

window.addEventListener("hashchange", () => route());
$("#refresh").addEventListener("click", () => refresh());
// Hidden tabs drop their live-refresh stream (browsers allow only a few
// connections per host over plain HTTP) and catch up when shown again.
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "hidden") {
    state.events?.source.close();
    state.events = null;
  } else if (state.repo) {
    connectEvents(state.repo);
    refresh().catch(() => {});
  }
});
$("#sel-clear").addEventListener("click", clearSelection);
$("#nav-prev").addEventListener("click", () => navigate("prev"));
$("#nav-next").addEventListener("click", () => navigate("next"));
$("#nav-scope").addEventListener("click", () => {
  const keys = Object.keys(SCOPES);
  state.scope = keys[(keys.indexOf(state.scope) + 1) % keys.length];
  localStorage.setItem("mr.scope", state.scope);
  state.pending = null;
  updateScopeChip();
  toast(`▲▼ visit: ${SCOPES[state.scope]} threads`, 1500);
});
// Any other tap cancels a pending cross-commit jump.
document.addEventListener("click", (e) => {
  if (!e.target.closest("#nav-prev, #nav-next")) state.pending = null;
}, true);
$("#composer-cancel").addEventListener("click", () => closeComposer());
$("#composer-submit").addEventListener("click", submitComposer);
$("#composer-text").addEventListener("input", saveDraft);
$("#composer-text").addEventListener("keydown", (e) => {
  if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) submitComposer();
  if (e.key === "Escape") closeComposer();
});
$("#backdrop").addEventListener("click", () => {
  if (!$("#menu").hidden) { $("#menu").hidden = true; syncBackdrop(); }
  else closeComposer();
});

if ("serviceWorker" in navigator) navigator.serviceWorker.register("/sw.js").catch(() => {});
route();
