const film = JSON.parse(document.getElementById("film").textContent);
const $ = (id) => document.getElementById(id);
const root = document.documentElement;
const text = new TextEncoder();
const bytes = (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
if (window.self !== window.top || new URLSearchParams(location.search).has("embed")) root.classList.add("embed");

// What this browser remembers. It can refuse, for example in private windows: then things last as long as the page.
const recall = (name) => { try { return localStorage.getItem("openscreening " + name); } catch { return null; } };
const remember = (name, value) => { try { value === null ? localStorage.removeItem("openscreening " + name) : localStorage.setItem("openscreening " + name, value); } catch {} };

// ---- Secrets. Must match vault.rs.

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

/**
 * The qualities that this browser can play, in groups. Browsers change between qualities of one group without anybody noticing.
 * From H.264 to another kind they often fail, so that is a new start. The film's own picture comes first.
 */
function groups({ renditions }) {
  const Source = window.ManagedMediaSource ?? window.MediaSource;
  const plays = renditions.filter((r) => Source?.isTypeSupported(`video/mp4; codecs="${r.codecs}"`));
  const own = plays.find((r) => r.original), others = plays.filter((r) => !r.original);
  // HDR is for screens that have it: everywhere else the converted picture looks right.
  if (!own || (own.hdr && others.length && !matchMedia("(dynamic-range: high)").matches)) return others.length ? [others] : [];
  return own.codecs.startsWith("avc1") || !others.length ? [[own, ...others]] : [[own], others];
}

const blob = (data, type) => URL.createObjectURL(new Blob([data], { type }));

/** `sound` is the number of the sound to begin with. Films from before January 2027 don't say the numbers of their files. */
function playlist(details, qualities, sound) {
  const key = blob(details.key, "application/octet-stream");
  const lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"], sounds = details.sounds ?? [];
  const list = (r, n) => {
    const file = new URL(film.files + "/" + r.file, location.href.split(/[?#]/)[0]).href;
    const iv = (piece) => "0x" + n.toString(16).padStart(24, "0") + piece.toString(16).padStart(8, "0");
    const lock = (piece) => `#EXT-X-KEY:METHOD=AES-128,URI="${key}",IV=${iv(piece)}`;
    const longest = Math.ceil(Math.max(...r.pieces.map((p) => p.duration)));
    const media = ["#EXTM3U", "#EXT-X-VERSION:7", `#EXT-X-TARGETDURATION:${longest}`, "#EXT-X-PLAYLIST-TYPE:VOD", `#EXT-X-MAP:URI="${blob(bytes(r.header), "video/mp4")}"`];
    r.pieces.forEach((p, i) => media.push(lock(i), `#EXTINF:${p.duration.toFixed(5)},`, `#EXT-X-BYTERANGE:${p.length}@${p.offset}`, file));
    media.push("#EXT-X-ENDLIST");
    return blob(media.join("\n"), "application/vnd.apple.mpegurl");
  };
  const text = (s) => s.replace(/["\r\n]/g, "'"), most = (what) => Math.max(0, ...sounds.map((s) => s.rendition[what]));
  sounds.forEach((s, i) => lines.push(`#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="sound",NAME="${text(s.label)}",LANGUAGE="${text(s.language)}",DEFAULT=${i === sound ? "YES" : "NO"},AUTOSELECT=YES,URI="${list(s.rendition, s.rendition.number ?? details.renditions.length + i)}"`));
  const [codec, group] = sounds.length ? ["," + sounds[0].rendition.codecs, ',AUDIO="sound"'] : ["", ""];
  qualities.forEach((r) => lines.push(`#EXT-X-STREAM-INF:BANDWIDTH=${r.peak + most("peak")},AVERAGE-BANDWIDTH=${r.average + most("average")},CODECS="${r.codecs}${codec}",RESOLUTION=${r.width}x${r.height},NAME="${details.renditions.indexOf(r)}"${group}`, list(r, r.number ?? details.renditions.indexOf(r))));
  return blob(lines.join("\n"), "application/vnd.apple.mpegurl");
}

// ---- Downloads and captions. Files come in locked chunks, which are opened here. Must match Download in film.rs.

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

/** A small file, whole. */
async function fetchFile(details, file) {
  const chunks = [];
  while (chunks.length * CHUNK < file.size) chunks.push(await fetchChunk(details, file, chunks.length));
  return new Blob(chunks);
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

// 1920 x 800 is a 1080p film. Must match size in ladder.rs.
const sizeName = (w, h) => { const size = Math.max(Math.min(w, h), Math.round((Math.max(w, h) * 9) / 16)); return size >= 2160 ? "4K" : size + "p"; };

// ---- Notes. They stay in this browser until the viewer sends them, as text that notes.rs can read.

function notes(details, video) {
  const panel = $("notes"), store = "notes " + location.pathname;
  const exact = (s) => { const t = Math.round(s * 100); return clock(Math.floor(t / 100)) + "." + String(t % 100).padStart(2, "0"); };
  let list = JSON.parse(recall(store)) ?? [], at = 0;
  $("name").value = recall("name") ?? "";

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
    remember(store, JSON.stringify(list));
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
  $("name").onchange = () => remember("name", $("name").value);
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

  // Each viewer's own choice, from this film or an earlier one, comes before the film's usual sound.
  const { captions, sounds = [], chapters = [], duration: total } = details, speaks = (tag) => navigator.languages.some((l) => l.slice(0, 2) === tag.slice(0, 2));
  const find = (list, language) => list.findIndex((one) => one.language === language);
  let hls, sound = Math.max(0, find(sounds, recall("sound")));
  // A long film goes on where it was stopped.
  const place = "place " + location.pathname, stopped = Number(recall(place)), start = stopped < total * 0.95 ? stopped : 0;
  const kinds = groups(details), smaller = (r) => r.original || !kinds[0][0].original || r.average < kinds[0][0].average * 0.8;
  // The number of the quality that the viewer chose, or -1, and the group that is playing. A new start pauses the film, which is
  // not what the viewer did.
  let picked = -1, kind = 0, isOn = false, isChanging = false;
  const trouble = (text) => { $("trouble").textContent = text; $("trouble").hidden = false; root.classList.remove("loading"); };
  const goOn = () => { isChanging = isOn; if (isOn) video.play().catch(() => {}); };
  const begin = (next, at) => {
    isChanging = true;
    hls?.destroy();
    kind = next;
    // iPhones open the video only at the tap. The beginning is loaded before that, so that nobody waits for it then.
    hls = new Hls({ capLevelToPlayerSize: picked < 0, startLevel: -1, abrEwmaDefaultEstimate: hls?.bandwidthEstimate || 4e6, startFragPrefetch: true, startPosition: at || -1, enableCEA708Captions: false });
    // It also starts again by itself after some errors.
    hls.on(Hls.Events.MEDIA_DETACHING, () => { isChanging = true; });
    hls.on(Hls.Events.MEDIA_ATTACHED, () => goOn());
    hls.on(Hls.Events.MANIFEST_PARSED, () => { if (picked >= 0) hls.loadLevel = level(picked); });
    hls.on(Hls.Events.ERROR, (_, e) => {
      if (!e.fatal) return;
      if (e.type !== Hls.ErrorTypes.MEDIA_ERROR) return trouble("The film could not be loaded. Check your connection and reload.");
      // Some browsers say that they can play a kind, and then can't.
      if (kind + 1 < kinds.length) return begin(kind + 1, video.currentTime);
      hls.recoverMediaError();
    });
    hls.loadSource(playlist(details, kinds[kind], sound));
    hls.attachMedia(video);
  };
  const level = (number) => hls.levels.findIndex((l) => l.name === String(number));
  const pick = (number) => {
    picked = number;
    const next = Math.max(0, kinds.findIndex((list) => list.includes(details.renditions[number])));
    if (next !== kind) return begin(next, video.currentTime);
    hls.config.capLevelToPlayerSize = number < 0;
    // This one changes at the next piece. The other throws away what is loaded, to show the chosen quality at once.
    if (number < 0 || hls.levels.length < 2) hls.loadLevel = number < 0 ? -1 : level(number);
    else hls.nextLevel = level(number);
  };
  // The film's own picture may be too much for this connection, and alone in its group: then the smaller ones take over.
  const isStuck = () => { if (root.classList.contains("loading") && picked < 0 && kind + 1 < kinds.length) begin(kind + 1, video.currentTime); };
  let stuck;
  if (!Hls.isSupported()) trouble("This browser is too old to play this film.");
  else if (kinds.length) begin(0, start);
  else {
    trouble(details.growing
      ? "This browser can't play this film yet. A version that it can play is being made. Come back in a while, or try another device."
      : "This browser can't play this film. Try Chrome, Edge or Safari on a newer device.");
    $("poster").hidden = true;
  }
  window.player = { video, details, pick, get hls() { return hls; }, get kind() { return kind; } };

  // iPhones show the film in a full screen of their own, with a menu of their own, where captions that are still to come don't turn
  // on. There they all come at the start, and wait hidden.
  const isPhone = !$("stage").requestFullscreen, off = isPhone ? "hidden" : "disabled";
  // In a small player the controls take much of the picture: captions make room for them while they are there.
  // On an iPhone a line is 21 pixels high, however small the picture is.
  let low = 88, line = 6;
  const settle = (track) => { for (const cue of track?.cues ?? []) if (cue.isFree) cue.line = Math.max(0, low - line * cue.text.split("\n").length); };
  const makeRoom = () => {
    const isAlone = video.webkitDisplayingFullscreen, shape = video.videoWidth / video.videoHeight || 16 / 9;
    const height = isAlone ? Math.min(innerHeight, innerWidth / shape) : $("stage").clientHeight, isInTheWay = height < 400 && !root.classList.contains("idle") && !isAlone;
    const next = isInTheWay ? Math.round(100 - 6400 / height) : height < 400 ? 94 : 88, high = isPhone ? Math.max(6, Math.ceil(2100 / height)) : 6;
    if (next !== low || high !== line) { [low, line] = [next, high]; tracks.forEach(settle); }
  };
  addEventListener("resize", makeRoom);
  const tracks = captions.map((c) => {
    const track = Object.assign(document.createElement("track"), { kind: "subtitles", label: c.label, srclang: c.language });
    video.append(track);
    track.track.mode = "disabled";
    // Clear of the frame's edge and of the controls.
    track.onload = () => { for (const cue of track.track.cues) if (cue.line === "auto") { cue.snapToLines = false; cue.isFree = true; } settle(track.track); };
    // Captions come when somebody wants them. Until December 2026 they were part of the details.
    let isComing = false;
    track.track.fill = async () => {
      if (track.src || isComing) return;
      isComing = true;
      try { track.src = blob(c.file ? await fetchFile(details, c.file) : c.vtt, "text/vtt"); } catch {}
      isComing = false;
    };
    return track.track;
  });
  // What was on last, or what helps with a language that this viewer doesn't speak.
  const foreign = sounds.length && sounds[sound].language !== "und" && !speaks(sounds[sound].language), saved = recall("captions");
  let shown = saved === null && foreign ? captions.findIndex((c) => speaks(c.language)) : find(captions, saved), last = Math.max(0, shown);
  const caption = (i) => { tracks.forEach((t, n) => (t.mode = n === i ? "showing" : off)); tracks[i]?.fill(); };
  const pickCaptions = (i) => { caption(i); remember("captions", captions[i]?.language ?? "off"); };
  caption(shown);
  // Chrome makes a choice of its own when a page brings captions along: this one comes after it.
  video.addEventListener("loadedmetadata", () => {
    caption(shown);
    if (isPhone) tracks.forEach((track) => track.fill());
    // iPhones have a menu of their own for this in full screen.
    video.textTracks.onchange = () => { shown = tracks.findIndex((t) => t.mode === "showing"); if (shown >= 0) last = shown; tracks[shown]?.fill(); pressed(); };
  }, { once: true });
  const pressed = () => $("captions").setAttribute("aria-pressed", shown >= 0);
  pressed();

  const toggle = () => { isOn = video.paused; isOn ? video.play() : video.pause(); };
  // The cover stays until there is a picture. Impatient people tap twice, and the second tap must not pause the film.
  $("poster").onclick = () => video.play();
  // On a touch screen a tap on the film only shows the controls.
  video.onclick = () => { if (!isDismissing && !matchMedia("(hover: none)").matches) toggle(); };
  $("play").onclick = toggle;
  const state = () => { $("play").innerHTML = video.paused ? $("i-play").innerHTML : $("i-pause").innerHTML; $("play").setAttribute("aria-label", video.paused ? "Play" : "Pause"); wake(); };
  const load = () => {
    const isLoading = root.classList.toggle("loading", $("trouble").hidden && video.readyState < 3 && (!video.paused || video.seeking));
    if (!isLoading) stuck = clearTimeout(stuck);
    else stuck ??= setTimeout(() => { stuck = undefined; isStuck(); }, 6000);
  };
  video.onplay = video.onpause = () => { if (!video.paused || !isChanging) isOn = !video.paused; state(); load(); };
  video.onplaying = () => { isChanging = false; root.classList.add("started"); wake(); load(); };
  video.onwaiting = video.onseeking = video.onseeked = video.oncanplay = load;
  video.ontimeupdate = () => {
    $("played").style.width = (100 * video.currentTime) / total + "%";
    $("now").textContent = clock(video.currentTime);
    $("seek").setAttribute("aria-valuenow", Math.round(video.currentTime));
    $("seek").setAttribute("aria-valuetext", [clock(video.currentTime), chapterAt(video.currentTime)].filter(Boolean).join(", "));
    if (total > 600 && root.classList.contains("started")) remember(place, video.currentTime > 60 ? Math.floor(video.currentTime) : null);
  };
  video.onprogress = () => { const b = video.buffered; if (b.length) $("loaded").style.width = (100 * b.end(b.length - 1)) / total + "%"; };
  $("now").textContent = clock(start);
  $("total").textContent = " / " + clock(total);
  $("seek").setAttribute("aria-valuemax", Math.round(total));

  const chapterAt = (time) => chapters.findLast((c) => c.time <= time)?.title;
  // On a small screen, many marks would leave nothing of the bar.
  if (chapters.length * 12 < $("seek").clientWidth) chapters.forEach((c) => { if (!c.time) return; const mark = document.createElement("b"); mark.style.left = (100 * c.time) / total + "%"; $("seek").append(mark); });
  // Says where a click would go, and on a touch screen where the finger is.
  let isSeeking = false;
  const under = (e) => { const r = $("seek").getBoundingClientRect(); return total * Math.min(1, Math.max(0, (e.clientX - r.left) / r.width)); };
  const point = (e) => {
    const time = under(e), tip = $("tip"), seek = $("seek");
    tip.textContent = [chapterAt(time), clock(time)].filter(Boolean).join("  ");
    tip.hidden = false;
    // The tip stays above the bar.
    const half = tip.offsetWidth / 2, x = (time / total) * seek.offsetWidth;
    tip.style.left = Math.max(half - seek.offsetLeft, Math.min($("bar").clientWidth - seek.offsetLeft - half, x)) + "px";
    if (isSeeking) { video.currentTime = time; video.ontimeupdate(); }
  };
  const release = () => { isSeeking = false; $("tip").hidden = true; };
  $("seek").onpointerdown = (e) => { $("seek").setPointerCapture(e.pointerId); isSeeking = true; point(e); };
  $("seek").onpointermove = point;
  $("seek").onpointerup = (e) => { isSeeking = false; if (e.pointerType !== "mouse") release(); };
  $("seek").onpointercancel = release;
  $("seek").onpointerleave = () => { if (!isSeeking) release(); };

  $("sound").onclick = () => { video.muted = !video.muted; };
  video.onvolumechange = () => { $("sound").innerHTML = $(video.muted || !video.volume ? "i-mute" : "i-sound").innerHTML; $("sound").setAttribute("aria-label", video.muted ? "Turn sound on" : "Turn sound off"); };

  // Menus: lists of choices, side by side. Each has a name, its choices as [value, name], the current value, and what to do.
  const menu = $("menu");
  let opener = null, isDismissing = false;
  const close = () => { menu.hidden = true; opener?.setAttribute("aria-expanded", false); opener = null; };
  const choose = (button, ...lists) => {
    const wasOpen = opener === button;
    close();
    if (wasOpen) return;
    menu.replaceChildren(...lists.filter(([, items]) => items.length > 1).map(([name, items, now, pick]) => {
      const list = document.createElement("div"), head = document.createElement("small");
      list.role = "group";
      list.ariaLabel = head.textContent = name;
      list.append(head, ...items.map(([value, label]) => {
        const b = Object.assign(document.createElement("button"), { textContent: label, onclick: () => { pick(value); close(); button.focus(); } });
        b.role = "menuitemradio";
        b.ariaChecked = value === now;
        return b;
      }));
      return list;
    }));
    opener = button;
    button.setAttribute("aria-expanded", true);
    // A film on a phone held upright is too low for a menu.
    const isLow = !document.fullscreenElement && stage.clientHeight < 320;
    menu.classList.toggle("sheet", isLow);
    (isLow ? document.body : stage).append(menu);
    menu.hidden = false;
    menu.querySelectorAll("[aria-checked=true]").forEach((b) => b.scrollIntoView({ block: "nearest" }));
    menu.querySelector("[aria-checked=true]")?.focus();
  };
  // A click beside an open menu only closes it.
  document.addEventListener("pointerdown", (e) => { isDismissing = !!opener && !menu.contains(e.target) && !opener.contains(e.target); if (isDismissing) close(); }, true);

  const toggleCaptions = () => { if (captions.length) pickCaptions(shown < 0 ? last : -1); };
  $("captions").hidden = !captions.length && sounds.length < 2;
  if (!captions.length) $("captions").ariaLabel = "Sound";
  $("captions").onclick = () => {
    if (sounds.length < 2 && captions.length < 2) return toggleCaptions();
    choose($("captions"),
      ["Sound", sounds.map((s, i) => [i, s.label]), sound, (i) => { hls.audioTrack = sound = i; remember("sound", sounds[i].language); }],
      ["Captions", captions.length ? [[-1, "Off"], ...captions.map((c, i) => [i, c.label])] : [], shown, pickCaptions]);
  };
  const speed = (rate) => { video.playbackRate = rate; };
  $("settings").onclick = () => choose($("settings"),
    ["Chapters", chapters.map((c) => [c.time, c.title]), chapters.findLast((c) => c.time <= video.currentTime)?.time, (time) => { video.currentTime = time; }],
    ["Quality", [[-1, "Auto"], ...kinds.flat().filter(smaller).sort((a, b) => b.height - a.height || b.average - a.average).map((r) => [details.renditions.indexOf(r), sizeName(r.width, r.height) + (r.original ? ", original" : "")])], picked, pick],
    ["Speed", [0.5, 0.75, 1, 1.25, 1.5, 2].map((rate) => [rate, rate === 1 ? "Normal" : rate + " ×"]), video.playbackRate, speed]);
  $("window").hidden = !document.pictureInPictureEnabled;
  $("window").onclick = () => (document.pictureInPictureElement ? document.exitPictureInPicture() : video.requestPictureInPicture()).catch(() => {});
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
    makeRoom();
    clearTimeout(timer);
    if (!video.paused) timer = setTimeout(() => { if (!opener) root.classList.add("idle"); makeRoom(); }, 2500);
  }
  stage.onpointermove = stage.onpointerdown = wake;
  for (const change of ["fullscreenchange", "webkitbeginfullscreen", "webkitendfullscreen"]) stage.addEventListener(change, makeRoom, true);
  document.onkeydown = (e) => {
    if (e.metaKey || e.ctrlKey || e.altKey || /INPUT|TEXTAREA/.test(e.target.tagName)) return;
    const onButton = e.target.tagName === "BUTTON", jump = (seconds) => () => { video.currentTime += seconds; }, picture = 1 / details.frameRate;
    const louder = (by) => () => { video.muted = false; video.volume = Math.min(1, Math.max(0, video.volume + by)); };
    const move = (by) => () => { const all = [...menu.querySelectorAll("button")]; all[(all.indexOf(document.activeElement) + by + all.length) % all.length].focus(); };
    const act = {
      " ": () => !onButton && toggle(), k: toggle, f: full, m: $("sound").onclick, c: toggleCaptions, n: noting,
      ArrowLeft: jump(-5), ArrowRight: jump(5), j: jump(-10), l: jump(10), Home: () => { video.currentTime = 0; }, End: () => { video.currentTime = total; },
      // One picture back or on, while the film stands still.
      ",": () => video.paused && jump(-picture)(), ".": () => video.paused && jump(picture)(),
      "<": () => speed(Math.max(0.5, video.playbackRate - 0.25)), ">": () => speed(Math.min(2, video.playbackRate + 0.25)),
      ArrowUp: opener ? move(-1) : louder(0.1), ArrowDown: opener ? move(1) : louder(-0.1),
      Escape: () => { const button = opener; close(); button?.focus(); },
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
