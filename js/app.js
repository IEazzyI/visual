/* Visual — видеоредактор в браузере.
 * Без сборки и зависимостей: HTML5 canvas + Web Audio + MediaRecorder. */
(() => {
  'use strict';

  /* ================= helpers ================= */
  const $ = (s, r = document) => r.querySelector(s);
  const uid = () => Math.random().toString(36).slice(2, 9);
  const clamp = (v, a, b) => Math.min(b, Math.max(a, v));
  const sleep = ms => new Promise(r => setTimeout(r, ms));
  const FPS = 30;
  const LABEL_W = 84;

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
  function fmtShort(t) {
    const m = Math.floor(t / 60), s = Math.floor(t % 60);
    return `${m}:${String(s).padStart(2, '0')}`;
  }
  function fmtTick(t, step) {
    if (step >= 1) return fmtShort(t);
    const m = Math.floor(t / 60), s = t % 60;
    return `${m}:${s.toFixed(1).padStart(4, '0')}`;
  }

  let toastTimer = 0;
  function toast(msg) {
    const el = $('#toast');
    el.textContent = msg;
    el.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.remove('show'), 3200);
  }

  const once = (el, ev, ms = 8000) => new Promise((res, rej) => {
    const cleanup = () => { clearTimeout(tm); el.removeEventListener(ev, ok); el.removeEventListener('error', bad); };
    const ok = () => { cleanup(); res(); };
    const bad = () => { cleanup(); rej(new Error('media error')); };
    const tm = setTimeout(() => { cleanup(); rej(new Error('timeout')); }, ms);
    el.addEventListener(ev, ok);
    el.addEventListener('error', bad);
  });

  /* ================= state ================= */
  const state = {
    assets: new Map(),   // id -> { id, name, type, url, duration, thumb, img? }
    clips: [],           // { id, track, kind, assetId, name, start, in, dur, ... }
    selected: null,
    time: 0,
    playing: false,
    zoom: 80,            // px / сек
  };

  const FONTS = {
    sans: 'system-ui, "Segoe UI", Roboto, Arial, sans-serif',
    serif: 'Georgia, "Times New Roman", serif',
    mono: 'ui-monospace, Menlo, Consolas, monospace',
  };

  const canvas = $('#canvas');
  const ctx = canvas.getContext('2d');

  const duration = () => state.clips.reduce((m, c) => Math.max(m, c.start + c.dur), 0);
  const curT = () => Math.min(state.time, Math.max(0, duration() - 1e-3));
  const selectedClip = () => state.clips.find(c => c.id === state.selected) || null;
  const trackEnd = track => state.clips.filter(c => c.track === track).reduce((m, c) => Math.max(m, c.start + c.dur), 0);

  /* ================= media pool & audio graph ================= */
  const media = new Map();   // clipId -> HTMLMediaElement | HTMLImageElement
  const audio = { ctx: null, master: null, rec: null, routes: new Map() };

  function mediaFor(clip) {
    if (!['video', 'audio', 'image'].includes(clip.kind)) return null;
    let el = media.get(clip.id);
    if (el) return el;
    const a = state.assets.get(clip.assetId);
    if (!a) return null;
    if (clip.kind === 'image') {
      el = a.img;
    } else {
      el = document.createElement(clip.kind === 'video' ? 'video' : 'audio');
      el.preload = 'auto';
      el.playsInline = true;
      el.src = a.url;
      el.addEventListener('loadedmetadata', () => { try { el.currentTime = clip.in; } catch (_) { /* noop */ } }, { once: true });
    }
    media.set(clip.id, el);
    return el;
  }

  function ensureAudio() {
    if (!audio.ctx) {
      const AC = window.AudioContext || window.webkitAudioContext;
      audio.ctx = new AC();
      audio.master = audio.ctx.createGain();
      audio.master.connect(audio.ctx.destination);
      audio.rec = audio.ctx.createMediaStreamDestination();
    }
    if (audio.ctx.state === 'suspended') audio.ctx.resume();
  }

  function route(el, vol) {
    if (!audio.ctx) return;
    let r = audio.routes.get(el);
    if (!r) {
      const src = audio.ctx.createMediaElementSource(el);
      const gain = audio.ctx.createGain();
      src.connect(gain);
      gain.connect(audio.master);
      gain.connect(audio.rec);
      r = { src, gain };
      audio.routes.set(el, r);
    }
    r.gain.gain.value = vol;
  }

  function releaseMedia(clipId) {
    const el = media.get(clipId);
    media.delete(clipId);
    if (el instanceof HTMLMediaElement) {
      el.pause();
      const r = audio.routes.get(el);
      if (r) { r.gain.disconnect(); r.src.disconnect(); audio.routes.delete(el); }
      el.removeAttribute('src');
      el.load();
    }
  }

  /* синхронизация <video>/<audio> с позицией на таймлайне */
  function syncMedia() {
    const t = curT();
    for (const c of state.clips) {
      if (c.kind !== 'video' && c.kind !== 'audio') continue;
      const active = t >= c.start && t < c.start + c.dur;
      const el = media.get(c.id) || (active ? mediaFor(c) : null);
      if (!el) continue;
      if (active) {
        const target = c.in + (t - c.start);
        if (state.playing) {
          route(el, c.volume);
          if (el.paused) {
            if (Math.abs(el.currentTime - target) > 0.05) el.currentTime = target;
            el.play().catch(() => {});
          } else if (Math.abs(el.currentTime - target) > 0.3) {
            el.currentTime = target;
          }
        } else {
          if (!el.paused) el.pause();
          if (Math.abs(el.currentTime - target) > 0.04) el.currentTime = target;
        }
      } else if (!el.paused) {
        el.pause();
      }
    }
  }

  /* ================= rendering (canvas) ================= */
  function fxFilter(c) {
    const f = c.fx;
    if (!f || (f.brightness === 100 && f.contrast === 100 && f.saturate === 100)) return 'none';
    return `brightness(${f.brightness}%) contrast(${f.contrast}%) saturate(${f.saturate}%)`;
  }

  function drawFit(src, sw, sh) {
    const W = canvas.width, H = canvas.height;
    const s = Math.min(W / sw, H / sh);
    const w = sw * s, hh = sh * s;
    ctx.drawImage(src, (W - w) / 2, (H - hh) / 2, w, hh);
  }

  function drawText(c) {
    const W = canvas.width, H = canvas.height;
    const px = c.size / 100 * H;
    ctx.save();
    ctx.font = `${c.bold ? 700 : 500} ${px}px ${FONTS[c.font] || FONTS.sans}`;
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    ctx.fillStyle = c.color;
    if (c.shadow) {
      ctx.shadowColor = 'rgba(0,0,0,.75)';
      ctx.shadowBlur = px * 0.18;
      ctx.shadowOffsetY = px * 0.05;
    }
    const lines = c.text.split('\n');
    const lh = px * 1.2;
    const cx = c.x / 100 * W;
    const y0 = c.y / 100 * H - (lines.length - 1) * lh / 2;
    lines.forEach((l, i) => ctx.fillText(l, cx, y0 + i * lh));
    ctx.restore();
  }

  function render() {
    const t = curT();
    ctx.fillStyle = '#000';
    ctx.fillRect(0, 0, canvas.width, canvas.height);
    for (const c of state.clips) {
      if (c.track !== 'video' || !(t >= c.start && t < c.start + c.dur)) continue;
      const el = mediaFor(c);
      if (!el) continue;
      ctx.save();
      ctx.filter = fxFilter(c);
      if (c.kind === 'image') {
        if (el.naturalWidth) drawFit(el, el.naturalWidth, el.naturalHeight);
      } else if (el.readyState >= 2 && el.videoWidth) {
        drawFit(el, el.videoWidth, el.videoHeight);
      }
      ctx.restore();
    }
    for (const c of state.clips) {
      if (c.track === 'text' && t >= c.start && t < c.start + c.dur) drawText(c);
    }
  }

  /* ================= import ================= */
  function loadImage(url) {
    return new Promise((res, rej) => {
      const img = new Image();
      img.onload = () => res(img);
      img.onerror = () => rej(new Error('image error'));
      img.src = url;
    });
  }

  async function probe(url, type) {
    const el = document.createElement(type);
    el.preload = 'auto';
    el.muted = true;
    el.src = url;
    await once(el, 'loadedmetadata');
    // webm из MediaRecorder приходит с duration = Infinity
    if (el.duration === Infinity) {
      el.currentTime = 1e101;
      await once(el, 'timeupdate');
    }
    const dur = el.duration;
    let thumb = null;
    if (type === 'video') {
      try {
        const target = Math.min(0.1, dur / 2);
        if (Math.abs(el.currentTime - target) > 0.001) {
          el.currentTime = target;
          await once(el, 'seeked');
        }
        const c = document.createElement('canvas');
        c.width = 160; c.height = 90;
        const g = c.getContext('2d');
        g.fillStyle = '#000'; g.fillRect(0, 0, 160, 90);
        const s = Math.min(160 / el.videoWidth, 90 / el.videoHeight);
        g.drawImage(el, (160 - el.videoWidth * s) / 2, (90 - el.videoHeight * s) / 2, el.videoWidth * s, el.videoHeight * s);
        thumb = c.toDataURL('image/jpeg', 0.7);
      } catch (_) { /* миниатюра необязательна */ }
    }
    el.removeAttribute('src');
    el.load();
    return { duration: dur, thumb };
  }

  async function importFiles(files) {
    for (const f of files) {
      const type = f.type.startsWith('video') ? 'video'
        : f.type.startsWith('audio') ? 'audio'
        : f.type.startsWith('image') ? 'image' : null;
      if (!type) { toast(`Формат не поддерживается: ${f.name}`); continue; }
      const url = URL.createObjectURL(f);
      const a = { id: uid(), name: f.name, type, url, duration: 0, thumb: null };
      try {
        if (type === 'image') {
          a.img = await loadImage(url);
          a.duration = 5;
          a.thumb = url;
        } else {
          const info = await probe(url, type);
          a.duration = info.duration;
          a.thumb = info.thumb;
        }
      } catch (_) {
        URL.revokeObjectURL(url);
        toast(`Не удалось открыть файл: ${f.name}`);
        continue;
      }
      state.assets.set(a.id, a);
      renderAssets();
    }
  }

  /* ================= clips ================= */
  function addClipFromAsset(asset, start = null) {
    const track = asset.type === 'audio' ? 'audio' : 'video';
    if (start == null) start = track === 'video' ? trackEnd('video') : state.time;
    const clip = {
      id: uid(), track, kind: asset.type, assetId: asset.id, name: asset.name,
      start, in: 0, dur: asset.duration, volume: 1,
    };
    if (asset.type !== 'audio') clip.fx = { brightness: 100, contrast: 100, saturate: 100 };
    state.clips.push(clip);
    mediaFor(clip);
    select(clip.id);
    return clip;
  }

  function addTextClip() {
    const clip = {
      id: uid(), track: 'text', kind: 'text', name: 'Текст',
      start: state.time, in: 0, dur: 3,
      text: 'Ваш текст', size: 8, color: '#ffffff', x: 50, y: 85,
      font: 'sans', bold: true, shadow: true,
    };
    state.clips.push(clip);
    select(clip.id);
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
    renderAll();
  }

  function removeAsset(a) {
    const used = state.clips.filter(c => c.assetId === a.id);
    if (used.length && !confirm(`Файл используется в ${used.length} клип(ах) на таймлайне. Удалить вместе с ними?`)) return;
    used.forEach(c => removeClip(c.id));
    state.assets.delete(a.id);
    if (a.type !== 'image') URL.revokeObjectURL(a.url);
    renderAll();
  }

  function splitAtPlayhead() {
    const t = state.time;
    const inside = k => t > k.start + 0.05 && t < k.start + k.dur - 0.05;
    let c = selectedClip();
    if (!(c && inside(c))) c = state.clips.find(k => k.track === 'video' && inside(k)) || state.clips.find(inside);
    if (!c) { toast('Поставьте указатель внутри клипа'); return; }
    const right = { ...c, id: uid(), start: t, in: c.in + (t - c.start), dur: c.start + c.dur - t };
    if (c.fx) right.fx = { ...c.fx };
    c.dur = t - c.start;
    state.clips.push(right);
    mediaFor(right);
    select(right.id);
  }

  /* ================= playback ================= */
  let lastTs = 0;
  let exporting = null;

  function play() {
    if (!state.clips.length) return;
    ensureAudio();
    if (state.time >= duration() - 0.01) state.time = 0;
    state.playing = true;
    lastTs = performance.now();
    $('#btnPlay').textContent = '⏸';
  }
  function pause() {
    state.playing = false;
    syncMedia();
    $('#btnPlay').textContent = '▶';
  }
  const togglePlay = () => (state.playing ? pause() : play());
  function setTime(t) {
    state.time = clamp(t, 0, Math.max(duration(), 0));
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
    syncMedia();
    render();
    updateTimeUI();
    updatePlayhead();
    requestAnimationFrame(tick);
  }

  /* ================= UI: library ================= */
  function renderAssets() {
    const box = $('#assetList');
    box.replaceChildren();
    if (!state.assets.size) {
      box.append(h('p', { class: 'hint' }, 'Здесь появятся ваши файлы. Перетащите их в окно или нажмите «+ Импорт».'));
      return;
    }
    const labels = { video: 'видео', audio: 'аудио', image: 'картинка' };
    for (const a of state.assets.values()) {
      box.append(h('div', {
        class: 'asset', draggable: true, title: 'Двойной клик — добавить на таймлайн',
        ondragstart: e => { e.dataTransfer.setData('application/x-visual-asset', a.id); e.dataTransfer.effectAllowed = 'copy'; },
        ondblclick: () => addClipFromAsset(a),
      },
      h('div', { class: `thumb ${a.type}`, style: a.thumb ? `background-image:url("${a.thumb}")` : '' },
        a.thumb ? null : h('span', {}, a.type === 'audio' ? '♪' : '▶')),
      h('div', { class: 'meta' },
        h('div', { class: 'name', title: a.name }, a.name),
        h('div', { class: 'sub' }, `${labels[a.type]}${a.type === 'image' ? '' : ' · ' + fmtShort(a.duration)}`)),
      h('button', { class: 'icon', title: 'Добавить на таймлайн', onclick: () => addClipFromAsset(a) }, '+'),
      h('button', { class: 'icon danger', title: 'Удалить из проекта', onclick: () => removeAsset(a) }, '×')));
    }
  }

  /* ================= UI: timeline ================= */
  function renderTimeline() {
    const end = duration() + 8;
    const scroll = $('#tlScroll');
    const w = Math.max(end * state.zoom, scroll.clientWidth - LABEL_W);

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
        const div = h('div', {
          class: `clip ${c.kind}${c.id === state.selected ? ' sel' : ''}`,
          style: `left:${c.start * state.zoom}px;width:${Math.max(c.dur * state.zoom, 4)}px`,
          title: c.name,
        },
        h('div', { class: 'handle l', onpointerdown: e => startDrag(e, c, 'trimL') }),
        h('div', { class: 'clip-label' }, c.kind === 'text' ? `“${c.text.split('\n')[0]}”` : c.name),
        h('div', { class: 'handle r', onpointerdown: e => startDrag(e, c, 'trimR') }));
        if ((c.kind === 'video' || c.kind === 'image') && a && a.thumb) {
          div.style.backgroundImage = `url("${a.thumb}")`;
        }
        div.addEventListener('pointerdown', e => startDrag(e, c, 'move'));
        lane.append(div);
      }
    }
    updatePlayhead();
  }

  function updatePlayhead() {
    const ph = $('#playhead');
    const x = LABEL_W + state.time * state.zoom;
    ph.style.left = x + 'px';
    if (state.playing) {
      const sc = $('#tlScroll');
      if (x > sc.scrollLeft + sc.clientWidth - 40) sc.scrollLeft = x - 120;
    }
  }

  function updateTimeUI() {
    $('#timeLabel').textContent = `${fmt(state.time)} / ${fmt(duration())}`;
    $('#emptyHint').hidden = state.clips.length > 0;
  }

  function snapPoints(except) {
    const pts = [state.time];
    for (const c of state.clips) if (c !== except) pts.push(c.start, c.start + c.dur);
    return pts;
  }

  function startDrag(e, clip, mode) {
    if (e.button !== 0) return;
    e.preventDefault();
    e.stopPropagation();
    if (state.selected !== clip.id) select(clip.id);
    const x0 = e.clientX;
    const o = { start: clip.start, in: clip.in, dur: clip.dur };
    const a = state.assets.get(clip.assetId);
    const timed = clip.kind === 'video' || clip.kind === 'audio';
    const maxSrc = timed && a ? a.duration : Infinity;
    const pts = snapPoints(clip);
    const th = 8 / state.zoom;
    const snap = v => { for (const p of pts) if (Math.abs(p - v) < th) return p; return v; };

    const onMove = ev => {
      const dx = (ev.clientX - x0) / state.zoom;
      if (mode === 'move') {
        let s = o.start + dx;
        const sa = snap(s), sb = snap(s + o.dur) - o.dur;
        s = sa !== s ? sa : sb;
        clip.start = Math.max(0, s);
      } else if (mode === 'trimL') {
        const minD = -(timed ? Math.min(o.in, o.start) : o.start);
        let d = clamp(dx, minD, o.dur - 0.1);
        d = clamp(snap(o.start + d) - o.start, minD, o.dur - 0.1);
        clip.start = o.start + d;
        if (timed) clip.in = o.in + d;
        clip.dur = o.dur - d;
      } else {
        const maxD = maxSrc - o.in;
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
      renderInspector();
    };
    window.addEventListener('pointermove', onMove);
    window.addEventListener('pointerup', onUp);
  }

  function bindScrub(target, onlyOnSelf) {
    target.addEventListener('pointerdown', e => {
      if (e.button !== 0 || (onlyOnSelf && e.target !== target)) return;
      const rect = () => $('#ruler').getBoundingClientRect();
      const scrub = ev => setTime((ev.clientX - rect().left) / state.zoom);
      if (onlyOnSelf && state.selected) select(null);
      scrub(e);
      const up = () => { window.removeEventListener('pointermove', scrub); window.removeEventListener('pointerup', up); };
      window.addEventListener('pointermove', scrub);
      window.addEventListener('pointerup', up);
    });
  }

  /* ================= UI: inspector ================= */
  function slider(label, min, max, step, value, onInput, suffix = '') {
    const out = h('span', { class: 'val' }, `${value}${suffix}`);
    const inp = h('input', {
      type: 'range', min, max, step, value,
      oninput: e => { const v = +e.target.value; onInput(v); out.textContent = `${v}${suffix}`; },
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
        },
      }));
  }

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
        h('div', { class: 'section' }, 'Горячие клавиши'),
        h('ul', { class: 'keys' },
          h('li', {}, h('kbd', {}, 'Пробел'), ' — пуск / пауза'),
          h('li', {}, h('kbd', {}, 'S'), ' — разрезать клип'),
          h('li', {}, h('kbd', {}, 'Delete'), ' — удалить клип'),
          h('li', {}, h('kbd', {}, '←'), ' ', h('kbd', {}, '→'), ' — кадр назад / вперёд'),
          h('li', {}, h('kbd', {}, 'Shift'), '+', h('kbd', {}, '←'), ' ', h('kbd', {}, '→'), ' — секунда'),
          h('li', {}, h('kbd', {}, 'Home'), ' — в начало')));
      return;
    }

    const timed = c.kind === 'video' || c.kind === 'audio';
    const a = state.assets.get(c.assetId);
    box.append(
      h('div', { class: 'insp-title' }, c.kind === 'text' ? 'Текстовый клип' : c.name),
      numField('Начало, с', c.start, v => { c.start = Math.max(0, v); refresh(); return c.start; }),
      numField('Длина, с', c.dur, v => {
        const max = timed && a ? a.duration - c.in : Infinity;
        c.dur = clamp(v, 0.1, max);
        refresh();
        return c.dur;
      }));

    if (timed) {
      box.append(slider('Громкость', 0, 200, 1, Math.round(c.volume * 100), v => { c.volume = v / 100; }, '%'));
    }
    if (c.fx) {
      box.append(
        h('div', { class: 'section' }, 'Цветокоррекция'),
        slider('Яркость', 0, 200, 1, c.fx.brightness, v => { c.fx.brightness = v; }, '%'),
        slider('Контраст', 0, 200, 1, c.fx.contrast, v => { c.fx.contrast = v; }, '%'),
        slider('Насыщ.', 0, 200, 1, c.fx.saturate, v => { c.fx.saturate = v; }, '%'),
        h('button', { onclick: () => { c.fx = { brightness: 100, contrast: 100, saturate: 100 }; renderInspector(); } }, 'Сбросить'));
    }
    if (c.kind === 'text') {
      box.append(
        h('div', { class: 'section' }, 'Текст'),
        h('label', { class: 'field col' },
          h('textarea', { rows: 3, value: c.text, oninput: e => { c.text = e.target.value; renderTimeline(); } })),
        slider('Размер', 2, 30, 0.5, c.size, v => { c.size = v; }, '%'),
        slider('Позиция X', 0, 100, 1, c.x, v => { c.x = v; }, '%'),
        slider('Позиция Y', 0, 100, 1, c.y, v => { c.y = v; }, '%'),
        h('label', { class: 'field two' }, h('span', { class: 'lbl' }, 'Цвет'),
          h('input', { type: 'color', value: c.color, oninput: e => { c.color = e.target.value; } })),
        h('label', { class: 'field two' }, h('span', { class: 'lbl' }, 'Шрифт'),
          h('select', { onchange: e => { c.font = e.target.value; } },
            h('option', { value: 'sans', selected: c.font === 'sans' }, 'Без засечек'),
            h('option', { value: 'serif', selected: c.font === 'serif' }, 'С засечками'),
            h('option', { value: 'mono', selected: c.font === 'mono' }, 'Моноширинный'))),
        h('label', { class: 'field two' }, h('span', { class: 'lbl' }, 'Жирный'),
          h('input', { type: 'checkbox', checked: c.bold, onchange: e => { c.bold = e.target.checked; } })),
        h('label', { class: 'field two' }, h('span', { class: 'lbl' }, 'Тень'),
          h('input', { type: 'checkbox', checked: c.shadow, onchange: e => { c.shadow = e.target.checked; } })));
    }
    box.append(
      h('div', { class: 'section' }, ' '),
      h('button', { onclick: splitAtPlayhead }, '✂ Разрезать на указателе'),
      ' ',
      h('button', { onclick: deleteSelected }, '🗑 Удалить'));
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

  /* ================= export ================= */
  function finishExport() {
    if (exporting && exporting.finish) {
      const f = exporting.finish;
      exporting.finish = null;
      f();
    }
  }

  async function doExport() {
    if (!duration()) { toast('Сначала добавьте клипы на таймлайн'); return; }
    if (!window.MediaRecorder || !canvas.captureStream) { toast('Этот браузер не поддерживает экспорт (нужен MediaRecorder)'); return; }
    if (exporting) return;
    pause();
    ensureAudio();

    const mimes = ['video/webm;codecs=vp9,opus', 'video/webm;codecs=vp8,opus', 'video/webm', 'video/mp4;codecs=avc1,mp4a.40.2', 'video/mp4'];
    const mime = mimes.find(m => MediaRecorder.isTypeSupported(m)) || '';
    const stream = canvas.captureStream(FPS);
    audio.rec.stream.getAudioTracks().forEach(t => stream.addTrack(t));
    const rec = new MediaRecorder(stream, mime ? { mimeType: mime, videoBitsPerSecond: 8e6 } : {});
    const chunks = [];
    rec.ondataavailable = e => { if (e.data && e.data.size) chunks.push(e.data); };
    const stopped = new Promise(r => { rec.onstop = r; });

    exporting = { cancelled: false, finish: null };
    $('#overlay').hidden = false;
    $('#ovBar').value = 0;

    state.time = 0;
    syncMedia();
    render();
    await sleep(600);

    const done = new Promise(r => { exporting.finish = r; });
    rec.start(250);
    play();
    const bar = setInterval(() => { $('#ovBar').value = duration() ? state.time / duration() : 0; }, 200);
    await done;
    clearInterval(bar);
    pause();
    await sleep(150);
    rec.stop();
    await stopped;
    stream.getVideoTracks().forEach(t => t.stop());

    const cancelled = exporting.cancelled;
    exporting = null;
    $('#overlay').hidden = true;
    setTime(0);
    if (cancelled) { toast('Экспорт отменён'); return; }

    const type = rec.mimeType || mime || 'video/webm';
    const ext = type.includes('mp4') ? 'mp4' : 'webm';
    const blob = new Blob(chunks, { type });
    const link = h('a', { href: URL.createObjectURL(blob), download: `visual-${Date.now()}.${ext}` });
    document.body.append(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(link.href), 60000);
    toast(`Готово: файл .${ext} сохранён`);
  }

  /* ================= wiring ================= */
  $('#fileInput').addEventListener('change', e => { importFiles([...e.target.files]); e.target.value = ''; });
  $('#btnAddText').addEventListener('click', addTextClip);
  $('#btnPlay').addEventListener('click', togglePlay);
  $('#btnStart').addEventListener('click', () => setTime(0));
  $('#btnSplit').addEventListener('click', splitAtPlayhead);
  $('#btnDelete').addEventListener('click', deleteSelected);
  $('#btnExport').addEventListener('click', doExport);
  $('#ovCancel').addEventListener('click', () => { if (exporting) { exporting.cancelled = true; finishExport(); } });

  $('#zoom').addEventListener('input', e => { state.zoom = +e.target.value; renderTimeline(); });
  $('#resolution').addEventListener('change', e => {
    const [w, hh] = e.target.value.split('x').map(Number);
    canvas.width = w;
    canvas.height = hh;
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
      const r = lane.getBoundingClientRect();
      addClipFromAsset(a, Math.max(0, (e.clientX - r.left) / state.zoom));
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
    if (exporting || /^(INPUT|TEXTAREA|SELECT)$/.test(e.target.tagName)) return;
    const step = e.shiftKey ? 1 : 1 / FPS;
    switch (e.code) {
      case 'Space': e.preventDefault(); togglePlay(); break;
      case 'KeyS': splitAtPlayhead(); break;
      case 'Delete': case 'Backspace': e.preventDefault(); deleteSelected(); break;
      case 'ArrowLeft': e.preventDefault(); setTime(state.time - step); break;
      case 'ArrowRight': e.preventDefault(); setTime(state.time + step); break;
      case 'Home': setTime(0); break;
      default: break;
    }
  });

  window.addEventListener('resize', renderTimeline);

  // отладочный доступ из консоли / тестов
  window.visual = { state, addTextClip, addClipFromAsset, importFiles, splitAtPlayhead, setTime, play, pause };

  renderAll();
  requestAnimationFrame(tick);
})();
