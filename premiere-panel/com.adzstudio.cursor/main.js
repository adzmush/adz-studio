/* Adz Studio Cursor panel: finds the Adz Studio clips on the timeline, works out which pieces
   were kept, asks Adz Studio to draw only the pointer (gliding across cuts) and places that
   see-through layer on the track above. */
const fs = require("fs");
const path = require("path");
const os = require("os");
const { spawn } = require("child_process");

const LIB = path.join(os.homedir(), "Movies", "Adz Studio");
const LAYERS = path.join(LIB, "Adz Studio Cursor Layers");
const APP_BIN = "/Applications/Adz Studio.app/Contents/MacOS/Adz Studio";

const $ = (id) => document.getElementById(id);
let busy = false;

function host(script) {
  return new Promise((resolve) => {
    window.__adobe_cep__.evalScript(script, (res) => {
      try { resolve(JSON.parse(res)); }
      catch (e) { resolve({ ok: false, error: "Premiere said: " + res }); }
    });
  });
}

function say(text, isError) {
  const s = $("status");
  s.textContent = text;
  s.className = "status" + (isError ? " err" : "");
}

function setBusy(on) {
  busy = on;
  ["add", "check", "remove"].forEach((id) => ($(id).disabled = on));
  $("progress").classList.toggle("hidden", !on);
  if (!on) $("bar").style.width = "0";
}

function readJSON(file) {
  try { return JSON.parse(fs.readFileSync(file, "utf8")); } catch (e) { return null; }
}

function fmt(sec) {
  sec = Math.max(0, Math.round(sec));
  return Math.floor(sec / 60) + ":" + String(sec % 60).padStart(2, "0");
}

/* ---------- Recordings list ---------- */

function listRecordings() {
  const list = $("list");
  list.innerHTML = "";
  let dirs = [];
  try {
    dirs = fs.readdirSync(LIB).filter((d) => d.endsWith(".adzstudio")).map((d) => path.join(LIB, d));
  } catch (e) {
    list.innerHTML = '<div class="hint">No recordings found in Movies › Adz Studio.</div>';
    return;
  }
  const items = dirs
    .map((dir) => {
      const rec = readJSON(path.join(dir, "recording.json"));
      const edit = readJSON(path.join(dir, "edit.json"));
      if (!rec || !edit) return null;
      return { dir, name: edit.name || path.basename(dir, ".adzstudio"), dur: rec.duration, made: fs.statSync(dir).mtimeMs };
    })
    .filter(Boolean)
    .sort((a, b) => b.made - a.made);
  if (!items.length) {
    list.innerHTML = '<div class="hint">No recordings yet.</div>';
    return;
  }
  for (const it of items) {
    const row = document.createElement("div");
    row.className = "item";
    const thumb = path.join(it.dir, "thumb.jpg");
    const img = document.createElement("img");
    if (fs.existsSync(thumb)) img.src = "file://" + encodeURI(thumb);
    const meta = document.createElement("div");
    meta.className = "meta";
    meta.innerHTML = '<div class="name"></div><div class="dur"></div>';
    meta.querySelector(".name").textContent = it.name;
    meta.querySelector(".dur").textContent = fmt(it.dur);
    const btn = document.createElement("button");
    btn.textContent = "Import";
    btn.onclick = async () => {
      const movie = path.join(it.dir, "recording.mov");
      const r = await host(`adz_importRecording(${JSON.stringify(movie)}, ${JSON.stringify(it.name)})`);
      if (!r.ok) return say(r.error, true);
      // The camera (face cam), if it was recorded, comes in as its own clip; it starts at the same moment.
      const cam = path.join(it.dir, "camera.mov");
      if (fs.existsSync(cam)) {
        const c = await host(`adz_importRecording(${JSON.stringify(cam)}, ${JSON.stringify(it.name + " – camera")})`);
        return say(c.ok ? `Imported “${it.name}” and its camera. Put the camera on the track above, starting at the same time.` : c.error, !c.ok);
      }
      say(`Imported “${it.name}” into your project.`);
    };
    row.append(img, meta, btn);
    list.append(row);
  }
}

/* ---------- Timeline ---------- */

