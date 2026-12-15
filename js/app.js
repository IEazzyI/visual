/* Visual — видеоредактор в браузере. Ориентирован на iPhone (Safari / PWA).
 * Без сборки и зависимостей: canvas + Web Audio + MediaRecorder + IndexedDB.
 *
 * Важные решения под iOS:
 *  - <video> всегда без звука (muted + playsinline), звук играет через Web Audio
 *    из декодированных буферов — так не нужны «разблокировки» каждого элемента;
 *  - у Safari нет ctx.filter, поэтому фильтры есть и в виде пиксельного фолбэка;
 *  - видеоэлементы создаются только для клипов рядом с указателем (лимит декодеров);
 *  - готовый файл отдаётся через системное меню «Поделиться» (сохранить в Фото). */
(() => {
  'use strict';

  /* ================= helpers ================= */
  const $ = (s, r = document) => r.querySelector(s);
  const uid = () => Math.random().toString(36).slice(2, 9);
  const clamp = (v, a, b) => Math.min(b, Math.max(a, v));
  const sleep = ms => new Promise(r => setTimeout(r, ms));
  const FPS = 30;
  const isMobile = () => window.matchMedia('(max-width: 860px)').matches;
  const LABEL_W = () => (isMobile() ? 64 : 84);

  function h(tag, attrs = {}, ...kids) {
    const e = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs)) {
      if (k === 'value') continue;
      if (k === 'class') e.className = v;
      else if (k === 'style') e.style.cssText = v;
      else if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
      else if (v === true) e.setAttribute(k, '');
      else if (v !== false && v != null) e.setAttribute(k, v);
    }
    for (const kid of kids.flat()) if (kid != null) e.append(kid);
    if ('value' in attrs) e.value = attrs.value;
    return e;
  }

  function fmt(t) {
    t = Math.max(0, t);
    const m = Math.floor(t / 60), s = Math.floor(t % 60), f = Math.floor((t % 1) * 100);
    return `${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')}.${String(f).padStart(2, '0')}`;
  }
  const fmtShort = t => `${Math.floor(t / 60)}:${String(Math.floor(t % 60)).padStart(2, '0')}`;
  function fmtTick(t, step) {
    if (step >= 1) return fmtShort(t);
    return `${Math.floor(t / 60)}:${(t % 60).toFixed(1).padStart(4, '0')}`;
  }

  let toastTimer = 0;
  function toast(msg) {
    const el = $('#toast');
    el.textContent = msg;
    el.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.remove('show'), 3500);
  }

  const once = (el, ev, ms = 8000) => new Promise((res, rej) => {
    const cleanup = () => { clearTimeout(tm); el.removeEventListener(ev, ok); el.removeEventListener('error', bad); };
    const ok = () => { cleanup(); res(); };
    const bad = () => { cleanup(); rej(new Error('media error')); };
    const tm = setTimeout(() => { cleanup(); rej(new Error('timeout')); }, ms);
    el.addEventListener(ev, ok);
    el.addEventListener('error', bad);
  });

  /* ================= модель ================= */
  const state = {
    assets: new Map(),   // id -> { id, name, type, url, blob, duration, thumb, img?, abuf?, peaks?, pps? }
    clips: [],
    selected: null,
    time: 0,
    playing: false,
    zoom: isMobile() ? 60 : 80,   // px / сек
  };

  const FONTS = {
    sans: 'system-ui, -apple-system, "Segoe UI", Roboto, Arial, sans-serif',
    serif: 'Georgia, "Times New Roman", serif',
    mono: 'ui-monospace, Menlo, Consolas, monospace',
  };

  const PRESETS = {
    none:     { label: 'Без фильтра', fx: {} },
    vivid:    { label: 'Яркий',       fx: { brightness: 105, contrast: 115, saturate: 140 } },
    warm:     { label: 'Тёплый',      fx: { brightness: 105, contrast: 105, saturate: 115, sepia: 25, hue: -10 } },
    cool:     { label: 'Холодный',    fx: { contrast: 105, saturate: 110, hue: 15 } },
    bw:       { label: 'Ч/Б',         fx: { gray: 100, contrast: 115 } },
    vintage:  { label: 'Винтаж',      fx: { brightness: 105, contrast: 90, saturate: 85, sepia: 60 } },
    drama:    { label: 'Драма',       fx: { brightness: 90, contrast: 140, saturate: 110 } },
  };

  const DEF_FX = () => ({ brightness: 100, contrast: 100, saturate: 100, sepia: 0, gray: 0, hue: 0, blur: 0 });
  const isVisual = c => c.kind === 'video' || c.kind === 'image';
  const isTimed = c => c.kind === 'video' || c.kind === 'audio';

  function withDefaults(c) {
    const o = { speed: 1, volume: 1, fadeIn: 0, fadeOut: 0, opacity: 100, x: 50, y: 50, scale: 100, rot: 0, in: 0, ...c };
    if (isVisual(o)) o.fx = { ...DEF_FX(), ...(c.fx || {}) };
    if (o.kind === 'text') {
      Object.assign(o, { size: 8, color: '#ffffff', font: 'sans', bold: true, shadow: true, outline: false, box: false, anim: 'none', ...c });
    }
    return o;
  }

  const canvas = $('#canvas');
  const ctx = canvas.getContext('2d');
  const pool = $('#mediaPool');

  const duration = () => state.clips.reduce((m, c) => Math.max(m, c.start + c.dur), 0);
  const curT = () => Math.min(state.time, Math.max(0, duration() - 1e-3));
  const clipById = id => state.clips.find(c => c.id === id) || null;
  const selectedClip = () => clipById(state.selected);
  const trackEnd = track => state.clips.filter(c => c.track === track).reduce((m, c) => Math.max(m, c.start + c.dur), 0);
  const maxDur = c => {
    if (!isTimed(c)) return Infinity;
    const a = state.assets.get(c.assetId);
    return a ? Math.max(0.1, (a.duration - c.in) / c.speed) : Infinity;
  };

  function fadeFactor(c, t) {
    const lt = t - c.start;
    let f = 1;
    if (c.fadeIn > 0) f = Math.min(f, lt / c.fadeIn);
    if (c.fadeOut > 0) f = Math.min(f, (c.dur - lt) / c.fadeOut);
    return clamp(f, 0, 1);
  }

  /* ================= история (отмена / повтор) ================= */
  const hist = { stack: [], idx: -1 };
  const snapshot = () => JSON.stringify({ clips: state.clips, w: canvas.width, h: canvas.height });

  function commit() {
    const s = snapshot();
    if (hist.stack[hist.idx] === s) return;
    hist.stack.length = hist.idx + 1;
    hist.stack.push(s);
    if (hist.stack.length > 100) hist.stack.shift();
    hist.idx = hist.stack.length - 1;
    if (state.playing) scheduleAudio();
    updateHistoryButtons();
  }

  function applySnapshot(s) {
    const d = JSON.parse(s);
    const ids = new Set(d.clips.map(c => c.id));
    for (const id of [...media.keys()]) if (!ids.has(id)) releaseMedia(id);
    state.clips = d.clips;
    if (canvas.width !== d.w || canvas.height !== d.h) {
      canvas.width = d.w;
      canvas.height = d.h;
      $('#resolution').value = `${d.w}x${d.h}`;
    }
    if (!selectedClip()) state.selected = null;
    if (state.playing) scheduleAudio();
    renderAll();
    updateHistoryButtons();
  }

  function undo() { if (hist.idx > 0) { hist.idx--; applySnapshot(hist.stack[hist.idx]); } }
  function redo() { if (hist.idx < hist.stack.length - 1) { hist.idx++; applySnapshot(hist.stack[hist.idx]); } }
  function updateHistoryButtons() {
    $('#btnUndo').disabled = hist.idx <= 0;
    $('#btnRedo').disabled = hist.idx >= hist.stack.length - 1;
  }

  /* ================= хранилище (IndexedDB) ================= */
  const idb = {
    db: null,
    open() {
      return new Promise((res, rej) => {
        const r = indexedDB.open('visual', 1);
        r.onupgradeneeded = () => {
          r.result.createObjectStore('media', { keyPath: 'id' });
          r.result.createObjectStore('meta');
        };
        r.onsuccess = () => res(r.result);
        r.onerror = () => rej(r.error);
      });
    },
    async tx(store, mode, fn) {
      if (!this.db) this.db = await this.open();
      return new Promise((res, rej) => {
        const t = this.db.transaction(store, mode);
        const r = fn(t.objectStore(store));
        t.oncomplete = () => res(r && r.result);
        t.onerror = () => rej(t.error);
        t.onabort = () => rej(t.error);
      });
    },
    put(store, val, key) { return this.tx(store, 'readwrite', s => s.put(val, key)); },
    get(store, key) { return this.tx(store, 'readonly', s => s.get(key)); },
    all(store) { return this.tx(store, 'readonly', s => s.getAll()); },
    del(store, key) { return this.tx(store, 'readwrite', s => s.delete(key)); },
    clear(store) { return this.tx(store, 'readwrite', s => s.clear()); },
  };

  let lastSaved = '';
  async function autosave() {
    if (exporting) return;
    const meta = { clips: state.clips, w: canvas.width, h: canvas.height, assets: [...state.assets.keys()] };
    const s = JSON.stringify(meta);
    if (s === lastSaved) return;
    try { await idb.put('meta', meta, 'project'); lastSaved = s; } catch (_) { /* нет места / приватный режим */ }
  }

  /* ================= звук (Web Audio) ================= */
  const audio = { ctx: null, master: null, rec: null, active: new Map() };

  function ensureAudio() {
    if (!audio.ctx) {
      const AC = window.AudioContext || window.webkitAudioContext;
      audio.ctx = new AC();
      audio.master = audio.ctx.createGain();
      audio.master.connect(audio.ctx.destination);
      audio.rec = audio.ctx.createMediaStreamDestination();
    }
    // iOS: без этого Web Audio молчит при включённом беззвучном режиме
    try { if (navigator.audioSession) navigator.audioSession.type = 'playback'; } catch (_) { /* noop */ }
    if (audio.ctx.state !== 'running') audio.ctx.resume();
  }

  function stopAudio() {
    for (const n of audio.active.values()) {
      try { n.src.stop(); } catch (_) { /* уже остановлен */ }
      n.src.disconnect();
      n.gain.disconnect();
    }
    audio.active.clear();
  }

  /* ставит все звуковые клипы в расписание относительно текущего времени */
  function scheduleAudio() {
    stopAudio();
    if (!audio.ctx || !state.playing) return;
    const t0 = state.time;
    const now = audio.ctx.currentTime + 0.03;
    for (const c of state.clips) {
      if (!isTimed(c)) continue;
      const a = state.assets.get(c.assetId);
      if (!a || !a.abuf) continue;
      if (c.start + c.dur <= t0) continue;
      let when, offset, dur;
      if (c.start >= t0) { when = now + (c.start - t0); offset = c.in; dur = c.dur * c.speed; }
      else { const el = t0 - c.start; when = now; offset = c.in + el * c.speed; dur = (c.dur - el) * c.speed; }
      if (offset >= a.abuf.duration) continue;
      dur = Math.min(dur, a.abuf.duration - offset);
      const src = audio.ctx.createBufferSource();
      src.buffer = a.abuf;
      src.playbackRate.value = c.speed;
      const gain = audio.ctx.createGain();
      gain.gain.value = 0;
      src.connect(gain);
      gain.connect(audio.master);
      gain.connect(audio.rec);
      src.start(when, offset, dur);
      audio.active.set(c.id, { src, gain });
    }
  }

  function updateGains(t) {
    for (const [id, n] of audio.active) {
      const c = clipById(id);
      if (!c) continue;
      const inside = t >= c.start && t < c.start + c.dur;
      n.gain.gain.value = inside ? c.volume * fadeFactor(c, t) : 0;
    }
  }

  async function decodeAudio(blob) {
    if (blob.size > 150e6) return null;   // чтобы не съесть всю память iPhone
    const AC = window.OfflineAudioContext || window.webkitOfflineAudioContext;
    const oc = new AC(1, 1, 44100);
    const buf = await blob.arrayBuffer();
    return new Promise((res, rej) => {
      const p = oc.decodeAudioData(buf, res, rej);
      if (p && p.then) p.then(res, rej);
    });
  }

  function computePeaks(ab) {
    const PPS = 20;
    const n = Math.max(1, Math.ceil(ab.duration * PPS));
    const ch = ab.getChannelData(0);
    const block = Math.max(1, Math.floor(ab.sampleRate / PPS));
    const peaks = new Float32Array(n);
    let max = 0;
    for (let i = 0; i < n; i++) {
      let m = 0;
      const end = Math.min((i + 1) * block, ch.length);
      for (let j = i * block; j < end; j += 8) { const v = Math.abs(ch[j]); if (v > m) m = v; }
      peaks[i] = m;
      if (m > max) max = m;
    }
    if (max > 0) for (let i = 0; i < n; i++) peaks[i] /= max;
    return { peaks, pps: PPS };
  }

  async function attachAudio(a) {
    try {
      const ab = await decodeAudio(a.blob);
      if (!ab) { toast(`Звук «${a.name}» не загружен: файл слишком большой`); return; }
      a.abuf = ab;
      const p = computePeaks(ab);
      a.peaks = p.peaks;
      a.pps = p.pps;
      renderTimeline();
      if (state.playing) scheduleAudio();
    } catch (_) {
      if (a.type === 'audio') toast(`Не удалось прочитать звук: ${a.name}`);
      /* у видео без звуковой дорожки декодирование просто не удаётся — это нормально */
    }
  }

  /* ================= видео-элементы ================= */
  const media = new Map();   // clipId -> HTMLVideoElement (только для клипов рядом с указателем)

  function videoEl(clip) {
    let el = media.get(clip.id);
    if (el) return el;
    const a = state.assets.get(clip.assetId);
    if (!a) return null;
    el = document.createElement('video');
    el.muted = true;
    el.defaultMuted = true;
    el.playsInline = true;
    el.setAttribute('muted', '');
    el.setAttribute('playsinline', '');
    el.setAttribute('webkit-playsinline', '');
    el.preload = 'auto';
    el.src = a.url;
    pool.append(el);
    media.set(clip.id, el);
    return el;
  }

  function releaseMedia(id) {
    const el = media.get(id);
    if (!el) return;
    media.delete(id);
    el.pause();
    el.removeAttribute('src');
    el.load();
    el.remove();
  }

  /* синхронизация видеоэлементов с позицией на таймлайне */
  function syncMedia() {
    const t = curT();
    for (const c of state.clips) {
      if (c.kind !== 'video') continue;
      const active = t >= c.start && t < c.start + c.dur;
      const near = t >= c.start - 1.5 && t < c.start + c.dur + 0.3;
      let el = media.get(c.id);
      if (!near) { if (el) releaseMedia(c.id); continue; }
      if (!el) el = videoEl(c);
      if (!el) continue;
      if (el.playbackRate !== c.speed) el.playbackRate = c.speed;
      const target = active ? c.in + (t - c.start) * c.speed : c.in;
      if (active && state.playing) {
        if (el.paused) {
          if (Math.abs(el.currentTime - target) > 0.05) el.currentTime = target;
          el.play().catch(() => {});
        } else if (Math.abs(el.currentTime - target) > 0.3) {
          el.currentTime = target;
        }
      } else {
        if (!el.paused) el.pause();
        if (Math.abs(el.currentTime - target) > 0.04) el.currentTime = target;
        // iOS не декодирует первый кадр, пока видео хоть раз не запускали
        if (!el._primed && el.readyState < 2) {
          el._primed = true;
          el.play().then(() => el.pause()).catch(() => {});
        }
      }
    }
  }

  /* ================= рендер ================= */
  const hits = [];   // области клипов на превью, для выбора и перетаскивания

  // у Safari нет ctx.filter — проверяем честно, рисуя пиксель
  const FILTER_OK = (() => {
    try {
      const c = document.createElement('canvas');
      c.width = c.height = 1;
      const g = c.getContext('2d');
      g.filter = 'grayscale(1)';
      g.fillStyle = '#f00';
      g.fillRect(0, 0, 1, 1);
      const d = g.getImageData(0, 0, 1, 1).data;
      return d[0] === d[1] && d[1] === d[2];
    } catch (_) { return false; }
  })();

  const fxIsDefault = f => !f || (f.brightness === 100 && f.contrast === 100 && f.saturate === 100 && !f.sepia && !f.gray && !f.hue && !f.blur);

  function fxFilter(f) {
    if (fxIsDefault(f)) return 'none';
    return `brightness(${f.brightness}%) contrast(${f.contrast}%) saturate(${f.saturate}%) sepia(${f.sepia}%) grayscale(${f.gray}%) hue-rotate(${f.hue}deg) blur(${f.blur}px)`;
  }

  /* цветовая матрица для фолбэка (формулы из спецификации CSS filter) */
  const AFF = (m, o = [0, 0, 0]) => ({ m, o });
  function affMul(A, B) {   // сначала B, потом A
    const m = new Array(9), o = [0, 0, 0];
    for (let i = 0; i < 3; i++) {
      for (let j = 0; j < 3; j++) m[i * 3 + j] = A.m[i * 3] * B.m[j] + A.m[i * 3 + 1] * B.m[3 + j] + A.m[i * 3 + 2] * B.m[6 + j];
      o[i] = A.m[i * 3] * B.o[0] + A.m[i * 3 + 1] * B.o[1] + A.m[i * 3 + 2] * B.o[2] + A.o[i];
    }
    return { m, o };
  }
  const matCache = new Map();
  function fxMatrix(f) {
    const key = JSON.stringify(f);
    if (matCache.has(key)) return matCache.get(key);
    const b = f.brightness / 100, c = f.contrast / 100, s = f.saturate / 100;
    const sp = clamp(f.sepia / 100, 0, 1), g = clamp(f.gray / 100, 0, 1);
    const th = f.hue * Math.PI / 180, cs = Math.cos(th), sn = Math.sin(th);
    let M = AFF([b, 0, 0, 0, b, 0, 0, 0, b]);
    M = affMul(AFF([c, 0, 0, 0, c, 0, 0, 0, c], [0.5 * (1 - c), 0.5 * (1 - c), 0.5 * (1 - c)]), M);
    M = affMul(AFF([0.213 + 0.787 * s, 0.715 - 0.715 * s, 0.072 - 0.072 * s,
      0.213 - 0.213 * s, 0.715 + 0.285 * s, 0.072 - 0.072 * s,
      0.213 - 0.213 * s, 0.715 - 0.715 * s, 0.072 + 0.928 * s]), M);
    const k = 1 - sp;
    M = affMul(AFF([0.393 + 0.607 * k, 0.769 - 0.769 * k, 0.189 - 0.189 * k,
      0.349 - 0.349 * k, 0.686 + 0.314 * k, 0.168 - 0.168 * k,
      0.272 - 0.272 * k, 0.534 - 0.534 * k, 0.131 + 0.869 * k]), M);
    const q = 1 - g;
    M = affMul(AFF([0.2126 + 0.7874 * q, 0.7152 - 0.7152 * q, 0.0722 - 0.0722 * q,
      0.2126 - 0.2126 * q, 0.7152 + 0.2848 * q, 0.0722 - 0.0722 * q,
      0.2126 - 0.2126 * q, 0.7152 - 0.7152 * q, 0.0722 + 0.9278 * q]), M);
    M = affMul(AFF([0.213 + cs * 0.787 - sn * 0.213, 0.715 - cs * 0.715 - sn * 0.715, 0.072 - cs * 0.072 + sn * 0.928,
      0.213 - cs * 0.213 + sn * 0.143, 0.715 + cs * 0.285 + sn * 0.140, 0.072 - cs * 0.072 - sn * 0.283,
      0.213 - cs * 0.213 - sn * 0.787, 0.715 - cs * 0.715 + sn * 0.715, 0.072 + cs * 0.928 + sn * 0.072]), M);
    matCache.set(key, M);
    return M;
  }

  let fxCanvas = null, fxCtx = null;
  function drawFiltered(el, w, hh, fx) {
    const k = Math.min(1, 1280 / Math.max(w, hh));
    const cw = Math.max(1, Math.round(w * k)), ch = Math.max(1, Math.round(hh * k));
    if (!fxCanvas) {
      fxCanvas = document.createElement('canvas');
      fxCtx = fxCanvas.getContext('2d', { willReadFrequently: true });
    }
    if (fxCanvas.width !== cw || fxCanvas.height !== ch) { fxCanvas.width = cw; fxCanvas.height = ch; }
    fxCtx.drawImage(el, 0, 0, cw, ch);
    const img = fxCtx.getImageData(0, 0, cw, ch);
    const d = img.data;
    const { m, o } = fxMatrix(fx);
    const o0 = o[0] * 255, o1 = o[1] * 255, o2 = o[2] * 255;
    for (let i = 0; i < d.length; i += 4) {
      const r = d[i], gg = d[i + 1], bb = d[i + 2];
      d[i] = m[0] * r + m[1] * gg + m[2] * bb + o0;
      d[i + 1] = m[3] * r + m[4] * gg + m[5] * bb + o1;
      d[i + 2] = m[6] * r + m[7] * gg + m[8] * bb + o2;
    }
    fxCtx.putImageData(img, 0, 0);
    ctx.drawImage(fxCanvas, -w / 2, -hh / 2, w, hh);
  }

  function dims(el) {
    if (el instanceof HTMLVideoElement) return [el.videoWidth, el.videoHeight];
    if (el instanceof HTMLImageElement) return [el.naturalWidth, el.naturalHeight];
    return [el.width, el.height];
  }

  function drawMedia(c, t) {
    const el = c.kind === 'image' ? (state.assets.get(c.assetId) || {}).img : media.get(c.id);
    if (!el) return;
    if (c.kind === 'video' && el.readyState < 2) return;
    const [sw, sh] = dims(el);
    if (!sw || !sh) return;
    const W = canvas.width, H = canvas.height;
    const fit = Math.min(W / sw, H / sh) * c.scale / 100;
    const w = sw * fit, hh = sh * fit;
    ctx.save();
    ctx.globalAlpha = clamp(c.opacity / 100, 0, 1) * fadeFactor(c, t);
    ctx.translate(c.x / 100 * W, c.y / 100 * H);
    ctx.rotate(c.rot * Math.PI / 180);
    if (fxIsDefault(c.fx)) {
      ctx.drawImage(el, -w / 2, -hh / 2, w, hh);
    } else if (FILTER_OK) {
      ctx.filter = fxFilter(c.fx);
      ctx.drawImage(el, -w / 2, -hh / 2, w, hh);
    } else {
      drawFiltered(el, w, hh, c.fx);
    }
    ctx.restore();
    hits.push({ id: c.id, cx: c.x / 100 * W, cy: c.y / 100 * H, w, h: hh, rot: c.rot });
  }

  const easeOutBack = p => { const c1 = 1.70158, c3 = c1 + 1; return 1 + c3 * Math.pow(p - 1, 3) + c1 * Math.pow(p - 1, 2); };

  function drawTextClip(c, t) {
    const W = canvas.width, H = canvas.height;
    const lt = t - c.start;
    const px = c.size / 100 * H;
    let alpha = clamp(c.opacity / 100, 0, 1) * fadeFactor(c, t);
    let s = c.scale / 100, dy = 0, shown = c.text;
    const p = clamp(lt / 0.5, 0, 1);
    if (c.anim === 'fade') alpha *= p;
    else if (c.anim === 'pop') s *= easeOutBack(p);
    else if (c.anim === 'slide') { alpha *= p; dy = (1 - p) * 0.08 * H; }
    else if (c.anim === 'type') shown = c.text.slice(0, Math.floor(lt * 18));

    ctx.save();
    ctx.font = `${c.bold ? 700 : 500} ${px}px ${FONTS[c.font] || FONTS.sans}`;
    ctx.textBaseline = 'middle';
    ctx.textAlign = 'left';
    const lines = c.text.split('\n');
    const widths = lines.map(l => ctx.measureText(l).width);
    const lh = px * 1.2;
    const boxW = Math.max(...widths, 1) + px * 0.7, boxH = lines.length * lh + px * 0.3;
    const cx = c.x / 100 * W, cy = c.y / 100 * H + dy;

    ctx.globalAlpha = alpha;
    ctx.translate(cx, cy);
    ctx.rotate(c.rot * Math.PI / 180);
    ctx.scale(s, s);
    if (c.box) {
      ctx.fillStyle = 'rgba(0,0,0,.55)';
      ctx.beginPath();
      if (ctx.roundRect) ctx.roundRect(-boxW / 2, -boxH / 2, boxW, boxH, px * 0.25); else ctx.rect(-boxW / 2, -boxH / 2, boxW, boxH);
      ctx.fill();
    }
    if (c.shadow) {
      ctx.shadowColor = 'rgba(0,0,0,.75)';
      ctx.shadowBlur = px * 0.18;
      ctx.shadowOffsetY = px * 0.05;
    }
    const y0 = -(lines.length - 1) * lh / 2;
    const shownLines = shown.split('\n');
    ctx.lineJoin = 'round';
    ctx.lineWidth = px * 0.14;
    ctx.strokeStyle = '#000';
    ctx.fillStyle = c.color;
    shownLines.forEach((l, i) => {
      const x = -(widths[i] || 0) / 2, y = y0 + i * lh;
      if (c.outline) ctx.strokeText(l, x, y);
      ctx.fillText(l, x, y);
    });
    ctx.restore();
    hits.push({ id: c.id, cx: c.x / 100 * W, cy: c.y / 100 * H, w: boxW * s, h: boxH * s, rot: c.rot });
  }

  function drawSelection() {
    const b = hits.find(x => x.id === state.selected);
    if (!b) return;
    const lw = Math.max(2, canvas.width / 450);
    ctx.save();
    ctx.translate(b.cx, b.cy);
    ctx.rotate(b.rot * Math.PI / 180);
    ctx.strokeStyle = '#8b6cff';
    ctx.lineWidth = lw;
    ctx.setLineDash([lw * 4, lw * 3]);
    ctx.strokeRect(-b.w / 2, -b.h / 2, b.w, b.h);
    ctx.setLineDash([]);
    ctx.fillStyle = '#fff';
    const r = lw * 2.5;
    for (const [x, y] of [[-1, -1], [1, -1], [1, 1], [-1, 1]]) ctx.fillRect(x * b.w / 2 - r, y * b.h / 2 - r, r * 2, r * 2);
    ctx.restore();
  }

  function render() {
    hits.length = 0;
    const t = curT();
    ctx.fillStyle = '#000';
    ctx.fillRect(0, 0, canvas.width, canvas.height);
    for (const track of ['video', 'overlay']) {
      for (const c of state.clips) {
        if (c.track === track && t >= c.start && t < c.start + c.dur) drawMedia(c, t);
      }
    }
    for (const c of state.clips) {
      if (c.track === 'text' && t >= c.start && t < c.start + c.dur) drawTextClip(c, t);
    }
    if (!exporting && !state.playing) drawSelection();
  }

  /* ================= импорт ================= */
  function loadImage(url) {
    return new Promise((res, rej) => {
      const img = new Image();
      img.onload = () => res(img);
      img.onerror = () => rej(new Error('image error'));
      img.src = url;
    });
  }

  /* фото с айфона огромные — уменьшаем до 2048 px, чтобы не упереться в память */
  async function loadImageScaled(url, max = 2048) {
    const img = await loadImage(url);
    const s = Math.min(1, max / Math.max(img.naturalWidth, img.naturalHeight));
    const c = document.createElement('canvas');
    c.width = Math.max(1, Math.round(img.naturalWidth * s));
    c.height = Math.max(1, Math.round(img.naturalHeight * s));
    c.getContext('2d').drawImage(img, 0, 0, c.width, c.height);
    return c;
  }

  function makeThumb(src, sw, sh) {
    const c = document.createElement('canvas');
    c.width = 160; c.height = 90;
    const g = c.getContext('2d');
    g.fillStyle = '#000';
    g.fillRect(0, 0, 160, 90);
    const s = Math.min(160 / sw, 90 / sh);
    g.drawImage(src, (160 - sw * s) / 2, (90 - sh * s) / 2, sw * s, sh * s);
    return c.toDataURL('image/jpeg', 0.7);
  }

  async function probeVideo(url) {
    const el = document.createElement('video');
    el.muted = true;
    el.defaultMuted = true;
    el.playsInline = true;
    el.setAttribute('muted', '');
    el.setAttribute('playsinline', '');
    el.preload = 'auto';
    el.src = url;
    pool.append(el);
    try {
      await once(el, 'loadedmetadata', 15000);
      if (el.duration === Infinity) {   // webm из MediaRecorder приходит без длительности
        el.currentTime = 1e101;
        await once(el, 'timeupdate');
        el.currentTime = 0;
      }
      const dur = el.duration;
      let thumb = null;
      try {
        try { await el.play(); el.pause(); } catch (_) { /* iOS иногда не даёт — не страшно */ }
        const target = Math.min(0.1, dur / 2);
        if (Math.abs(el.currentTime - target) > 0.001) { el.currentTime = target; await once(el, 'seeked'); }
        if (el.readyState < 2) await once(el, 'loadeddata', 4000);
        thumb = makeThumb(el, el.videoWidth, el.videoHeight);
      } catch (_) { /* миниатюра необязательна */ }
      return { duration: dur, thumb };
    } finally {
      el.removeAttribute('src');
      el.load();
      el.remove();
    }
  }

  async function buildAsset(rec) {
    const url = URL.createObjectURL(rec.blob);
    const a = { id: rec.id, name: rec.name, type: rec.type, url, blob: rec.blob, duration: rec.duration || 0, thumb: rec.thumb || null };
    if (a.type === 'image') {
      a.img = await loadImageScaled(url);
      a.duration = 5;
      a.thumb = makeThumb(a.img, a.img.width, a.img.height);
    } else if (a.type === 'video' && !a.duration) {
      const info = await probeVideo(url);
      a.duration = info.duration;
      a.thumb = info.thumb;
    }
    return a;
  }

  async function importFiles(files) {
    for (const f of files) {
      const type = f.type.startsWith('video') ? 'video'
        : f.type.startsWith('audio') ? 'audio'
        : f.type.startsWith('image') ? 'image' : null;
      if (!type) { toast(`Формат не поддерживается: ${f.name}`); continue; }
      let a;
      try {
        a = await buildAsset({ id: uid(), name: f.name, type, blob: f });
        if (type === 'audio') {
          await attachAudio(a);
          if (!a.abuf) throw new Error('no audio');
          a.duration = a.abuf.duration;
        }
      } catch (_) {
        toast(`Не удалось открыть файл: ${f.name}`);
        continue;
      }
      state.assets.set(a.id, a);
      renderAssets();
      idb.put('media', { id: a.id, name: a.name, type: a.type, blob: f, duration: a.duration, thumb: a.type === 'image' ? null : a.thumb })
        .catch(() => toast('Не хватило места, чтобы сохранить файл в браузере: после перезагрузки его придётся добавить заново'));
      if (type === 'video') attachAudio(a);
    }
  }

  /* ================= клипы ================= */
  function addClipFromAsset(asset, start = null, trackOverride = null) {
    const track = trackOverride || (asset.type === 'audio' ? 'audio' : 'video');
    if (start == null) start = track === 'video' ? trackEnd('video') : state.time;
    const clip = withDefaults({
      id: uid(), track, kind: asset.type, assetId: asset.id, name: asset.name,
      start, in: 0, dur: asset.duration,
      ...(track === 'overlay' ? { scale: 50, x: 72, y: 28 } : {}),
    });
    state.clips.push(clip);
    commit();
    select(clip.id);
    return clip;
  }

  function addTextClip(opts = {}) {
    const clip = withDefaults({
      id: uid(), track: 'text', kind: 'text', name: 'Текст',
      start: state.time, dur: 3, text: 'Ваш текст', y: isMobile() ? 60 : 85, anim: 'pop', ...opts,
    });
    state.clips.push(clip);
    commit();
    select(clip.id);
    if (isMobile() && !opts.sticker) setTab('props');
  }

  function removeClip(id) {
    releaseMedia(id);
    state.clips = state.clips.filter(c => c.id !== id);
    if (state.selected === id) state.selected = null;
  }

  function deleteSelected() {
    const c = selectedClip();
    if (!c) { toast('Выберите клип на таймлайне'); return; }
    removeClip(c.id);
    commit();
    renderAll();
  }

  function duplicateSelected() {
    const c = selectedClip();
    if (!c) { toast('Выберите клип на таймлайне'); return; }
    const d = { ...c, id: uid(), start: c.start + c.dur };
    if (c.fx) d.fx = { ...c.fx };
    state.clips.push(d);
    commit();
    select(d.id);
  }

  async function removeAsset(a) {
    const used = state.clips.filter(c => c.assetId === a.id);
    if (used.length && !confirm(`Файл используется в клипах на таймлайне (${used.length}). Удалить вместе с ними?`)) return;
    used.forEach(c => removeClip(c.id));
    state.assets.delete(a.id);
    URL.revokeObjectURL(a.url);
    idb.del('media', a.id).catch(() => {});
    commit();
    renderAll();
  }

  function splitAtPlayhead() {
    const t = state.time;
    const inside = k => t > k.start + 0.05 && t < k.start + k.dur - 0.05;
    let c = selectedClip();
    if (!(c && inside(c))) c = state.clips.find(k => k.track === 'video' && inside(k)) || state.clips.find(inside);
    if (!c) { toast('Поставьте указатель внутри клипа'); return; }
    const right = { ...c, id: uid(), start: t, in: c.in + (t - c.start) * c.speed, dur: c.start + c.dur - t, fadeIn: 0 };
    if (c.fx) right.fx = { ...c.fx };
    c.dur = t - c.start;
    c.fadeOut = 0;
    state.clips.push(right);
    commit();
    select(right.id);
  }

  async function newProject() {
    if (!confirm('Начать новый проект? Текущий проект и загруженные файлы будут удалены.')) return;
    pause();
    for (const id of [...media.keys()]) releaseMedia(id);
    for (const a of state.assets.values()) URL.revokeObjectURL(a.url);
    state.assets.clear();
    state.clips = [];
    state.selected = null;
    state.time = 0;
    try { await idb.clear('media'); await idb.clear('meta'); } catch (_) { /* noop */ }
    lastSaved = '';
    hist.stack = [];
    hist.idx = -1;
    commit();
    renderAll();
  }

  /* ================= воспроизведение ================= */
  let lastTs = 0;
  let exporting = null;

  function play() {
    if (!state.clips.length) return;
    ensureAudio();
    if (state.time >= duration() - 0.01) state.time = 0;
    state.playing = true;
    lastTs = performance.now();
    scheduleAudio();
    $('#btnPlay').textContent = '⏸';
  }
  function pause() {
    state.playing = false;
    stopAudio();
    syncMedia();
    $('#btnPlay').textContent = '▶';
  }
  const togglePlay = () => (state.playing ? pause() : play());

  function setTime(t) {
    state.time = clamp(t, 0, Math.max(duration(), 0));
    if (state.playing) scheduleAudio();
    syncMedia();
    render();
    updateTimeUI();
    updatePlayhead();
  }

  function tick(now) {
    if (state.playing) {
      state.time += (now - lastTs) / 1000;
      const end = duration();
      if (state.time >= end) {
        state.time = end;
        if (exporting) finishExport(); else pause();
      }
    }
    lastTs = now;
    if (state.playing) updateGains(curT());
    syncMedia();
    render();
    updateTimeUI();
    updatePlayhead();
    requestAnimationFrame(tick);
  }

  /* ================= UI: библиотека ================= */
  function renderAssets() {
    const box = $('#assetList');
    box.replaceChildren();
    if (!state.assets.size) {
      box.append(h('p', { class: 'hint' }, 'Здесь появятся ваши файлы. Нажмите «+ Импорт» и выберите видео, фото или музыку.'));
      return;
    }
    const labels = { video: 'видео', audio: 'аудио', image: 'картинка' };
    for (const a of state.assets.values()) {
      box.append(h('div', {
        class: 'asset', draggable: true,
        ondragstart: e => { e.dataTransfer.setData('application/x-visual-asset', a.id); e.dataTransfer.effectAllowed = 'copy'; },
        ondblclick: () => addClipFromAsset(a),
      },
      h('div', { class: `thumb ${a.type}`, style: a.thumb ? `background-image:url("${a.thumb}")` : '' },
        a.thumb ? null : h('span', {}, a.type === 'audio' ? '♪' : '▶')),
      h('div', { class: 'meta' },
        h('div', { class: 'name', title: a.name }, a.name),
        h('div', { class: 'sub' }, `${labels[a.type]}${a.type === 'image' ? '' : ' · ' + fmtShort(a.duration)}`)),
      h('button', { class: 'icon', title: 'Добавить на таймлайн', onclick: () => { addClipFromAsset(a); if (isMobile()) setTab('timeline'); } }, '+'),
      h('button', { class: 'icon danger', title: 'Удалить из проекта', onclick: () => removeAsset(a) }, '×')));
    }
  }

  function renderStickers() {
    const box = $('#stickers');
    for (const e of ['😀', '😂', '😍', '🔥', '⭐', '❤️', '👍', '🎉', '💯', '✨']) {
      box.append(h('button', {
        title: 'Добавить стикер',
        onclick: () => { addTextClip({ text: e, size: 18, dur: 2.5, y: 50, shadow: false, sticker: true }); if (isMobile()) setTab('timeline'); },
      }, e));
    }
  }

  /* ================= UI: таймлайн ================= */
  function waveCanvas(c, a, wpx) {
    const wd = clamp(Math.round(wpx), 1, 3000);
    const cv = h('canvas', { class: 'wave' });
    cv.width = wd;
    cv.height = 40;
    const g = cv.getContext('2d');
    g.fillStyle = 'rgba(255,255,255,.6)';
    const i0 = c.in * a.pps, i1 = (c.in + c.dur * c.speed) * a.pps;
    for (let x = 0; x < wd; x++) {
      const v = a.peaks[Math.floor(i0 + (x / wd) * (i1 - i0))] || 0;
      const bh = Math.max(1, v * 38);
      g.fillRect(x, (40 - bh) / 2, 1, bh);
    }
    return cv;
  }

  function renderTimeline() {
    const LW = LABEL_W();
    const end = duration() + 8;
    const scroll = $('#tlScroll');
    const w = Math.max(end * state.zoom, scroll.clientWidth - LW);

    const ruler = $('#ruler');
    ruler.style.width = w + 'px';
    ruler.replaceChildren();
    const step = [0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300].find(s => s * state.zoom >= 70) || 600;
    for (let t = 0; t * state.zoom <= w; t += step) {
      ruler.append(h('div', { class: 'tick', style: `left:${t * state.zoom}px` }, fmtTick(t, step)));
    }

    for (const lane of document.querySelectorAll('.tl-lane[data-track]')) {
      lane.style.width = w + 'px';
      lane.replaceChildren();
      for (const c of state.clips.filter(k => k.track === lane.dataset.track)) {
        const a = state.assets.get(c.assetId);
        const label = c.kind === 'text' ? `“${c.text.split('\n')[0]}”` : `${c.name}${c.speed !== 1 ? ` · ${c.speed}×` : ''}`;
        const div = h('div', {
          class: `clip ${c.kind}${c.id === state.selected ? ' sel' : ''}`,
          style: `left:${c.start * state.zoom}px;width:${Math.max(c.dur * state.zoom, 4)}px`,
        },
        h('div', { class: 'handle l', onpointerdown: e => startDrag(e, c, 'trimL') }),
        h('div', { class: 'clip-label' }, label),
        h('div', { class: 'handle r', onpointerdown: e => startDrag(e, c, 'trimR') }));
        if (isVisual(c) && a && a.thumb) div.style.backgroundImage = `url("${a.thumb}")`;
        if (c.kind === 'audio' && a && a.peaks) div.append(waveCanvas(c, a, c.dur * state.zoom));
        div.addEventListener('pointerdown', e => startDrag(e, c, 'move'));
        lane.append(div);
      }
    }
    updatePlayhead();
  }

  function updatePlayhead() {
    const x = LABEL_W() + state.time * state.zoom;
    $('#playhead').style.left = x + 'px';
    if (state.playing) {
      const sc = $('#tlScroll');
      if (x > sc.scrollLeft + sc.clientWidth - 40) sc.scrollLeft = x - 120;
    }
  }

  function updateTimeUI() {
    $('#timeLabel').textContent = `${fmt(state.time)} / ${fmt(duration())}`;
    $('#emptyHint').hidden = state.clips.length > 0;
  }

  function startDrag(e, clip, mode) {
    if (e.button !== 0) return;
    e.preventDefault();
    e.stopPropagation();
    if (state.selected !== clip.id) select(clip.id);
    const x0 = e.clientX;
    const o = { start: clip.start, in: clip.in, dur: clip.dur };
    const timed = isTimed(clip);
    const sp = clip.speed || 1;
    const pts = [state.time];
    for (const c of state.clips) if (c !== clip) pts.push(c.start, c.start + c.dur);
    const th = 8 / state.zoom;
    const snap = v => { for (const p of pts) if (Math.abs(p - v) < th) return p; return v; };
    let moved = false;

    const onMove = ev => {
      if (Math.abs(ev.clientX - x0) > 4) moved = true;
      if (!moved) return;
      const dx = (ev.clientX - x0) / state.zoom;
      if (mode === 'move') {
        let s = o.start + dx;
        const sa = snap(s), sb = snap(s + o.dur) - o.dur;
        s = sa !== s ? sa : sb;
        clip.start = Math.max(0, s);
      } else if (mode === 'trimL') {
        const minD = -(timed ? Math.min(o.in / sp, o.start) : o.start);
        let d = clamp(dx, minD, o.dur - 0.1);
        d = clamp(snap(o.start + d) - o.start, minD, o.dur - 0.1);
        clip.start = o.start + d;
        if (timed) clip.in = o.in + d * sp;
        clip.dur = o.dur - d;
      } else {
        const maxD = timed ? (state.assets.get(clip.assetId).duration - o.in) / sp : Infinity;
        let nd = clamp(o.dur + dx, 0.1, maxD);
        nd = clamp(snap(o.start + nd) - o.start, 0.1, maxD);
        clip.dur = nd;
      }
      renderTimeline();
      syncMedia();
      render();
      updateTimeUI();
    };
    const onUp = () => {
      window.removeEventListener('pointermove', onMove);
      window.removeEventListener('pointerup', onUp);
      window.removeEventListener('pointercancel', onUp);
      if (moved) commit();
      renderInspector();
      // на телефоне простой тап по клипу открывает его свойства
      if (!moved && mode === 'move' && isMobile()) setTab('props');
    };
    window.addEventListener('pointermove', onMove);
    window.addEventListener('pointerup', onUp);
    window.addEventListener('pointercancel', onUp);
  }

  function bindScrub(target, onlyOnSelf) {
    target.addEventListener('pointerdown', e => {
      if (e.button !== 0 || (onlyOnSelf && e.target !== target)) return;
      if (state.playing) pause();
      const scrub = ev => setTime((ev.clientX - $('#ruler').getBoundingClientRect().left) / state.zoom);
      if (onlyOnSelf && state.selected) select(null);
      scrub(e);
      const up = () => {
        window.removeEventListener('pointermove', scrub);
        window.removeEventListener('pointerup', up);
        window.removeEventListener('pointercancel', up);
      };
      window.addEventListener('pointermove', scrub);
      window.addEventListener('pointerup', up);
      window.addEventListener('pointercancel', up);
    });
  }

  /* ================= превью: выбор, перенос, щипок ================= */
  function canvasPoint(e) {
    const r = canvas.getBoundingClientRect();
    const s = Math.min(r.width / canvas.width, r.height / canvas.height);
    const ox = (r.width - canvas.width * s) / 2, oy = (r.height - canvas.height * s) / 2;
    return { x: (e.clientX - r.left - ox) / s, y: (e.clientY - r.top - oy) / s };
  }

  function hitTest(px, py) {
    for (let i = hits.length - 1; i >= 0; i--) {
      const b = hits[i];
      const th = b.rot * Math.PI / 180, cs = Math.cos(th), sn = Math.sin(th);
      const dx = px - b.cx, dy = py - b.cy;
      const lx = dx * cs + dy * sn, ly = -dx * sn + dy * cs;
      if (Math.abs(lx) <= b.w / 2 && Math.abs(ly) <= b.h / 2) return b;
    }
    return null;
  }

  const ptrs = new Map();
  let gesture = null;
  const dist = (a, b) => Math.hypot(a.x - b.x, a.y - b.y);
  const ang = (a, b) => Math.atan2(b.y - a.y, b.x - a.x);

  canvas.addEventListener('pointerdown', e => {
    if (exporting) return;
    canvas.setPointerCapture(e.pointerId);
    ptrs.set(e.pointerId, { x: e.clientX, y: e.clientY });
    if (ptrs.size === 1) {
      const p = canvasPoint(e);
      const hit = hitTest(p.x, p.y);
      if (!hit) { if (state.selected) select(null); gesture = null; return; }
      const c = clipById(hit.id);
      if (state.selected !== c.id) select(c.id);
      gesture = { mode: 'drag', clip: c, x0: p.x, y0: p.y, ox: c.x, oy: c.y, moved: false };
    } else if (ptrs.size === 2) {
      const c = selectedClip();
      if (c && c.kind !== 'audio' && hits.some(b => b.id === c.id)) {
        const [a, b] = [...ptrs.values()];
        gesture = { mode: 'pinch', clip: c, d0: dist(a, b), a0: ang(a, b), s0: c.scale, r0: c.rot, moved: true };
      }
    }
  });

  canvas.addEventListener('pointermove', e => {
    if (!ptrs.has(e.pointerId)) return;
    ptrs.set(e.pointerId, { x: e.clientX, y: e.clientY });
    if (!gesture) return;
    if (gesture.mode === 'drag' && ptrs.size === 1) {
      const q = canvasPoint(e);
      const g = gesture;
      if (!g.moved && Math.hypot(q.x - g.x0, q.y - g.y0) < canvas.width / 200) return;
      g.moved = true;
      g.clip.x = g.ox + (q.x - g.x0) / canvas.width * 100;
      g.clip.y = g.oy + (q.y - g.y0) / canvas.height * 100;
    } else if (gesture.mode === 'pinch' && ptrs.size === 2) {
      const [a, b] = [...ptrs.values()];
      const g = gesture;
      g.clip.scale = clamp(g.s0 * dist(a, b) / Math.max(1, g.d0), 5, 400);
      let r = g.r0 + (ang(a, b) - g.a0) * 180 / Math.PI;
      r = ((r + 540) % 360) - 180;
      g.clip.rot = r;
    }
  });

  function endPointer(e) {
    ptrs.delete(e.pointerId);
    if (ptrs.size === 0) {
      if (gesture && gesture.moved) { commit(); renderInspector(); }
      gesture = null;
    } else if (gesture && gesture.mode === 'pinch') {
      if (gesture.moved) commit();
      gesture = null;
    }
  }
  canvas.addEventListener('pointerup', endPointer);
  canvas.addEventListener('pointercancel', endPointer);

  let wheelTimer = 0;
  canvas.addEventListener('wheel', e => {
    const c = selectedClip();
    if (!c || c.kind === 'audio') return;
    e.preventDefault();
    c.scale = clamp(c.scale * (e.deltaY < 0 ? 1.05 : 0.95), 5, 400);
    clearTimeout(wheelTimer);
    wheelTimer = setTimeout(() => { commit(); renderInspector(); }, 400);
  }, { passive: false });

  /* ================= UI: свойства ================= */
  function slider(label, min, max, step, value, onInput, suffix = '', rebuild = false) {
    const out = h('span', { class: 'val' }, `${value}${suffix}`);
    const inp = h('input', {
      type: 'range', min, max, step, value,
      oninput: e => { const v = +e.target.value; onInput(v); out.textContent = `${v}${suffix}`; },
      onchange: () => { commit(); if (rebuild) renderInspector(); },
    });
    return h('label', { class: 'field' }, h('span', { class: 'lbl' }, label), inp, out);
  }

  function numField(label, value, onChange) {
    return h('label', { class: 'field two' },
      h('span', { class: 'lbl' }, label),
      h('input', {
        type: 'number', step: 0.1, value: value.toFixed(2),
        onchange: e => {
          const v = parseFloat(e.target.value);
          if (!Number.isFinite(v)) { e.target.value = value.toFixed(2); return; }
          e.target.value = onChange(v).toFixed(2);
          commit();
        },
      }));
  }

  const section = (title, open, ...kids) => h('details', { class: 'sect', open }, h('summary', {}, title), ...kids);

  function refresh() {
    renderTimeline();
    syncMedia();
    render();
    updateTimeUI();
  }

  function renderInspector() {
    const box = $('#inspector');
    box.replaceChildren();
    const c = selectedClip();

    if (!c) {
      box.append(
        h('div', { class: 'insp-title' }, 'Проект «Visual»'),
        h('p', { class: 'hint' }, `Клипов: ${state.clips.length} · Длительность: ${fmt(duration())}`),
        h('p', { class: 'hint' }, 'Коснитесь клипа на таймлайне или на превью, чтобы изменить его. Двумя пальцами на превью можно менять размер и поворот.'),
        h('div', { class: 'sect' }),
        h('ul', { class: 'keys' },
          h('li', {}, h('kbd', {}, 'Пробел'), ' — пуск / пауза'),
          h('li', {}, h('kbd', {}, 'S'), ' — разрезать клип'),
          h('li', {}, h('kbd', {}, 'Delete'), ' — удалить клип'),
          h('li', {}, h('kbd', {}, 'Ctrl+Z'), ' / ', h('kbd', {}, 'Ctrl+Shift+Z'), ' — отмена / повтор'),
          h('li', {}, h('kbd', {}, '←'), ' ', h('kbd', {}, '→'), ' — кадр назад / вперёд')));
      return;
    }

    const a = state.assets.get(c.assetId);
    box.append(
      h('div', { class: 'insp-title' }, c.kind === 'text' ? 'Текст / стикер' : c.name),
      numField('Начало, с', c.start, v => { c.start = Math.max(0, v); refresh(); return c.start; }),
      numField('Длина, с', c.dur, v => { c.dur = clamp(v, 0.1, maxDur(c)); refresh(); return c.dur; }));

    if (c.kind === 'video' || c.kind === 'image') {
      box.append(h('label', { class: 'field two' }, h('span', { class: 'lbl' }, 'Дорожка'),
        h('select', {
          onchange: e => {
            c.track = e.target.value;
            if (c.track === 'overlay') Object.assign(c, { scale: 50, x: 72, y: 28 });
            else Object.assign(c, { scale: 100, x: 50, y: 50 });
            commit();
            renderAll();
          },
        },
        h('option', { value: 'video', selected: c.track === 'video' }, 'Основная'),
        h('option', { value: 'overlay', selected: c.track === 'overlay' }, 'Накладка (картинка в картинке)'))));
    }

    if (c.kind !== 'audio') {
      box.append(section('Положение', true,
        slider('Размер', 5, 400, 1, Math.round(c.scale), v => { c.scale = v; }, '%'),
        slider('Поворот', -180, 180, 1, Math.round(c.rot), v => { c.rot = v; }, '°'),
        slider('Прозрачн.', 0, 100, 1, Math.round(c.opacity), v => { c.opacity = v; }, '%'),
        slider('Позиция X', -20, 120, 1, Math.round(c.x), v => { c.x = v; }, '%'),
        slider('Позиция Y', -20, 120, 1, Math.round(c.y), v => { c.y = v; }, '%')));
    }

    if (c.kind === 'text') {
      box.append(section('Текст', true,
        h('label', { class: 'field col' },
          h('textarea', { rows: 3, value: c.text, oninput: e => { c.text = e.target.value; renderTimeline(); }, onchange: () => commit() })),
        slider('Размер', 2, 40, 0.5, c.size, v => { c.size = v; }, '%'),
        h('label', { class: 'field two' }, h('span', { class: 'lbl' }, 'Цвет'),
          h('input', { type: 'color', value: c.color, oninput: e => { c.color = e.target.value; }, onchange: () => commit() })),
        h('label', { class: 'field two' }, h('span', { class: 'lbl' }, 'Шрифт'),
          h('select', { onchange: e => { c.font = e.target.value; commit(); } },
            h('option', { value: 'sans', selected: c.font === 'sans' }, 'Без засечек'),
            h('option', { value: 'serif', selected: c.font === 'serif' }, 'С засечками'),
            h('option', { value: 'mono', selected: c.font === 'mono' }, 'Моноширинный'))),
        h('label', { class: 'field two' }, h('span', { class: 'lbl' }, 'Анимация'),
          h('select', { onchange: e => { c.anim = e.target.value; commit(); } },
            h('option', { value: 'none', selected: c.anim === 'none' }, 'Нет'),
            h('option', { value: 'fade', selected: c.anim === 'fade' }, 'Появление'),
            h('option', { value: 'pop', selected: c.anim === 'pop' }, 'Всплытие'),
            h('option', { value: 'slide', selected: c.anim === 'slide' }, 'Снизу вверх'),
            h('option', { value: 'type', selected: c.anim === 'type' }, 'Печатная машинка'))),
        ...[['bold', 'Жирный'], ['shadow', 'Тень'], ['outline', 'Контур'], ['box', 'Плашка']].map(([k, l]) =>
          h('label', { class: 'field two' }, h('span', { class: 'lbl' }, l),
            h('input', { type: 'checkbox', checked: c[k], onchange: e => { c[k] = e.target.checked; commit(); } })))));
    }

    if (c.fx) {
      box.append(section('Фильтры', c.kind !== 'text',
        h('div', { class: 'chips' }, Object.entries(PRESETS).map(([k, p]) =>
          h('button', {
            class: `chip${(c.preset || 'none') === k ? ' on' : ''}`,
            onclick: () => { c.fx = { ...DEF_FX(), ...p.fx }; c.preset = k; commit(); renderInspector(); },
          }, p.label))),
        slider('Яркость', 0, 200, 1, c.fx.brightness, v => { c.fx.brightness = v; c.preset = null; }, '%'),
        slider('Контраст', 0, 200, 1, c.fx.contrast, v => { c.fx.contrast = v; c.preset = null; }, '%'),
        slider('Насыщ.', 0, 200, 1, c.fx.saturate, v => { c.fx.saturate = v; c.preset = null; }, '%'),
        slider('Оттенок', -180, 180, 1, c.fx.hue, v => { c.fx.hue = v; c.preset = null; }, '°'),
        ...(FILTER_OK ? [slider('Размытие', 0, 20, 0.5, c.fx.blur, v => { c.fx.blur = v; c.preset = null; }, 'px')] : [])));
    }

    if (isTimed(c)) {
      const hasAudio = a && a.abuf;
      box.append(section('Звук и скорость', true,
        ...(hasAudio ? [slider('Громкость', 0, 200, 1, Math.round(c.volume * 100), v => { c.volume = v / 100; }, '%')]
          : [h('p', { class: 'hint' }, 'В этом файле нет звука.')]),
        slider('Скорость', 0.25, 4, 0.05, c.speed, v => {
          const span = c.dur * c.speed;
          c.speed = v;
          c.dur = Math.min(span / v, maxDur(c));
          renderTimeline();
        }, '×', true)));
    }

    const maxFade = Math.max(0.1, Math.min(3, c.dur / 2));
    box.append(section('Плавность', false,
      slider('Появление', 0, +maxFade.toFixed(1), 0.1, Math.min(c.fadeIn, maxFade), v => { c.fadeIn = v; }, ' с'),
      slider('Затухание', 0, +maxFade.toFixed(1), 0.1, Math.min(c.fadeOut, maxFade), v => { c.fadeOut = v; }, ' с')));

    box.append(h('div', { class: 'actions-row' },
      h('button', { onclick: splitAtPlayhead }, '✂ Разрезать'),
      h('button', { onclick: duplicateSelected }, '⧉ Дублировать'),
      h('button', { onclick: deleteSelected }, '🗑 Удалить')));
  }

  function select(id) {
    state.selected = id;
    renderTimeline();
    renderInspector();
    render();
  }

  function renderAll() {
    renderAssets();
    renderTimeline();
    renderInspector();
    syncMedia();
    render();
    updateTimeUI();
  }

  function setTab(t) {
    document.body.dataset.tab = t;
    document.querySelectorAll('.tabbar button').forEach(b => b.classList.toggle('on', b.dataset.tab === t));
  }

  /* ================= экспорт ================= */
  function finishExport() {
    if (exporting && exporting.finish) {
      const f = exporting.finish;
      exporting.finish = null;
      f();
    }
  }

  function showOverlay(...nodes) {
    const card = $('#overlay .card');
    card.replaceChildren(...nodes);
    $('#overlay').hidden = false;
  }
  const hideOverlay = () => { $('#overlay').hidden = true; };

  function showExportDone(file) {
    const url = URL.createObjectURL(file);
    const canShare = !!(navigator.canShare && navigator.canShare({ files: [file] }));
    showOverlay(
      h('h3', {}, 'Видео готово'),
      h('p', {}, canShare
        ? 'Нажмите «Сохранить», затем «Сохранить видео» — оно попадёт в Фото.'
        : 'Файл готов — скачайте его.'),
      h('div', { class: 'ov-actions' },
        canShare ? h('button', {
          class: 'primary',
          onclick: async () => { try { await navigator.share({ files: [file], title: 'Visual' }); } catch (_) { /* отменено */ } },
        }, 'Сохранить / Поделиться') : null,
        ' ',
        h('a', { class: 'btn', href: url, download: file.name }, 'Скачать'),
        ' ',
        h('button', { onclick: () => { hideOverlay(); URL.revokeObjectURL(url); } }, 'Закрыть')));
  }

  async function doExport() {
    if (!duration()) { toast('Сначала добавьте клипы на таймлайн'); return; }
    if (!window.MediaRecorder || !canvas.captureStream) { toast('Этот браузер не умеет записывать видео. На iPhone нужна iOS 14.3 или новее.'); return; }
    if (exporting) return;
    pause();
    ensureAudio();

    const mimes = ['video/mp4;codecs=avc1,mp4a.40.2', 'video/mp4', 'video/webm;codecs=vp9,opus', 'video/webm;codecs=vp8,opus', 'video/webm'];
    const mime = mimes.find(m => MediaRecorder.isTypeSupported(m)) || '';

    exporting = { cancelled: false, finish: null };
    showOverlay(
      h('h3', {}, 'Экспорт видео'),
      h('p', {}, 'Идёт запись в реальном времени. Не блокируйте экран и не переключайтесь на другие приложения, пока она не закончится.'),
      h('progress', { id: 'ovBar', max: 1, value: 0 }),
      h('div', { class: 'ov-actions' }, h('button', { onclick: () => { if (exporting) { exporting.cancelled = true; finishExport(); } } }, 'Отмена')));

    let wake = null;
    const chunks = [];
    let rec = null, stream = null;
    try {
      try { if (navigator.wakeLock) wake = await navigator.wakeLock.request('screen'); } catch (_) { /* не критично */ }
      audio.master.gain.value = 0;   // во время записи динамик молчит, звук идёт только в файл
      stream = canvas.captureStream(FPS);
      audio.rec.stream.getAudioTracks().forEach(t => stream.addTrack(t));
      const bps = Math.round(canvas.width * canvas.height * FPS * 0.15);
      rec = new MediaRecorder(stream, mime ? { mimeType: mime, videoBitsPerSecond: bps } : {});
      rec.ondataavailable = e => { if (e.data && e.data.size) chunks.push(e.data); };
      const stopped = new Promise(r => { rec.onstop = r; });

      state.time = 0;
      syncMedia();
      render();
      await sleep(700);

      const done = new Promise(r => { exporting.finish = r; });
      rec.start(250);
      play();
      const bar = setInterval(() => { const b = $('#ovBar'); if (b) b.value = duration() ? state.time / duration() : 0; }, 200);
      await done;
      clearInterval(bar);
      pause();
      await sleep(200);
      rec.stop();
      await stopped;
    } catch (err) {
      exporting.cancelled = true;
      toast('Не удалось записать видео в этом браузере');
    } finally {
      if (stream) stream.getVideoTracks().forEach(t => t.stop());
      if (wake) wake.release().catch(() => {});
      if (audio.master) audio.master.gain.value = 1;
    }

    const cancelled = exporting.cancelled;
    exporting = null;
    pause();
    setTime(0);
    if (cancelled || !chunks.length) { hideOverlay(); if (cancelled) toast('Экспорт отменён'); return; }

    const type = (rec && rec.mimeType) || mime || 'video/webm';
    const ext = type.includes('mp4') ? 'mp4' : 'webm';
    showExportDone(new File([new Blob(chunks, { type })], `visual-${Date.now()}.${ext}`, { type }));
  }

  /* ================= подключение событий ================= */
  $('#fileInput').addEventListener('change', e => { importFiles([...e.target.files]); e.target.value = ''; });
  $('#btnAddText').addEventListener('click', () => addTextClip());
  $('#btnPlay').addEventListener('click', togglePlay);
  $('#btnStart').addEventListener('click', () => setTime(0));
  $('#btnSplit').addEventListener('click', splitAtPlayhead);
  $('#btnDup').addEventListener('click', duplicateSelected);
  $('#btnDelete').addEventListener('click', deleteSelected);
  $('#btnExport').addEventListener('click', doExport);
  $('#btnUndo').addEventListener('click', undo);
  $('#btnRedo').addEventListener('click', redo);
  $('#btnNew').addEventListener('click', newProject);
  document.querySelectorAll('.tabbar button').forEach(b => b.addEventListener('click', () => setTab(b.dataset.tab)));

  $('#zoom').addEventListener('input', e => { state.zoom = +e.target.value; renderTimeline(); });
  $('#resolution').addEventListener('change', e => {
    const [w, hh] = e.target.value.split('x').map(Number);
    canvas.width = w;
    canvas.height = hh;
    commit();
    render();
  });

  bindScrub($('#ruler'), false);
  for (const lane of document.querySelectorAll('.tl-lane[data-track]')) {
    bindScrub(lane, true);
    lane.addEventListener('dragover', e => {
      if (e.dataTransfer.types.includes('application/x-visual-asset')) e.preventDefault();
    });
    lane.addEventListener('drop', e => {
      const a = state.assets.get(e.dataTransfer.getData('application/x-visual-asset'));
      if (!a) return;
      e.preventDefault();
      e.stopPropagation();
      const track = a.type !== 'audio' && (lane.dataset.track === 'video' || lane.dataset.track === 'overlay') ? lane.dataset.track : null;
      addClipFromAsset(a, Math.max(0, (e.clientX - lane.getBoundingClientRect().left) / state.zoom), track);
    });
  }

  window.addEventListener('dragover', e => {
    if (e.dataTransfer && [...e.dataTransfer.types].includes('Files')) e.preventDefault();
  });
  window.addEventListener('drop', e => {
    if (e.dataTransfer && e.dataTransfer.files.length) {
      e.preventDefault();
      importFiles([...e.dataTransfer.files]);
    }
  });

  window.addEventListener('keydown', e => {
    const tag = e.target.tagName, type = e.target.type;
    if (exporting || tag === 'TEXTAREA' || tag === 'SELECT' || (tag === 'INPUT' && (type === 'text' || type === 'number'))) return;
    const mod = e.ctrlKey || e.metaKey;
    if (mod && e.code === 'KeyZ') { e.preventDefault(); if (e.shiftKey) redo(); else undo(); return; }
    if (mod && e.code === 'KeyY') { e.preventDefault(); redo(); return; }
    if (mod && e.code === 'KeyD') { e.preventDefault(); duplicateSelected(); return; }
    const step = e.shiftKey ? 1 : 1 / FPS;
    switch (e.code) {
      case 'Space': e.preventDefault(); togglePlay(); break;
      case 'KeyS': if (!mod) splitAtPlayhead(); break;
      case 'Delete': case 'Backspace': e.preventDefault(); deleteSelected(); break;
      case 'ArrowLeft': e.preventDefault(); setTime(state.time - step); break;
      case 'ArrowRight': e.preventDefault(); setTime(state.time + step); break;
      case 'Home': setTime(0); break;
      default: break;
    }
  });

  window.addEventListener('resize', renderTimeline);
  document.addEventListener('visibilitychange', () => { if (document.hidden && state.playing && !exporting) pause(); });

  // отладочный доступ из консоли и тестов
  window.visual = { state, hist, addTextClip, addClipFromAsset, importFiles, splitAtPlayhead, setTime, play, pause, undo, redo, commit, hits, FILTER_OK, select };

  /* ================= запуск ================= */
  async function restore() {
    try {
      const meta = await idb.get('meta', 'project');
      if (!meta) return;
      const items = await idb.all('media');
      const byId = new Map(items.map(i => [i.id, i]));
      for (const id of meta.assets || []) {
        const rec = byId.get(id);
        if (!rec) continue;
        try {
          const a = await buildAsset(rec);
          state.assets.set(id, a);
          if (a.type !== 'image') attachAudio(a);
        } catch (_) { /* файл не открылся — пропускаем */ }
      }
      state.clips = (meta.clips || [])
        .filter(c => c.kind === 'text' || state.assets.has(c.assetId))
        .map(withDefaults);
      if (meta.w && meta.h) {
        canvas.width = meta.w;
        canvas.height = meta.h;
        $('#resolution').value = `${meta.w}x${meta.h}`;
      }
      if (state.clips.length) toast('Проект восстановлен');
    } catch (_) { /* IndexedDB недоступна — работаем без автосохранения */ }
  }

  (async function boot() {
    if (isMobile()) {   // на телефоне по умолчанию вертикальное видео
      canvas.width = 720;
      canvas.height = 1280;
      $('#resolution').value = '720x1280';
    }
    renderStickers();
    renderAll();
    requestAnimationFrame(tick);
    await restore();
    commit();
    renderAll();
    setInterval(autosave, 2000);
    if ('serviceWorker' in navigator && /^https?:$/.test(location.protocol)) navigator.serviceWorker.register('sw.js').catch(() => {});
    if (navigator.storage && navigator.storage.persist) navigator.storage.persist().catch(() => {});
  })();
})();
