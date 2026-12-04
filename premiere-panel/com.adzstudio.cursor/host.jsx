// Adz Studio Cursor: Premiere side. Reads the timeline, places and removes cursor layers.
// Every function returns a JSON string (built by hand: not every ExtendScript has JSON).

var ADZ_LAYER_MARK = "Adz Studio Cursor Layers";
var ADZ_BIN = "Adz Studio Cursor";

function adz_q(s) {
    return '"' + String(s).replace(/\\/g, "\\\\").replace(/"/g, '\\"').replace(/\n/g, "\\n").replace(/\r/g, "") + '"';
}
function adz_json(v) {
    if (v === null || v === undefined) return "null";
    if (typeof v === "number") return isFinite(v) ? String(v) : "null";
    if (typeof v === "boolean") return v ? "true" : "false";
    if (typeof v === "string") return adz_q(v);
    if (v instanceof Array) {
        var a = [];
        for (var i = 0; i < v.length; i++) a.push(adz_json(v[i]));
        return "[" + a.join(",") + "]";
    }
    var parts = [];
    for (var k in v) if (v.hasOwnProperty(k)) parts.push(adz_q(k) + ":" + adz_json(v[k]));
    return "{" + parts.join(",") + "}";
}
function adz_err(msg) { return adz_json({ ok: false, error: String(msg) }); }

function adz_mediaPath(clip) {
    try { if (clip.projectItem) return clip.projectItem.getMediaPath() || ""; } catch (e) {}
    return "";
}
function adz_isRecording(path) { return /\.adzstudio[\/\\]recording\.mov$/i.test(path); }
function adz_isLayer(path) { return path.indexOf(ADZ_LAYER_MARK) >= 0; }

function adz_motion(clip) {
    var m = {};
    try {
        for (var c = 0; c < clip.components.numItems; c++) {
            var comp = clip.components[c];
            if (comp.displayName !== "Motion" && comp.matchName !== "AE.ADBE Motion") continue;
            for (var p = 0; p < comp.properties.numItems; p++) {
                var prop = comp.properties[p];
                var v;
                try { v = prop.getValue(); } catch (e) { continue; }
                m[prop.displayName] = v;
            }
        }
    } catch (e) {}
    return m;
}

function adz_fps(seq) {
    try {
        var s = seq.getSettings();
        if (s && s.videoFrameRate && s.videoFrameRate.seconds > 0) return 1 / s.videoFrameRate.seconds;
    } catch (e) {}
    try { return 254016000000 / Number(seq.timebase); } catch (e2) {}
    return 30;
}

// Everything the panel needs: the sequence, the Adz Studio clips on it, and old cursor layers.
function adz_readTimeline() {
    try {
        var seq = app.project.activeSequence;
        if (!seq) return adz_err("Open a sequence first.");
        var clips = [], layers = [];
        for (var t = 0; t < seq.videoTracks.numTracks; t++) {
            var tr = seq.videoTracks[t];
            for (var i = 0; i < tr.clips.numItems; i++) {
                var cl = tr.clips[i];
                var path = adz_mediaPath(cl);
                var info = { track: t, start: cl.start.seconds, end: cl.end.seconds, media: path, name: cl.name };
                if (adz_isLayer(path)) { layers.push(info); continue; }
                if (!adz_isRecording(path)) continue;
                info.inPoint = cl.inPoint.seconds;
                info.outPoint = cl.outPoint.seconds;
                var sp = 1;
                try { sp = cl.getSpeed(); } catch (e) {}
                try { if (cl.isSpeedReversed && cl.isSpeedReversed()) sp = -Math.abs(sp); } catch (e) {}
                info.speed = sp;
                info.motion = adz_motion(cl);
                clips.push(info);
            }
        }
        var busy = [];
        for (var t2 = 0; t2 < seq.videoTracks.numTracks; t2++) {
            var tr2 = seq.videoTracks[t2], spans = [];
            for (var j = 0; j < tr2.clips.numItems; j++) {
                var c2 = tr2.clips[j];
                if (adz_isLayer(adz_mediaPath(c2))) continue;
                spans.push([c2.start.seconds, c2.end.seconds]);
            }
            busy.push(spans);
        }
        return adz_json({ ok: true, name: seq.name, fps: adz_fps(seq), tracks: seq.videoTracks.numTracks,
                          clips: clips, layers: layers, busy: busy });
    } catch (e) {
        return adz_err(e.toString() + (e.line ? " (line " + e.line + ")" : ""));
    }
}

// Removes every cursor layer from the active sequence.
function adz_removeLayers() {
    try {
        var seq = app.project.activeSequence;
        if (!seq) return adz_err("Open a sequence first.");
        var n = 0;
        for (var t = 0; t < seq.videoTracks.numTracks; t++) {
            var tr = seq.videoTracks[t];
            for (var i = tr.clips.numItems - 1; i >= 0; i--) {
                var cl = tr.clips[i];
                if (adz_isLayer(adz_mediaPath(cl))) { cl.remove(false, false); n++; }
            }
        }
        return adz_json({ ok: true, removed: n });
    } catch (e) {
        return adz_err(e.toString());
    }
}

function adz_bin() {
    var root = app.project.rootItem;
    for (var i = 0; i < root.children.numItems; i++) {
        var it = root.children[i];
        if (it.name === ADZ_BIN && it.type === ProjectItemType.BIN) return it;
    }
    return root.createBin(ADZ_BIN);
}

function adz_findItem(bin, path) {
    for (var i = 0; i < bin.children.numItems; i++) {
        var it = bin.children[i];
        try { if (it.getMediaPath && it.getMediaPath() === path) return it; } catch (e) {}
    }
    return null;
}

function adz_ensureTrack(seq, index) {
    // Adds video tracks at the top until `index` exists.
    if (index < seq.videoTracks.numTracks) return true;
    try {
        app.enableQE();
        var qs = qe.project.getActiveSequence();
        while (seq.videoTracks.numTracks <= index) {
            var before = seq.videoTracks.numTracks;
            qs.addTracks(1, before, 0);
            if (seq.videoTracks.numTracks === before) return false;
        }
        return true;
    } catch (e) { return false; }
}

// Imports a finished layer and puts it on the timeline at `start` on video track `track`,
// with the same position, scale and rotation as the recording clip.
function adz_placeLayer(path, track, start, motionJSON, label) {
    try {
        var seq = app.project.activeSequence;
        if (!seq) return adz_err("Open a sequence first.");
        var bin = adz_bin();
        if (!app.project.importFiles([path], true, bin, false)) return adz_err("Premiere could not import the cursor layer.");
        var item = adz_findItem(bin, path);
        if (!item) return adz_err("The imported cursor layer was not found in the project.");
        try { item.name = label; } catch (e) {}
        if (!adz_ensureTrack(seq, track)) return adz_err("Add an empty video track above your clips, then try again.");
        var when = new Time();
        when.seconds = start;
        seq.videoTracks[track].overwriteClip(item, when);
        // Copy Motion settings from the recording clip.
        var motion = eval("(" + motionJSON + ")");
        var tr = seq.videoTracks[track];
        for (var i = 0; i < tr.clips.numItems; i++) {
            var cl = tr.clips[i];
            if (Math.abs(cl.start.seconds - start) > 0.02 || adz_mediaPath(cl) !== path) continue;
            for (var c = 0; c < cl.components.numItems; c++) {
                var comp = cl.components[c];
                if (comp.displayName !== "Motion" && comp.matchName !== "AE.ADBE Motion") continue;
                for (var p = 0; p < comp.properties.numItems; p++) {
                    var prop = comp.properties[p];
                    if (motion.hasOwnProperty(prop.displayName)) {
                        try { prop.setValue(motion[prop.displayName], true); } catch (e) {}
                    }
                }
            }
        }
        return adz_json({ ok: true });
    } catch (e) {
        return adz_err(e.toString() + (e.line ? " (line " + e.line + ")" : ""));
    }
}

function adz_importRecording(path, label) {
    try {
        var root = app.project.rootItem;
        if (!app.project.importFiles([path], true, root, false)) return adz_err("Premiere could not import it.");
        var item = adz_findItem(root, path);
        if (item) { try { item.name = label; } catch (e) {} }
        return adz_json({ ok: true });
    } catch (e) {
        return adz_err(e.toString());
    }
}
