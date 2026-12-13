// Anikoto Downloader, web: search, pick a title, check episodes, Download.
// The server downloads and remuxes each episode; finished ones get Save / Play links.
// Every URL is relative, so the page works under whatever sub-path it is served from.
"use strict";

const PROBE_AHEAD = 12, PROBE_WORKERS = 4; // top results whose resolutions are checked unasked
const POLL_MS = 1000;
const STATES = { idle: "", queued: "Queued", waiting: "Waiting…", resolving: "Resolving…", stopped: "Stopped", failed: "Failed" };

const $ = (id) => document.getElementById(id);
const ui = {
  form: $("search"), query: $("query"), go: $("go"),
  results: $("results").tBodies[0], resultsEmpty: $("results-empty"),
  picked: $("picked"), cover: $("cover"), name: $("name"), count: $("count"),
  episodes: $("episodes").tBodies[0], all: $("all"),
  quality: $("quality"), start: $("start"), saveAll: $("save-all"),
  message: $("message"), bar: $("bar"), keep: $("keep"),
};

const state = {
  gen: 0,          // bumped by every search, so late answers to an older one are dropped
  entries: [],     // {result, row, heights, probing, probed, error}
  current: null,   // the picked entry
  anime: null,     // its episode list from the server
  checked: new Set(),
  job: null,       // the running or last batch for this anime
  poll: null,
  searching: false,
};

const store = {
  get(key) { try { return localStorage.getItem("kotodl." + key); } catch { return null; } },
  set(key, value) { try { value == null ? localStorage.removeItem("kotodl." + key) : localStorage.setItem("kotodl." + key, value); } catch {} },
};

async function api(path, body) {
  const options = body === undefined ? {} : { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) };
  let response;
  try {
    response = await fetch(path, options);
  } catch {
    throw new Error("Can't reach the server");
  }
  const data = await response.json().catch(() => ({}));
  if (!response.ok) throw new Error(data.error || `HTTP ${response.status}`);
  return data;
}

const fileUrl = (file, play) => "files/" + file.split("/").map(encodeURIComponent).join("/") + (play ? "?play=1" : "");
const qualityName = (h) => (h > 0 ? `${h}p` : "Best");

function say(text, overall) {
  ui.message.textContent = text;
  ui.message.title = text;
  ui.bar.style.width = overall == null ? "0" : `${Math.round(overall * 100)}%`;
}

function cell(row, text, className) {
  const td = row.insertCell();
  td.textContent = text;
  td.title = text;
  if (className) td.className = className;
  return td;
}

// -- search ------------------------------------------------------------------

async function search(event) {
  event?.preventDefault();
  const text = ui.query.value.trim();
  if (!text || state.searching) return;
  const gen = ++state.gen;
  state.searching = true;
  state.entries = [];
  ui.results.replaceChildren();
  ui.resultsEmpty.hidden = true;
  lock();
  say("Searching…");
  let results = [], error = null;
  if (text.includes("://") || text.includes("/watch/")) {
    results = [{ title: text, url: text, kind: "", dub: "" }]; // a pasted watch link opens directly
  } else {
    try {
      results = (await api("api/search?q=" + encodeURIComponent(text))).results;
    } catch (e) {
      error = e.message;
    }
  }
  if (gen !== state.gen) return;
  state.searching = false;
  lock();
  state.entries = results.map((result) => ({ result, heights: [], probing: false, probed: false, error: "" }));
  for (const entry of state.entries) addResult(entry);
  ui.resultsEmpty.hidden = state.entries.length > 0;
  ui.resultsEmpty.textContent = error || "No English dub found";
  say(error || (state.entries.length ? `${state.entries.length} found` : "No English dub found"));
  if (state.entries.length) pick(state.entries[0]); // the best match

  const ahead = state.entries.slice(0, PROBE_AHEAD);
  let next = 0;
  for (let w = 0; w < PROBE_WORKERS; w++) {
    (async () => {
      while (gen === state.gen && next < ahead.length) await probe(ahead[next++]);
    })();
  }
}

function addResult(entry) {
  const row = (entry.row = ui.results.insertRow());
  cell(row, entry.result.title);
  cell(row, entry.result.kind || "", "kind");
  cell(row, entry.result.dub || "");
  cell(row, "", "muted");
  row.addEventListener("click", () => pick(entry));
  showHeights(entry);
}

function showHeights(entry) {
  const td = entry.row.cells[3];
  const text = entry.heights.length ? entry.heights.map(qualityName).join(", ")
    : entry.probing ? "Checking…" : entry.error || (entry.probed ? "Best" : "");
  td.textContent = text;
  td.title = text;
  td.className = entry.heights.length ? "" : "muted";
}

