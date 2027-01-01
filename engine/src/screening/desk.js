// The owner's page. It asks the server for everything in one place, and shows what comes back.
const $ = (selector) => document.querySelector(selector);
const [gate, main, sheet, films, jobs] = ["#gate", "main", "#sheet", "#films", "#jobs"].map($);
const WHO = { link: "Only with the link", password: "With a password", open: "Anyone" };
const ICONS = {
  folder: "M3 6.5A1.5 1.5 0 0 1 4.5 5h4l2 2.5h9A1.5 1.5 0 0 1 21 9v8.500a1.500 1.500 0 0 1-1.500 1.500h-15A1.500 1.500 0 0 1 3 17.500z",
  film: "M4 5h16v14H4zM8 5v14M16 5v14M4 9.700h4M4 14.300h4M16 9.700h4M16 14.300h4",
};
let shown = {}, timer, isSending = 0;

/** el("p", { className: "quiet" }, "text", child). Text stays text: names of films can't become anything else. */
function el(kind, about = {}, ...inside) {
  const made = Object.assign(document.createElement(kind), about);
  made.append(...inside.filter((child) => child !== null && child !== undefined && child !== false));
  return made;
}

function icon(name) {
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg"), path = document.createElementNS(svg.namespaceURI, "path");
  for (const [key, value] of Object.entries({ viewBox: "0 0 24 24", fill: "none", stroke: "currentColor", "stroke-width": "1.6", "stroke-linejoin": "round", "aria-hidden": "true" })) svg.setAttribute(key, value);
  path.setAttribute("d", ICONS[name]);
  svg.append(path);
  return svg;
}

const size = (bytes) => (bytes < 1e9 ? `${Math.max(1, Math.round(bytes / 1e6))} MB` : `${(bytes / 1e9).toFixed(1)} GB`);
const length = (seconds) => {
  const minutes = Math.round(seconds / 60);
  return minutes < 1 ? `${Math.round(seconds)} s` : minutes < 60 ? `${minutes} min` : `${Math.floor(minutes / 60)} h ${minutes % 60} min`;
};

// ---- Talking to the server

async function ask(what) {
  isSending++;
  try {
    const answer = await fetch("api", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(what) }).catch(() => null);
    if (!answer) throw new Error("The server can't be reached.");
    const said = await answer.json().catch(() => ({ error: "The server gave no clear answer." }));
    if (answer.status === 401) signIn();
    if (!answer.ok) throw new Error(said.error);
    if (said.films && "about" in said) show(said);
    return said;
  } finally { isSending--; }
}

function signIn() {
  clearTimeout(timer);
  shown = {};
  if (sheet.open) sheet.close();
  main.hidden = true;
  gate.hidden = false;
  gate.password.focus();
}

/** Runs what a button does, and says what went wrong. */
async function run(button, work, trouble) {
  button.disabled = true;
  if (trouble) trouble.hidden = true;
  try { return await work(); } catch (error) {
    if (!error.message) return;
    if (!trouble) return say(error.message);
    trouble.textContent = error.message;
    trouble.hidden = false;
  } finally { button.disabled = false; }
}

function say(text) {
  const said = $("#said");
  said.textContent = text;
  said.classList.add("on");
  clearTimeout(say.timer);
  say.timer = setTimeout(() => said.classList.remove("on"), 3000);
}

function later() {
  clearTimeout(timer);
  timer = setTimeout(async () => {
    if (!isSending && !document.hidden) await ask({ do: "look" }).catch(() => {});
    if (!main.hidden) later();
  }, !shown.about || shown.jobs.some((job) => !job.why) || shown.films.some((film) => typeof film.growing === "number") ? 2000 : 15000);
}

// ---- The list

function show(state) {
  gate.hidden = true;
  main.hidden = false;
  const old = shown, isNew = (part) => JSON.stringify(old[part]) !== JSON.stringify(state[part]);
  shown = state;
  if (isNew("about")) $("#about").replaceChildren(...about(state.about));
  if (isNew("jobs")) showJobs(state.jobs);
  if (isNew("films") || isNew("hasFolder")) films.replaceChildren(...(state.films.length ? state.films.map(filmRow) : [nothing()]));
  later();
}