/** Groups the Adz Studio clips into runs: back-to-back pieces of the same recording on the same track. */
function makeRuns(clips) {
  const sorted = clips.slice().sort((a, b) => a.track - b.track || a.start - b.start);
  const runs = [];
  for (const c of sorted) {
    const last = runs[runs.length - 1];
    const prev = last && last.clips[last.clips.length - 1];
    if (last && prev.media === c.media && prev.track === c.track && c.start - prev.end < 0.05) {
      last.clips.push(c);
      last.end = c.end;
    } else {
      runs.push({ media: c.media, track: c.track, start: c.start, end: c.end, clips: [c] });
    }
  }
  return runs;
}

/** The lowest video track above `track` with nothing on it between start and end. */
function freeTrack(timeline, track, start, end, taken) {
  const overlaps = (spans) => spans.some(([a, b]) => a < end - 0.001 && b > start + 0.001);
  for (let t = track + 1; t < timeline.tracks + 8; t++) {
    const spans = (timeline.busy[t] || []).concat(taken[t] || []);
    if (!overlaps(spans)) return t;
  }
  return timeline.tracks;
}

async function check() {
  const tl = await host("adz_readTimeline()");
  if (!tl.ok) return say(tl.error, true);
  if (!tl.clips.length) {
    return say(`No Adz Studio recordings on “${tl.name}”.\nImport one from the list below, put it on the timeline and cut it as you like.`);
  }
  const runs = makeRuns(tl.clips);
  const lines = runs.map((r, i) => {
    const name = path.basename(path.dirname(r.media), ".adzstudio");
    return `${i + 1}. ${name}: ${r.clips.length} piece${r.clips.length > 1 ? "s" : ""}, ${fmt(r.start)}–${fmt(r.end)} on V${r.track + 1}`;
  });
  say(`Sequence “${tl.name}” (${tl.fps.toFixed(2)} fps)\nFound:\n${lines.join("\n")}` +
      (tl.layers.length ? `\n\n${tl.layers.length} cursor layer(s) already on it.` : ""));
}

function render(job, onProgress, kind = "cursor") {
  return new Promise((resolve) => {
    if (!fs.existsSync(APP_BIN)) return resolve("Adz Studio is not installed in Applications.");
    const jobFile = path.join(os.tmpdir(), `adz-cursor-job-${Date.now()}.json`);
    fs.writeFileSync(jobFile, JSON.stringify(job));
    const p = spawn(APP_BIN, [kind === "blur" ? "--blur-layer" : "--cursor-layer", jobFile]);
    let out = "", failed = null;
    p.stdout.on("data", (d) => {
      out += d.toString();
      const lines = out.split("\n");
      out = lines.pop();
      for (const l of lines) {
        if (l.startsWith("PROGRESS ")) onProgress(Number(l.slice(9)) / 100);
        if (l.startsWith("FAILED ")) failed = l.slice(7);
      }
    });
    p.on("close", (code) => {
      try { fs.unlinkSync(jobFile); } catch (e) {}
      if (failed) return resolve(failed);
      if (code !== 0 || !fs.existsSync(job.out)) return resolve(`Adz Studio could not draw the ${kind} layer.`);
      resolve(null);
    });
  });
}