/** The resolutions every dub server offers for this title. Does nothing if done or underway. */
async function probe(entry) {
  if (entry.probed || entry.probing) return;
  entry.probing = true;
  entry.error = "";
  showHeights(entry);
  try {
    entry.heights = (await api("api/qualities?url=" + encodeURIComponent(entry.result.url))).heights;
    entry.probed = true;
  } catch (e) {
    entry.error = e.message; // keep "Best"; each episode is resolved again at download time
  }
  entry.probing = false;
  showHeights(entry);
  if (entry === state.current) setQualities(entry.heights);
}

// -- picked title --------------------------------------------------------------

async function pick(entry) {
  if (running() || entry === state.current) {
    if (entry === state.current && entry.error) probe(entry); // clicking again retries a failed check
    return;
  }
  for (const e of state.entries) e.row.classList.toggle("selected", e === entry);
  state.current = entry;
  state.anime = null;
  state.job = null;
  ui.picked.hidden = false;
  ui.name.textContent = entry.result.title;
  ui.count.textContent = "Loading episodes…";
  ui.cover.removeAttribute("src");
  if (entry.result.poster) ui.cover.src = entry.result.poster;
  ui.episodes.replaceChildren();
  setQualities(entry.heights);
  lock();
  probe(entry);
  try {
    const anime = await api("api/anime?url=" + encodeURIComponent(entry.result.url));
    if (state.current !== entry) return;
    showAnime(anime);
  } catch (e) {
    if (state.current !== entry) return;
    ui.count.textContent = e.message;
    say(e.message);
  }
}

function showAnime(anime) {
  state.anime = anime;
  ui.name.textContent = anime.title;
  if (!ui.cover.getAttribute("src") && anime.poster) ui.cover.src = anime.poster;
  const dubbed = anime.episodes.filter((e) => e.dub).length;
  ui.count.textContent = `${anime.episodes.length} episodes, ${dubbed} dubbed`;
  state.checked = new Set(anime.episodes.flatMap((e, i) => (e.dub && !e.file ? [i] : [])));
  ui.episodes.replaceChildren();
  anime.episodes.forEach((ep, i) => {
    const row = ui.episodes.insertRow();
    if (!ep.dub) row.className = "nodub";
    const check = row.insertCell();
    check.className = "check";
    const box = document.createElement("input");
    box.type = "checkbox";
    box.disabled = !ep.dub;
    box.setAttribute("aria-label", `Episode ${ep.num}`);
    box.addEventListener("change", () => {
      box.checked ? state.checked.add(i) : state.checked.delete(i);
      syncChecks();
    });
    check.append(box);
    cell(row, ep.num);
    cell(row, ep.title || `Episode ${ep.num}`);
    row.insertCell().className = "state";
    showRow(i, ep.file ? { state: "done", file: ep.file } : { state: ep.dub ? "idle" : "nodub" });
  });
  syncChecks();
  lock();
  say(dubbed ? "Ready" : "No English dub");
}

function setQualities(heights) {
  const keep = Number(ui.quality.value || store.get("quality") || 0);
  ui.quality.replaceChildren(...[...heights, 0].map((h) => new Option(qualityName(h), h)));
  const options = [...heights, 0];
  // the saved pick if offered, else the tallest not above it, as the server will pick
  const best = options.includes(keep) ? keep : heights.find((h) => keep <= 0 || h <= keep) ?? 0;
  ui.quality.value = String(best);
}

function syncChecks() {
  ui.episodes.querySelectorAll("tr").forEach((row, i) => {
    row.cells[0].firstChild.checked = state.checked.has(i);
  });
  const dub = state.anime ? state.anime.episodes.filter((e) => e.dub).length : 0;
  ui.all.checked = dub > 0 && state.checked.size === dub;
  ui.all.indeterminate = state.checked.size > 0 && state.checked.size < dub;
  lock();
}

/** One episode's status cell: a label, a progress bar, or Save / Play links. */
function showRow(i, row) {
  const td = ui.episodes.rows[i]?.cells[3];
  if (!td) return;
  td.className = "state" + (row.state === "failed" ? " failed" : "");
  td.title = row.error || "";
  if (row.state === "done" && row.file) {
    if (state.anime) state.anime.episodes[i].file = row.file;
    const save = Object.assign(document.createElement("a"), { href: fileUrl(row.file), textContent: "Save" });
    save.setAttribute("download", row.file.split("/").pop());
    const play = Object.assign(document.createElement("a"), { href: fileUrl(row.file, true), textContent: "Play", target: "_blank", rel: "noopener" });
    const links = document.createElement("span");
    links.className = "actions";
    links.append(save, play);
    td.replaceChildren(links);
    td.title = row.file.split("/").pop();
  } else if (row.state === "downloading") {
    const bar = document.createElement("div");
    bar.className = "progress";
    bar.innerHTML = '<div class="chunks"><span></span></div><span class="pct"></span>';
    bar.querySelector(".chunks span").style.width = `${row.percent}%`;
    bar.querySelector(".pct").textContent = `${row.percent}%`;
    td.replaceChildren(bar);
  } else {
    td.textContent = row.state === "nodub" ? "No dub" : STATES[row.state] ?? "";
  }
}