function about(state) {
  if (!state) return [];
  const { address, relay, left, shop, blocked, trouble } = state;
  const host = (text) => new URL(text).host;
  if (address) return [`Viewers watch at ${host(address)}.`];
  if (trouble) return [el("span", { className: "trouble" }, `Viewers can't watch right now. ${trouble}`)];
  if (blocked) return [el("span", { className: "trouble" }, `Viewers can't watch: ${host(relay)} has blocked this server. ${blocked}`)];
  const rest = typeof left === "number" ? (left ? `, ${size(left)} left to send` : ", and nothing is left to send") : "";
  return [`Viewers watch through ${host(relay)}${rest}. `, shop && el("a", { href: shop, target: "_blank", rel: "noreferrer" }, "Get more")].filter(Boolean);
}

const nothing = () => el("p", {}, shown.hasFolder ? "No films yet. Add one from the folder on this server." : "No films yet. To add films here, set FILMS to a folder on this server.");

/** Rows stay where they are while a film is converted, so that a button never moves away under a finger. */
function showJobs(list) {
  const rows = new Map([...jobs.children].map((row) => [row.dataset.id, row]));
  const next = list.map((job, place) => {
    const row = rows.get(job.id) ?? jobRow(job), [, line, bar] = row.children, isOn = typeof job.share === "number";
    const share = Math.floor(job.share * 100);
    line.textContent = job.why ?? (isOn ? `Converting, ${share} %${job.left > 60 ? `, about ${length(job.left)} left` : ""}` : place ? "Waiting for the films before it" : "Starting");
    line.className = job.why ? "trouble" : "quiet";
    bar.hidden = !isOn;
    bar.value = job.share ?? 0;
    row.querySelector("button").textContent = job.why ? "Close" : "Stop";
    return row;
  });
  if (next.length !== jobs.children.length || next.some((row, i) => row !== jobs.children[i])) jobs.replaceChildren(...next);
}

function jobRow({ id, title }) {
  const stop = el("button", { onclick: () => run(stop, () => ask({ do: "stop", job: id })) }), row = el("li", {}, el("b", {}, title), el("p"), el("progress", { max: 1 }), stop);
  row.dataset.id = id;
  return row;
}

function filmRow(film) {
  const picture = el("img", { src: `covers/${film.id}`, alt: "", loading: "lazy" });
  const facts = [WHO[film.who], length(film.duration), size(film.bytes), !film.isHere && "in your storage", typeof film.growing === "number" && `making smaller versions, ${Math.floor(film.growing * 100)} %`].filter(Boolean).join(" · ");
  const copyLink = el("button", { onclick: () => copy(film.link) }, "Copy link");
  return el("li", {}, picture, el("div", { className: "words" }, el("b", {}, film.title), el("p", {}, facts)),
    el("div", { className: "buttons" }, copyLink, el("a", { href: film.link, target: "_blank", rel: "noreferrer" }, "Watch"), el("button", { onclick: () => change(film) }, "Change")));
}

async function copy(text) {
  // Browsers only lend the clipboard to pages with https. At home there may be none.
  if (navigator.clipboard) await navigator.clipboard.writeText(text).catch(() => {});
  else {
    const field = el("textarea", { value: text, readOnly: true });
    (sheet.open ? sheet : document.body).append(field);
    field.select();
    document.execCommand("copy");
    field.remove();
  }
  say("Link copied");
}

// ---- Sheets

/** Opens a sheet. `work` runs when its form is sent, and the sheet closes when that worked. */
function open(title, inside, action, work, more) {
  const trouble = el("p", { className: "trouble", hidden: true, role: "alert" });
  const send = action && el("button", { className: "main" }, action), cancel = el("button", { type: "button", className: more ? "" : "plain", onclick: () => sheet.close() }, "Cancel");
  const form = el("form", {}, el("h2", { id: "sheet-title" }, title), ...inside, trouble, el("div", { className: "buttons" }, more, cancel, send));
  form.onsubmit = (event) => {
    event.preventDefault();
    if (work) run(send, async () => { await work(form); sheet.close(); }, trouble);
  };
  sheet.replaceChildren(form);
  if (!sheet.open) sheet.showModal();
  return form;
}
// A click next to the sheet closes it. (A handler that returns false would cancel every click in it.)
sheet.onclick = (event) => { if (event.target === sheet) sheet.close(); };

