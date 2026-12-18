/* SoundOne 听一 · 官网交互（无依赖，静音） */
(() => {
  "use strict";

  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));
  const clamp = (v, a = 0, b = 1) => Math.min(b, Math.max(a, v));
  const smooth = (a, b, v) => { const t = clamp((v - a) / (b - a)); return t * t * (3 - 2 * t); };
  const mqReduce = window.matchMedia("(prefers-reduced-motion: reduce)");
  let reduce = mqReduce.matches;
  mqReduce.addEventListener?.("change", (e) => { reduce = e.matches; });

  /* ---------- 颜色工具 ---------- */
  const hex = (h) => [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16));
  const mix = (a, b, t) => a.map((v, i) => Math.round(v + (b[i] - v) * t));
  const css = (c) => `rgb(${c[0]} ${c[1]} ${c[2]})`;

  /* 每段的环境光：取自封面暮光、漫游封面海色、存储圆环与图标渐变 */
  const PALETTES = {
    dusk:  { bg: hex("#1c1419"), sun: hex("#ff8a5b"), sea: hex("#7a3f58") },
    ember: { bg: hex("#1d1215"), sun: hex("#ff5a6e"), sea: hex("#6e3a2a") },
    tide:  { bg: hex("#16151f"), sun: hex("#f2a08f"), sea: hex("#3e4c78") },
    night: { bg: hex("#121019"), sun: hex("#7b62ff"), sea: hex("#a8304f") },
    dawn:  { bg: hex("#1b1418"), sun: hex("#ffb27a"), sea: hex("#9a4a73") },
  };
  const DUSK_LATE = hex("#d0507e"); // 演示播放到后段，日落转玫紫

  const root = document.documentElement;
  const ambient = { scroll: PALETTES.dusk, demo: 0, last: "" };

  function paintAmbient() {
    const p = ambient.scroll;
    // 首屏时，歌词演示进度让"太阳"下沉并转色，呼应封面
    const heroWeight = clamp(1 - window.scrollY / (window.innerHeight * 0.9));
    const d = ambient.demo * heroWeight;
    const sun = mix(p.sun, DUSK_LATE, d * 0.55);
    const key = sun.join() + p.bg.join() + p.sea.join() + Math.round(d * 100);
    if (key === ambient.last) return;
    ambient.last = key;
    root.style.setProperty("--bg", css(p.bg));
    root.style.setProperty("--sun", css(sun));
    root.style.setProperty("--sea", css(p.sea));
    root.style.setProperty("--sun-y", `${16 + d * 18}%`);
  }

  /* ---------- 滚动：环境光、导航 ---------- */
  const glowSections = $$("[data-glow]");
  const nav = $("[data-nav]");
  const navLinks = $$(".nav__links a");

  const menu = $(".menu");
  function closeMenu() { menu.setAttribute("aria-expanded", "false"); }
  menu.addEventListener("click", () => {
    menu.setAttribute("aria-expanded", String(menu.getAttribute("aria-expanded") !== "true"));
  });
  document.addEventListener("click", event => {
    if (!menu.contains(event.target)) closeMenu();
  });
  document.addEventListener("keydown", event => {
    if (event.key === "Escape" && menu.getAttribute("aria-expanded") === "true") {
      closeMenu();
      menu.focus();
    }
  });
  nav.addEventListener("focusout", e => { if (!nav.contains(e.relatedTarget)) closeMenu(); });

  function onScroll() {
    const mid = window.innerHeight * 0.5;
    let cur = 0;
    glowSections.forEach((s, i) => { if (s.getBoundingClientRect().top <= mid) cur = i; });
    const sec = glowSections[cur];
    const next = glowSections[cur + 1];
    const r = sec.getBoundingClientRect();
    const f = clamp((mid - r.top) / Math.max(1, r.height));
    const a = PALETTES[sec.dataset.glow];
    const b = next ? PALETTES[next.dataset.glow] : a;
    const t = smooth(0.6, 1, f);
    ambient.scroll = { bg: mix(a.bg, b.bg, t), sun: mix(a.sun, b.sun, t), sea: mix(a.sea, b.sea, t) };
    paintAmbient();

    nav.classList.toggle("is-scrolled", window.scrollY > 8);
    const id = sec.id === "top" ? "" : sec.id;
    navLinks.forEach((l) => l.setAttribute("aria-current", String(l.hash === "#" + id)));

    mixUpdate();
    roamUpdate();
  }
  let scrollQueued = false;
  const queueScroll = () => {
    if (scrollQueued) return;
    scrollQueued = true;
    requestAnimationFrame(() => { scrollQueued = false; onScroll(); });
  };

  /* ---------- 首屏标题：逐字点亮 ---------- */
  const title = $("[data-sweep]");
  if (title) {
    let i = 0;
    const frag = document.createDocumentFragment();
    title.childNodes.forEach((n) => {
      if (n.nodeType === 3) {
        for (const ch of n.textContent.trim()) {
          const s = document.createElement("span");
          s.className = "ch"; s.textContent = ch; s.setAttribute("aria-hidden", "true");
          s.style.setProperty("--i", i++);
          frag.appendChild(s);
        }
      } else frag.appendChild(n.cloneNode(true));
    });
    title.replaceChildren(frag);
    title.addEventListener("click", () => {
      if (reduce) return;
      title.classList.add("is-replay");
      void title.offsetWidth;
      title.classList.remove("is-replay");
    });
  }

  /* =========================================================
     单机歌词演示：静音、可拖动、点行跳转
     ========================================================= */
  const DURATION = 30000;
  const LINE_START = 600;
  const LINE_STEP = 3500;
  const LINE_SING = 3000;
  // 原创演示歌词
  const LYRICS = [
    "把耳机里的城市调暗一点",
    "晚风刚好经过第七个路口",
    "你说这一句先别急着唱完",
    "让每个字都落在拍子上",
    "天边的橙慢慢褪成了紫",
    "歌还在走，我们也在走",
    "下一首会接得刚刚好",
    "听一首，就听进去",
  ];

  const player = $("[data-player]");
  if (player) {
    const track = $("[data-track]", player);
    const viewport = $("[data-lyrics]", player);
    const scrub = $(".scrub", player);
    const input = $("[data-scrub]", player);
    const elapsedEl = $("[data-elapsed]", player);
    const remainEl = $("[data-remain]", player);
    const playBtn = $("[data-play]", player);

    // 构建时间轴：每个字有自己的起止；句末字略拖长，更像唱
    const lines = LYRICS.map((text, li) => {
      const start = LINE_START + li * LINE_STEP;
      const end = start + LINE_SING;
      const chars = Array.from(text);
      const weights = chars.map((c, i) => (/[，。、,.\s]/.test(c) ? 0.25 : i === chars.length - 1 ? 1.9 : 1 + ((i * 7) % 3) * 0.18));
      const total = weights.reduce((a, b) => a + b, 0);
      let acc = start;
      const timed = chars.map((c, i) => {
        const d = (weights[i] / total) * (end - start);
        const t = { c, s: acc, e: acc + d };
        acc += d;
        return t;
      });
      return { start, end, chars: timed };
    });

    // DOM
    lines.forEach((l, li) => {
      const item = document.createElement("li");
      item.className = "lyrics__line";
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "lyrics__btn";
      btn.setAttribute("aria-label", `跳到第 ${li + 1} 句：${LYRICS[li]}`);
      l.els = l.chars.map((ch) => {
        const s = document.createElement("span");
        s.className = "ch"; s.textContent = ch.c;
        btn.appendChild(s);
        return s;
      });
      btn.addEventListener("click", () => seek(l.start, true));
      item.appendChild(btn);
      track.appendChild(item);
      l.li = item;
    });

    let t = 0;
    let playing = false;
    let userPaused = false;
    let inView = false;
    let activeIdx = -2;
    let raf = 0;
    let last = 0;

    const fmt = (ms) => { const s = Math.max(0, Math.floor(ms / 1000)); return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`; };

    function placeTrack() {
      const idx = Math.max(0, activeIdx);
      const li = lines[idx].li;
      const y = viewport.clientHeight * 0.28 - li.offsetTop - li.offsetHeight / 2;
      track.style.transform = `translate3d(0, ${Math.round(y)}px, 0)`;
    }

    function render() {
      let idx = -1;
      for (let i = 0; i < lines.length; i++) if (t >= lines[i].start) idx = i;

      if (idx !== activeIdx) {
        lines.forEach((l, i) => {
          l.li.classList.toggle("is-active", i === idx);
          l.li.classList.toggle("is-past", i < idx);
          l.li.classList.toggle("is-far", Math.abs(i - Math.max(idx, 0)) >= 3);
          if (i !== idx) l.els.forEach((e) => e.style.removeProperty("--f"));
        });
        activeIdx = idx;
        placeTrack();
      }
      if (idx >= 0) {
        const l = lines[idx];
        l.chars.forEach((ch, i) => {
          const f = clamp((t - ch.s) / (ch.e - ch.s));
          l.els[i].style.setProperty("--f", f.toFixed(3));
        });
      }

      const p = t / DURATION;
      scrub.style.setProperty("--p", p.toFixed(4));
      input.value = Math.round(t);
      input.setAttribute("aria-valuetext", `${Math.round(t / 1000)} 秒`);
      elapsedEl.textContent = fmt(t);
      remainEl.textContent = "−" + fmt(Math.ceil((DURATION - t) / 1000) * 1000);
      player.style.setProperty("--dim", p.toFixed(3));
      ambient.demo = p;
      paintAmbient();
    }

    function seek(ms, fromUser) {
      t = clamp(ms, 0, DURATION - 1);
      if (fromUser && !playing && !userPaused && inView && !reduce) start();
      render();
    }

    function frame(now) {
      const dt = Math.min(64, now - last);
      last = now;
      t += dt;
      if (t >= DURATION) t = 0;
      render();
      raf = requestAnimationFrame(frame);
    }
    function start() {
      if (playing) return;
      playing = true;
      last = performance.now();
      raf = requestAnimationFrame(frame);
      syncBtn();
    }
    function stop() {
      playing = false;
      cancelAnimationFrame(raf);
      syncBtn();
    }
    function syncBtn() {
      playBtn.setAttribute("aria-pressed", String(playing));
      playBtn.setAttribute("aria-label", playing ? "暂停演示" : "播放演示（静音）");
    }

    playBtn.addEventListener("click", () => {
      if (playing) { userPaused = true; stop(); }
      else { userPaused = false; start(); }
    });
    const stepLine = (dir) => {
      const cur = Math.max(0, activeIdx);
      const target = dir < 0 && activeIdx >= 0 && t - lines[cur].start > 1200 ? cur : cur + dir;
      seek(lines[(target + lines.length) % lines.length].start, true);
    };
    $("[data-prev]", player).addEventListener("click", () => stepLine(-1));
    $("[data-next]", player).addEventListener("click", () => stepLine(1));

    // 键盘：原生 range 负责
    input.addEventListener("input", () => seek(Number(input.value), false));

    // 指针：横向拖动才接管，纵向手势留给页面滚动
    let drag = null;
    const valueAt = (x) => { const r = scrub.getBoundingClientRect(); return clamp((x - r.left) / r.width) * DURATION; };
    scrub.addEventListener("pointerdown", (e) => {
      drag = { id: e.pointerId, x: e.clientX, y: e.clientY, active: e.pointerType === "mouse", wasPlaying: playing };
      if (drag.active) begin(e);
    });
    function begin(e) {
      drag.active = true;
      scrub.setPointerCapture?.(drag.id);
      scrub.classList.add("is-dragging");
      if (playing) stop();
      seek(valueAt(e.clientX), false);
    }
    scrub.addEventListener("pointermove", (e) => {
      if (!drag || e.pointerId !== drag.id) return;
      if (!drag.active) {
        const dx = Math.abs(e.clientX - drag.x), dy = Math.abs(e.clientY - drag.y);
        if (dx > 6 && dx > dy) begin(e);
        return;
      }
      seek(valueAt(e.clientX), false);
    });
    const end = (e, cancelled) => {
      if (!drag || e.pointerId !== drag.id) return;
      const tap = !drag.active && !cancelled && Math.abs(e.clientX - drag.x) < 6 && Math.abs(e.clientY - drag.y) < 6;
      if (tap) seek(valueAt(e.clientX), false);
      if (drag.active || tap) {
        scrub.classList.remove("is-dragging");
        if (drag.wasPlaying && !userPaused) start();
      }
      drag = null;
    };
    scrub.addEventListener("pointerup", (e) => end(e, false));
    scrub.addEventListener("pointercancel", (e) => end(e, true));

    // 可见时自动演示；减少动态效果时静止在"让每个字都落在拍子上"
    if (reduce) t = lines[3].end;
    new IntersectionObserver(([en]) => {
      inView = en.isIntersecting;
      if (inView && !userPaused && !reduce) start();
      else if (!inView) stop();
    }, { threshold: 0.35 }).observe(player);
    document.addEventListener("visibilitychange", () => {
      if (document.hidden) stop();
      else if (inView && !userPaused && !reduce) start();
    });
    mqReduce.addEventListener?.("change", (e) => { if (e.matches) { stop(); } });
    window.addEventListener("resize", placeTrack);
    document.fonts?.ready.then(placeTrack);
    syncBtn();
    render();
  }

  /* =========================================================
     AutoMix：滚动驱动的节拍对齐示意
     ========================================================= */
  const mixSec = $("[data-mix]");
  let mixUpdate = () => {};
  if (mixSec) {
    const BARS = 64, BEAT = 8;
    const waveA = $('[data-wave="a"]', mixSec);
    const waveB = $('[data-wave="b"]', mixSec);
    const deckB = $("[data-deck-b]", mixSec);
    const grid = $("[data-grid]", mixSec);
    const status = $("[data-mix-status]", mixSec);
    const loop = $("[data-loop]", mixSec);
    const loopLen = loop.getTotalLength();
    loop.style.strokeDasharray = `0 ${loopLen}`;

    // 伪随机但固定的波形
    const rnd = (seed) => () => ((seed = (seed * 16807) % 2147483647) / 2147483647);
    const build = (el, seed, shape) => {
      const r = rnd(seed);
      for (let i = 0; i < BARS; i++) {
        const b = document.createElement("i");
        const beat = i % BEAT === 0;
        const env = shape(i / (BARS - 1));
        b.style.setProperty("--h", (clamp(env * (beat ? 1 : 0.35 + r() * 0.5), 0.06, 1)).toFixed(3));
        if (beat) b.classList.add("is-beat");
        el.appendChild(b);
      }
    };
    build(waveA, 7, (x) => 0.95 - x * 0.7);           // 尾奏渐弱
    build(waveB, 13, (x) => 0.25 + Math.min(1, x * 1.6) * 0.7); // 前奏渐强
    for (let i = 0; i < BARS; i += BEAT) {
      const s = document.createElement("span");
      s.style.left = `${(i / BARS) * 100 + 0.6}%`;
      grid.appendChild(s);
    }

    let lastStage = -1;
    mixUpdate = () => {
      const r = mixSec.getBoundingClientRect();
      const vh = window.innerHeight;
      const p = clamp((vh - r.top) / (vh + r.height));
      const m = reduce ? 1 : smooth(0.22, 0.55, p);
      deckB.style.setProperty("--off", (1 - m).toFixed(3));
      deckB.style.setProperty("--mx", m.toFixed(3));
      waveA.style.opacity = (1 - m * 0.6).toFixed(3);
      loop.style.strokeDasharray = `${(loopLen * m).toFixed(1)} ${loopLen}`;
      const stage = m < 0.35 ? 0 : m < 0.97 ? 1 : 2;
      if (stage !== lastStage) {
        lastStage = stage;
        status.textContent = ["分析尾奏与前奏节拍…", "对齐节拍 · 速度微调 ≤ ±2% · 保音高", "节拍已对齐 · 交给下一首"][stage];
        mixSec.classList.toggle("is-locked", stage === 2);
      }
    };
  }

  /* =========================================================
     漫游：调频旋钮
     ========================================================= */
  const roamSec = $("[data-roam]");
  let roamUpdate = () => {};
  if (roamSec) {
    const tuner = $(".tuner", roamSec);
    const needle = $("[data-needle]", roamSec);
    const stations = $$("[data-station]", roamSec);
    let touched = false;
    let cur = -1;
    const tune = (i, focus) => {
      if (i === cur) return;
      cur = i;
      $("[data-current-station]", roamSec).textContent = stations[i].dataset.station;
      stations.forEach((b, j) => {
        b.setAttribute("aria-checked", String(j === i));
        b.tabIndex = j === i ? 0 : -1;
      });
      const tb = tuner.getBoundingClientRect();
      const bb = stations[i].getBoundingClientRect();
      needle.style.setProperty("--needle", `${((bb.left + bb.width / 2 - tb.left) / tb.width) * 100}%`);
      if (focus) stations[i].focus();
    };
    stations.forEach((b, i) => {
      b.addEventListener("click", () => { touched = true; tune(i); });
      b.addEventListener("keydown", (e) => {
        const d = { ArrowRight: 1, ArrowDown: 1, ArrowLeft: -1, ArrowUp: -1 }[e.key];
        if (!d) return;
        e.preventDefault(); touched = true;
        tune((cur + d + stations.length) % stations.length, true);
      });
    });
    tune(0);
    window.addEventListener("resize", () => { const c = cur; cur = -1; tune(c); });
    // 用户没手动调台前，旋钮跟随滚动
    roamUpdate = () => {
      if (touched || reduce) return;
      const r = roamSec.getBoundingClientRect();
      const p = clamp((window.innerHeight * 0.75 - r.top) / (r.height * 0.8));
      tune(Math.min(stations.length - 1, Math.floor(p * stations.length)));
    };
  }

  /* ---------- 资料库谱线上的音符 ---------- */
  const staff = $(".staff");
  if (staff) $$("li", staff).forEach((li, i) => li.style.setProperty("--i", i));

  /* ---------- 进场 ---------- */
  const revealTargets = $$(".sec-head, .mix__stage, .modes, .roam__body, .roam__shot, .lib__score, .cache, .get__grid, .platforms, .liner__list");
  const io = new IntersectionObserver((entries) => {
    entries.forEach((en) => {
      if (!en.isIntersecting) return;
      en.target.classList.add("is-in");
      io.unobserve(en.target);
    });
  }, { threshold: 0.15, rootMargin: "0px 0px -8% 0px" });
  revealTargets.forEach((el) => { el.classList.add("reveal"); io.observe(el); });
  if (staff) io.observe(staff);

  /* =========================================================
     缓存圆环：粒子沿圆环流动（对应 App 内的存储圆环）
     ========================================================= */
  const canvas = $("[data-particles]");
  if (canvas) {
    const ctx = canvas.getContext("2d");
    const N = 140;
    const parts = Array.from({ length: N }, (_, i) => ({
      a: Math.random() * Math.PI * 2,
      r: 0.74 + Math.random() * 0.2,
      v: 0.0008 + Math.random() * 0.0016,
      s: 0.6 + Math.random() * 1.4,
      k: i,
    }));
    let size = 0, dpr = 1, running = false, rid = 0;
    const resize = () => {
      dpr = Math.min(2, window.devicePixelRatio || 1);
      size = canvas.clientWidth;
      canvas.width = canvas.height = Math.round(size * dpr);
      draw();
    };
    const SPLIT = 0.82; // 示意比例：玫红段 / 紫段
    function draw() {
      const c = size / 2;
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      ctx.clearRect(0, 0, size, size);
      const R = size * 0.42, W = size * 0.17;
      const start = -Math.PI / 2;
      ctx.lineWidth = W;
      ctx.lineCap = "butt";
      const seg = (from, to, col) => {
        ctx.beginPath();
        ctx.strokeStyle = col;
        ctx.arc(c, c, R, start + from * Math.PI * 2 + 0.02, start + to * Math.PI * 2 - 0.02);
        ctx.stroke();
      };
      seg(0, SPLIT, "rgba(255,77,109,.85)");
      seg(SPLIT, 1, "rgba(139,99,255,.85)");
      parts.forEach((p) => {
        const rr = R + (p.r - 0.84) * W * 4.2;
        const x = c + Math.cos(p.a) * rr, y = c + Math.sin(p.a) * rr;
        ctx.beginPath();
        ctx.fillStyle = `rgba(255,255,255,${0.35 + (p.k % 5) * 0.1})`;
        ctx.arc(x, y, p.s, 0, Math.PI * 2);
        ctx.fill();
      });
      ctx.fillStyle = "rgba(251,243,238,.92)";
      ctx.font = `600 ${Math.round(size * 0.085)}px -apple-system, "PingFang SC", sans-serif`;
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      ctx.fillText("边听边缓存", c, c);
    }
    const tick = () => {
      parts.forEach((p) => { p.a += p.v; });
      draw();
      rid = requestAnimationFrame(tick);
    };
    new IntersectionObserver(([en]) => {
      if (en.isIntersecting && !reduce && !running) { running = true; tick(); }
      else if ((!en.isIntersecting || reduce) && running) { running = false; cancelAnimationFrame(rid); }
    }).observe(canvas);
    window.addEventListener("resize", resize);
    resize();
  }

  /* ---------- 复制命令 ---------- */
  $$("[data-copy]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const text = $("code", btn.closest("[data-code]")).textContent;
      try { await navigator.clipboard.writeText(text); btn.textContent = "已复制"; }
      catch { btn.textContent = "请手动复制"; }
      setTimeout(() => { btn.textContent = "复制"; }, 1600);
    });
  });

// Verify exactly the same payload as the iOS app before rendering public updates.
async function signedRelease() {
  const decode = str => Uint8Array.from(atob(str), c => c.charCodeAt(0));
  const response = await fetch('/v1/announcements.json', {
    credentials: 'omit', redirect: 'error', signal: AbortSignal.timeout(10000)
  });
  if (!response.ok || !response.headers.get('content-type')?.startsWith('application/json')) throw Error();
  const body = await response.arrayBuffer();
  if (body.byteLength > 65536) throw Error();
  const decoder = new TextDecoder('utf-8', {fatal: true});
  const envelope = JSON.parse(decoder.decode(body));
  const payload = decode(envelope.signedPayload);
  const key = await crypto.subtle.importKey('raw', decode('5QcQqyQhNaFh9gFSi68wWKQIfsgXH43swVgSu1yBem0='), 'Ed25519', false, ['verify']);
  if (!await crypto.subtle.verify('Ed25519', key, decode(envelope.signature), payload)) throw Error();
  const release = JSON.parse(decoder.decode(payload));
  if (release.schema !== 1 || typeof release.version !== 'string' ||
      !Number.isSafeInteger(release.build) || typeof release.notes !== 'string' ||
      !Array.isArray(release.announcements)) throw Error();
  return release;
}

  const updatesBox = $("[data-updates-body]");
  const SoundOneUpdates = {
    render(data) {
      if (!updatesBox) return;
      updatesBox.replaceChildren();
      if (!data || !data.version) {
        const p = document.createElement("p");
        p.className = "updates__empty";
        p.textContent = "暂时取不到版本信息，可以先看 GitHub 上的更新日志。";
        updatesBox.appendChild(p);
        return;
      }
      const ver = document.createElement("div");
      ver.className = "updates__ver";
      const strong = document.createElement("strong");
      strong.textContent = data.version;
      ver.appendChild(strong);
      if (data.build != null) {
        const b = document.createElement("span");
        b.textContent = `build ${data.build}`;
        ver.appendChild(b);
      }
      updatesBox.appendChild(ver);
      if (data.notes) {
        const n = document.createElement("p");
        n.className = "updates__notes";
        n.textContent = data.notes;
        updatesBox.appendChild(n);
      }
      const list = Array.isArray(data.announcements) ? data.announcements : [];
      if (list.length) {
        const ol = document.createElement("ol");
        ol.className = "updates__list";
        list.slice(0, 4).forEach((a) => {
          const li = document.createElement("li");
          const date = a.date || a.publishedAt;
          if (date) { const tm = document.createElement("time"); tm.textContent = String(date).slice(0, 10); li.appendChild(tm); }
          if (a.title) { const h = document.createElement("h4"); h.textContent = a.title; li.appendChild(h); }
          const body = a.body || a.content || a.message;
          if (body) { const p = document.createElement("p"); p.textContent = body; li.appendChild(p); }
          ol.appendChild(li);
        });
        updatesBox.appendChild(ol);
      }
    },
  };
  if (location.protocol === 'file:') {
    SoundOneUpdates.render(null);
  } else {
    signedRelease().then(data => SoundOneUpdates.render(data))
      .catch(() => SoundOneUpdates.render(null));
  }

  /* ---------- 启动 ---------- */
  window.addEventListener("scroll", queueScroll, { passive: true });
  window.addEventListener("resize", queueScroll);
  onScroll();
})();
