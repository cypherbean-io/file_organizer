/* File Organizer — graphical interface.
 *
 * Plain browser JavaScript, no build step and no libraries. Two rules matter
 * for safety and are followed everywhere below:
 *
 *   1. Text that comes from the filesystem (names, metadata, previews) is only
 *      ever put on the page as text — never as markup — so a file cannot
 *      inject anything into this page.
 *   2. Files are referred to by the opaque ids the program handed out, never by
 *      path, so the page cannot ask about a file outside the current folder.
 */

"use strict";

const TOKEN = new URLSearchParams(window.location.search).get("t") || "";
const SVG_NS = "http://www.w3.org/2000/svg";
const THEME_KEY = "file-organizer.theme";

const CATEGORIES = {
  photo: { label: "Images", icon: "i-image" },
  audio: { label: "Audio", icon: "i-audio" },
  video: { label: "Video", icon: "i-video" },
  document: { label: "Documents", icon: "i-doc" },
  archive: { label: "Archives", icon: "i-archive" },
  executable: { label: "Executables", icon: "i-code" },
  text: { label: "Text", icon: "i-text" },
  data: { label: "Data", icon: "i-data" },
  binary: { label: "Binary", icon: "i-binary" },
  link: { label: "Links", icon: "i-link" },
  other: { label: "Other", icon: "i-other" },
};

// Made once: setting up the rules of a language costs far more than comparing
// two names, and sorting a folder compares many.
const NAME_ORDER = new Intl.Collator(undefined, { numeric: true, sensitivity: "base" });
const KIND_ORDER = new Intl.Collator();

const state = {
  session: null,
  files: [],
  truncated: false,
  limit: 0,
  edits: 0, // how often the page itself has changed that list or `duplicates`
  generation: null, // which folder `files` are of
  duplicates: null, // once looked for: { groups: [[id]], pending, unchecked, truncated, stopped }
  category: "all",
  filter: "",
  sort: "name",
  view: "list",
  selectedId: null, // the file on show
  ticked: new Set(), // the ids of the files selected to be copied or moved together
  spares: new Set(), // those of them that were selected while another copy was not
  leaving: new Set(), // the ids of files being moved or deleted on their own right now
  tickedFrom: null, // where a range starts: the last one ticked on its own
  detail: null,
  checksums: new Map(),
  hashing: new Set(),
  stopped: false,
};

/* ------------------------------------------------------------------ helpers */

const $ = (id) => document.getElementById(id);

function el(tag, attrs, children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(attrs || {})) {
    if (value === null || value === undefined || value === false) continue;
    if (key === "text") node.textContent = value;
    else if (key === "class") node.className = value;
    else node.setAttribute(key, value === true ? "" : String(value));
  }
  for (const child of children || []) {
    if (child !== null && child !== undefined && child !== false) node.append(child);
  }
  return node;
}

function icon(name, className) {
  const svg = document.createElementNS(SVG_NS, "svg");
  svg.setAttribute("aria-hidden", "true");
  if (className) svg.setAttribute("class", className);
  const use = document.createElementNS(SVG_NS, "use");
  use.setAttribute("href", `#${name}`);
  svg.append(use);
  return svg;
}

function category(name) {
  return Object.prototype.hasOwnProperty.call(CATEGORIES, name) ? name : "other";
}

function formatSize(bytes) {
  if (!Number.isFinite(bytes)) return "";
  if (bytes < 1024) return `${bytes} B`;
  const units = ["KB", "MB", "GB", "TB", "PB"];
  let value = bytes / 1024;
  let index = 0;
  while (value >= 1024 && index < units.length - 1) {
    value /= 1024;
    index += 1;
  }
  return `${value < 10 ? value.toFixed(1) : Math.round(value)} ${units[index]}`;
}

function formatDate(epoch) {
  return new Date(epoch * 1000).toLocaleString(undefined, {
    year: "numeric", month: "short", day: "2-digit", hour: "2-digit", minute: "2-digit",
  });
}

function formatDay(epoch) {
  return new Date(epoch * 1000).toLocaleDateString(undefined, {
    year: "numeric", month: "short", day: "numeric",
  });
}

function plural(count, word) {
  return `${count} ${word}${count === 1 ? "" : "s"}`;
}

/* ---------------------------------------------------------------------- api */

async function api(path, options = {}) {
  const url = new URL(path, window.location.origin);
  for (const [key, value] of Object.entries(options.params || {})) {
    url.searchParams.set(key, value);
  }
  const init = {
    method: options.method || "GET",
    cache: "no-store",
    headers: { "X-Session-Token": TOKEN },
    signal: options.signal,
  };
  if (options.body) {
    init.headers["Content-Type"] = "application/json";
    init.body = JSON.stringify(options.body);
  }

  let response;
  let text;
  try {
    response = await fetch(url, init);
    text = await response.text();
  } catch {
    return { status: "error", unreachable: true, message: "The program is not answering — it may have stopped." };
  }

  try {
    const data = text ? JSON.parse(text) : {};
    if (!data.status) data.status = response.ok ? "ok" : "error";
    // Another tab moved the program to a different folder; this page's ids
    // belong to the old one. Show the folder as it is now — with nothing
    // selected, so a keystroke meant for the old folder's file cannot land
    // on a file of this one.
    if (data.stale) setTimeout(() => refreshAfterFolderChange({ autoSelect: false }), 0);
    return data;
  } catch {
    return { status: "error", message: text.trim() || `Request failed (${response.status}).` };
  }
}

// Read-only mode is enforced by the program; the page only avoids offering
// what would be refused.
function refuseReadOnly() {
  if (!state.session?.readOnly) return false;
  toast("Read-only mode: nothing can be modified, opened, or deleted.", "error");
  return true;
}

// Repeats a request the program answered with "confirm" once the user has
// typed "yes"; the program checks the agreement itself.
async function confirmAndRepeat(result, path, body, { title, confirmText }) {
  if (result.status !== "confirm") return result;
  const go = await typedYesDialog({ title, content: [result.message], confirmText });
  if (!go) return null;
  return api(path, { method: "POST", body: { ...body, confirm: "yes" } });
}

const rawUrl = (id) => `/api/raw?id=${encodeURIComponent(id)}&t=${encodeURIComponent(TOKEN)}`;

/* ------------------------------------------------------------------- toasts */

function toast(message, kind = "info") {
  if (!message) return;
  const glyph = kind === "error" ? "i-warning" : kind === "ok" ? "i-check" : "i-help";
  const node = el("div", { class: `toast ${kind}` }, [
    icon(glyph),
    el("span", { class: "msg", text: message }),
  ]);
  $("toasts").append(node);
  window.setTimeout(() => {
    node.classList.add("leaving");
    window.setTimeout(() => node.remove(), 220);
  }, kind === "error" ? 6500 : 3800);
}

/* ------------------------------------------------------------------ dialogs */

// Resolves with the dialog's value when confirmed, or null when dismissed.
//
// All questions share one element and its buttons, so they take turns. The
// answer to one request can come in while another question is open, and a
// click must not answer both.
let lastDialog = Promise.resolve();

function openDialog(options) {
  const answer = lastDialog.then(() => askInDialog(options));
  lastDialog = answer.catch(() => null);
  return answer;
}

// How long a notice stays before a key can dismiss it. It comes up by itself,
// and the key may have been meant for what was there before.
const NOTICE_MS = 700;

// A notice only tells something, and has no Cancel button.
function askInDialog({ title, build, confirmText = "Confirm", danger = false, notice = false }) {
  return new Promise((resolve) => {
    const node = $("dialog");
    const confirm = $("dialog-confirm");
    const cancel = $("dialog-cancel");
    const close = $("dialog-close");
    const body = $("dialog-body");

    $("dialog-title").textContent = title;
    body.textContent = "";
    confirm.className = `btn ${danger ? "destructive" : "primary"}`;
    confirm.textContent = confirmText;
    confirm.disabled = false;
    cancel.hidden = notice;

    const context = { value: () => true, enable: (on) => { confirm.disabled = !on; } };
    const focus = build(body, context);

    let settled = false;
    const finish = (result) => {
      if (settled) return;
      settled = true;
      confirm.removeEventListener("click", onConfirm);
      cancel.removeEventListener("click", onDismiss);
      close.removeEventListener("click", onDismiss);
      node.removeEventListener("close", onClose);
      body.removeEventListener("keydown", onKey);
      node.removeEventListener("keydown", onNoticeKey);
      if (node.open) node.close();
      resolve(result);
    };
    const onConfirm = () => { if (!confirm.disabled) finish(context.value()); };
    const onDismiss = () => finish(null);
    // A browser reports a close a moment late. By then this may be the next
    // question, and it is not the one that was closed.
    const onClose = () => { if (!node.open) onDismiss(); };
    const onKey = (event) => {
      if (event.key === "Enter" && event.target.tagName === "INPUT") {
        event.preventDefault();
        onConfirm();
      }
    };

    const shown = performance.now();
    const onNoticeKey = (event) => {
      if (event.key !== "Enter" && event.key !== "Escape") return;
      event.preventDefault();
      event.stopPropagation(); // or the page, too, would take it as a shortcut
      if (!event.repeat && performance.now() - shown > NOTICE_MS) finish(null);
    };

    confirm.addEventListener("click", onConfirm);
    cancel.addEventListener("click", onDismiss);
    close.addEventListener("click", onDismiss);
    node.addEventListener("close", onClose);
    body.addEventListener("keydown", onKey);
    if (notice) node.addEventListener("keydown", onNoticeKey);

    node.showModal();
    // A destructive dialog never starts on its destructive button, so a
    // stray or repeated Enter cannot confirm it.
    if (notice) $("dialog-title").focus();
    else if (focus && focus.focus) focus.focus();
    else (danger ? cancel : confirm).focus();
  });
}