async function addCursor() {
  if (busy) return;
  setBusy(true);
  try {
    let tl = await host("adz_readTimeline()");
    if (!tl.ok) return say(tl.error, true);
    if (!tl.clips.length) return say("No Adz Studio recordings on this sequence yet. Import one from the list below.", true);
    if (tl.layers.length) {
      say("Removing the old cursor layer…");
      const r = await host("adz_removeLayers()");
      if (!r.ok) return say(r.error, true);
      tl = await host("adz_readTimeline()");
      if (!tl.ok) return say(tl.error, true);
    }
    fs.mkdirSync(LAYERS, { recursive: true });
    const runs = makeRuns(tl.clips);
    const taken = {};
    let done = 0, blurred = 0, skipped = [];
    for (let i = 0; i < runs.length; i++) {
      const run = runs[i];
      const dir = path.dirname(run.media);
      const rec = readJSON(path.join(dir, "recording.json"));
      const edit = readJSON(path.join(dir, "edit.json"));
      const name = (edit && edit.name) || path.basename(dir, ".adzstudio");
      if (!rec || !rec.samples || !rec.samples.length) { skipped.push(`${name} (no mouse data)`); continue; }
      if (run.clips.some((c) => c.speed < 0)) { skipped.push(`${name} (reversed clips aren't supported)`); continue; }
      const segments = run.clips.map((c) => ({
        // Premiere gives speed as a multiplier (1 = normal); some versions give a percentage.
        t0: c.start - run.start, t1: c.end - run.start, src: c.inPoint,
        speed: (Math.abs(c.speed) > 20 ? Math.abs(c.speed) / 100 : Math.abs(c.speed)) || 1,
      }));
      const stamp = new Date().toISOString().replace(/[:.]/g, "-").slice(0, 19);
      const motion = run.clips[0].motion || {};
      const bar = (p, part, parts) => ($("bar").style.width = Math.round(((i + (part + p) / parts) / runs.length) * 100) + "%");
      const hasBlur = Array.isArray(edit && edit.blurs) && edit.blurs.length > 0;
      const parts = hasBlur ? 2 : 1;

      // Blurs first, on the track just above the clip, so the pointer (added next, higher up) stays sharp.
      if (hasBlur) {
        const blurOut = path.join(LAYERS, `${name} blur ${stamp}.mov`.replace(/[\/:]/g, "-"));
        say(`Blurring private info in “${name}” (${i + 1} of ${runs.length})…`);
        const job = { project: dir, out: blurOut, fps: tl.fps, width: rec.sourceWidth, height: rec.sourceHeight, segments };
        const err = await render(job, (p) => bar(p, 0, parts), "blur");
        if (err) { skipped.push(`${name} blur (${err})`); }
        else {
          const bt = freeTrack(tl, run.track, run.start, run.end, taken);
          (taken[bt] = taken[bt] || []).push([run.start, run.end]);
          const placed = await host(`adz_placeLayer(${JSON.stringify(blurOut)}, ${bt}, ${run.start}, ${JSON.stringify(JSON.stringify(motion))}, ${JSON.stringify(name + " – blur")})`);
          if (!placed.ok) skipped.push(`${name} blur (${placed.error})`);
          else blurred++;
        }
      }

      const out = path.join(LAYERS, `${name} cursor ${stamp}.mov`.replace(/[\/:]/g, "-"));
      const job = { project: dir, out, fps: tl.fps, width: rec.sourceWidth, height: rec.sourceHeight, segments };
      say(`Drawing the cursor for “${name}” (${i + 1} of ${runs.length})…`);
      const err = await render(job, (p) => bar(p, parts - 1, parts));
      if (err) { skipped.push(`${name} (${err})`); continue; }
      const track = freeTrack(tl, run.track, run.start, run.end, taken);
      (taken[track] = taken[track] || []).push([run.start, run.end]);
      const placed = await host(`adz_placeLayer(${JSON.stringify(out)}, ${track}, ${run.start}, ${JSON.stringify(JSON.stringify(motion))}, ${JSON.stringify(name + " – cursor")})`);
      if (!placed.ok) { skipped.push(`${name} (${placed.error})`); continue; }
      done++;
    }
    let msg = done ? `Cursor added to ${done} recording${done > 1 ? "s" : ""}. It sits on the track above your clips.` : "No cursor was added.";
    if (blurred) msg += `\nPrivate info blurred in ${blurred} recording${blurred > 1 ? "s" : ""} (track just above the clip).`;
    if (skipped.length) msg += `\n\nSkipped:\n• ${skipped.join("\n• ")}`;
    msg += "\n\nChanged your cuts? Click Add / Update cursor again.";
    say(msg, !done);
  } catch (e) {
    say("Something went wrong: " + e.message, true);
  } finally {
    setBusy(false);
  }
}

async function removeCursor() {
  if (busy) return;
  const r = await host("adz_removeLayers()");
  say(r.ok ? (r.removed ? `Removed ${r.removed} layer${r.removed > 1 ? "s" : ""} (cursor and blur).` : "There was no cursor or blur layer on this sequence.") : r.error, !r.ok);
}

$("add").onclick = addCursor;
$("check").onclick = check;
$("remove").onclick = removeCursor;
$("refresh").onclick = listRecordings;
listRecordings();
say("Ready. Put your Adz Studio recording on the timeline, cut it, then click Add / Update cursor.");
