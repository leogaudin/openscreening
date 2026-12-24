const film = JSON.parse(document.getElementById("film").textContent);
const $ = (id) => document.getElementById(id);
const root = document.documentElement;
const text = new TextEncoder();
const bytes = (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
if (window.self !== window.top || new URLSearchParams(location.search).has("embed")) root.classList.add("embed");

// ---- Secrets. Must match Vault.swift.

const openBox = async (key, box) => new Uint8Array(await crypto.subtle.decrypt({ name: "AES-GCM", iv: box.slice(0, 12) }, key, box.slice(12)));

async function unlock(lock, password) {
  const base = await crypto.subtle.importKey("raw", text.encode(password.normalize("NFKC")), "PBKDF2", false, ["deriveKey"]);
  const key = await crypto.subtle.deriveKey({ name: "PBKDF2", hash: "SHA-256", salt: bytes(lock.salt), iterations: lock.rounds }, base, { name: "AES-GCM", length: 256 }, false, ["decrypt"]);
  return openBox(key, bytes(lock.sealed));
}

async function open(master) {
  const base = await crypto.subtle.importKey("raw", master, "HKDF", false, ["deriveKey", "deriveBits"]);
  const use = (name) => ({ name: "HKDF", hash: "SHA-256", salt: new Uint8Array(), info: text.encode(name) });
  const key = await crypto.subtle.deriveKey(use("openscreening details v1"), base, { name: "AES-GCM", length: 256 }, false, ["decrypt"]);
  const details = JSON.parse(new TextDecoder().decode(await openBox(key, bytes(film.details))));
  details.key = new Uint8Array(await crypto.subtle.deriveBits(use("openscreening video v1"), base, 128));
  details.downloadKey = await crypto.subtle.deriveKey(use("openscreening downloads v1"), base, { name: "AES-GCM", length: 256 }, false, ["decrypt"]);
  return details;
}

// ---- Playlists are written here, in the browser, so the storage never sees one.

const blob = (data, type) => URL.createObjectURL(new Blob([data], { type }));

function playlist(details) {
  const key = blob(details.key, "application/octet-stream");
  const lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"];
  details.renditions.forEach((r, n) => {
    const file = new URL(film.files + "/" + r.file, location.href.split(/[?#]/)[0]).href;
    const iv = (piece) => "0x" + n.toString(16).padStart(24, "0") + piece.toString(16).padStart(8, "0");
    const lock = (piece) => `#EXT-X-KEY:METHOD=AES-128,URI="${key}",IV=${iv(piece)}`;
    const longest = Math.ceil(Math.max(...r.pieces.map((p) => p.duration)));
    const media = ["#EXTM3U", "#EXT-X-VERSION:7", `#EXT-X-TARGETDURATION:${longest}`, "#EXT-X-PLAYLIST-TYPE:VOD", `#EXT-X-MAP:URI="${blob(bytes(r.header), "video/mp4")}"`];
    r.pieces.forEach((p, i) => media.push(lock(i), `#EXTINF:${p.duration.toFixed(5)},`, `#EXT-X-BYTERANGE:${p.length}@${p.offset}`, file));
    media.push("#EXT-X-ENDLIST");
    lines.push(`#EXT-X-STREAM-INF:BANDWIDTH=${r.peak},AVERAGE-BANDWIDTH=${r.average},CODECS="${r.codecs}",RESOLUTION=${r.width}x${r.height}`, blob(media.join("\n"), "application/vnd.apple.mpegurl"));
  });
  return blob(lines.join("\n"), "application/vnd.apple.mpegurl");
}

// ---- Downloads. Files come in locked chunks, which are opened here. Must match Download in Film.swift.

const CHUNK = 4 * 2 ** 20, EXTRA = 28;

async function fetchChunk(details, file, i) {
  const count = Math.ceil(file.size / CHUNK), start = i * (CHUNK + EXTRA), end = Math.min(start + CHUNK + EXTRA, file.size + count * EXTRA);
  for (let wait = 1; ; wait *= 2) {
    try {
      const res = await fetch(film.files + "/" + file.id, { headers: { range: `bytes=${start}-${end - 1}` }, cache: "no-store" });
      if (res.status !== 206) throw new Error("status " + res.status);
      const box = new Uint8Array(await res.arrayBuffer());
      return await crypto.subtle.decrypt({ name: "AES-GCM", iv: box.slice(0, 12), additionalData: text.encode(`${file.id} ${i}`) }, details.downloadKey, box.slice(12));
    } catch (e) {
      if (wait > 16) throw e;
      await new Promise((r) => setTimeout(r, wait * 1000));
    }
  }
}

async function save(details, file, report) {
  const count = Math.ceil(file.size / CHUNK), pieces = [];
  // Chrome and Edge can write straight to the disk. Elsewhere the browser holds the pieces until the file is complete.
  const target = await window.showSaveFilePicker?.({ suggestedName: file.name }).then((f) => f.createWritable());
  let next = 0, done = 0;
  report(0);
  const work = async () => {
    for (let i = next++; i < count; i = next++) {
      const data = await fetchChunk(details, file, i);
      target ? await target.write({ type: "write", position: i * CHUNK, data }) : (pieces[i] = new Blob([data]));
      report(++done / count);
    }
  };
  try { await Promise.all([work(), work(), work()]); } catch (e) { next = count; await target?.abort(); throw e; }
  if (target) return target.close();
  const link = Object.assign(document.createElement("a"), { href: URL.createObjectURL(new Blob(pieces)), download: file.name });
  link.click();
  setTimeout(() => URL.revokeObjectURL(link.href), 60_000);
}

const sizeText = (n) => { const i = Math.min(4, Math.floor(Math.log10(Math.max(n, 1)) / 3)), v = n / 1000 ** i; return (i && v < 10 ? v.toFixed(1) : Math.round(v)) + " " + ["bytes", "KB", "MB", "GB", "TB"][i]; };

function downloadButton(details, file) {
  const row = document.createElement("li"), button = document.createElement("button"), name = document.createElement("b"), state = document.createElement("small");
  name.textContent = file.name;
  state.textContent = sizeText(file.size);
  button.innerHTML = $("i-save").innerHTML;
  button.append(name, state);
  button.setAttribute("aria-label", `Download ${file.name}, ${sizeText(file.size)}`);
  button.onclick = async () => {
    if (button.ariaBusy === "true") return;
    button.ariaBusy = "true";
    try {
      await save(details, file, (share) => { button.style.setProperty("--share", share); state.textContent = Math.floor(share * 100) + " %"; });
      state.textContent = "Saved";
    } catch (e) {
      state.textContent = e.name === "AbortError" ? sizeText(file.size) : "Failed. Try again";
    }
    button.style.setProperty("--share", 0);
    button.ariaBusy = "false";
  };
  row.append(button);
  return row;
}

// ---- Player

const clock = (s) => {
  s = Math.max(0, Math.floor(s || 0));
  const [h, m, r] = [Math.floor(s / 3600), Math.floor(s / 60) % 60, s % 60];
  return (h ? h + ":" + String(m).padStart(2, "0") : m) + ":" + String(r).padStart(2, "0");
};

// 1920 x 800 is a 1080p film. Must match Ladder.size in Encoder.swift.
const sizeName = (w, h) => { const size = Math.max(Math.min(w, h), Math.round((Math.max(w, h) * 9) / 16)); return size >= 2160 ? "4K" : size + "p"; };

// ---- Notes. They stay in this browser until the viewer sends them, as text that Notes.swift can read.

function notes(details, video) {
  const panel = $("notes"), store = "openscreening notes " + location.pathname;
  const exact = (s) => { const t = Math.round(s * 100); return clock(Math.floor(t / 100)) + "." + String(t % 100).padStart(2, "0"); };
  let list = [], at = 0;
  // Browsers can refuse storage, for example in private windows: then the notes last as long as the page.
  try { list = JSON.parse(localStorage.getItem(store)) ?? []; $("name").value = localStorage.getItem("openscreening name") ?? ""; } catch {}

  const draw = () => {
    list.sort((a, b) => a.time - b.time);
    $("list").replaceChildren(...list.map((note) => {
      const row = document.createElement("li"), go = document.createElement("button"), text = document.createElement("span"), drop = document.createElement("button");
      go.textContent = clock(note.time);
      go.onclick = () => { root.classList.add("started"); video.pause(); video.currentTime = note.time; };
      text.textContent = note.text;
      Object.assign(drop, { textContent: "×", className: "drop", onclick: () => { list.splice(list.indexOf(note), 1); draw(); } });
      drop.setAttribute("aria-label", "Remove the note at " + clock(note.time));
      row.append(go, text, drop);
      return row;
    }));
    $("seek").querySelectorAll("i").forEach((dot) => dot.remove());
    $("seek").append(...list.map((note) => { const dot = document.createElement("i"); dot.style.left = (100 * note.time) / details.duration + "%"; return dot; }));
    $("send").hidden = !list.length;
    $("sent").textContent = "";
    try { localStorage.setItem(store, JSON.stringify(list)); } catch {}
  };
  const moment = () => { at = video.currentTime; $("when").textContent = exact(at); };
  const message = () => [`Notes on “${details.title}”`, "", ...list.map((n) => exact(n.time) + "  " + n.text.replace(/\s*\n\s*/g, " ")), ...($("name").value.trim() ? ["— " + $("name").value.trim()] : [])].join("\n");

  $("write").onsubmit = (e) => {
    e.preventDefault();
    list.push({ time: at, text: $("text").value.trim() });
    $("text").value = "";
    draw();
  };
  $("text").onkeydown = (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); $("write").requestSubmit(); } if (e.key === "Escape") toggle(); };
  // Typing while the film runs notes the moment the viewer started to write.
  $("text").oninput = () => { if (!video.paused) { video.pause(); moment(); } };
  $("name").onchange = () => { try { localStorage.setItem("openscreening name", $("name").value); } catch {} };
  const canShare = !!navigator.share && matchMedia("(pointer: coarse)").matches;
  $("copy").textContent = canShare ? "Send notes" : "Copy notes";
  $("copy").onclick = async () => {
    try {
      canShare ? await navigator.share({ text: message() }) : await navigator.clipboard.writeText(message());
      $("sent").textContent = canShare ? "Sent." : `Copied. Paste them in a message${details.by ? " to " + details.by : ""}.`;
    } catch (e) {
      if (e.name !== "AbortError") $("sent").textContent = "Your browser didn't allow it. Select the notes and copy them.";
    }
  };
  video.addEventListener("pause", moment);
  video.addEventListener("seeked", () => { if (video.paused) moment(); });
  $("note").hidden = false;

  const toggle = () => {
    if (document.fullscreenElement) document.exitFullscreen();
    panel.hidden = !panel.hidden;
    root.classList.toggle("noting", !panel.hidden);
    $("note").setAttribute("aria-pressed", !panel.hidden);
    if (panel.hidden) return;
    video.pause();
    moment();
    $("text").focus();
  };
  draw();
  return toggle;
}

function show(details) {
  const video = $("video"), stage = $("stage");
  document.title = details.title;
  $("title").textContent = details.title;
  $("by").textContent = [details.by, details.note].filter(Boolean).join("\n");
  $("downloads").replaceChildren(...details.downloads.map((file) => downloadButton(details, file)));
  root.style.setProperty("--shape", details.width / details.height);
  const poster = `url(${blob(bytes(details.poster), "image/jpeg")})`;
  $("poster").style.backgroundImage = $("glow").style.backgroundImage = poster;
  $("gate").hidden = true;
  $("page").hidden = false;
  root.classList.add("ready");

  let hls;
  const source = playlist(details);
  if (Hls.isSupported()) {
    // iPhones open the video only at the tap. The beginning is loaded before that, so that nobody waits for it then.
    hls = new Hls({ capLevelToPlayerSize: true, startLevel: -1, abrEwmaDefaultEstimate: 4e6, startFragPrefetch: true });
    hls.on(Hls.Events.ERROR, (_, e) => {
      if (!e.fatal) return;
      if (e.type === Hls.ErrorTypes.MEDIA_ERROR) return hls.recoverMediaError();
      $("trouble").hidden = false;
      root.classList.remove("loading");
    });
    hls.loadSource(source);
    hls.attachMedia(video);
  } else {
    $("trouble").textContent = "This browser is too old to play this film.";
    $("trouble").hidden = false;
  }
  window.player = { video, hls, details };

  details.captions.forEach((c) => {
    const track = Object.assign(document.createElement("track"), { kind: "subtitles", label: c.label, srclang: c.language, src: blob(c.vtt, "text/vtt") });
    video.append(track);
    track.track.mode = "disabled";
    // Clear of the frame's edge and of the controls.
    track.onload = () => { for (const cue of track.track.cues) if (cue.line === "auto") { cue.snapToLines = false; cue.line = 82; } };
  });

  const total = details.duration;
  const toggle = () => (video.paused ? video.play() : video.pause());
  // The cover stays until there is a picture. Impatient people tap twice, and the second tap must not pause the film.
  $("poster").onclick = () => video.play();
  // On a touch screen a tap on the film only shows the controls.
  video.onclick = () => { if (!matchMedia("(hover: none)").matches) toggle(); };
  $("play").onclick = toggle;
  const state = () => { $("play").innerHTML = video.paused ? $("i-play").innerHTML : $("i-pause").innerHTML; $("play").setAttribute("aria-label", video.paused ? "Play" : "Pause"); wake(); };
  const load = () => root.classList.toggle("loading", $("trouble").hidden && video.readyState < 3 && (!video.paused || video.seeking));
  video.onplay = video.onpause = () => { state(); load(); };
  video.onplaying = () => { root.classList.add("started"); wake(); load(); };
  video.onwaiting = video.onseeking = video.onseeked = video.oncanplay = load;
  video.ontimeupdate = () => {
    $("played").style.width = (100 * video.currentTime) / total + "%";
    $("time").textContent = clock(video.currentTime) + " / " + clock(total);
    $("seek").setAttribute("aria-valuenow", Math.round(video.currentTime));
    $("seek").setAttribute("aria-valuetext", clock(video.currentTime));
  };
  video.onprogress = () => { const b = video.buffered; if (b.length) $("loaded").style.width = (100 * b.end(b.length - 1)) / total + "%"; };
  $("time").textContent = "0:00 / " + clock(total);
  $("seek").setAttribute("aria-valuemax", Math.round(total));

  const seek = (e) => { const r = $("seek").getBoundingClientRect(); video.currentTime = total * Math.min(1, Math.max(0, (e.clientX - r.left) / r.width)); video.ontimeupdate(); };
  $("seek").onpointerdown = (e) => { $("seek").setPointerCapture(e.pointerId); seek(e); $("seek").onpointermove = seek; };
  $("seek").onpointerup = $("seek").onpointercancel = () => { $("seek").onpointermove = null; };

  $("sound").onclick = () => { video.muted = !video.muted; };
  video.onvolumechange = () => { $("sound").innerHTML = $(video.muted || !video.volume ? "i-mute" : "i-sound").innerHTML; $("sound").setAttribute("aria-label", video.muted ? "Turn sound on" : "Turn sound off"); };
  const captions = () => {
    const tracks = [...video.textTracks], now = tracks.findIndex((t) => t.mode === "showing");
    tracks.forEach((t, i) => (t.mode = i === now + 1 ? "showing" : "disabled"));
    $("captions").setAttribute("aria-pressed", now + 1 < tracks.length);
  };
  $("captions").hidden = !details.captions.length;
  $("captions").onclick = captions;
  $("quality").onclick = () => {
    const menu = $("menu");
    if (!menu.hidden) return (menu.hidden = true);
    const items = [[-1, "Auto"], ...hls.levels.map((l, i) => [i, sizeName(l.width, l.height)]).reverse()];
    menu.replaceChildren(...items.map(([i, name]) => {
      const b = Object.assign(document.createElement("button"), { textContent: name, role: "menuitemradio" });
      b.setAttribute("aria-checked", hls.autoLevelEnabled ? i === -1 : i === hls.loadLevel);
      b.onclick = () => { hls.nextLevel = i; hls.config.capLevelToPlayerSize = i === -1; menu.hidden = true; };
      return b;
    }));
    menu.hidden = false;
  };
  const full = () => {
    if (document.fullscreenElement) return document.exitFullscreen();
    // iPhones can only make the video itself full screen.
    stage.requestFullscreen ? stage.requestFullscreen() : video.webkitEnterFullscreen?.();
  };
  $("full").onclick = full;

  const noting = details.asksForNotes ? notes(details, video) : () => {};
  $("note").onclick = noting;

  let timer;
  function wake() {
    root.classList.remove("idle");
    clearTimeout(timer);
    if (!video.paused) timer = setTimeout(() => { if ($("menu").hidden) root.classList.add("idle"); }, 2500);
  }
  stage.onpointermove = stage.onpointerdown = wake;
  document.onkeydown = (e) => {
    if (e.metaKey || e.ctrlKey || e.altKey || /INPUT|TEXTAREA/.test(e.target.tagName)) return;
    const onButton = e.target.tagName === "BUTTON";
    const act = {
      " ": () => !onButton && toggle(), k: toggle, f: full, m: $("sound").onclick, c: captions, n: noting,
      ArrowLeft: () => (video.currentTime -= 5), ArrowRight: () => (video.currentTime += 5), j: () => (video.currentTime -= 10), l: () => (video.currentTime += 10),
      Escape: () => ($("menu").hidden = true),
    }[e.key];
    if (!act || (e.key === " " && onButton)) return;
    e.preventDefault();
    act();
    wake();
  };
  state();
  video.onvolumechange();
}

// ---- Which kind of link is this?

async function begin() {
  const fail = (title, line) => { $("gate").hidden = false; $("gate-title").textContent = title; $("gate-line").textContent = line; $("ask").hidden = true; };
  // Browsers only offer encryption on https pages (and on this computer).
  if (!crypto.subtle) return fail("This page needs https", "Open the link with https:// in front.");
  if (film.key) return show(await open(bytes(film.key)));
  if (film.lock) {
    $("gate").hidden = false;
    $("password").focus();
    $("form").onsubmit = async (e) => {
      e.preventDefault();
      $("go").disabled = true;
      $("bad").textContent = "";
      try {
        show(await open(await unlock(film.lock, $("password").value)));
      } catch {
        $("bad").textContent = "That password does not open this film.";
        $("form").classList.remove("shake");
        void $("form").offsetWidth;
        $("form").classList.add("shake");
        $("password").select();
      }
      $("go").disabled = false;
    };
    return;
  }
  try {
    show(await open(bytes(location.hash.slice(1))));
  } catch {
    fail("This link is incomplete", "The part after the # opens the film. Ask for the full link.");
  }
}

window.onhashchange = () => location.reload();
begin();