function confirmDialog({ title, message, confirmText, danger = false, detail = null }) {
  return openDialog({
    title,
    confirmText,
    danger,
    build: (body) => {
      body.append(el("p", { text: message }));
      if (detail) body.append(el("p", { class: "hint", text: detail }));
    },
  });
}

function textDialog({ title, label, value, confirmText, hint, intro = [], quickPicks = [], danger = false, mono = false }) {
  return openDialog({
    title,
    confirmText,
    danger,
    build: (body, context) => {
      const input = el("input", { type: "text", value, spellcheck: "false", autocomplete: "off", class: mono ? "mono" : null });
      body.append(...intro);
      body.append(el("label", { text: label, for: "dialog-input" }));
      input.id = "dialog-input";
      body.append(input);
      if (hint) body.append(el("p", { class: "hint", text: hint }));
      if (quickPicks.length) {
        const picks = el("div", { class: "chips" });
        for (const pick of quickPicks.slice(0, 14)) {
          const chip = el("button", { type: "button", class: "chip", title: pick.path }, [
            icon(pick.icon || "i-folder"),
            el("span", { text: pick.label }),
          ]);
          chip.addEventListener("click", () => {
            input.value = pick.path;
            input.focus();
          });
          picks.append(chip);
        }
        body.append(picks);
      }
      // Blanks around what was typed are slips; in a name that was given they
      // are part of it, and without them it is the name of something else.
      const given = new Set([value, ...quickPicks.map((pick) => pick.path)]);
      context.value = () => (given.has(input.value) ? input.value : input.value.trim()) || null;
      return input;
    },
  });
}

// Steps that cannot be undone, or that run a risk, ask for the word "yes",
// exactly as the terminal interface does; the program refuses the request
// without it, too.
function typedYesDialog({ title, content, detail = null, confirmText }) {
  return openDialog({
    title,
    confirmText,
    danger: true,
    build: (body, context) => {
      body.append(el("div", { class: "warnbox" }, [icon("i-warning"), el("span", {}, content)]));
      if (detail) body.append(el("p", { class: "hint", text: detail }));
      body.append(el("label", { text: "Type yes to confirm" }));
      const input = el("input", { type: "text", value: "", autocomplete: "off", spellcheck: "false" });
      body.append(input);
      context.enable(false);
      context.value = () => (input.value.trim() === "yes" ? "yes" : null);
      input.addEventListener("input", () => context.enable(input.value.trim() === "yes"));
      return input;
    },
  });
}

// What this system calls it: "Trash" or "Recycle Bin".
function trashName() {
  return state.session?.trashName || "Trash";
}

// Can be undone, so a click agrees to it — but it starts on Cancel, since an
// Enter meant for something else must not move a file.
function trashDialog(what, content, hint) {
  return openDialog({
    title: `Move ${what}to the ${trashName()}?`,
    confirmText: `Move to ${trashName()}`,
    build: (body) => {
      body.append(...content, el("p", { class: "hint", text: `${hint} until the ${trashName()} is emptied.` }));
      return $("dialog-cancel");
    },
  });
}

function trashOneDialog(file) {
  return trashDialog("", [
    el("p", {}, [
      file.symlink ? "The link " : "",
      el("strong", { text: file.name }),
      ` goes to the ${trashName()} of your system.`,
      file.symlink ? " The file it points at stays where it is." : "",
    ]),
  ], "It can be taken out again");
}

// +reason+ says why it is not going to the Trash instead, if that was asked.
function deleteDialog(file, reason = null) {
  return typedYesDialog({
    title: "Delete permanently",
    confirmText: "Delete",
    detail: reason,
    content: [
      "This deletes ",
      el("strong", { text: file.name }),
      " from ",
      el("strong", { text: state.session?.directory || "this folder" }),
      file.symlink
        ? " — the link itself, never the file it points at. It cannot be undone."
        : ". It cannot be undone.",
    ],
  });
}

// Creating a folder destroys nothing, so a click agrees to it — but it starts
// on Cancel: an Enter held down or repeated from the dialog before must not
// turn a mistyped path into a folder.
// +what+ goes there: the name of a file, or how many there are.
function newFolderDialog(folders, kind, what) {
  const one = folders.length === 1;
  return openDialog({
    title: one ? "Create this folder?" : "Create these folders?",
    confirmText: kind === "copy" ? "Create and copy" : "Create and move",
    build: (body) => {
      body.append(
        el("p", {}, [one ? "This folder does not exist yet. " : "These folders do not exist yet. ",
          one ? "It will be created, and " : "They will be created, and ",
          el("strong", { text: what }), kind === "copy" ? " copied there." : " moved there."]),
        el("ul", { class: "folders" }, folders.map((folder) => el("li", { text: folder }))),
      );
      return $("dialog-cancel");
    },
  });
}

// The folders files last went to, told apart by the last two parts of their
// path ("Pictures/2026"); the whole path is in the tooltip and, once picked, in
// the box.
function recentPicks() {
  const separator = state.session?.separator || "/";
  return (state.session?.recentFolders || []).map((path) => ({
    label: path.split(separator).filter(Boolean).slice(-2).join(separator) || path,
    path,
    icon: "i-clock",
  }));
}

// The folder being reviewed, to start a path from — unless its name cannot be
// shown as it is, in which case what is shown is the path of another folder.
function startingPath() {
  return state.session?.exactPath ? state.session.directory : "";
}

function destinationPicks() {
  const recent = recentPicks();
  const listed = new Set(recent.map((pick) => pick.path));
  return [...recent, ...folderPicks().filter((pick) => !listed.has(pick.path))];
}

function folderPicks() {
  const picks = [];
  if (state.session?.parent) {
    picks.push({ label: "Parent folder", path: state.session.parent, icon: "i-arrow-up" });
  }
  for (const sub of state.session?.subdirectories || []) {
    picks.push({ label: sub.name, path: sub.path });
  }
  return picks;
}

/* ------------------------------------------------------------------ loading */

async function loadSession() {
  const data = await api("/api/session");
  if (data.status === "error") {
    toast(data.message, "error");
    return false;
  }
  state.session = data;
  $("version").textContent = `v${data.version}`;
  const badge = $("mode-badge");
  badge.textContent = data.readOnly ? "read-only" : data.dryRun ? "dry run" : "";
  badge.title = data.readOnly
    ? "Nothing can be modified, opened, or deleted."
    : "Actions are reported, but no file is changed.";
  badge.hidden = !(data.readOnly || data.dryRun);
  document.title = `${data.directory} — File Organizer`;
  renderCrumbs();
  return true;
}

async function fetchFiles() {
  const data = await api("/api/files");
  if (data.status !== "error") return data;
  toast(data.message, "error");
  return null;
}

function takeFiles(data) {
  state.files = data.files;
  state.truncated = data.truncated;
  state.limit = data.limit;
  state.generation = data.generation;
  state.checksums.clear();
}

// For what the page knows without asking for the whole list again. A reload
// that is under way was told of the folder as it was before.
function editFiles(files) {
  state.files = files;
  state.edits += 1;
}

// Reloads the folder and lands on `select` when it is still there — or, with
// autoSelect, on the first file. Everything is asked for first and then
// replaced at once, so that a key pressed meanwhile acts on what is on show.
async function reload({ select = null, autoSelect = true, note = "" } = {}) {
  let found;
  let data;
  let edits;
  do {
    edits = state.edits;
    found = state.duplicates && await askDuplicates({ stopped: state.duplicates.stopped });
    data = await fetchFiles();
    if (!data) return false;
    await loadSession();
  } while (state.edits !== edits);

  state.duplicates = data.generation === state.generation ? found : null;
  takeFiles(data);
  return showFiles({ select, autoSelect, note });
}

// Brings the list up to date with an action on one file, without reading the
// whole folder again. `newId` is what the program calls the file now, or
// nothing once it has left the folder; `next` is then selected in its place.
// What other programs did meanwhile appears with the next reload.
async function fileChanged(id, newId, next = null) {
  const renamed = newId && newId !== id ? await api("/api/file", { params: { id: newId } }) : null;
  if (renamed?.stale) return;

  // Past the limit, an entry that leaves makes room for one the page has not
  // been told about. And a list without this file is not the list it was in.
  const listed = state.files.some((file) => file.id === id);
  if (state.truncated || !listed || renamed?.status === "error") {
    await reload({ select: newId || next });
    return;
  }

  if (newId !== id) {
    const others = state.files.filter((file) => file.id !== id && file.id !== newId);
    editFiles(renamed ? [...others, renamed] : others);
    if (renamed) renameDuplicate(id, newId);
    state.checksums.delete(id);
    state.checksums.delete(newId);
  }
  await showFiles({ select: newId || next });
}

// Gives whether files had to be unselected, which `note` can add to.
async function showFiles({ select = null, autoSelect = true, note = "" } = {}) {
  const unticked = untickLastCopies();
  if (unticked.length) reportUnticked(unticked, note);
  renderChips();
  renderList();
  renderCounts();

  const known = (id) => id && state.files.some((file) => file.id === id);
  const visible = visibleFiles();
  const target = (known(select) && select) || (known(state.selectedId) && state.selectedId) ||
                 (autoSelect && visible.length ? visible[0].id : null);
  if (target) {
    await selectFile(target);
  } else {
    state.selectedId = null;
    state.detail = null;
    showStage();
  }
  if (state.view === "grid") renderGallery();
  return unticked.length > 0;
}

