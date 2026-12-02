// Scenes for the Stowmap launch set. Each scene returns frame(t): a pure function of time.
// The window is the app's interface design (stowmap-ui.js). Scenes only choose state, camera and cursor.
(function () {
  const { E, clamp, lerp } = Stow;
  let C, D, els;
  const cache = {};
  const seg = (t, a, d) => clamp((t - a) / d);

  const tf = w => `translate(${w.x}px,${w.y}px) scale(${w.s})`;
  function measure(sc, key, st) {
    if (cache.cur !== key) { els.meas.innerHTML = Stow.appHTML(Object.assign({ L: sc.L }, st), D); els.meas.style.transform = tf(sc.win); cache.cur = key; }
    return els.meas;
  }
  function pt(sc, key, st, id, ax = 0.5, ay = 0.5) {
    const ck = key + '|' + id + '|' + ax + '|' + ay; if (cache[ck]) return cache[ck];
    const el = measure(sc, key, st).querySelector(`[data-id="${id}"]`);
    if (!el) throw new Error('no target ' + id + ' in ' + key);
    const r = el.getBoundingClientRect(), s = els.stage.getBoundingClientRect();
    return cache[ck] = [r.left - s.left + r.width * ax, r.top - s.top + r.height * ay];
  }
  function slicePt(sc, key, st, i) {
    const ck = key + '|slice' + i; if (cache[ck]) return cache[ck];
    const o = pt(sc, key, st, 'donut', 0, 0), size = sc.L.donut || 320;
    const [lx, ly] = Stow.sliceMid(Stow.slices(D.node(st.drive, st.path || []).items), i, size);
    return cache[ck] = [o[0] + lx * sc.win.s, o[1] + ly * sc.win.s];
  }
  const local = (sc, x, y) => [sc.win.x + x * sc.win.s, sc.win.y + y * sc.win.s];
  function cursor(t, start, kfs) {
    let prev = start;
    for (const k of kfs) {
      if (t < k.t - k.d) return prev;
      if (t < k.t) { const e = (k.e || E.travel)((t - (k.t - k.d)) / k.d); return [lerp(prev[0], k.p[0], e), lerp(prev[1], k.p[1], e)]; }
      prev = k.p;
    }
    return prev;
  }
  // view track: [{at, st, kind: 'body' | 'split', sweep}] — the first entry is the opening frame
  function view(t, views) {
    let i = 0; for (let j = 0; j < views.length; j++) if (t >= views[j].at) i = j;
    const cur = views[i], next = views[i + 1], tau = t - cur.at, first = i === 0;
    let a = first ? 1 : E.out(clamp(tau / 0.26));
    if (next) a = Math.min(a, clamp((next.at - t) / 0.1));
    const sweep = cur.sweep == null ? 0.9 : cur.sweep;
    const st = Object.assign({}, cur.st, { i, tau });
    const outKind = next && t > next.at - 0.1 ? (next.kind || 'body') : (cur.kind || 'body');
    if (outKind === 'split') st.splitAlpha = a; else st.bodyAlpha = a;
    if (!first && cur.st.view === 'map') {
      st.reveal = sweep === 0 ? 1 : E.arrive(clamp(tau / sweep));
      st.centerAlpha = E.out(clamp((tau - 0.05) / 0.3));
      st.rowReveal = idx => E.out(clamp((tau - 0.06 - idx * 0.045) / 0.4));
    }
    return st;
  }
  function hover(t, hs) {
    for (const h of hs) if (t >= h.a - 0.02 && t <= h.b + 0.18) { const k = Math.min(E.out(clamp((t - h.a) / 0.16)), 1 - E.out(clamp((t - h.b) / 0.16))); return h.row ? { hotRow: h.i, hotK: k } : { hot: h.i, hk: k, hotRow: h.i, hotK: k }; }
    return {};
  }
  const press = (t, ps) => { for (const p of ps) if (t >= p.at && t < p.at + 0.17) return p.id; return null; };
  const pressK = (t, ps) => { for (const p of ps) if (t >= p.at - 0.05 && t < p.at + 0.22) return 1 - 0.14 * Math.sin(Math.PI * clamp((t - p.at + 0.05) / 0.27)); return 1; };
  // collector: adds = [{at, n, s}], leaves at exitAt
  function coll(t, adds, exitAt) {
    if (t < adds[0].at) return null;
    let count = 0, size = 0; const items = [];
    for (const a of adds) if (t >= a.at) { count++; size += a.s * E.out(clamp((t - a.at) / 0.32)); items.push({ n: a.n, s: a.s, e: a.e, k: E.arrive(clamp((t - a.at - 0.05) / 0.4)) }); }
    const show = Math.min(E.arrive(clamp((t - adds[0].at) / 0.5)), exitAt == null ? 1 : 1 - E.io(clamp((t - exitAt) / 0.45)));
    return { count, size, items, show };
  }
  function scanState(base, t, s0, s1) {
    const p = clamp((t - s0) / (s1 - s0)), pe = p * p * (3 - 2 * p) * 0.3 + p * 0.7;
    return Object.assign({}, base, { view: 'scan', scan: { p: pe, t: t - s0 }, scanning: base.drive, spin: (t - s0) * 420, scanned: { [base.drive]: false }, rail: { map: pe } });
  }

  const S = {};

  // ---------------------------------------------------------------- scan
  // Camera: left 756 px of the window (rail, drive sidebar and the left card).
  S.scan = function () {
    const sc = { w: 1000, h: 1198, dur: 9.5, win: { x: 0, y: 0, s: 1000 / 756 }, L: { W: 1305, H: 906 } };
    const M = { drive: 'mac', view: 'map', path: ['Users', 'alex'] };
    const I = { drive: 'arc', view: 'idle' };
    const A = { drive: 'arc', view: 'map', path: [], pills: ['Scanned just now', '412K files'], scanned: { arc: true } };
    sc.frame = function (t) {
      const P0 = local(sc, 423, 820);
      const kfs = [
        { t: 0.95, d: 0.7, p: pt(sc, 'M', M, 'vol-arc', 0.84, 0.62) },
        { t: 2.3, d: 0.8, p: pt(sc, 'I', I, 'btn-scan', 0.84, 0.72) },
        { t: 3.5, d: 0.75, p: P0 },
        { t: 7.9, d: 0.85, p: pt(sc, 'M', M, 'vol-mac', 0.84, 0.62) },
        { t: 8.95, d: 0.75, p: P0 }
      ];
      const presses = [{ id: 'vol-arc', at: 1.0 }, { id: 'btn-scan', at: 2.4 }, { id: 'vol-mac', at: 8.0 }];
      const s0 = 2.62, s1 = 5.2;
      const st = view(t, [{ at: 0, st: M }, { at: 1.12, st: I }, { at: 2.52, st: scanState(I, t, s0, s1) }, { at: 5.32, st: A, sweep: 1.0 }, { at: 8.12, st: Object.assign({}, M, { scanned: { arc: true } }), sweep: 0.6 }]);
      st.pressed = press(t, presses);
      const c = cursor(t, P0, kfs);
      return { st, cursor: { x: c[0], y: c[1], k: pressK(t, presses), a: 1 } };
    };
    return sc;
  };

  // --------------------------------------------------------------- drill
  // Camera: the main pane of a 1200x780 window (sidebar off the left edge).
  // the window is 105 (rail) + 250 (drive sidebar) + the old 949 px main pane, so this camera matches the earlier cut
  const PANE = () => ({ w: 1200, h: 994, win: { x: -363 * 1.2739, y: 0, s: 1.2739 }, L: { W: 1305, H: 780 } });
  // Tool pages (Copy & Verify, Duplicates, Integrity) fill the width beside the rail: the whole window is on stage
  const TOOL = () => ({ w: 1200, h: 994, win: { x: 0, y: 0, s: 1.05 }, L: { W: 1143, H: 947 } });
  S.drill = function () {
    const sc = Object.assign(PANE(), { dur: 9 });
    const R = { drive: 'mac', view: 'map', path: [] }, U = { drive: 'mac', view: 'map', path: ['Users'] }, A = { drive: 'mac', view: 'map', path: ['Users', 'alex'] };
    sc.frame = function (t) {
      const P0 = local(sc, 1010, 213);
      const kfs = [
        { t: 0.9, d: 0.75, p: slicePt(sc, 'R', R, 0) },
        { t: 4.3, d: 0.7, p: slicePt(sc, 'A', A, 1) },
        { t: 5.9, d: 0.6, p: slicePt(sc, 'A', A, 2) },
        { t: 7.2, d: 0.85, p: pt(sc, 'A', A, 'crumb-0', 0.94, 0.85) },
        { t: 8.4, d: 0.8, p: P0 }
      ];
      const presses = [{ id: 'slice', at: 1.85 }, { id: 'slice', at: 2.9 }, { id: 'crumb-0', at: 7.3 }];
      const st = view(t, [{ at: 0, st: R }, { at: 1.97, st: U, kind: 'split', sweep: 0.6 }, { at: 3.02, st: A, kind: 'split', sweep: 0.9 }, { at: 7.42, st: R, kind: 'split', sweep: 0.7 }]);
      Object.assign(st, st.i === 0 ? hover(t, [{ i: 0, a: 0.85, b: 2.2 }]) : st.i === 1 ? hover(t, [{ i: 0, a: 2.15, b: 3.2 }]) : st.i === 2 ? hover(t, [{ i: 1, a: 4.25, b: 5.45 }, { i: 2, a: 5.75, b: 6.6 }]) : {});
      st.pressed = press(t, presses);
      const c = cursor(t, P0, kfs);
      return { st, cursor: { x: c[0], y: c[1], k: pressK(t, presses), a: 1 } };
    };
    return sc;
  };

  // ------------------------------------------------------------- collect
  const PICKS = [[6, '.Trash', 12.7], [8, '.cache', 4.1], [9, '.docker', 2.4]];
  S.collect = function () {
    const sc = Object.assign(PANE(), { dur: 8.5 });
    const A = { drive: 'mac', view: 'map', path: ['Users', 'alex'] };
    const Ac = Object.assign({}, A, { coll: { count: 3, size: 19.2, items: [], show: 1 } });
    sc.frame = function (t) {
      const P0 = local(sc, 1010, 213);
      const kfs = [
        { t: 0.95, d: 0.75, p: pt(sc, 'A', A, 'col-6', 0.62, 0.66) },
        { t: 1.75, d: 0.45, p: pt(sc, 'A', A, 'col-8', 0.62, 0.66) },
        { t: 2.45, d: 0.45, p: pt(sc, 'A', A, 'col-9', 0.62, 0.66) },
        { t: 4.0, d: 0.8, p: pt(sc, 'Ac', Ac, 'btn-trash', 0.84, 0.72) },
        { t: 5.9, d: 0.85, p: P0 }
      ];
      const presses = [{ id: 'col-6', at: 1.0 }, { id: 'col-8', at: 1.8 }, { id: 'col-9', at: 2.5 }, { id: 'btn-trash', at: 4.15 }];
      const st = Object.assign({}, A);
      st.collected = PICKS.filter((p, i) => t >= presses[i].at + 0.1).map(p => p[1]);
      st.coll = coll(t, PICKS.map((p, i) => ({ at: presses[i].at + 0.1, n: p[1], s: p[2] })), 4.5);
      st.rowGone = it => { const j = PICKS.findIndex(p => p[1] === it.n); return j < 0 ? 0 : E.io(seg(t, 4.27 + j * 0.06, 0.42)); };
      Object.assign(st, hover(t, [{ i: 6, a: 0.75, b: 1.45, row: 1 }, { i: 8, a: 1.6, b: 2.15, row: 1 }, { i: 9, a: 2.3, b: 3.3, row: 1 }]));
      if (t > 7.55) { st.splitAlpha = t < 7.85 ? 1 - seg(t, 7.55, 0.25) : E.out(seg(t, 7.9, 0.4)); if (t >= 7.85) { st.rowGone = null; st.collected = []; } } // seam: cut under cover
      st.pressed = press(t, presses);
      const c = cursor(t, P0, kfs);
      return { st, cursor: { x: c[0], y: c[1], k: pressK(t, presses), a: 1 } };
    };
    return sc;
  };

  // ------------------------------------------------------------ queue jobs
  // a job row in the queue column: arrives at `at` (from just above), runs from r0 to r1, its own line under the bar
  function qjob(t, o) {
    const k = o.at == null ? 1 : E.arrive(seg(t, o.at, 0.45));
    const f = o.r0 == null ? 0 : o.ease ? o.ease(seg(t, o.r0, o.r1 - o.r0)) : seg(t, o.r0, o.r1 - o.r0);
    const f0 = o.f0 || 0, F = f0 + (1 - f0) * f;
    let state = 'wait', line = 'Waiting  ·  ' + o.detail;
    if (o.r0 != null && t >= o.r0) state = 'run';
    if (o.r1 != null && t >= o.r1) state = 'done';
    if (state === 'run') line = o.runLine ? o.runLine(F, t) : Stow.pct(F).replace(/\.\d%/, '%');
    if (state === 'done') line = o.summary;
    const barK = state === 'run' ? Math.min(E.out(seg(t, o.r0, 0.3)), 1) : state === 'done' ? 1 - E.out(seg(t, o.r1, 0.3)) : 0;
    return { kind: o.kind, title: o.title, state, f: F, line, k, barK, sel: o.sel ? o.sel(t) : false, b: o.b, at: o.at };
  }
  function qstate(t, jobs) {
    const vis = jobs.filter(j => j.at == null || t >= j.at);
    const tot = vis.reduce((a, j) => a + j.b, 0) || 1;
    const f = vis.reduce((a, j) => a + j.b * (j.state === 'done' ? 1 : j.state === 'run' ? j.f : 0), 0) / tot;
    const run = vis.filter(j => j.state === 'run').length, wait = vis.filter(j => j.state === 'wait').length;
    return { f, jobs: vis, run, wait, busy: run + wait > 0 };
  }
  const etaText = m => { m = Math.max(1, Math.round(m)); return m >= 60 ? `about ${Math.floor(m / 60)} hr${m % 60 ? ` ${m % 60} min` : ''} left` : `about ${m} min left`; };
  const qStatus = (q, mb, eta) => `${q.run} running${q.wait ? `, ${q.wait} waiting` : ''}  ·  ${mb} MB/s  ·  ${eta}`;

  // ---------------------------------------------------------------- copy
  // Copy & Verify: a copy to LaCie 5TB Shuttle is already running in the queue. Add to Queue starts the Lakeshore copy
  // at once (other drives) -> ring fills, the inner ring is the whole queue -> the first job finishes -> all verified -> New Copy.
  const CBASE = { drive: 'mac', view: 'copy' };
  const cset = extra => Object.assign({}, CBASE, { copy: { phase: 'setup' } }, extra || {});
  const crun = (tf, extra) => Object.assign({}, CBASE, { copy: { phase: 'run', tf } }, extra || {});
  const cdone = (k, extra) => Object.assign({}, CBASE, { copy: { phase: 'done', k } }, extra || {});
  S.copy = function () {
    const sc = Object.assign(TOOL(), { dur: 12.6 });
    sc.frame = function (t) {
      if (!sc.q0) { sc.q0 = {}; sc.q0 = Object.assign({}, sc.frame(0).st.q); }
      const P0 = local(sc, 600, 560);
      const Q = D.queue;
      // job A (already running, Macintosh HD -> LaCie): 41% at t=0, done at 6.8. Job B: the Lakeshore copy, 1.72 -> 9.45
      const jA = qjob(t, { kind: 'copy', title: Q.card.title, detail: Q.card.detail, r0: -3.4, r1: 6.8, b: 48.2, summary: '214 files verified', runLine: F => `${Math.floor(F * 100)}%  ·  ${Math.round(330 + 20 * Math.sin(t * 2))} MB/s  ·  about ${Math.max(1, Math.ceil((1 - F) * 9))} min left` });
      const tfB = seg(t, 1.9, 7.5);
      const jB = qjob(t, { kind: 'copy', title: Q.copy.title, detail: Q.copy.detail, at: 1.72, r0: 1.72, r1: 9.45, b: 312, summary: '1,204 files verified', sel: () => true, runLine: () => `${Math.floor(tfB * 100)}%  ·  ${Math.round(Stow.speedAt ? 0 : 0) || Math.round(380 + 25 * Math.sin(tfB * 38))} MB/s  ·  about ${Math.max(1, Math.ceil((1 - tfB) * 14))} min left` });
      jB.f = tfB;
      const early = Q.earlier.map(([kind, title, summary]) => ({ kind, title, state: 'done', f: 1, line: summary, b: 0, barK: 0 }));
      let q = qstate(t, [...early, jA, jB]);
      // time left for the whole queue: each job's own (they use different drives, so they overlap)
      const leftA = jA.state === 'run' ? (1 - jA.f) * 9 : 0, leftB = jB.state === 'run' ? (1 - tfB) * 14 : 0;
      q.status = qStatus(q, q.run > 1 ? 712 : 380, etaText(Math.ceil(Math.max(leftA, leftB))));
      if (t >= 12.42) { q = sc.q0; q.show = E.out(seg(t, 12.42, 0.18)); }  // the opening queue comes back for the loop
      const kfs = [
        { t: 1.5, d: 0.8, p: pt(sc, 'CSET', cset({ q, copy: { phase: 'setup', busy: true } }), 'btn-start', 0.85, 0.62) },
        { t: 10.5, d: 0.01, p: local(sc, 760, 470) },
        { t: 11.55, d: 0.75, p: pt(sc, 'CDONE', cdone(1, { q }), 'btn-new', 0.8, 0.62) },
        { t: 12.5, d: 0.6, p: P0 }
      ];
      const presses = [{ id: 'btn-start', at: 1.6 }, { id: 'btn-new', at: 11.7 }];
      const st = view(t, [{ at: 0, st: cset({ copy: { phase: 'setup', busy: true } }) }, { at: 1.72, st: crun(tfB) }, { at: 9.55, st: cdone(E.arrive(seg(t, 9.65, 0.6))) }, { at: 11.82, st: cset({ copy: { phase: 'setup', busy: false } }) }]);
      st.q = q;
      if (st.copy.phase === 'setup' && t > 11) st.copy.busy = false;
      st.copy.job = Q.copy;
      st.rail = q.busy ? { copy: q.f } : {};
      // seam: the finished rows give way to the opening queue (job A running) under a short fade of the column
      if (t > 12.25 && t < 12.42) { q.show = 1 - seg(t, 12.25, 0.17); }
      if (t >= 12.42) { st.copy.busy = true; st.rail = { copy: q.f }; }
      st.pressed = press(t, presses);
      const c = cursor(t, P0, kfs);
      const a = t < 10.4 ? 1 - seg(t, 2.3, 0.3) : seg(t, 10.55, 0.3);
      return { st, cursor: { x: c[0], y: c[1], k: pressK(t, presses), a } };
    };
    return sc;
  };

  // ---------------------------------------------------------------- dups
  // Duplicates: Find Duplicates -> matching folders arrive -> one set verifies -> one side goes to the collector.
  S.dups = function () {
    const sc = Object.assign(TOOL(), { dur: 9 });
    const B = { drive: 'mac', view: 'dups' };
    const I = Object.assign({}, B, { dups: {} }), F = Object.assign({}, B, { dups: { found: true } });
    sc.frame = function (t) {
      const P0 = local(sc, 900, 110);
      const kfs = [
        { t: 0.85, d: 0.6, p: pt(sc, 'DI', I, 'btn-find', 0.85, 0.62) },
        { t: 3.5, d: 0.85, p: pt(sc, 'DF', F, 'ver-0', 0.85, 0.62) },
        { t: 6.9, d: 0.8, p: pt(sc, 'DF', F, 'side-0-0', 0.62, 0.66) },
        { t: 8.5, d: 0.75, p: P0 }
      ];
      const presses = [{ id: 'btn-find', at: 0.9 }, { id: 'ver-0', at: 3.6 }, { id: 'side-0-0', at: 7.0 }];
      const tt = t >= 8.72 ? -1 : t; // after the cut under cover the pane is back at its opening state
      const d = {};
      if (tt >= 1.02 && tt < 2.1) { d.finding = E.io(seg(tt, 1.02, 0.95)); d.pa = 1 - seg(tt, 1.95, 0.15); }
      if (tt >= 2.1) { d.found = true; d.tau = tt - 2.1; d.ver = {}; if (tt >= 3.72) d.ver[0] = tt < 5.9 ? seg(tt, 3.72, 2.1) : 'done'; if (tt >= 7.1) d.side = [0, 0]; }
      const st = Object.assign({}, B, { dups: d });
      if (d.finding != null) st.rail = { dups: d.finding };
      else if (d.ver && d.ver[0] != null && d.ver[0] !== 'done') st.rail = { dups: d.ver[0] };
      if (tt >= 7.1) st.coll = coll(tt, [{ at: 7.1, n: '11 Lakeshore Wedding', s: 212.4, e: 'on Footage SSD  ·  212.4 GB' }], null);
      if (t > 8.45) st.bodyAlpha = t < 8.72 ? 1 - seg(t, 8.45, 0.25) : E.out(seg(t, 8.74, 0.26));
      st.pressed = press(t, presses);
      const c = cursor(t, P0, kfs);
      return { st, cursor: { x: c[0], y: c[1], k: pressK(t, presses), a: 1 } };
    };
    return sc;
  };

  // ------------------------------------------------------------ integrity
  // A folder on the NAS is checked: ring and graph fill, a damaged clip appears, the run finishes, the row opens on a
  // good copy on Cold Storage, Replace with This Copy, the row turns green. Check Again starts the run over (the loop).
  S.integrity = function () {
    const sc = Object.assign(TOOL(), { dur: 14, win: { x: 0, y: 0, s: 1.15 }, L: { W: 1043, H: 864 } });   // closer camera: no queue column on this page
    const I = () => D.integ;
    const P0 = () => local(sc, 760, 620);
    const RUN0 = 0, RUN1 = 6.6, BADAT = 2.6;
    const goodRows = () => I().good.map(([s, n, f, fmt, size, v], i) => ({ st: s, n, folder: f, fmt, size, v }));
    function runState(t) {
      const p = 0.015 + 0.985 * E.io(seg(t, RUN0, RUN1 - RUN0)) ;
      const files = Math.round(I().files * Math.pow(p, 1.04));
      const tick = (t - RUN0) / 0.62, cur = Math.floor(Math.max(0, tick)), curF = tick - cur;
      // finished files arrive at the top of the list, newest first; the damaged one is pinned above them
      const G = goodRows(), nGood = Math.min(G.length, 8 + Math.floor(Math.max(0, t - RUN0) / 0.55));
      const rows = [];
      const kb = seg(t, BADAT, 0.45);
      if (t >= BADAT) rows.push({ st: 'bad', n: I().bad[0], folder: I().bad[1], fmt: I().bad[2], size: I().bad[3], v: I().badLive, h: E.travel(kb), k: E.out(seg(t, BADAT + 0.12, 0.4)), id: 'irow-bad' });
      for (let i = nGood - 1; i >= 0; i--) {
        const at = (i - 2) * 0.55 + RUN0; const r = G[G.length - 1 - (nGood - 1 - i)] ;
        const born = RUN0 + Math.max(0, (nGood - 1 - 3 + 1)) * 0.55; // unused, kept simple below
        rows.push(Object.assign({}, G[(nGood - 1 - i) % G.length]));
      }
      // newest good row eases in at the top of the good rows
      const ng = 8 + Math.floor(Math.max(0, t - RUN0) / 0.55), fr = (Math.max(0, t - RUN0) / 0.55) % 1;
      const topIdx = rows.findIndex(r => r.st !== 'bad');
      if (ng <= G.length && topIdx >= 0 && t > RUN0 + 0.55) { rows[topIdx].h = E.travel(clamp(fr / 0.4)); rows[topIdx].k = E.out(clamp((fr - 0.08) / 0.35)); }
      return { phase: 'run', p, files, cur, curF, rows, problems: t >= BADAT ? 1 : 0 };
    }
    function goodListOrder(n) { return goodRows().slice(0, n); }
    sc.frame = function (t) {
      const Iq = I();
      const R0 = { st: 'bad', n: Iq.bad[0], folder: Iq.bad[1], fmt: Iq.bad[2], size: Iq.bad[3], v: Iq.badShort, id: 'irow-0' };
      const doneBase = (o) => ({ phase: 'done', first: Object.assign({}, R0, o.first || {}), open: o.open || 0, bodyH: 398, good: o.good || '1,198', damaged: o.damaged || '2', problemsN: o.problemsN || 3, attention: o.attention || '3 need attention', restore: o.restore, hover: o.hover });
      const base = { drive: 'mac', view: 'integ' };
      const OPENAT = 8.35, REPAT = 10.35, DONEAT = 11.2;
      // cursor targets
      const QD = { q: { f: 1, jobs: [{ kind: 'integ', title: D.queue.integ.title, state: 'done', f: 1, line: '', barK: 0 }] }, qOpen: false };
      const stOpen = Object.assign({}, base, QD, { integ: doneBase({ open: 1 }) });
      const stClosed = Object.assign({}, base, QD, { integ: doneBase({}) });
      const kfs = [
        { t: 8.2, d: 0.85, p: pt(sc, 'IC', stClosed, 'irow-0', 0.32, 0.55), e: Stow.bezier(0.1, 0.8, 0.3, 0.95) },
        { t: 10.2, d: 0.8, p: pt(sc, 'IO', stOpen, 'btn-replace', 0.8, 0.62) },
        { t: 13.2, d: 0.85, p: pt(sc, 'IC', stClosed, 'btn-again', 0.8, 0.62) },
        { t: 14.2, d: 0.6, p: P0() }
      ];
      const presses = [{ id: 'irow-0', at: 8.3 }, { id: 'btn-replace', at: 10.3 }, { id: 'btn-again', at: 13.3 }];
      let g;
      const tt = t >= 13.42 ? Math.max(RUN0, t - 14) : t;   // Check Again: the run starts over and is at the opening frame when the loop wraps
      if (t < 6.75 || t >= 13.42) g = runState(Math.max(0, tt));
      else {
        const open = t < OPENAT ? 0 : seg(t, OPENAT, 0.55);
        const close = t < 11.55 ? 0 : seg(t, 11.55, 0.5);
        const fixed = t >= DONEAT;
        const kf = E.out(seg(t, DONEAT, 0.35));
        const first = fixed ? { st: 'fixed', v: 'Replaced with the good copy from Cold Storage', pill: kf } : {};
        g = doneBase({ open: Math.max(0, open - close), first, good: fixed ? '1,199' : '1,198', damaged: fixed ? '1' : '2', problemsN: fixed ? 2 : 3, attention: fixed ? '2 need attention' : '3 need attention',
          restore: t >= REPAT + 0.12 && t < DONEAT + 0.3 ? { pending: Math.min(E.out(seg(t, REPAT + 0.12, 0.2)), 1 - seg(t, DONEAT, 0.2)), spin: (t - REPAT) * 520 } : null,
          hover: t > 7.9 && t < OPENAT ? E.out(seg(t, 7.9, 0.2)) : 0 });
      }
      const st = Object.assign({}, base, { integ: g });
      if (g.phase === 'run') st.rail = { integ: g.p };
      const rq = g.phase === 'run' ? [{ kind: 'integ', title: D.queue.integ.title, state: 'run', f: g.p, line: `${Math.floor(g.p * 100)}%  ·  ${(40 + 2 * Math.sin(t)).toFixed(0)} MB/s` }] : [];
      st.q = { f: g.phase === 'run' ? g.p : 1, jobs: rq.length ? rq : [{ kind: 'integ', title: D.queue.integ.title, state: 'done', f: 1, line: '3 need attention', barK: 0 }] };
      st.qOpen = false;
      // run -> results crossfade, results -> run (Check Again) crossfade
      if (t >= 6.6 && t < 7.0) st.detailFade = t < 6.75 ? `opacity:${f3(1 - seg(t, 6.6, 0.15))}` : `opacity:${f3(E.out(seg(t, 6.75, 0.25)))}`;
      if (t >= 13.3) st.detailFade = t < 13.42 ? `opacity:${f3(1 - seg(t, 13.3, 0.12))}` : `opacity:${f3(E.out(seg(t, 13.42, 0.4)))}`;
      st.pressed = press(t, presses);
      const c = cursor(t, P0(), kfs);
      const a = t < 7.3 ? 0 : Math.min(seg(t, 7.3, 0.3), 1);
      return { st, cursor: { x: c[0], y: c[1], k: pressK(t, presses), a: t >= 13.6 ? 1 - seg(t, 13.6, 0.3) : a } };
    };
    return sc;
  };
  const f3 = n => n.toFixed(3);

  // ---------------------------------------------------------------- queue
  // Three jobs: a copy to Footage SSD, an integrity check on the NAS, a duplicate search. The first two run side by side
  // (no drive in common); the search waits for the copy's drives, then starts. The Dock icon's bar fills with the queue.
  S.queue = function () {
    const sc = Object.assign(TOOL(), { dur: 12 });
    const frame = function (t) {
      const Q = D.queue, P0 = local(sc, 600, 560);
      const A0 = 0.95, A1 = 6.9, B0 = 3.0, B1 = 11.0, C0 = 5.25, C1 = 10.6;   // clip time is compressed: real jobs take minutes to hours
      const jA = qjob(t, { kind: 'copy', title: Q.ssd.title, detail: Q.ssd.detail, at: A0, r0: A0, r1: A1, b: 148.6, summary: Q.ssd.summary, ease: x => x, runLine: F => `${Math.floor(F * 100)}%  ·  ${Math.round(395 + 15 * Math.sin(t * 2.3))} MB/s  ·  about ${Math.max(1, Math.ceil((1 - F) * 7))} min left` });
      const jB = qjob(t, { kind: 'integ', title: Q.integ.title, detail: Q.integ.detail, at: B0, r0: B0, r1: B1, b: 300, summary: '3 need attention', ease: x => x, runLine: F => `${Math.floor(F * 100)}%  ·  ${Math.round(41 + 2 * Math.sin(t * 1.7))} MB/s  ·  ${etaText(Math.ceil((1 - F) * 140))}` });
      const C0run = A1 + 0.25;
      const jC = qjob(t, { kind: 'dups', title: Q.dups.title, detail: Q.dups.detail, at: C0, r0: C0run, r1: C1, b: 60, summary: '14 folder matches  ·  412.6 GB to free', ease: x => x, runLine: F => `${F < 0.3 ? 'Reading maps' : 'Comparing files'}  ${Math.floor(F * 100)}%` });
      const q = qstate(t, [jA, jB, jC]);
      const mb = (jA.state === 'run' ? 395 : 0) + (jB.state === 'run' ? 41 : 0) + (jC.state === 'run' ? 180 : 0);
      // time left for the whole queue: each job's own; the copy and the check overlap, the search waits for the copy's drives
      const own = (j, m) => j.at != null && t < j.at ? 0 : j.state === 'run' ? (1 - j.f) * m : j.state === 'wait' ? m : 0;
      const leftA = own(jA, 7), leftC = t < C0 ? 0 : jC.state === 'wait' ? leftA + 3 : own(jC, 3);
      q.status = q.busy ? qStatus(q, mb, etaText(Math.ceil(Math.max(leftA, own(jB, 140), leftC)))) : '';
      // pages: Copy & Verify (setup -> the running copy) -> Integrity (setup -> running) -> Duplicates (waiting -> running)
      const busy = q.busy;
      const CD = Q.ssd.data;
      const copySt = t < A0 + 0.12 ? cset({ copy: { phase: 'setup', busy: false, data: CD } }) : crun(0, { copy: { phase: 'run', tf: seg(t, A0, A1 - A0) * 0.999, job: Q.ssd, data: CD } });
      if (t >= A1) copySt.copy = { phase: 'done', k: 1, job: Q.ssd, data: CD };
      const integSetup = { drive: 'mac', view: 'integ', integ: { phase: 'setup' }, qBusy: true };
      const pB = jB.f;
      const integRun = { drive: 'mac', view: 'integ', integ: { phase: 'run', p: pB * 0.999, files: Math.round(1284 * pB), cur: Math.floor(t / 0.62), curF: (t / 0.62) % 1, rows: D.integ.good.slice(0, Math.min(D.integ.good.length, 4 + Math.floor(Math.max(0, t - B0) / 0.45))).map(([s, n, f, fmt, size, v]) => ({ st: s, n, folder: f, fmt, size, v })), problems: 0 } };
      const dupWait = { drive: 'mac', view: 'dups', qBusy: true, dups: jC.state === 'wait' ? { waiting: true } : {}, lookIn: [['mac', true, '2h ago'], ['ssd', true, 'saved yesterday'], ['nas', false, 'saved 3 days ago'], ['fold', true, '2h ago']] };
      const views = [{ at: 0, st: copySt }, { at: A0 + 0.12, st: copySt }, { at: 2.27, st: integSetup }, { at: B0 + 0.12, st: integRun }, { at: 4.52, st: dupWait }];
      const st = view(t, views);
      if (st.view === 'dups') {
        st.qBusy = q.busy;
        st.dups = jC.state === 'wait' ? { waiting: true } : jC.state === 'run' ? { finding: jC.f } : { found: true, tau: t - C1 };
        if (t < C0 + 0.12) st.dups = {};
      }
      st.q = q;
      st.rail = {};
      if (jA.state === 'run') st.rail.copy = jA.f;
      if (jB.state === 'run') st.rail.integ = jB.f;
      if (jC.state === 'run') st.rail.dups = jC.f;
      const kfs = [
        { t: 0.8, d: 0.75, p: pt(sc, 'QC0', cset({ copy: { phase: 'setup', data: Q.ssd.data }, q: qstate(0.5, [jA]) }), 'btn-start', 0.85, 0.62), e: Stow.bezier(0.1, 0.8, 0.3, 0.95) },
        { t: 2.1, d: 0.75, p: pt(sc, 'QC1', copySt, 'rail-integ', 0.78, 0.42) },
        { t: 2.95, d: 0.6, p: pt(sc, 'QI0', Object.assign({}, integSetup, { q }), 'btn-check', 0.85, 0.62) },
        { t: 4.35, d: 0.75, p: pt(sc, 'QI1', integRun, 'rail-dups', 0.3, 0.5) },
        { t: 5.15, d: 0.65, p: pt(sc, 'QD0', Object.assign({}, dupWait, { dups: {}, q }), 'btn-find', 0.85, 0.62) },
        { t: 6.4, d: 0.8, p: local(sc, 560, 520) }
      ];
      const presses = [{ id: 'btn-start', at: 0.9 }, { id: 'rail-integ', at: 2.15 }, { id: 'btn-check', at: 3.0 }, { id: 'rail-dups', at: 4.4 }, { id: 'btn-find', at: 5.2 }];
      st.pressed = press(t, presses);
      // reset at the loop point under a fade of the window body
      if (t > 11.55) st.bodyAlpha = 1 - seg(t, 11.55, 0.4);
      const c = cursor(t, P0, kfs);
      const ca = Math.min(seg(t, 0.05, 0.3), 1 - seg(t, 10.9, 0.4));
      // the Dock: the app icon with the queue's bar along its bottom (DockProgress)
      const dk = 1;
      const dockF = q.busy ? q.f : t >= A0 ? 1 : 0;
      const over = `<div class="dock" style="right:84px;bottom:16px"><span class="dic"><img src="${D.icon512}" width="96" height="96" alt="">` +
        (q.busy || (t >= A0 && t < 11.45) ? `<span class="dtrk"><i style="width:${(Math.max(0.1, dockF) * 96.4).toFixed(2)}%"></i></span>` : '') + `</span><div class="ddot"></div></div>`;
      return { st, over, cursor: { x: c[0], y: c[1], k: pressK(t, presses), a: ca } };
    };
    // loop: the finished page fades out, the opening page (empty queue) fades back in
    sc.frame = t => { if (t < 11.8) return frame(t); const f = frame(0); f.st.bodyAlpha = E.out(seg(t, 11.8, 0.2)); f.cursor.a = 0; return f; };
    return sc;
  };

  // ---------------------------------------------------------------- hero
  S.hero = function () {
    const sc = { w: 1920, h: 1080, dur: 22, win: { x: 0, y: 0, s: 1920 / 1491 }, L: { W: 1491, H: 838 } };
    const base = { drive: 'mac', view: 'map', pills: ['Scanned just now', '1.4M files'] };
    const R = Object.assign({}, base, { path: [] }), U = Object.assign({}, base, { path: ['Users'] }), A = Object.assign({}, base, { path: ['Users', 'alex'] });
    const Ac = Object.assign({}, A, { coll: { count: 3, size: 19.2, items: [], show: 1 } });
    const CSET = cset();
    sc.frame = function (t) {
      const out = { over: '' };
      if (t < 2.3) {
        const ex = 1 - E.out(seg(t, 1.8, 0.4));
        const lines = C.copy.hook.map((l, i) => { const k = E.arrive(seg(t, 0.25 + i * 0.13, 0.8)); return `<div class="tl"><span style="transform:translateY(${((1 - k) * 105).toFixed(2)}%)">${l}</span></div>`; }).join('');
        out.over += `<div class="title" style="font-size:124px;opacity:${ex.toFixed(3)};transform:translateY(${((1 - ex) * -24).toFixed(2)}px)">${lines}</div>`;
      }
      // end card: the window (Copy & Verify, all verified) steps back to the right, the name arrives on the left
      const END = 19.7, kend = E.io(seg(t, END, 0.9));
      if (t >= END + 0.25) {
        const ex = 1 - seg(t, 21.55, 0.36), k = i => E.arrive(seg(t, END + 0.35 + i * 0.11, 0.8));
        const row = (i, html) => `<div style="opacity:${(Math.min(1, k(i) * 1.5) * ex).toFixed(3)};transform:translateY(${((1 - k(i)) * 30).toFixed(2)}px)">${html}</div>`;
        out.over += `<div class="endc">` + row(0, `<img src="${C.brand.icon}" width="150" height="150" alt="">`) + row(1, `<div class="e-n">${C.copy.end.name}</div>`) + row(2, `<div class="e-l">${C.copy.end.line}</div>`) + `</div>`;
      }
      if (t >= 2.2) {
        const kin = E.arrive(seg(t, 2.25, 1.0)), kout = E.io(seg(t, 21.4, 0.6));
        out.win = { x: 800 * kend, y: (1 - kin) * sc.h + 236 * kend + kout * sc.h, s: lerp(sc.win.s, 1.15, kend) };
        out.framed = t >= END;
        const s0 = 3.0, s1 = 5.0;
        const tf = seg(t, 16.55, 2.35), run = crun(tf);
        const st = view(t, [{ at: 0, st: scanState({ drive: 'mac' }, t, s0, s1) }, { at: 5.12, st: R, sweep: 1.0 }, { at: 7.32, st: U, kind: 'split', sweep: 0.6 }, { at: 8.37, st: A, kind: 'split', sweep: 0.85 },
          { at: 15.32, st: CSET }, { at: 16.42, st: run }, { at: 19.0, st: cdone(E.arrive(seg(t, 19.08, 0.5))) }]);
        if (st.i === 5) { st.rail = { copy: tf }; st.q = { f: tf, jobs: [{ kind: 'copy', title: D.queue.copy.title, state: 'run', f: tf, line: '' }] }; st.qOpen = false; }
        if (st.i === 6) { st.q = { f: 1, jobs: [{ kind: 'copy', title: D.queue.copy.title, state: 'done', f: 1, line: '1,204 files verified' }] }; st.qOpen = false; }
        Object.assign(st, st.i === 1 ? hover(t, [{ i: 0, a: 6.45, b: 7.6 }]) : st.i === 2 ? hover(t, [{ i: 0, a: 7.9, b: 8.6 }]) : st.i === 3 ? hover(t, [{ i: 1, a: 9.5, b: 10.35 }, { i: 6, a: 10.85, b: 11.5, row: 1 }, { i: 8, a: 11.65, b: 12.2, row: 1 }, { i: 9, a: 12.35, b: 13.3, row: 1 }]) : {});
        const start = [1560, 1200];
        const kfs = [
          { t: 6.5, d: 0.95, p: slicePt(sc, 'R', R, 0), e: Stow.bezier(0.1, 0.8, 0.3, 0.95) },
          { t: 9.5, d: 0.7, p: slicePt(sc, 'A', A, 1) },
          { t: 11.0, d: 0.7, p: pt(sc, 'A', A, 'col-6', 0.62, 0.66) },
          { t: 11.8, d: 0.45, p: pt(sc, 'A', A, 'col-8', 0.62, 0.66) },
          { t: 12.5, d: 0.45, p: pt(sc, 'A', A, 'col-9', 0.62, 0.66) },
          { t: 13.75, d: 0.8, p: pt(sc, 'Ac', Ac, 'btn-trash', 0.84, 0.72) },
          { t: 15.15, d: 0.85, p: pt(sc, 'A', A, 'rail-copy', 0.78, 0.42) },
          { t: 16.25, d: 0.8, p: pt(sc, 'CSET', CSET, 'btn-start', 0.85, 0.62) }
        ];
        const presses = [{ id: 'slice', at: 7.2 }, { id: 'slice', at: 8.25 }, { id: 'col-6', at: 11.05 }, { id: 'col-8', at: 11.85 }, { id: 'col-9', at: 12.55 }, { id: 'btn-trash', at: 13.9 }, { id: 'rail-copy', at: 15.2 }, { id: 'btn-start', at: 16.3 }];
        if (st.i === 3) {
          st.collected = PICKS.filter((p, i) => t >= presses[2 + i].at + 0.1).map(p => p[1]);
          st.coll = coll(t, PICKS.map((p, i) => ({ at: presses[2 + i].at + 0.1, n: p[1], s: p[2] })), 14.25);
          st.rowGone = it => { const j = PICKS.findIndex(p => p[1] === it.n); return j < 0 ? 0 : E.io(seg(t, 14.02 + j * 0.06, 0.42)); };
        }
        st.pressed = press(t, presses);
        out.st = st;
        if (t >= 5.5 && t < 17.4) { const c = cursor(t, start, kfs); out.cursor = { x: c[0], y: c[1], k: pressK(t, presses), a: 1 - seg(t, 16.9, 0.3) }; }
      }
      return out;
    };
    return sc;
  };

  // --------------------------------------------------------------- stills
  S['still-hidden'] = function () { // root map, the "Hidden space" slice under the pointer
    const sc = Object.assign(PANE(), { dur: 1 });
    sc.frame = () => ({ st: { drive: 'mac', view: 'map', path: [], hot: 1, hk: 1, hotRow: 1, hotK: 1 } }); return sc;
  };
  S.og = function () {
    const sc = { w: 1200, h: 630, dur: 1, win: { x: 566, y: 60, s: 0.95 }, L: { W: 1200, H: 780 }, og: true };
    const st = { drive: 'mac', view: 'map', path: ['Users', 'alex'], hot: 1, hk: 1, hotRow: 1, hotK: 1 };
    sc.frame = () => ({ st, over: `<div class="ogc"><img src="${C.brand.icon}" width="92" height="92" alt=""><div class="og-n">Stowmap</div><div class="og-t">${C.copy.og.title.join('<br>')}</div><div class="og-s">${C.copy.og.sub}</div></div>` });
    return sc;
  };

  window.Scenes = {
    init(campaign, elements) {
      C = campaign; els = elements;
      D = { vols: C.data.vols, groups: C.data.groups, copy: C.data.copy, dups: C.data.dups, queue: C.data.queue, integ: C.data.integ, icon: '../../assets/img/icon-128.png', icon512: C.brand.icon,
        node(drive, path) { const n = C.data.nodes[drive + ':' + path.join('/')]; const items = n.items.map(x => Object.assign({}, x)); return { name: n.name, items, total: items.reduce((a, b) => a + b.s, 0) }; } };
      return D;
    },
    make(name) { return S[name](); }
  };
})();