// -- downloading -----------------------------------------------------------------

const running = () => !!state.job?.running;

function lock() {
  const busy = running();
  ui.go.disabled = state.searching || busy;
  ui.query.disabled = busy;
  ui.quality.disabled = busy || !state.anime;
  ui.all.disabled = busy || !state.anime;
  ui.episodes.querySelectorAll("input").forEach((box, i) => {
    box.disabled = busy || !state.anime.episodes[i].dub;
  });
  ui.start.textContent = busy ? "Stop" : "Download";
  ui.start.disabled = busy ? !!state.job.stopping : !state.anime || state.checked.size === 0;
  const saved = state.anime ? state.anime.episodes.filter((e) => e.file).length : 0;
  ui.saveAll.hidden = busy || saved < 2;
}

async function toggle() {
  if (running()) {
    try {
      showJob(await api(`api/jobs/${state.job.id}/stop`, {}));
      say("Stopping…", state.job.overall);
    } catch (e) {
      say(e.message);
    }
    return;
  }
  const height = Number(ui.quality.value);
  store.set("quality", String(height));
  const episodes = [...state.checked].sort((a, b) => a - b);
  ui.start.disabled = true;
  say("Starting…", 0);
  try {
    const job = await api("api/jobs", { url: state.anime.url, episodes, height });
    store.set("job", job.id);
    showJob(job);
    watch();
  } catch (e) {
    say(e.message);
    lock();
  }
}

function showJob(job) {
  state.job = job;
  state.checked = new Set(job.rows.filter((r) => r.state !== "done").map((r) => r.index)); // what's left to fetch
  for (const row of job.rows) showRow(row.index, row);
  syncChecks();
  say(job.message, job.running ? job.overall : null);
}

function watch() {
  clearTimeout(state.poll);
  const id = state.job?.id;
  state.poll = setTimeout(async () => {
    if (state.job?.id !== id) return;
    try {
      const job = await api(`api/jobs/${id}`);
      if (state.job?.id !== id) return;
      showJob(job);
      if (!job.running) {
        store.set("job", null);
        return;
      }
    } catch (e) {
      say(e.message);
    }
    watch();
  }, POLL_MS);
}

/** Save every finished episode; browsers ask once before allowing several downloads. */
async function saveAll() {
  const files = state.anime.episodes.map((e) => e.file).filter(Boolean);
  for (const file of files) {
    const a = Object.assign(document.createElement("a"), { href: fileUrl(file), download: file.split("/").pop() });
    document.body.append(a);
    a.click();
    a.remove();
    await new Promise((r) => setTimeout(r, 800));
  }
}

/** A batch started earlier in this browser keeps running on the server: show it again.
 * True if one was found. */
async function resume() {
  const id = store.get("job");
  if (!id) return false;
  try {
    const job = await api(`api/jobs/${id}`);
    const entry = { result: { title: job.title, url: job.url }, heights: [], probing: false, probed: false, error: "" };
    state.entries = [entry];
    addResult(entry);
    ui.resultsEmpty.hidden = true;
    await pick(entry);
    if ([...ui.quality.options].some((o) => Number(o.value) === job.height)) ui.quality.value = String(job.height);
    showJob(job);
    if (job.running) watch();
    else store.set("job", null);
    return true;
  } catch {
    store.set("job", null);
    return false;
  }
}

ui.form.addEventListener("submit", search);
ui.start.addEventListener("click", toggle);
ui.saveAll.addEventListener("click", saveAll);
ui.quality.addEventListener("change", () => store.set("quality", ui.quality.value));
ui.all.addEventListener("change", () => {
  state.checked = ui.all.checked
    ? new Set(state.anime.episodes.flatMap((e, i) => (e.dub ? [i] : [])))
    : new Set();
  syncChecks();
});
ui.cover.addEventListener("error", () => ui.cover.removeAttribute("src"));

lock();
api("api/config").then(({ keep_hours: hours }) => {
  const span = hours === 1 ? "1 hour" : `${+hours.toFixed(1)} hours`;
  ui.keep.textContent = `Each file is deleted from the server ${span} after it's ready, so save it before then.`;
}, () => {});
resume().then((resumed) => {
  const shared = new URLSearchParams(location.search).get("q"); // a link like …/?q=frieren searches at once
  if (!resumed && shared) {
    ui.query.value = shared;
    search();
  }
});