/* ---------------------------------------------------------------- filtering */

function visibleFiles() {
  const needle = state.filter.trim().toLowerCase();
  const files = state.category === DUPLICATES ? duplicateGroups().flat() : sortedFiles();
  return files.filter((file) => {
    const every = state.category === "all" || state.category === DUPLICATES;
    if (!every && category(file.category) !== state.category) return false;
    return !needle || file.name.toLowerCase().includes(needle);
  });
}

// Remembered until the files or the order change, not sorted again for every
// letter typed into the filter. `state.files` is only ever replaced, never
// changed in place, so the same array means the same files.
const sorted = { files: null, order: null, result: [] };

function sortedFiles() {
  if (sorted.files !== state.files || sorted.order !== state.sort) {
    const direction = state.sort === "size" || state.sort === "modified" ? -1 : 1;
    sorted.files = state.files;
    sorted.order = state.sort;
    sorted.result = state.files.slice().sort((a, b) => direction * compareFiles(a, b));
  }
  return sorted.result;
}

function compareFiles(a, b) {
  switch (state.sort) {
    case "size": return a.size - b.size || byName(a, b);
    case "modified": return a.modified - b.modified || byName(a, b);
    case "kind": return KIND_ORDER.compare(a.kind, b.kind) || byName(a, b);
    default: return byName(a, b);
  }
}

// Names that differ only in case or accents count as equal in that order, so
// the last word goes to the plain comparison: a file has one place in the
// list, whether it was loaded there or renamed into it.
function byName(a, b) {
  return NAME_ORDER.compare(a.name, b.name) || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
}

function currentFile() {
  return state.files.find((file) => file.id === state.selectedId) || null;
}

/* ---------------------------------------------------------------- rendering */

function renderCrumbs() {
  const bar = $("crumbs");
  bar.textContent = "";
  const session = state.session;
  if (!session) return;

  const parts = crumbTrail(session.directory, session.separator);
  parts.forEach((part, index) => {
    const last = index === parts.length - 1;
    if (index > 0) bar.append(icon("i-chevron", "crumb-sep"));
    const crumb = el("button", {
      type: "button",
      class: `crumb${last ? " current" : ""}`,
      title: part.path,
      disabled: last,
    }, [index === 0 ? icon("i-folder") : null, el("span", { text: part.label })]);
    if (!last) crumb.addEventListener("click", () => changeFolder(part.path));
    bar.append(crumb);
  });
}

function crumbTrail(directory, separator) {
  const sep = separator || "/";
  const parts = directory.split(sep).filter((part, index) => part !== "" || index === 0);
  const trail = [];
  let path = "";
  parts.forEach((part, index) => {
    if (index === 0) {
      path = part === "" ? sep : part + sep;
      trail.push({ label: part === "" ? sep : part, path });
      return;
    }
    path = path.endsWith(sep) ? path + part : `${path}${sep}${part}`;
    trail.push({ label: part, path });
  });
  return trail;
}

function renderChips() {
  const bar = $("chips");
  bar.textContent = "";
  const counts = new Map();
  for (const file of state.files) {
    const key = category(file.category);
    counts.set(key, (counts.get(key) || 0) + 1);
  }
  const copies = duplicateGroups().flat().length;
  if (copies) counts.set(DUPLICATES, copies);
  if (state.category !== "all" && !counts.has(state.category)) state.category = "all";

  const entries = [["all", { label: "All", icon: null }, state.files.length]];
  for (const key of Object.keys(CATEGORIES)) {
    if (counts.has(key)) entries.push([key, CATEGORIES[key], counts.get(key)]);
  }
  if (copies) entries.push([DUPLICATES, { label: "Duplicates" }, copies]);
  $("sort").disabled = state.category === DUPLICATES; // they come in groups

  for (const [key, meta, count] of entries) {
    const chip = el("button", {
      type: "button",
      class: "chip",
      role: "tab",
      "aria-selected": String(state.category === key),
    }, [
      key === "all" ? null : el("span", { class: `dot cat-${key}` }),
      el("span", { text: meta.label }),
      el("span", { class: "n", text: String(count) }),
    ]);
    chip.addEventListener("click", () => {
      state.category = key;
      renderChips();
      renderList();
      renderCounts();
      if (state.view === "grid") renderGallery();
    });
    bar.append(chip);
  }
}

// The list row and the gallery tile of each entry of `state.files`, made when
// first shown and used again until that entry is replaced: filtering a large
// folder then only takes rows out and puts them back.
const rows = new WeakMap();
const tiles = new WeakMap();

function nodeFor(file, nodes, make) {
  let node = nodes.get(file);
  if (!node) {
    node = make(file);
    nodes.set(file, node);
  }
  // The selection may have moved while this one was filtered out.
  setSelected(node);
  setTicked(node);
  setKeep(node);
  return node;
}

// Makes `nodes` the children of `parent`, touching only those that come, go or
// move: the browser then has that much to lay out again, not the whole folder.
function showNodes(parent, nodes) {
  const wanted = new Set(nodes);
  for (const child of [...parent.children]) {
    if (!wanted.has(child)) child.remove();
  }
  let place = parent.firstChild;
  for (const node of nodes) {
    if (node === place) place = place.nextSibling;
    else parent.insertBefore(node, place);
  }
}

function setSelected(node) {
  const selected = String(node.dataset.id === state.selectedId);
  if (node.getAttribute("aria-selected") !== selected) node.setAttribute("aria-selected", selected);
}

function renderList() {
  const files = visibleFiles();
  showNodes($("filelist"), files.length
    ? withGaps(files, (file) => nodeFor(file, rows, makeRow), () => el("li", { class: "groupgap", role: "presentation" }))
    : [el("li", { class: "emptynote", text: state.files.length ? "Nothing matches this filter." : "This folder has no files." })]);
}

function makeRow(file) {
  const meta = CATEGORIES[category(file.category)];
  const row = el("li", {
    class: `row${file.hidden ? " dim" : ""}${state.session?.readOnly ? "" : " withtick"}`,
    role: "option",
    "data-id": file.id,
  }, [
    tickBox(file),
    el("span", { class: `glyph cat-${category(file.category)}` }, [icon(meta.icon)]),
    el("span", { class: "rowtext" }, [
      el("span", { class: "nm", text: file.name }),
      el("span", { class: "mt" }, [
        el("span", {}, [keepMark(), `${file.kind} · ${formatSize(file.size)}`]),
        file.mismatch ? el("span", { class: "flag", title: "The extension does not match the content" }, [icon("i-warning")]) : null,
      ]),
    ]),
  ]);
  row.addEventListener("click", (event) => {
    if (!clickedTick(event, file)) selectFile(file.id);
  });
  return row;
}

function renderCounts() {
  renderDuplicatesNote();
  renderTickbar();
  const files = visibleFiles();
  const bytes = files.reduce((total, file) => total + file.size, 0);
  const shown = `${plural(files.length, "file")}${files.length === state.files.length ? "" : ` of ${state.files.length}`}`;
  $("counts").textContent = "";
  $("counts").append(
    el("span", { text: shown }),
    el("span", { text: formatSize(bytes) }),
  );
  if (state.truncated) {
    $("counts").append(el("span", { class: "flag", title: `Only the first ${state.limit} entries are listed` }, [icon("i-warning")]));
  }
}

function markSelection() {
  const chosen = `[data-id="${cssEscape(state.selectedId)}"]`;
  for (const node of document.querySelectorAll(`:is(#filelist .row, #gallery .tile):is([aria-selected="true"], ${chosen})`)) {
    setSelected(node);
  }
}

function scrollSelectionIntoView() {
  const row = document.querySelector(`#filelist .row[data-id="${cssEscape(state.selectedId)}"]`);
  if (row) row.scrollIntoView({ block: "nearest" });
}

