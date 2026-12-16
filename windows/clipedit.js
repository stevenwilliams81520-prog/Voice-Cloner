/* ---------- Clip editor ----------
   Clean up a recording before it becomes a voice: cut out coughs, clicks and background noise,
   trim, cut / copy / paste, and stitch in more audio (another file or a new recording).
   Shared by My Voice and the stand-alone .abvoice converter.
   ClipEditor.open(float32, { sr, title, ok, addAudio: async () => float32|null, record: { start(onLevel), stop() } })
     → Promise<Float32Array|null>  (null = cancelled) */
const ClipEditor = (() => {
  const CSS = `
.ce{position:fixed;inset:0;z-index:59;background:var(--bg,#f2f2f7);color:var(--ink,#111);display:flex;flex-direction:column;padding:var(--safe-t,0px) 0 var(--safe-b,0px);overflow:auto;-webkit-user-select:none;user-select:none}
.ce *{box-sizing:border-box;min-width:0}
.ce-top{display:flex;align-items:center;gap:10px;padding:10px 14px}
.ce-top b{flex:1;text-align:center;font-size:17px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.ce-body{width:100%;max-width:900px;margin:0 auto;padding:0 14px 18px}
.ce-info{display:flex;justify-content:space-between;gap:10px;font-size:13px;color:var(--muted,#6b6b75);margin:2px 2px 6px;font-variant-numeric:tabular-nums}
.ce-info b{color:var(--ink,#111);font-size:15px}
.ce-wave{position:relative;height:clamp(150px,32vh,260px);background:var(--panel,#fff);border:1px solid var(--line,#e3e3ea);border-radius:14px;overflow:hidden;touch-action:none;cursor:crosshair}
.ce-wave canvas,.ce-over canvas{width:100%;height:100%;display:block}
.ce-over{position:relative;height:34px;margin-top:6px;background:var(--panel,#fff);border:1px solid var(--line,#e3e3ea);border-radius:9px;overflow:hidden;touch-action:none;cursor:grab}
.ce-win{position:absolute;top:0;bottom:0;border:2px solid var(--accent,#5b4cf0);border-radius:6px;background:color-mix(in srgb,var(--accent,#5b4cf0) 12%,transparent);pointer-events:none}
.ce-row{display:flex;flex-wrap:wrap;gap:8px;margin-top:10px;align-items:center}
.ce-row .grow{flex:1}
.ce-grid{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:8px;margin-top:10px}
.ce h3{font-size:13px;font-weight:700;color:var(--muted,#6b6b75);margin:16px 2px 0}
.ce .btn:not(.p){background:var(--panel,#fff);border:1px solid var(--line,#e3e3ea)}
.ce .btn{min-height:44px;padding:8px 6px;font-size:14px;white-space:normal;line-height:1.15}
.ce .btn.sm{min-height:38px;padding:6px 12px}
.ce .play{min-width:96px}
.ce-hint{font-size:13px;color:var(--muted,#6b6b75);margin:12px 2px 0;line-height:1.45}
.ce-over2{position:absolute;inset:0;background:rgba(0,0,0,.45);display:grid;place-items:center;z-index:2;padding:20px}
.ce-box{background:var(--panel,#fff);border-radius:18px;padding:18px;max-width:420px;width:100%}
.ce-box h4{margin:0 0 6px;font-size:18px}
.ce-meter{height:8px;border-radius:4px;background:var(--line,#e3e3ea);overflow:hidden;margin:12px 0}
.ce-meter i{display:block;height:100%;width:0;background:var(--danger,#d6342c)}
@media (max-width:520px){.ce-grid{grid-template-columns:repeat(2,minmax(0,1fr))}}
@media (prefers-reduced-motion:reduce){.ce *{transition:none!important}}`;
  let styled = false, clipboard = null, actx = null;
  function style() { if (styled) return; styled = true; const s = document.createElement('style'); s.textContent = CSS; document.head.appendChild(s); }

  /* ---------- sample maths (exported for tests) ---------- */
  const cat = (...xs) => { const n = xs.reduce((a, x) => a + x.length, 0), o = new Float32Array(n); let p = 0; for (const x of xs) { o.set(x, p); p += x.length; } return o; };
  const peakOf = s => { let p = 0; for (let i = 0; i < s.length; i++) { const v = Math.abs(s[i]); if (v > p) p = v; } return p; };
  // short fades either side of a join so cuts don't click
  function smooth(s, at, sr) {
    const n = Math.min(Math.round(sr * 0.004), at, s.length - at);
    for (let i = 0; i < n; i++) { const g = i / n; s[at - 1 - i] *= g; s[at + i] *= g; }
    return s;
  }
  const joinAt = (a, b, sr) => smooth(cat(a, b), a.length, sr);
  // quieten everything between words (background hum, hiss, breaths): a gentle noise gate
  function gate(s, sr, amount = 0.06) {
    const fr = Math.max(1, Math.round(sr / 100)), n = Math.ceil(s.length / fr), lv = new Float32Array(n);
    for (let f = 0; f < n; f++) { let t = 0; const a = f * fr, b = Math.min(s.length, a + fr); for (let i = a; i < b; i++) t += s[i] * s[i]; lv[f] = Math.sqrt(t / Math.max(1, b - a)); }
    const sorted = Array.from(lv).sort((x, y) => x - y), floor = sorted[Math.floor(n * 0.15)] || 0, pk = sorted[n - 1] || 0;
    const th = Math.max(floor * 3, pk * 0.03, 0.002);
    // open for loud frames, held 120 ms so word endings aren't clipped
    const open = new Uint8Array(n), hold = 12;
    for (let f = 0; f < n; f++) if (lv[f] > th) for (let k = Math.max(0, f - 3); k <= Math.min(n - 1, f + hold); k++) open[k] = 1;
    const o = new Float32Array(s.length); let g = 1;
    const att = 1 - Math.exp(-1 / (sr * 0.003)), rel = 1 - Math.exp(-1 / (sr * 0.04));
    for (let i = 0; i < s.length; i++) { const target = open[Math.floor(i / fr)] ? 1 : amount; g += (target - g) * (target > g ? att : rel); o[i] = s[i] * g; }
    return o;
  }
  // remove low rumble (traffic, wind, desk knocks) below about 80 Hz
  function highpass(s, sr, hz = 80) {
    const w = 2 * Math.PI * hz / sr, cs = Math.cos(w), al = Math.sin(w) / (2 * Math.SQRT1_2), a0 = 1 + al;
    const b0 = (1 + cs) / 2 / a0, b1 = -(1 + cs) / a0, b2 = b0, a1 = -2 * cs / a0, a2 = (1 - al) / a0;
    const o = new Float32Array(s.length); let x1 = 0, x2 = 0, y1 = 0, y2 = 0;
    for (let i = 0; i < s.length; i++) { const x = s[i], y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2; o[i] = y; x2 = x1; x1 = x; y2 = y1; y1 = y; }
    return o;
  }
  function level(s) { const p = peakOf(s); if (!p) return s; const k = 0.95 / p, o = new Float32Array(s.length); for (let i = 0; i < s.length; i++) o[i] = s[i] * k; return o; }

  const fmt = sec => { sec = Math.max(0, sec); if (sec < 60) return sec.toFixed(1) + ' s'; const m = Math.floor(sec / 60), r = sec - m * 60; return `${m}:${r < 10 ? '0' : ''}${r.toFixed(1)}`; };
  const escH = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  function open(input, opts = {}) {
    style();
    const sr = opts.sr || 24000;
    return new Promise(resolve => {
      let buf = input && input.length ? input.slice() : new Float32Array(Math.round(sr * 0.5));
      let sel = null, ph = 0, v0 = 0, v1 = buf.length, changed = false;
      const undo = [], redo = [];
      let src = null, raf = 0, playFrom = 0, playT0 = 0, playEnd = 0;

      const el = document.createElement('div'); el.className = 'ce'; el.setAttribute('role', 'dialog'); el.setAttribute('aria-label', opts.title || 'Edit clip');
      el.innerHTML = `<div class="ce-top"><button class="btn sm" data-ce="cancel">Cancel</button><b>${escH(opts.title || 'Edit clip')}</b><button class="btn sm p" data-ce="done">${escH(opts.ok || 'Use this')}</button></div>
        <div class="ce-body">
          <div class="ce-info"><span>Length <b id="ce-len"></b></span><span id="ce-sel"></span></div>
          <div class="ce-wave" id="ce-wave"><canvas></canvas></div>
          <div class="ce-over" id="ce-over"><canvas></canvas><i class="ce-win"></i></div>
          <div class="ce-row">
            <button class="btn p play" data-ce="play">▶ Play</button>
            <button class="btn sm" data-ce="start" aria-label="Back to the start">⏮</button>
            <span class="grow"></span>
            <button class="btn sm" data-ce="zout" aria-label="Zoom out">−</button>
            <button class="btn sm" data-ce="zin" aria-label="Zoom in">+</button>
            <button class="btn sm" data-ce="zfit">Fit</button>
          </div>
          <h3>Edit the selection</h3>
          <div class="ce-grid">
            <button class="btn" data-ce="del" data-need="sel">Delete</button>
            <button class="btn" data-ce="silence" data-need="sel">Silence</button>
            <button class="btn" data-ce="keep" data-need="sel">Keep only this</button>
            <button class="btn" data-ce="paste" data-need="clip">Paste</button>
            <button class="btn" data-ce="cut" data-need="sel">Cut</button>
            <button class="btn" data-ce="copy" data-need="sel">Copy</button>
            <button class="btn" data-ce="undo">Undo</button>
            <button class="btn" data-ce="redo">Redo</button>
          </div>
          <h3>Stitch in more audio</h3>
          <div class="ce-grid">
            ${opts.addAudio ? '<button class="btn" data-ce="addfile">Add a file at the playhead</button><button class="btn" data-ce="addend">Add a file at the end</button>' : ''}
            ${opts.record ? '<button class="btn" data-ce="rec">Record at the playhead</button>' : ''}
          </div>
          <h3>Remove unwanted sounds</h3>
          <div class="ce-grid">
            <button class="btn" data-ce="gate">Quieten background</button>
            <button class="btn" data-ce="hp">Remove rumble</button>
            <button class="btn" data-ce="level">Level volume</button>
          </div>
          <p class="ce-hint">Drag across the waveform to select, tap to move the playhead. Drag the edges of a selection to adjust it. <b>Delete</b> removes a cough, click or wrong word and closes the gap; <b>Silence</b> mutes it and keeps the timing. Quieten background and Remove rumble work on the selection, or the whole clip if nothing is selected.${opts.hint ? ' ' + opts.hint : ''}</p>
        </div>`;
      document.body.appendChild(el);
      const $e = s => el.querySelector(s);
      const wave = $e('#ce-wave'), cv = $e('#ce-wave canvas'), over = $e('#ce-over'), ocv = $e('#ce-over canvas'), win = $e('.ce-win');

      const col = n => getComputedStyle(el).getPropertyValue(n).trim();
      function bars(canvas, from, to, opt) {
        const w = canvas.clientWidth, h = canvas.clientHeight, dpr = window.devicePixelRatio || 1;
        if (!w || !h) return null;
        canvas.width = Math.round(w * dpr); canvas.height = Math.round(h * dpr);
        const g = canvas.getContext('2d'); g.setTransform(dpr, 0, 0, dpr, 0, 0); g.clearRect(0, 0, w, h);
        const spp = (to - from) / w, x = s => (s - from) / spp;
        if (opt.sel && sel) { g.fillStyle = col('--acc-soft') || 'rgba(91,76,240,.15)'; g.fillRect(x(sel.a), 0, Math.max(2, x(sel.b) - x(sel.a)), h); }
        const pk = Math.max(peakOf(buf.length > 2e6 ? buf.subarray(0, 2e6) : buf), 0.02), mid = h / 2, stride = Math.max(1, Math.floor(spp / 48));
        g.fillStyle = col('--ink') || '#111';
        for (let px = 0; px < w; px++) {
          const a = Math.floor(from + px * spp), b = Math.min(buf.length, Math.max(a + 1, Math.floor(from + (px + 1) * spp)));
          if (a >= buf.length) break;
          let lo = 0, hi = 0; for (let i = a; i < b; i += stride) { const v = buf[i]; if (v < lo) lo = v; if (v > hi) hi = v; }
          const y1 = mid - hi / pk * mid * 0.92, y2 = mid - lo / pk * mid * 0.92;
          g.fillRect(px, y1, 1, Math.max(1, y2 - y1));
        }
        if (opt.sel && sel) { g.fillStyle = col('--accent') || '#5b4cf0'; g.fillRect(x(sel.a) - 1, 0, 3, h); g.fillRect(x(sel.b) - 1, 0, 3, h); }
        if (opt.ticks) {
          g.fillStyle = col('--muted') || '#888'; g.font = '11px -apple-system,system-ui,sans-serif';
          const span = (to - from) / sr, steps = [0.1, 0.25, 0.5, 1, 2, 5, 10, 30, 60, 120, 300];
          const st = steps.find(s => span / s <= 8) || 600;
          for (let t = Math.ceil(from / sr / st) * st; t * sr < to; t += st) { const px = x(t * sr); g.fillRect(px, h - 6, 1, 6); g.fillText(fmt(t).replace(' s', 's'), px + 3, h - 4); }
        }
        if (opt.ph) { g.fillStyle = col('--danger') || '#d6342c'; g.fillRect(x(ph) - 1, 0, 2, h); }
        return x;
      }
      function draw() {
        bars(cv, v0, v1, { sel: true, ph: true, ticks: true });
        bars(ocv, 0, buf.length, { sel: true });
        win.style.left = (v0 / buf.length * 100) + '%'; win.style.width = Math.max(1, (v1 - v0) / buf.length * 100) + '%';
        win.style.display = v0 <= 0 && v1 >= buf.length ? 'none' : 'block';
        $e('#ce-len').textContent = fmt(buf.length / sr);
        $e('#ce-sel').textContent = sel ? `Selected ${fmt((sel.b - sel.a) / sr)} (${fmt(sel.a / sr)} – ${fmt(sel.b / sr)})` : `Playhead ${fmt(ph / sr)}`;
        el.querySelectorAll('[data-need=sel]').forEach(b => b.disabled = !sel);
        el.querySelectorAll('[data-need=clip]').forEach(b => b.disabled = !clipboard);
        $e('[data-ce=undo]').disabled = !undo.length; $e('[data-ce=redo]').disabled = !redo.length;
      }
      const ro = new ResizeObserver(draw); ro.observe(wave); ro.observe(over);

      /* ---------- view ---------- */
      function setView(a, b) {
        const minSpan = Math.min(buf.length, Math.round(sr * 0.2));
        let span = Math.max(minSpan, Math.min(buf.length, b - a));
        a = Math.max(0, Math.min(buf.length - span, a)); v0 = Math.round(a); v1 = Math.round(a + span);
      }
      function zoom(f) {
        const c = sel ? (sel.a + sel.b) / 2 : (ph >= v0 && ph <= v1 ? ph : (v0 + v1) / 2), span = (v1 - v0) * f;
        setView(c - span / 2, c + span / 2); draw();
      }

      /* ---------- editing ---------- */
      function push() { undo.push({ buf, sel, ph }); if (undo.length > 30) undo.shift(); redo.length = 0; changed = true; }
      function set(nb, nsel, nph) { buf = nb; sel = nsel; ph = Math.max(0, Math.min(buf.length, nph == null ? ph : nph)); if (v1 > buf.length || v1 - v0 < 1) setView(0, buf.length); else setView(v0, v1); draw(); }
      const range = () => sel ? [sel.a, sel.b] : [0, buf.length];
      function applyFx(fn) {
        const [a, b] = range(); push();
        const nb = buf.slice(); nb.set(fn(buf.slice(a, b)), a);
        if (a > 0) smooth(nb, a, sr); if (b < nb.length) smooth(nb, b, sr);
        set(nb, sel, ph);
      }
      function insert(x, at, replace) {
        push(); const [a, b] = replace && sel ? [sel.a, sel.b] : [at, at];
        let nb = joinAt(buf.subarray(0, a), x, sr); nb = joinAt(nb, buf.subarray(b), sr);
        set(nb, { a, b: a + x.length }, a);
        if (a + x.length > v1 || a < v0) setView(Math.max(0, a - sr), a + x.length + sr);
        draw();
      }
      const ops = {
        del() { if (!sel) return; push(); set(joinAt(buf.subarray(0, sel.a), buf.subarray(sel.b), sr), null, sel.a); },
        silence() { if (!sel) return; push(); const nb = buf.slice(); nb.fill(0, sel.a, sel.b); smooth(nb, sel.a, sr); smooth(nb, sel.b, sr); set(nb, sel, ph); },
        keep() { if (!sel) return; push(); const nb = buf.slice(sel.a, sel.b); setView(0, nb.length); set(nb, null, 0); setView(0, buf.length); draw(); },
        copy() { if (sel) { clipboard = buf.slice(sel.a, sel.b); draw(); flash('Copied ' + fmt(clipboard.length / sr)); } },
        cut() { if (!sel) return; clipboard = buf.slice(sel.a, sel.b); ops.del(); flash('Cut ' + fmt(clipboard.length / sr) + '. Tap where it should go, then Paste.'); },
        paste() { if (clipboard) insert(clipboard, ph, true); },
        undo() { if (!undo.length) return; redo.push({ buf, sel, ph }); const u = undo.pop(); set(u.buf, u.sel, u.ph); },
        redo() { if (!redo.length) return; undo.push({ buf, sel, ph }); const u = redo.pop(); set(u.buf, u.sel, u.ph); },
        gate() { applyFx(x => gate(x, sr)); flash('Background quietened'); },
        hp() { applyFx(x => highpass(x, sr)); flash('Low rumble removed'); },
        level() { push(); set(level(buf), sel, ph); flash('Volume levelled'); },
        async addfile(end) {
          stop(); let x = null;
          try { x = await opts.addAudio(); } catch (e) { return flash('Couldn’t read that file. Try a WAV, MP3 or M4A.'); }
          if (x && x.length) { insert(x, end ? buf.length : ph); flash(`Added ${fmt(x.length / sr)}`); }
        },
        addend() { return ops.addfile(true); },
        rec: () => record(),
        zin: () => zoom(0.5), zout: () => zoom(2), zfit() { setView(0, buf.length); draw(); },
        start() { stop(); ph = 0; sel = null; setView(0, v1 - v0); draw(); },
        play: () => (src ? stop() : play()),
        cancel: () => cancel(),
        done: () => finish()
      };

      /* ---------- playback ---------- */
      function play() {
        try {
          actx = actx || new (window.AudioContext || window.webkitAudioContext)();
          if (actx.state === 'suspended') actx.resume();
          let a = sel ? sel.a : ph, b = sel ? sel.b : buf.length;
          if (b - a < sr * 0.05) { a = 0; b = buf.length; }
          const piece = buf.subarray(a, b), ab = actx.createBuffer(1, piece.length, sr); ab.copyToChannel(piece, 0);
          src = actx.createBufferSource(); src.buffer = ab; src.connect(actx.destination); src.onended = () => stop();
          playFrom = a; playEnd = b; playT0 = actx.currentTime; src.start();
          $e('[data-ce=play]').textContent = '■ Stop';
          const home = ph;
          const tick = () => {
            if (!src) return;
            ph = Math.min(playEnd, playFrom + Math.round((actx.currentTime - playT0) * sr));
            if (ph > v1 || ph < v0) setView(ph - (v1 - v0) * 0.1, ph + (v1 - v0) * 0.9);
            draw(); raf = requestAnimationFrame(tick);
          };
          src._home = sel ? home : playFrom; tick();
        } catch (e) { stop(); }
      }
      function stop() {
        if (!src) return; const s = src; src = null; cancelAnimationFrame(raf);
        try { s.onended = null; s.stop(); } catch {}
        ph = s._home; $e('[data-ce=play]').textContent = '▶ Play'; draw();
      }

      /* ---------- pointer ---------- */
      let drag = null;
      const sampleAt = e => { const r = wave.getBoundingClientRect(); return Math.round(v0 + Math.max(0, Math.min(1, (e.clientX - r.left) / r.width)) * (v1 - v0)); };
      wave.addEventListener('pointerdown', e => {
        stop(); wave.setPointerCapture(e.pointerId);
        const s = sampleAt(e), r = wave.getBoundingClientRect(), pxS = (v1 - v0) / r.width, near = 14 * pxS;
        if (sel && Math.abs(s - sel.a) < near) drag = { edge: 'a', x: e.clientX };
        else if (sel && Math.abs(s - sel.b) < near) drag = { edge: 'b', x: e.clientX };
        else drag = { anchor: s, x: e.clientX, moved: false };
      });
      wave.addEventListener('pointermove', e => {
        if (!drag) return; const s = sampleAt(e);
        if (drag.edge) { sel[drag.edge] = s; if (sel.a > sel.b) { const t = sel.a; sel.a = sel.b; sel.b = t; drag.edge = drag.edge === 'a' ? 'b' : 'a'; } return draw(); }
        if (Math.abs(e.clientX - drag.x) > 5) drag.moved = true;
        if (drag.moved) { sel = { a: Math.min(drag.anchor, s), b: Math.max(drag.anchor, s) }; ph = sel.a; draw(); }
      });
      const up = e => {
        if (!drag) return;
        if (!drag.edge && !drag.moved) { ph = sampleAt(e); sel = null; }
        if (sel && sel.b - sel.a < sr * 0.02) { sel = null; }
        if (sel) ph = sel.a;
        drag = null; draw();
      };
      wave.addEventListener('pointerup', up); wave.addEventListener('pointercancel', () => { drag = null; });
      wave.addEventListener('wheel', e => { if (!e.ctrlKey && Math.abs(e.deltaY) < Math.abs(e.deltaX)) { const sh = (v1 - v0) * e.deltaX / 600; setView(v0 + sh, v1 + sh); draw(); e.preventDefault(); } else if (e.ctrlKey) { zoom(e.deltaY > 0 ? 1.25 : 0.8); e.preventDefault(); } }, { passive: false });
      let odrag = false;
      const overMove = e => { const r = over.getBoundingClientRect(), c = (e.clientX - r.left) / r.width * buf.length, span = v1 - v0; setView(c - span / 2, c + span / 2); draw(); };
      over.addEventListener('pointerdown', e => { if (v1 - v0 >= buf.length) return; odrag = true; over.setPointerCapture(e.pointerId); overMove(e); });
      over.addEventListener('pointermove', e => { if (odrag) overMove(e); });
      over.addEventListener('pointerup', () => { odrag = false; });

      /* ---------- recording more ---------- */
      async function record() {
        stop();
        const box = document.createElement('div'); box.className = 'ce-over2';
        box.innerHTML = `<div class="ce-box"><h4>Recording…</h4><p class="ce-hint" style="margin:0" id="ce-rt">0 s · it goes in at ${fmt(ph / sr)}</p><div class="ce-meter"><i id="ce-rl"></i></div><div class="btns full"><button class="btn" data-r="0">Cancel</button><button class="btn p" data-r="1">■ Stop and add</button></div></div>`;
        el.appendChild(box);
        try {
          await opts.record.start((lv, secs) => { const l = box.querySelector('#ce-rl'), t = box.querySelector('#ce-rt'); if (l) l.style.width = Math.round(lv * 100) + '%'; if (t) t.textContent = `${Math.floor(secs)} s · it goes in at ${fmt(ph / sr)}`; });
        } catch (e) { box.remove(); return flash('The microphone isn’t available here.'); }
        box.onclick = async e => {
          const b = e.target.closest('[data-r]'); if (!b) return;
          box.onclick = null;
          const x = await opts.record.stop(); box.remove();
          if (b.dataset.r === '1' && x && x.length) { insert(x, ph); flash(`Added ${fmt(x.length / sr)}`); }
        };
      }

      /* ---------- messages, finish ---------- */
      let ft = 0;
      function flash(msg) {
        let f = $e('.ce-flash'); if (!f) { f = document.createElement('div'); f.className = 'ce-flash'; f.style.cssText = 'position:fixed;left:50%;transform:translateX(-50%);top:calc(64px + var(--safe-t,0px));background:var(--ink,#111);color:var(--bg,#fff);padding:9px 14px;border-radius:10px;font-size:13.5px;font-weight:600;z-index:3;max-width:90vw;text-align:center;pointer-events:none'; el.appendChild(f); }
        f.textContent = msg; f.style.display = 'block'; clearTimeout(ft); ft = setTimeout(() => { f.style.display = 'none'; }, 2400);
      }
      function confirmBox(title, msg, yes) {
        return new Promise(res => {
          const box = document.createElement('div'); box.className = 'ce-over2';
          box.innerHTML = `<div class="ce-box"><h4>${escH(title)}</h4><p class="ce-hint" style="margin:0">${escH(msg)}</p><div class="btns full"><button class="btn" data-c="0">Keep editing</button><button class="btn p" data-c="1">${escH(yes)}</button></div></div>`;
          el.appendChild(box); box.onclick = e => { const b = e.target.closest('[data-c]'); if (!b) return; box.remove(); res(b.dataset.c === '1'); };
        });
      }
      function close(v) { stop(); ro.disconnect(); document.removeEventListener('keydown', key, true); el.remove(); resolve(v); }
      async function cancel() { if (!changed || await confirmBox('Discard your changes?', 'The clip goes back to how it was.', 'Discard')) close(null); }
      async function finish() {
        if (buf.length < sr * 0.3) return flash('The clip is too short. Undo, or add some audio.');
        close(buf);
      }
      function key(e) {
        if (el.querySelector('.ce-over2') || /INPUT|TEXTAREA|SELECT/.test((e.target && e.target.tagName) || '')) return;
        const k = e.key.toLowerCase(), mod = e.ctrlKey || e.metaKey;
        const run = n => { e.preventDefault(); e.stopPropagation(); ops[n](); };
        if (k === ' ') return run('play');
        if (k === 'delete' || k === 'backspace') return run('del');
        if (k === 'escape') return run('cancel');
        if (mod && k === 'z') return run(e.shiftKey ? 'redo' : 'undo');
        if (mod && k === 'y') return run('redo');
        if (mod && k === 'x') return run('cut');
        if (mod && k === 'c') return run('copy');
        if (mod && k === 'v') return run('paste');
        if (mod && k === 'a') { e.preventDefault(); sel = { a: 0, b: buf.length }; return draw(); }
      }
      document.addEventListener('keydown', key, true);
      el.addEventListener('click', e => { const b = e.target.closest('[data-ce]'); if (!b || b.disabled) return; const f = ops[b.dataset.ce]; if (f) f(); });
      draw();
    });
  }
  return { open, _fx: { cat, gate, highpass, level, joinAt } };
})();