const pick = (kind, name, value, text, small, isOn) =>
  el("label", { className: "pick" }, el("input", { type: kind, name, value, checked: isOn }), el("span", {}, text, small && el("small", {}, small)));

function whoFields(now = "link") {
  const password = el("input", { name: "password", type: "text", placeholder: "Password for the viewers", ariaLabel: "Password for the viewers", autocomplete: "off", hidden: now !== "password" });
  const fields = el("fieldset", {}, el("legend", {}, "Who can watch"),
    pick("radio", "who", "link", WHO.link, "The film opens for whoever has the whole link.", now === "link"),
    pick("radio", "who", "password", WHO.password, "Viewers type it on the page. Send it separately.", now === "password"), password,
    pick("radio", "who", "open", WHO.open, "Search engines and chats can show the title and a picture.", now === "open"));
  fields.onchange = (event) => {
    if (event.target.name !== "who") return;
    password.hidden = event.target.value !== "password";
    if (!password.hidden) password.focus();
  };
  return fields;
}
const whoOf = (form) => (form.who.value === "password" ? { password: form.password.value } : form.who.value);

function change(film) {
  const remove = el("button", { type: "button", className: "bad", onclick: () => forget(film) }, "Delete");
  open(film.title, [whoFields(film.who)], "Save", (form) => ask({ do: "allow", film: film.id, who: whoOf(form) }), remove);
}

function forget(film) {
  const line = film.isHere ? "Its links stop working, and its copy on this server is deleted. The film you added it from stays." : "Its links stop working, and it is deleted from your storage.";
  const form = open(`Delete ${film.title}?`, [el("p", {}, line)], "Delete", () => ask({ do: "remove", film: film.id }));
  form.querySelector(".main").className = "bad";
}

async function browse(path = "") {
  const { folders, films } = await ask({ do: "folder", path }), inside = (name) => (path ? `${path}/${name}` : name), parts = path ? path.split("/") : [];
  const go = (to) => (event) => run(event.currentTarget, () => browse(to));
  const way = el("nav", { id: "way", ariaLabel: "Folder" }, ...["Films", ...parts].map((name, i) => el("button", { type: "button", onclick: go(parts.slice(0, i).join("/")) }, name)));
  const entry = (kind, name, small, onclick) => el("button", { type: "button", onclick }, icon(kind), el("span", {}, name), small && el("small", {}, small));
  const entries = el("div", { id: "entries" }, ...folders.map((name) => entry("folder", name, "", go(inside(name)))),
    ...films.map(({ name, bytes }) => entry("film", name, size(bytes), () => describe(inside(name), name))));
  if (!entries.children.length) entries.append(el("p", { className: "quiet" }, "There are no films in this folder."));
  open("Add a film", [way, entries]);
}

function describe(path, name) {
  const title = el("label", {}, "Title", el("input", { name: "name", value: name.replace(/\.[^.]+$/, ""), required: true, autocomplete: "off" }));
  const more = el("fieldset", {}, pick("checkbox", "notes", "", "Viewers can write notes", "About moments in the film. They send them to you."), pick("checkbox", "ultra", "", "Also offer 4K", "When the film has it. Converting takes much longer."));
  const back = el("button", { type: "button", onclick: (event) => run(event.currentTarget, () => browse(path.split("/").slice(0, -1).join("/"))) }, "Back");
  const form = open("Add a film", [title, whoFields(), more], "Add", (form) =>
    ask({ do: "add", path, title: form.elements.name.value.trim(), who: whoOf(form), notes: form.notes.checked, ultra: form.ultra.checked }), back);
  form.elements.name.select();
}

$("#add").onclick = (event) => (shown.hasFolder ? run(event.currentTarget, () => browse()) : say("Set FILMS to a folder on this server first."));
$("#leave").onclick = (event) => run(event.currentTarget, () => ask({ do: "leave" }));
gate.onsubmit = (event) => {
  event.preventDefault();
  run(gate.querySelector("button"), async () => {
    await ask({ do: "enter", password: gate.password.value });
    gate.reset();
  }, gate.querySelector(".trouble"));
};
document.addEventListener("visibilitychange", () => !document.hidden && !main.hidden && ask({ do: "look" }).catch(() => {}));
ask({ do: "look" }).catch(() => signIn());