function cssEscape(value) {
  return window.CSS && CSS.escape ? CSS.escape(value || "") : (value || "").replace(/["\\]/g, "\\$&");
}

/* --------------------------------------------------------- selecting several */

// "Selected" to the person; "ticked" in here, to keep it apart from the one
// file on show. Links cannot be copied or moved, and in read-only mode nothing
// can, so there is nothing to tick them for.
function canTick(file) {
  return Boolean(file) && !file.symlink && !state.session?.readOnly;
}

function tickBox(file) {
  if (state.session?.readOnly) return null;
  return el("span", { class: `tick${canTick(file) ? "" : " none"}`, title: canTick(file) ? "Select (x)" : null },
    canTick(file) ? [icon("i-check")] : []);
}

function setTicked(node) {
  const ticked = String(state.ticked.has(node.dataset.id));
  if (node.dataset.ticked === ticked) return;
  node.dataset.ticked = ticked;
  if (node.getAttribute("role") === "option") node.setAttribute("aria-checked", ticked);
}

// Whether a click was meant for the box, which it then ticks.
function clickedTick(event, file) {
  if (!event.target.closest(".tick:not(.none)")) return false;
  toggleTick(file, { range: event.shiftKey });
  return true;
}

// With `range`, every file shown from the last one ticked to this one follows
// it.
function toggleTick(file, { range = false } = {}) {
  if (!canTick(file)) return;
  const on = !state.ticked.has(file.id);
  const files = visibleFiles();
  const from = range ? files.findIndex((other) => other.id === state.tickedFrom) : -1;
  const to = files.findIndex((other) => other.id === file.id);
  const span = from < 0 || to < 0 ? [file] : files.slice(Math.min(from, to), Math.max(from, to) + 1);
  tick(span, on);
  state.tickedFrom = file.id;
}

function tick(files, on = true) {
  for (const file of files) {
    if (on && canTick(file)) state.ticked.add(file.id);
    else state.ticked.delete(file.id);
    state.spares.delete(file.id);
  }
  noteSpares(on ? files : []);
  renderTicks();
}

// Among duplicates this leaves out the one to keep of each group, so that no
// single key can select every copy of a file.
function tickAllShown() {
  if (state.category !== DUPLICATES) {
    tick(visibleFiles());
    return;
  }
  const keep = new Set(duplicateGroups().map((group) => group[0]));
  tick([...keep], false);
  tick(visibleFiles().filter((file) => !keep.has(file)));
}

function untickAll() {
  state.ticked.clear();
  state.spares.clear();
  state.tickedFrom = null;
  renderTicks();
}

function tickedFiles() {
  return sortedFiles().filter((file) => state.ticked.has(file.id));
}

function countShown(files) {
  const shown = new Set(visibleFiles().map((file) => file.id));
  return files.filter((file) => shown.has(file.id)).length;
}

function renderTicks() {
  for (const node of document.querySelectorAll("#filelist .row, #gallery .tile")) setTicked(node);
  renderTickbar();
}

// Also where files that have left the folder drop out of the selection.
function renderTickbar() {
  const files = tickedFiles();
  if (files.length !== state.ticked.size) state.ticked = new Set(files.map((file) => file.id));

  const hidden = files.length - countShown(files);
  $("tickbar").hidden = Boolean(state.session?.readOnly) || !state.files.length;
  $("tick-all").textContent = state.category === DUPLICATES ? "Select extra copies" : "Select all shown";
  $("tick-all").title = state.category === DUPLICATES
    ? "Select all but the one marked “keep” of each group (a)"
    : "Select every file shown (a)";
  $("ticked").textContent = files.length
    ? `${files.length} selected · ${formatSize(files.reduce((total, file) => total + file.size, 0))}${hidden ? ` · ${hidden} hidden` : ""}`
    : "";
  $("ticked-copy").hidden = $("ticked-move").hidden = $("ticked-trash").hidden = !files.length;
  $("ticked-trash").textContent = `Move to ${trashName()}`;
  $("ticked-trash").title = `Move the selected files to the ${trashName()} (d)`;
  // The row above the buttons, and what the file on show allows, only change
  // when there is a selection and was none, or the other way round.
  if ($("ticked").hidden !== !files.length) {
    for (const node of document.querySelectorAll("#ticked, #tick-none, .tickbar .break")) node.hidden = !files.length;
    if (state.detail) renderActions(state.detail);
  }
}

// Which of several files it would act on is not for a keystroke to guess.
function refuseSeveral() {
  if (!state.ticked.size) return false;
  toast("That works on one file at a time. Clear the selection first.", "error");
  return true;
}

/* --------------------------------------------------------------- duplicates */

// The category that is not one of the program's: files with the same content.
const DUPLICATES = "duplicates";

// The program looks at no more of them for one file.
const MAX_COPIES = 20;

// Which files have the same content, as far as the program knows by now, and
// how many it has yet to read to be sure. Null when it cannot say. With
// `fresh` it forgets what it knows first. `stopped` is whether the search was.
async function askDuplicates({ fresh = false, stopped = false } = {}) {
  const params = { generation: state.generation };
  if (fresh) params.fresh = "1";
  const found = await api("/api/duplicates", { params });
  if (found.status !== "ok") {
    if (!found.stale) toast(found.message, "error");
    return null;
  }
  return { groups: found.groups, pending: found.pending, unchecked: found.pending.length, truncated: found.truncated, stopped };
}

// Takes note of which selected files have another copy that is not selected.
// That may be the very reason they are: because one stays. Called whenever the
// selection has changed. The note stays with a file until the person selects
// the last of its group, which `chosen`, the files selected just now, tells
// from a group of which nothing else is left.
function noteSpares(chosen = []) {
  const groups = duplicateGroups();
  for (const group of groups) {
    const ticked = group.filter((file) => state.ticked.has(file.id));
    if (ticked.length < group.length) ticked.forEach((file) => state.spares.add(file.id));
  }
  for (const { id } of chosen) {
    const group = groups[grouped.place.get(id)] || [];
    if (group.every((file) => state.ticked.has(file.id))) group.forEach((file) => state.spares.delete(file.id));
  }
}

// Called whenever the files or the groups have changed, before they are shown:
// a file that was selected while a copy stayed behind is not to outlive that
// copy. Where all that is left of a group is selected, that is the one to keep
// now. Gives the files this unticks, without those that have left the folder.
function untickLastCopies() {
  const groups = duplicateGroups();
  const last = new Set();
  for (const id of state.spares) {
    if (!state.ticked.has(id)) continue;
    const group = groups[grouped.place.get(id)];
    if (!group) last.add(id);
    else if (group.every((file) => state.ticked.has(file.id))) last.add(group[0].id);
  }
  for (const id of last) state.ticked.delete(id);
  state.spares = new Set([...state.spares].filter((id) => state.ticked.has(id)));
  noteSpares();
  return state.files.filter((file) => last.has(file.id));
}

// The copies of `file` that stay behind when those with the ids `moving` are
// moved, for the program to look for. One that is on its way elsewhere itself
// does not stay.
function copiesThatStay(file, moving) {
  const group = duplicateGroups()[grouped.place.get(file.id)] || [];
  return group.map((other) => other.id)
    .filter((id) => !moving.has(id) && !state.leaving.has(id))
    .slice(0, MAX_COPIES);
}

// Sends a request that may make one file leave the folder.
async function takeAway(path, body) {
  state.leaving.add(body.id);
  try {
    return await api(path, { method: "POST", body });
  } finally {
    state.leaving.delete(body.id);
  }
}

function reportUnticked(files, note) {
  return openDialog({
    title: `${plural(files.length, "file")} ${files.length === 1 ? "was" : "were"} unselected`,
    confirmText: "OK",
    notice: true,
    build: (body) => {
      body.append(
        el("p", { text: `${note ? `${note} ` : ""}No other copy of these is known to stay in this folder: files have left it or changed, or have yet to be compared.` }),
        nameList(files.map((file) => file.name)),
      );
    },
  });
}

// Only files that share their size with another are read, one request for
// each, so that there is progress to show and it can be stopped. Every search
// reads them anew, unless the last one was stopped: then it goes on there.
async function findDuplicates() {
  const fresh = !state.duplicates?.stopped;
  const stop = new AbortController();
  const progress = progressDialog("Stopping…", () => stop.abort());
  progress.show({ at: 0, of: 1, title: "Looking for duplicates…", name: "" });
  let found;
  let unread = [];
  try {
    found = await askDuplicates({ fresh });
    if (found?.pending.length) {
      unread = await readAll(found.pending, progress, stop.signal);
      found = unread && await askDuplicates({ stopped: stop.signal.aborted });
    }
    if (!found) return;

    const known = new Set(state.files.map((file) => file.id));
    if (!found.groups.flat().every((id) => known.has(id))) {
      const data = await fetchFiles();
      if (!data) return;
      if (data.generation !== state.generation) {
        await refreshAfterFolderChange({ autoSelect: false });
        return;
      }
      takeFiles(data);
    }
    state.duplicates = found;
    state.edits += 1; // a reload under way may not have asked for any
    state.filter = "";
    $("search").value = "";
    if (found.groups.length) state.category = DUPLICATES;
    await showFiles({ select: found.groups[0]?.[0] });
  } finally {
    progress.hide();
  }

  if (!found.groups.length) toast(noDuplicates(found, stop.signal.aborted), "ok");
  if (unread.length) await reportUnread(unread);
}

// Has the program work out the checksums of `files`. Gives those it could not
// read, as [file, message], or null when there is no point in going on.
async function readAll(files, progress, signal) {
  const unread = [];
  const total = files.reduce((sum, file) => sum + file.size, 0);
  let read = 0;
  for (const [index, file] of files.entries()) {
    progress.show({
      at: read,
      of: total,
      title: `Comparing file ${index + 1} of ${files.length}…`,
      name: `${file.name} · ${formatSize(file.size)}`,
      note: unread.length ? `${unread.length} could not be read` : "",
    });
    let result;
    do {
      result = await api("/api/hash", { params: { id: file.id }, signal });
      // Being read already, if this was stopped before and started again.
      if (result.busy) await new Promise((resolve) => setTimeout(resolve, 250));
    } while (result.busy && !signal.aborted);

    if (signal.aborted) return unread;
    if (result.stale) return null; // the page is loading the other folder already
    if (result.unreachable) {
      toast(result.message, "error");
      return null;
    }
    if (result.status !== "ok") unread.push([file, result.message]);
    read += file.size;
  }
  return unread;
}

function noDuplicates({ unchecked, truncated }, stopped) {
  if (stopped) return "Stopped. No duplicates among the files compared so far.";
  if (unchecked) return "No duplicates among the files that could be read.";
  if (truncated) return `No duplicates among the first ${state.limit} entries of this folder.`;
  return "No duplicates in this folder.";
}

function reportUnread(unread) {
  return openDialog({
    title: `${plural(unread.length, "file")} could not be compared`,
    confirmText: "OK",
    notice: true,
    build: (body) => {
      body.append(nameList(unread.map(([file, message]) => `${file.name} — ${message}`)));
    },
  });
}

// The groups of the files that are still here, the one to keep first in each.
// Remembered until the files or the groups change.
const grouped = { files: null, from: null, result: [], place: new Map() };

function duplicateGroups() {
  const from = state.duplicates?.groups || null;
  if (grouped.files !== state.files || grouped.from !== from) {
    const byId = new Map(state.files.map((file) => [file.id, file]));
    grouped.files = state.files;
    grouped.from = from;
    grouped.result = (from || []).map((ids) => ids.map((id) => byId.get(id)).filter(Boolean))
      .filter((group) => group.length > 1);
    grouped.place = new Map(grouped.result.flatMap((group, index) => group.map((file) => [file.id, index])));
  }
  return grouped.result;
}

// A file with a new name still has the same content.
function renameDuplicate(id, newId) {
  if (!state.duplicates?.groups.some((group) => group.includes(id))) return;
  const groups = state.duplicates.groups.map((group) => group.map((other) => (other === id ? newId : other)));
  state.duplicates = { ...state.duplicates, groups };
}

function keepMark() {
  return el("span", { class: "keepmark", text: "keep · ", title: "The oldest of these. “Select extra copies” leaves it alone." });
}

function setKeep(node) {
  const group = state.category === DUPLICATES && duplicateGroups()[grouped.place.get(node.dataset.id)];
  node.dataset.keep = String(Boolean(group) && group[0].id === node.dataset.id);
}

// The nodes of `files`, with one from `makeGap` between two groups.
function withGaps(files, makeNode, makeGap) {
  if (state.category !== DUPLICATES) return files.map(makeNode);
  duplicateGroups();
  return files.flatMap((file, index) => {
    const same = index === 0 || grouped.place.get(file.id) === grouped.place.get(files[index - 1].id);
    return same ? [makeNode(file)] : [makeGap(), makeNode(file)];
  });
}

function renderDuplicatesNote() {
  const note = $("dupnote");
  note.hidden = state.category !== DUPLICATES;
  note.textContent = "";
  if (note.hidden) return;

  const groups = duplicateGroups();
  const extra = groups.reduce((sum, group) => sum + group.length - 1, 0);
  const bytes = groups.reduce((sum, group) => sum + (group.length - 1) * group[0].size, 0);
  const copies = `${extra} extra ${extra === 1 ? "copy" : "copies"}`;
  note.append(el("p", {}, [el("strong", { text: `${plural(groups.length, "group")} · ${copies} · ${formatSize(bytes)}` })]));
  if (state.duplicates.unchecked) {
    note.append(el("p", { text: `Not complete: ${plural(state.duplicates.unchecked, "file")} not compared yet. Press “Find duplicates” to ${state.duplicates.stopped ? "go on" : "search again"}.` }));
  }
  if (state.duplicates.truncated) {
    note.append(el("p", { text: `Only the first ${state.limit} entries of this folder were looked at.` }));
  }
}

function showStage() {
  const hasFiles = state.files.length > 0;
  const grid = state.view === "grid";
  $("gallery").hidden = !(grid && hasFiles);
  $("detail").hidden = grid || !state.detail;
  $("placeholder").hidden = (grid && hasFiles) || Boolean(state.detail);
  if ($("placeholder").hidden) return;
  $("placeholder-text").textContent = state.stopped
    ? "file_organizer has stopped. You can close this tab."
    : hasFiles ? "Choose a file to review." : "This folder has no files to review.";
}

async function selectFile(id, { scroll = true } = {}) {
  state.selectedId = id;
  markSelection();
  if (scroll) scrollSelectionIntoView();

  const data = await api("/api/file", { params: { id } });
  if (state.selectedId !== id) return;
  if (data.status === "error") {
    // Drop the entry rather than reloading: if the folder still offers this
    // file, reloading would just select it again and ask again, forever.
    toast(data.message, "error");
    editFiles(state.files.filter((file) => file.id !== id));
    state.selectedId = null;
    await showFiles({ autoSelect: false });
    return;
  }
  state.detail = data;
  renderDetail();
  showStage();
}

function renderDetail() {
  const detail = state.detail;
  if (!detail) return;

  const meta = CATEGORIES[category(detail.category)];
  const glyph = $("d-glyph");
  glyph.textContent = "";
  glyph.className = `fileglyph cat-${category(detail.category)}`;
  glyph.append(icon(meta.icon));

  $("d-name").textContent = detail.name;
  $("d-kind").textContent = detail.kind;

  renderBadges(detail);
  renderActions(detail);
  renderPreview(detail);
  renderFields(detail);
  renderSections(detail);
}

function renderBadges(detail) {
  const bar = $("d-badges");
  bar.textContent = "";
  const badges = [];
  if (detail.mismatch) badges.push(["warn", "i-warning", "Extension does not match content"]);
  if (detail.executable) badges.push(["danger", "i-code", "Executable — opening is disabled"]);
  if (detail.symlink) badges.push(["info", "i-link", "Symbolic link"]);
  if (detail.hidden) badges.push(["", "i-eye", "Hidden (dotfile)"]);
  if (detail.size === 0 && !detail.symlink) badges.push(["", "i-other", "Empty file"]);
  for (const [kind, glyph, label] of badges) {
    bar.append(el("span", { class: `badge${kind ? ` ${kind}` : ""}` }, [icon(glyph), el("span", { text: label })]));
  }
}

function renderActions(detail) {
  const bar = $("d-actions");
  bar.textContent = "";

  // While several files are selected these would not be about the file they
  // stand under, or not work at all.
  const several = state.ticked.size > 0;
  const add = (label, glyph, handler, { enabled = true, className = "btn", title = null } = {}) => {
    const usable = enabled && !several;
    const button = el("button", {
      type: "button", class: className, title: several ? "Clear the selection to act on this file" : title, disabled: !usable,
    }, [
      icon(glyph),
      el("span", { text: label }),
    ]);
    if (usable) button.addEventListener("click", handler);
    bar.append(button);
  };

  const readOnly = Boolean(state.session?.readOnly);
  if (!readOnly) {
    add("Open", "i-open", openFile, {
      enabled: detail.openable,
      title: detail.openable
        ? "Open with the system default application (o)"
        : "Disabled: executable content, a launcher file type, or not a regular file",
    });
    add("Rename", "i-rename", renameFile, { title: "Rename in place (r)" });
    add("Copy to…", "i-copy", () => transferFile("copy"), { enabled: !detail.symlink, title: "Copy to another folder (c)" });
    add("Move to…", "i-move", () => transferFile("move"), { enabled: !detail.symlink, title: "Move to another folder (m)" });
  }
  add("Checksum", "i-hash", checksumFile, { enabled: !detail.symlink, title: "SHA-256 of the contents (h)" });
  if (!readOnly) {
    add(`Move to ${trashName()}`, "i-trash", trashFile, { title: `Move to the ${trashName()} (d)` });
    add("Delete permanently", "i-warning", deleteFile, { className: "btn danger", title: "Delete for good (p)" });
  }
}

function renderPreview(detail) {
  const box = $("d-preview");
  box.textContent = "";
  if (detail.media === "image") box.append(imagePreview(detail));
  else if (detail.media === "audio") box.append(audioPreview(detail));
  else if (detail.media === "video") box.append(videoPreview(detail));
  else if (detail.textual) loadTextPreview(detail, box);
  else box.append(noPreview(previewExcuse(detail)));
}

function previewExcuse(detail) {
  if (detail.symlink) return "Links are described, not followed — open the target itself to see it.";
  if (detail.format === "svg") return "SVG is shown as text rather than drawn, so nothing inside it can run.";
  if (detail.format === "pdf") return "PDFs are not drawn in this page — use Open to view it in your usual application.";
  if (detail.size === 0) return "This file is empty.";
  return "No preview for this kind of file — use Open to view it in your usual application.";
}

function noPreview(message) {
  return el("div", { class: "nopreview" }, [icon("i-eye"), el("span", { text: message })]);
}

function imagePreview(detail) {
  const frame = el("div", { class: "mediaframe" });
  const caption = el("div", { class: "mediacaption", text: "Loading preview…" });
  const image = new Image();
  image.alt = "";
  image.decoding = "async";
  image.addEventListener("load", () => {
    caption.textContent = `${image.naturalWidth} × ${image.naturalHeight} px — click the image to zoom`;
  });
  image.addEventListener("error", () => {
    frame.replaceChildren(noPreview("Your browser could not decode this image."));
    caption.remove();
  });
  image.addEventListener("click", () => image.classList.toggle("zoom"));
  image.src = rawUrl(detail.id);
  frame.append(image);
  return el("div", {}, [frame, caption]);
}

function audioPreview(detail) {
  const tags = metadataMap(detail);
  const title = tags.get("Title") || detail.name;
  const line = ["Artist", "Album", "Year"].map((key) => tags.get(key)).filter(Boolean).join(" · ");
  const player = el("audio", { controls: true, preload: "metadata", src: rawUrl(detail.id) });
  const meta = el("div", { class: "meta" }, [
    el("div", { class: "track", text: title }),
    el("div", { class: "sub", text: line || detail.kind }),
    player,
  ]);
  const wrap = el("div", { class: "player" }, [
    el("span", { class: "art" }, [icon("i-audio")]),
    meta,
  ]);
  player.addEventListener("error", () => {
    player.replaceWith(noPreview("Your browser could not play this audio file."));
  });
  return wrap;
}

function videoPreview(detail) {
  const video = el("video", { controls: true, preload: "metadata", src: rawUrl(detail.id) });
  const frame = el("div", { class: "mediaframe" }, [video]);
  video.addEventListener("error", () => {
    frame.replaceChildren(noPreview("Your browser could not play this video file."));
  });
  return frame;
}

async function loadTextPreview(detail, box) {
  box.replaceChildren(el("div", { class: "nopreview" }, [icon("i-eye"), el("span", { text: "Reading the file…" })]));
  const data = await api("/api/text", { params: { id: detail.id } });
  if (!state.detail || state.detail.id !== detail.id) return;
  if (data.status !== "ok") {
    box.replaceChildren(noPreview(data.message || "This file could not be previewed."));
    return;
  }

  const lines = el("ol", { class: "code" });
  if (!data.lines.length) {
    lines.append(el("li", {}, [el("code", { class: "empty", text: "(this file is empty)" })]));
  }
  for (const line of data.lines) {
    lines.append(el("li", {}, [el("code", { text: line })]));
  }

  box.replaceChildren(el("div", { class: "textview" }, [
    el("header", {}, [icon("i-eye"), el("span", { text: "Text preview" })]),
    lines,
    data.truncated ? el("div", { class: "truncnote", text: "Preview truncated — only the beginning of the file is shown." }) : null,
  ]));
}

function metadataMap(detail) {
  const map = new Map();
  for (const section of detail.sections || []) {
    for (const field of section.fields) map.set(field.label, field.value);
  }
  return map;
}

function renderFields(detail) {
  const list = $("d-fields");
  list.textContent = "";
  const rows = detail.fields.slice();
  const checksum = state.checksums.get(detail.id);
  if (checksum) rows.push({ label: "SHA-256", value: checksum });

  rows.forEach((field, index) => {
    const stripe = index % 2 === 1 ? " stripe" : "";
    const flagged = field.label === "Warning" ? " flagged" : "";
    const mono = field.label === "SHA-256" ? " mono" : "";
    list.append(el("dt", { class: stripe.trim() || null, text: field.label }));
    list.append(el("dd", { class: `${stripe}${flagged}${mono}`.trim() || null, text: field.value }));
  });
}

function renderSections(detail) {
  const box = $("d-sections");
  box.textContent = "";
  for (const section of detail.sections || []) {
    const card = el("section", { class: "card" }, [el("header", { text: section.title })]);
    if (!section.fields.length) {
      card.append(el("div", { class: "none", text: "Nothing found in this file." }));
    } else {
      const list = el("dl", { class: "fields" });
      section.fields.forEach((field, index) => {
        const stripe = index % 2 === 1 ? "stripe" : null;
        list.append(el("dt", { class: stripe, text: field.label }));
        list.append(el("dd", { class: stripe, text: field.value }));
      });
      card.append(list);
    }
    box.append(card);
  }
}

function renderGallery() {
  const files = visibleFiles();
  showNodes($("gallery"), files.length
    ? withGaps(files, (file) => nodeFor(file, tiles, makeTile), () => el("div", { class: "groupgap" }))
    : [el("p", { class: "emptynote", text: "Nothing to show here." })]);
}

function makeTile(file) {
  const meta = CATEGORIES[category(file.category)];
  const thumb = el("div", { class: `thumb${file.media === "image" ? " image" : ""}` });
  if (file.media === "image") {
    const image = new Image();
    image.alt = "";
    image.loading = "lazy";
    image.decoding = "async";
    image.addEventListener("error", () => thumb.replaceChildren(icon(meta.icon, `cat-${category(file.category)}`)));
    image.src = rawUrl(file.id);
    thumb.append(image);
  } else {
    thumb.append(icon(meta.icon, `cat-${category(file.category)}`));
  }

  const tile = el("button", {
    type: "button",
    class: "tile",
    "data-id": file.id,
    title: file.name,
  }, [
    tickBox(file),
    thumb,
    el("span", { class: "cap" }, [
      el("span", { class: "nm", text: file.name }),
      el("span", { class: "mt" }, [keepMark(), `${formatSize(file.size)} · ${formatDay(file.modified)}`]),
    ]),
  ]);
  tile.addEventListener("click", async (event) => {
    if (clickedTick(event, file)) return;
    await selectFile(file.id);
    setView("list");
  });
  return tile;
}

/* -------------------------------------------------------------------actions */

async function openFile() {
  const file = currentFile();
  if (!file || refuseReadOnly() || refuseSeveral()) return;

  const body = { id: file.id };
  const result = await confirmAndRepeat(await api("/api/open", { method: "POST", body }), "/api/open", body, {
    title: "Open a file that may be disguised?",
    confirmText: "Open anyway",
  });
  if (!result) return;
  toast(result.message, result.status === "ok" ? "ok" : "error");
}

async function renameFile() {
  const file = currentFile();
  if (!file || refuseReadOnly() || refuseSeveral()) return;

  const name = await textDialog({
    title: "Rename file",
    label: "New name",
    value: file.name,
    confirmText: "Rename",
    hint: "A name is a single file name: no slashes, and nothing is ever overwritten.",
  });
  if (!name || name === file.name) return;

  const result = await api("/api/rename", { method: "POST", body: { id: file.id, name } });
  toast(result.message, result.status === "ok" ? "ok" : "error");
  if (result.status === "ok") await fileChanged(file.id, result.id);
}

function transfer(kind) {
  return state.ticked.size ? transferTicked(kind) : transferFile(kind);
}

function destinationDialog(kind, { title, intro = [] }) {
  return textDialog({
    title,
    intro,
    label: "Destination folder",
    value: startingPath(),
    confirmText: kind === "copy" ? "Copy" : "Move",
    mono: true,
    hint: "A name on its own is a folder inside this one. You are asked before a new folder is created.",
    quickPicks: destinationPicks(),
  });
}

async function transferFile(kind) {
  const file = currentFile();
  if (!file || refuseReadOnly()) return;

  const destination = await destinationDialog(kind, { title: kind === "copy" ? "Copy to folder" : "Move to folder" });
  if (!destination) return;

  const body = { id: file.id, destination };
  const send = (more) => (kind === "move" ? takeAway("/api/move", { ...body, ...more })
    : api("/api/copy", { method: "POST", body: { ...body, ...more } }));
  let result = await send();
  // Agreeing covers the folders that were listed and no others: should more of
  // them be missing by then, the program answers with the new list.
  while (result.status === "missing") {
    if (!(await newFolderDialog(result.folders, kind, file.name))) return;
    result = await send({ createFolders: result.folders });
    // The new folder may be inside this one, and is then offered as a pick.
    if (result.status === "ok") await loadSession();
  }
  if (result.status === "conflict") {
    const go = await typedYesDialog({
      title: "Overwrite the file there?",
      content: [`${result.message}.`],
      detail: "The file already in that folder will be replaced. It cannot be undone.",
      confirmText: "Overwrite",
    });
    if (!go) return;
    result = await send({ overwrite: true, confirm: "yes" });
  }
  if (result.recentFolders) state.session.recentFolders = result.recentFolders;

  toast(result.message, result.status === "ok" ? "ok" : "error");
  if (result.status !== "ok") return;
  // The program answers with the file's id while it is still in this folder
  // (a copy, a dry run, a move to where it already is) and with none once
  // it has left.
  await fileChanged(file.id, result.id, neighbourOf(file.id));
}

/* ----------------------------------- copying, moving or trashing several */

function transferTicked(kind) {
  return sendTicked(kind, (files) => destinationDialog(kind, {
    title: `${kind === "copy" ? "Copy" : "Move"} ${plural(files.length, "file")}`,
    intro: tickedIntro(files),
  }));
}

function trashTicked() {
  return sendTicked("trash", (files) => (
    trashDialog(`${plural(files.length, "file")} `, tickedIntro(files), "They can be taken out again")
  ));
}

// Every file takes the same request, one after the other, that it would take
// on its own, so the program checks each of them as it always does. What is
// never sent from here is an agreement to overwrite or to delete for good: a
// file whose name is taken, or that has no Trash, is skipped, and can be dealt
// with on its own.
//
// `ask` puts the one question there is for all of the files, and gives the
// destination, or anything else that is not false for the Trash.
async function sendTicked(kind, ask) {
  if (refuseReadOnly()) return;
  const files = tickedFiles();
  // What holds now has to hold for the whole batch, whatever becomes of the
  // selection while files are on their way.
  const spares = new Set(kind === "copy" ? [] : state.spares);
  const { generation } = state;
  const destination = await ask(files);
  if (!destination) return;
  if (kind !== "copy" && state.generation === generation && !files.every((file) => state.ticked.has(file.id))) {
    toast("The selection has changed meanwhile, so nothing was moved.", "error");
    return;
  }

  const progress = progressDialog("Stopping after this file…");
  let outcome;
  try {
    outcome = await sendEach(kind, files, destination, progress, spares);
    outcome.told = await showOutcome(outcome);
  } finally {
    progress.hide();
  }
  await reportOutcome(kind, destination, files.length, outcome);
}

function nameList(items) {
  return el("ul", { class: "names" }, items.map((text) => el("li", { text })));
}

function tickedIntro(files) {
  const hidden = files.length - countShown(files);
  return [
    nameList(files.map((file) => file.name)),
    hidden ? el("p", {}, [el("strong", { text: `${hidden} of them` }), ` ${hidden === 1 ? "is" : "are"} hidden by the filter.`]) : null,
  ].filter(Boolean);
}

// Sends the files off one by one and sorts them by what became of them:
//   done     it worked — `gone` has the ids of those that left the folder
//   notes    what the program had to say about one of those all the same
//   idle     the very same file is there already, so there was nothing to do
//   taken    a file of that name is there, and was left alone
//   kept     there is no Trash for it, as the message that says why
//   failed   refused or gone wrong, as [file, message]
//   unsure   sent, but no answer came back
//   untried  what was left when the batch stopped, for the reason in `ended`
//
// `spares` are the ids of those that were selected while another copy was not.
// Each is sent along with the copies of it that stay behind. The program looks
// for them right before it moves the file, and if none is there the batch ends:
// what else has changed is for the person to see first.
async function sendEach(kind, files, destination, progress, spares) {
  const outcome = {
    done: [], gone: new Set(), notes: [], idle: [], taken: [], kept: [], failed: [], unsure: [], untried: [], ended: null, created: false,
  };
  const moving = new Set(files.map((file) => file.id));
  let agreed = [];

  for (const [index, file] of files.entries()) {
    if (progress.stopping()) outcome.ended = "stopped";
    if (outcome.ended) {
      outcome.untried = files.slice(index);
      break;
    }
    progress.show({
      at: index,
      of: files.length,
      title: `${kind === "copy" ? "Copying" : "Moving"} ${index + 1} of ${files.length}${kind === "trash" ? ` to the ${trashName()}` : ""}…`,
      name: file.name,
      note: [
        spares.has(file.id) ? "First it is compared with the copy that stays" : "",
        outcome.taken.length + outcome.kept.length ? `${outcome.taken.length + outcome.kept.length} skipped` : "",
        outcome.failed.length ? `${outcome.failed.length} failed` : "",
      ].filter(Boolean).join(" · "),
    });

    // The agreement to new folders holds until a file is there. Should they be
    // missing after that, a disk may have been unmounted, and what is agreed to
    // now would be created underneath it: that is a new question. A dry run
    // creates nothing, so there they are missing each time.
    const more = spares.has(file.id) ? { copies: copiesThatStay(file, moving) } : {};
    const where = () => (kind === "trash" ? {} : { destination, createFolders: agreed });
    const send = () => api(`/api/${kind}`, { method: "POST", body: { id: file.id, ...where(), ...more } });
    let result = await send();
    while (result.status === "missing") {
      if (!(await newFolderDialog(result.folders, kind, plural(files.length - index, "file")))) break;
      agreed = result.folders;
      outcome.created = true;
      result = await send();
    }
    if (result.recentFolders) state.session.recentFolders = result.recentFolders;

    if (result.status === "missing") {
      outcome.ended = "declined";
      outcome.untried = files.slice(index);
      break;
    } else if (result.status === "alone") {
      outcome.ended = "alone";
      outcome.untried = files.slice(index);
      break;
    } else if (result.stale) {
      outcome.ended = "stale";
      outcome.untried = files.slice(index);
      break;
    } else if (result.status === "ok" && (result.transferred || kind === "trash")) {
      outcome.done.push(file);
      if (result.note) outcome.notes.push(result.message);
      if (!state.session.dryRun) agreed = [];
      if (!result.id) outcome.gone.add(file.id);
    } else if (result.status === "ok") {
      outcome.idle.push(file);
    } else if (result.status === "conflict") {
      outcome.taken.push(file);
    } else if (result.status === "no_trash") {
      outcome.kept.push(result.message);
    } else if (result.unreachable) {
      outcome.unsure.push(file);
      outcome.ended = "unreachable";
    } else {
      outcome.failed.push([file, result.message]);
    }
  }
  return outcome;
}

// The dialog that is up while files are on their way. It starts on its title
// and not on Stop, so an Enter held down from the dialog before cannot stop
// what it has just started.
//
// It has to stay up until the last file is done, underneath any question about
// new folders, since it is what keeps the page from starting anything else
// meanwhile. Esc only stops, then; see onKeyDown, because a browser lets a
// dialog refuse to be cancelled once and closes it the next time. Should it be
// closed all the same, it comes back.
//
// `stopNote` is what it says once stopped, and `onStop` is called right then.
function progressDialog(stopNote, onStop = () => {}) {
  const node = $("progress");
  const stop = $("progress-stop");
  let stopping = false;
  let up = false;
  const open = () => {
    up = true;
    if (node.open) return;
    node.showModal();
    $("progress-title").focus();
  };
  const halt = () => {
    stopping = true;
    stop.disabled = true;
    $("progress-note").textContent = stopNote;
    onStop();
  };
  stop.onclick = halt;
  node.oncancel = (event) => {
    event.preventDefault();
    halt();
  };
  node.onclose = () => {
    if (!up) return;
    open();
    // That put it on top of a question that may be waiting for its answer.
    const question = $("dialog");
    if (question.open) {
      question.close();
      question.showModal();
    }
  };
  stop.disabled = false;

  return {
    stopping: () => stopping,
    hide() {
      up = false;
      node.close();
    },
    show({ at, of, title, name, note = "" }) {
      $("progress-title").textContent = title;
      $("progress-bar").max = of;
      $("progress-bar").value = at;
      $("progress-name").textContent = name;
      if (!stopping) $("progress-note").textContent = note;
      open();
    },
  };
}

// Brings the page up to date once, however many files there were. Whatever
// did not get there stays selected, unless it is the last copy by now; gives
// whether that was so, which the person is then told.
async function showOutcome({ done, gone, ended, created }) {
  if (ended === "stale") return false; // the page is loading the other folder already

  const current = state.selectedId;
  const next = gone.has(current) ? neighbourOf(current, gone) : current;
  for (const file of done) state.ticked.delete(file.id);
  for (const id of gone) state.checksums.delete(id);

  if (gone.size) editFiles(state.files.filter((file) => !gone.has(file.id)));
  if (ended === "alone" || (gone.size && state.truncated)) {
    return reload({ select: next, note: done.length ? "" : "Nothing was moved." });
  }
  // A new folder may be inside this one, and is then offered as a pick.
  if (created && ended !== "unreachable") await loadSession();
  if (gone.size) return showFiles({ select: next });
  noteSpares();
  renderTicks();
  return false;
}

const ENDED = {
  stopped: "You stopped before these:",
  declined: "You did not agree to a new folder, so these were not sent:",
  alone: "The copy that was to stay in this folder is gone, has changed, or is being moved itself, so these were not sent:",
  stale: "Another tab opened a different folder, so these were not sent:",
  unreachable: "The program stopped answering, so these were not sent:",
};

// Nothing out of the ordinary takes a line in passing; anything that did not
// get there is listed by name until it has been read.
async function reportOutcome(kind, destination, total, outcome) {
  const { done, notes, idle, taken, kept, failed, unsure, untried, ended, told } = outcome;
  const dryRun = Boolean(state.session?.dryRun);
  const did = { copy: "copied", move: "moved", trash: `moved to the ${trashName()}` }[kind];
  const known = ended === "declined" || (ended === "alone" && told);
  if (known && !done.length && !taken.length && !kept.length && !failed.length) return;
  const left = notes.length + taken.length + kept.length + failed.length + unsure.length + untried.length;
  if (!left && !done.length) {
    toast("The selected files are in that folder already — nothing to do.", "ok");
    return;
  }
  if (!left && !idle.length) {
    toast(`${dryRun ? "[dry run] would " : ""}${{
      copy: dryRun ? "copy" : "Copied",
      move: dryRun ? "move" : "Moved",
      trash: dryRun ? "move" : "Moved",
    }[kind]} ${plural(done.length, "file")} to ${kind === "trash" ? `the ${trashName()}` : destination}.`, "ok");
    return;
  }

  const part = (text, names) => (names.length ? [el("p", { text }), nameList(names)] : []);
  const names = (files) => files.map((file) => file.name);
  await openDialog({
    title: `${dryRun ? "[dry run] " : ""}${done.length} of ${plural(total, "file")} ${dryRun ? `would be ${did}` : did}`,
    confirmText: "OK",
    notice: true,
    build: (body) => {
      body.append(
        ...part("Moved, but something was left behind:", notes),
        ...part(`Skipped, because ${destination} already has a file of that name:`, names(taken)),
        ...part("Left where they are, because there is no Trash for them:", kept),
        ...part(kind === "copy" ? "Could not be copied:" : "Could not be moved:",
          failed.map(([file, message]) => `${file.name} — ${message}`)),
        ...part(`No answer came back for this one, so it may have been ${did} all the same. Reload (R) to see:`, names(unsure)),
        ...part(ENDED[ended], names(untried)),
        ...part(`Not ${did}, because the very same file is there already:`, names(idle)),
      );
      if (ended !== "stale" && !told) {
        body.append(el("p", { class: "hint", text: "The files named here stay selected as long as they are in this folder." }));
      }
    },
  });
}

// Where there is no Trash the file is still there, and deleting it for good
// is offered instead.
async function trashFile() {
  const file = currentFile();
  if (!file || refuseReadOnly() || refuseSeveral()) return;
  if (!(await trashOneDialog(file))) return;

  const next = neighbourOf(file.id);
  const result = await takeAway("/api/trash", { id: file.id });
  if (result.status === "no_trash") {
    await deleteForGood(file, result.message);
    return;
  }
  toast(result.message, result.status === "ok" ? "ok" : "error");
  if (result.status === "ok") await fileChanged(file.id, result.id, next);
}

async function deleteFile() {
  const file = currentFile();
  if (!file || refuseReadOnly() || refuseSeveral()) return;
  await deleteForGood(file);
}

async function deleteForGood(file, reason = null) {
  if (!(await deleteDialog(file, reason))) return;

  const next = neighbourOf(file.id);
  const result = await takeAway("/api/delete", { id: file.id, confirm: "yes" });
  toast(result.message, result.status === "ok" ? "ok" : "error");
  if (result.status === "ok") await fileChanged(file.id, result.id, next);
}

// Ids carry the folder they were issued for, so a checksum that finishes
// after the page moved to another folder lands on no file there.
async function checksumFile() {
  const file = currentFile();
  if (!file || state.hashing.has(file.id) || refuseSeveral()) return;
  if (file.size > 50 * 1024 * 1024) toast("Computing SHA-256 — this may take a moment.", "info");

  state.hashing.add(file.id);
  let result;
  try {
    result = await api("/api/hash", { params: { id: file.id } });
  } finally {
    state.hashing.delete(file.id);
  }
  if (result.status !== "ok") {
    toast(result.message, "error");
    return;
  }
  state.checksums.set(file.id, result.sha256);
  if (state.detail && state.detail.id === file.id) renderFields(state.detail);
  toast("SHA-256 added to the file information.", "ok");
}

async function changeFolder(path) {
  const body = { path };
  const result = await confirmAndRepeat(await api("/api/folder", { method: "POST", body }), "/api/folder", body, {
    title: "Open a system or home folder?",
    confirmText: "Open it anyway",
  });
  if (!result) return;
  if (result.status !== "ok") {
    toast(result.message, "error");
    return;
  }
  await refreshAfterFolderChange();
}

// Forgets everything about the folder the page was showing and loads the
// one the program is in now.
async function refreshAfterFolderChange({ autoSelect = true } = {}) {
  state.selectedId = null;
  state.ticked.clear();
  state.spares.clear();
  state.duplicates = null;
  state.detail = null;
  state.filter = "";
  $("search").value = "";
  await reload({ autoSelect });
  showStage();
}

async function chooseFolder() {
  const path = await textDialog({
    title: "Open another folder",
    label: "Folder",
    value: startingPath(),
    confirmText: "Open",
    mono: true,
    hint: "Only the files directly inside the folder are listed; subfolders are never touched.",
    quickPicks: folderPicks(),
  });
  if (path) await changeFolder(path);
}

async function quitProgram() {
  const go = await confirmDialog({
    title: "Stop file_organizer?",
    message: "The program stops and this page stops working. Your files are left exactly as they are.",
    confirmText: "Stop the program",
    danger: true,
  });
  if (!go) return;

  const result = await api("/api/quit", { method: "POST", body: { confirm: "yes" } });
  toast(result.message || "Stopping.", "ok");
  state.stopped = true;
  state.detail = null;
  state.files = [];
  state.selectedId = null;
  document.title = "File Organizer — stopped";
  renderList();
  renderChips();
  renderCounts();
  showStage();
}

// The id to land on once the current file is gone.
// The file to show once the one with that id has left, and with it those in
// `gone`: the next one that stays, or else the last one before it.
function neighbourOf(id, gone = new Set()) {
  const files = visibleFiles();
  const index = files.findIndex((file) => file.id === id);
  if (index < 0) return null;
  const stays = (file) => !gone.has(file.id);
  const next = files.slice(index + 1).find(stays) || files.slice(0, index).reverse().find(stays);
  return next ? next.id : null;
}

function moveSelection(step) {
  const files = visibleFiles();
  if (!files.length) return;
  const index = files.findIndex((file) => file.id === state.selectedId);
  const target = files[Math.min(Math.max(index + step, 0), files.length - 1)] || files[0];
  if (target && target.id !== state.selectedId) selectFile(target.id);
}

/* ---------------------------------------------------------------- view/theme */

function setView(view) {
  state.view = view;
  $("view-list").setAttribute("aria-pressed", String(view === "list"));
  $("view-grid").setAttribute("aria-pressed", String(view === "grid"));
  if (view === "grid") renderGallery();
  showStage();
  markSelection();
}

function storedTheme() {
  try {
    return window.localStorage.getItem(THEME_KEY);
  } catch {
    return null;
  }
}

function applyTheme(theme, remember) {
  document.documentElement.setAttribute("data-theme", theme);
  const use = $("act-theme").querySelector("use");
  use.setAttribute("href", theme === "dark" ? "#i-sun" : "#i-moon");
  $("act-theme").title = theme === "dark" ? "Switch to the light theme (T)" : "Switch to the dark theme (T)";
  if (!remember) return;
  try {
    window.localStorage.setItem(THEME_KEY, theme);
  } catch {
    /* a browser that refuses storage still gets the theme, just not the memory */
  }
}

function currentTheme() {
  return document.documentElement.getAttribute("data-theme") ||
    (window.matchMedia("(prefers-color-scheme: light)").matches ? "light" : "dark");
}

/* ------------------------------------------------------------------ keyboard */

const SHORTCUTS = {
  o: openFile,
  r: renameFile,
  c: () => transfer("copy"),
  m: () => transfer("move"),
  x: () => toggleTick(currentFile()),
  d: () => (state.ticked.size ? trashTicked() : trashFile()),
  p: deleteFile,
  h: checksumFile,
};

function onKeyDown(event) {
  if (event.key === "Escape" && $("progress").open && !$("dialog").open) {
    event.preventDefault();
    $("progress-stop").click();
    return;
  }
  if (event.metaKey || event.ctrlKey || event.altKey) return;
  if (document.querySelector("dialog[open]")) return;

  const target = event.target;
  const typing = target instanceof HTMLElement &&
    (target.tagName === "INPUT" || target.tagName === "SELECT" || target.isContentEditable);
  if (typing) {
    if (event.key === "Escape") {
      target.blur();
      if (target.id === "search") {
        target.value = "";
        applyFilter("");
      }
    }
    return;
  }

  if (event.key === "ArrowDown" || event.key === "j") {
    event.preventDefault();
    moveSelection(1);
    return;
  }
  if (event.key === "ArrowUp" || event.key === "k") {
    event.preventDefault();
    moveSelection(-1);
    return;
  }
  if (event.key === "/") {
    event.preventDefault();
    $("search").focus();
    return;
  }
  if (event.key === "?") {
    $("shortcuts").showModal();
    return;
  }
  if (event.key === "R") {
    reload({ select: state.selectedId });
    return;
  }
  if (event.key === "T" || event.key === "t") {
    applyTheme(currentTheme() === "dark" ? "light" : "dark", true);
    return;
  }
  if (event.key === "g") {
    setView(state.view === "grid" ? "list" : "grid");
    return;
  }
  if (event.key === "Escape" && state.filter) {
    $("search").value = "";
    applyFilter("");
    return;
  }
  if (event.key === "Escape") {
    untickAll();
    return;
  }
  if (event.key === "a") {
    event.preventDefault();
    tickAllShown();
    return;
  }

  const action = SHORTCUTS[event.key];
  if (action && (currentFile() || state.ticked.size)) {
    event.preventDefault();
    action();
  }
}

function applyFilter(value) {
  state.filter = value;
  renderList();
  renderCounts();
  if (state.view === "grid") renderGallery();
}

/* ---------------------------------------------------------------------- init */

function wireUp() {
  $("search").addEventListener("input", (event) => applyFilter(event.target.value));
  $("sort").addEventListener("change", (event) => {
    state.sort = event.target.value;
    renderList();
    if (state.view === "grid") renderGallery();
  });
  $("view-list").addEventListener("click", () => setView("list"));
  $("view-grid").addEventListener("click", () => setView("grid"));
  $("find-duplicates").addEventListener("click", findDuplicates);
  $("tick-all").addEventListener("click", tickAllShown);
  $("tick-none").addEventListener("click", untickAll);
  $("ticked-copy").addEventListener("click", () => transferTicked("copy"));
  $("ticked-move").addEventListener("click", () => transferTicked("move"));
  $("ticked-trash").addEventListener("click", trashTicked);
  // Shift-click takes a range of files, not of the text between them.
  document.addEventListener("mousedown", (event) => {
    if (event.shiftKey && event.target.closest(".tick")) event.preventDefault();
  });
  $("act-folder").addEventListener("click", chooseFolder);
  $("act-refresh").addEventListener("click", () => reload({ select: state.selectedId }));
  $("act-theme").addEventListener("click", () => applyTheme(currentTheme() === "dark" ? "light" : "dark", true));
  $("act-help").addEventListener("click", () => $("shortcuts").showModal());
  $("act-quit").addEventListener("click", quitProgram);
  $("shortcuts-close").addEventListener("click", () => $("shortcuts").close());
  $("shortcuts-done").addEventListener("click", () => $("shortcuts").close());
  document.addEventListener("keydown", onKeyDown);
}

async function main() {
  applyTheme(storedTheme() || currentTheme(), Boolean(storedTheme()));
  wireUp();

  if (!TOKEN) {
    $("placeholder-text").textContent =
      "This page needs the one-time address that file_organizer printed in your terminal.";
    return;
  }
  if (!(await loadSession())) return;
  const data = await fetchFiles();
  if (!data) return;
  takeFiles(data);

  const startCategory = state.session.mode === "photo" ? "photo" : state.session.mode === "audio" ? "audio" : "all";
  if (state.files.some((file) => category(file.category) === startCategory)) state.category = startCategory;

  renderChips();
  renderList();
  renderCounts();

  const first = visibleFiles()[0];
  if (first) await selectFile(first.id);
  showStage();
}

main();
