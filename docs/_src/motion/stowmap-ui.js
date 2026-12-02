// Stowmap faux UI for the site's stills and videos.
// A JavaScript port of design/build.py (the app's interface design). Markup and class names match
// design/interface.html, and the styles are design/interface.css copied verbatim (interface.css here).
// appHTML(state) is a pure function: no timers, no randomness. Every frame is a function of the state.
(function () {
  const PAL = ['#8C5CFF', '#40D9FF', '#FF7366', '#FFC74D', '#59EBA6', '#FF8CB3', '#4DBFFF', '#B380FF', '#FFD94D', '#73F2B3'];
  const REST = 'rgba(255,255,255,.22)';
  const KICON = { folder: 'folder', video: 'film-strip', small: 'files', hidden: 'eye-slash' };
  const clamp = (x, a = 0, b = 1) => Math.max(a, Math.min(b, x));
  const lerp = (a, b, k) => a + (b - a) * k;

  function bezier(x1, y1, x2, y2) {
    const cx = 3 * x1, bx = 3 * (x2 - x1) - cx, ax = 1 - cx - bx, cy = 3 * y1, by = 3 * (y2 - y1) - cy, ay = 1 - cy - by;
    return function (x) {
      x = clamp(x); let t = x;
      for (let i = 0; i < 8; i++) { const f = ((ax * t + bx) * t + cx) * t - x, d = (3 * ax * t + 2 * bx) * t + cx; if (Math.abs(d) < 1e-6) break; t -= f / d; }
      t = clamp(t); return ((ay * t + by) * t + cy) * t;
    };
  }
  const E = { travel: bezier(0.45, 0, 0.1, 1), arrive: bezier(0.25, 0.8, 0.25, 1), io: bezier(0.65, 0, 0.1, 1), out: x => 1 - Math.pow(1 - clamp(x), 3) };

  const icon = (n, cls = '', extra = '') => `<svg class="i ${cls}" viewBox="0 0 256 256" aria-hidden="true" ${extra}>${window.ICONS[n] || ''}</svg>`;
  const esc = s => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;');
  const gb = v => v >= 1000 ? (v / 1000).toFixed(2) + ' TB' : v >= 1 ? v.toFixed(1) + ' GB' : Math.round(v * 1000) + ' MB';
  const pct = f => f < 0.1 ? (f * 100).toFixed(1) + '%' : Math.round(f * 100) + '%';
  const int = n => Math.round(n).toLocaleString('en-US');
  const f2 = n => n.toFixed(2), f3 = n => n.toFixed(3);

  // slices drawn in the donut: top nine items in palette order, the rest merged
  function slices(items) {
    const top = items.slice(0, 9), rest = items.slice(9);
    const out = top.map((it, i) => ({ v: it.s, col: PAL[i] }));
    if (rest.length) out.push({ v: rest.reduce((a, b) => a + b.s, 0), col: REST });
    return out;
  }
  // same geometry as build.py donut(): clockwise from 12 o'clock, 1.4 degree gaps, hovered slice grows 8px
  function donut(items, o) {
    const size = o.size || 320, thick = o.thick || 54, c = size / 2, reveal = o.reveal == null ? 1 : o.reveal;
    const total = items.reduce((a, b) => a + b.v, 0), hk = o.hk || 0;
    let a = 0, out = `<svg class="donut" data-id="donut" width="${size}" height="${size}" viewBox="0 0 ${size} ${size}">`;
    items.forEach((it, idx) => {
      const span = it.v / total * 360 * reveal, g = span > 3 ? 0.7 : 0, a0 = a + g, a1 = a + span - g; a += span;
      if (span < 0.05) return;
      const hot = idx === o.hot, ro = c - 8 + (hot ? 8 * hk : 0), ri = c - 8 - thick;
      const P = (r, ang) => { const t = (ang - 90) * Math.PI / 180; return [c + r * Math.cos(t), c + r * Math.sin(t)]; };
      const [x0, y0] = P(ro, a0), [x1, y1] = P(ro, a1), [x2, y2] = P(ri, a1), [x3, y3] = P(ri, a0), large = (a1 - a0) > 180 ? 1 : 0;
      const op = o.hot == null || hot ? 1 : 1 - 0.45 * hk;
      const glow = hot && hk > 0.01 ? ` style="filter:drop-shadow(0 0 7px rgba(64,217,255,${f3(0.55 * hk)}))"` : '';
      out += `<path d="M${f2(x0)} ${f2(y0)}A${f2(ro)} ${f2(ro)} 0 ${large} 1 ${f2(x1)} ${f2(y1)}L${f2(x2)} ${f2(y2)}A${ri} ${ri} 0 ${large} 0 ${f2(x3)} ${f2(y3)}Z" fill="${it.col}" opacity="${f3(op)}"${glow}/>`;
    });
    return out + '</svg>';
  }
  function sliceMid(items, i, size = 320, thick = 54) {
    const total = items.reduce((a, b) => a + b.v, 0); let a = 0;
    for (let j = 0; j < i; j++) a += items[j].v / total * 360;
    const m = (a + items[i].v / total * 180 - 90) * Math.PI / 180, rm = size / 2 - 8 - thick / 2;
    return [size / 2 + rm * Math.cos(m), size / 2 + rm * Math.sin(m)];
  }

  const DRV = { mac: '#40D9FF', ssd: '#B380FF', arc: '#FFC74D', nas: '#59EBA6', fold: '#FF8CB3' };
  const badge = (D, k) => `<span class="badge"><i style="color:${DRV[k]}">${icon(D.vols[k].icon)}</i>${esc(D.vols[k].name)}</span>`;
  const tile = (D, k) => `<div class="vic" style="color:${DRV[k]}">${icon(D.vols[k].icon)}</div>`;
  const loc = (D, k, path) => `<span class="loc">${badge(D, k)}<small>${esc(path)}</small></span>`;
  // The drive sidebar (Disk Map only): brand, search, drive groups, footer. The window buttons live in the rail.
  function sidebar(st, D) {
    let h = `<aside class="side"><div class="brand"><img src="${D.icon}" alt=""><span>Stowmap</span></div>` +
      `<div class="sbox">${icon('magnifying-glass')}<span class="q">Search all drives</span><kbd>⌘F</kbd></div><div class="vols">`;
    for (const [title, keys] of D.groups) {
      h += `<div class="grp">${title}</div>`;
      for (const k of keys) {
        const v = D.vols[k], on = !st.sel && st.drive === k ? ' on' : '';
        const scanned = st.scanned && st.scanned[k] != null ? st.scanned[k] : v.scanned;
        const scanning = st.scanning === k;
        const state = scanning ? `<span class="spin" style="transform:rotate(${f2((st.spin || 0) % 360)}deg)"></span>` : scanned ? icon('check-circle', 'ok') : '';
        const col = (v.frac || 0) > 0.92 ? '#FF6666' : (v.frac || 0) > 0.82 ? '#FFBF40' : '#40D9FF';
        let meter = v.frac ? `<div class="meter"><i style="width:${Math.round(v.frac * 100)}%;background:${col}"></i></div>` : '', sub = `<div class="vs">${esc(v.sub)}</div>`;
        if (scanning) {
          const n = v.fileCount * st.scan.p, files = n >= 1e6 ? (n / 1e6).toFixed(1) + 'M' : Math.round(n / 1000) + 'K';
          meter = `<div class="meter scan"><i style="width:${f2(st.scan.p * 100)}%"></i></div>`;
          sub = `<div class="vs cy">Scanning ${Math.round(st.scan.p * 100)}% · ${files} files</div>`;
        }
        h += `<div class="vol${on}" data-id="vol-${k}"${st.pressed === 'vol-' + k ? ' style="background:rgba(255,255,255,.14)"' : ''}><div class="vic">${icon(v.icon)}</div><div class="vtx"><div class="vn"><span>${esc(v.name)}</span>${state}</div>${meter}${sub}</div></div>`;
      }
    }
    return h + `</div><div class="sfoot"><button class="quiet scanall">${icon('hard-drives')}Scan All Drives</button><div class="sfr"><button class="quiet">${icon('folder-plus')}Scan a Folder…</button>${icon('gear-six', 'gear')}</div></div></aside>`;
  }
  function header(st, D) {
    const v = D.vols[st.drive];
    const pills = st.pills || (st.view === 'map' ? ['Scanned 2m ago', v.files] : null);
    const right = pills ? `<span class="pill g"><i></i>${pills[0]}</span><span class="pill c"><i></i>${pills[1]}</span><button class="quiet cy">${icon('eye')}Hidden</button>${icon('dots-three-circle', 'more')}<button class="quiet">${icon('arrow-clockwise')}Rescan</button>` : '';
    const col = v.frac > 0.92 ? '#FF6666' : '#40D9FF';
    return `<div class="head"><div class="ht"><div class="h1">${esc(v.name)}</div><div class="hs">${esc(v.head)}</div></div><div class="hr" style="opacity:${f3(st.pillAlpha == null ? 1 : st.pillAlpha)}">${right}</div></div><div class="meter big"><i style="width:${Math.round(v.frac * 100)}%;background:${col}"></i></div>`;
  }
  function tabs(active) {
    const t = [['Map', 'chart-donut'], ['Tree', 'tree-structure'], ['File Types', 'stack'], ['Largest Files', 'ranking']];
    return '<div class="tabs">' + t.map(([n, ic], i) => `<div class="tab${i === active ? ' on' : ''}">${icon(ic)}${n}</div>`).join('') + '</div>';
  }
  function crumbs(st, parts) {
    let h = `<div class="crumbs"><span class="ib">${icon('caret-up')}</span>`;
    parts.forEach((p, i) => { if (i) h += icon('caret-right', 'sep'); h += `<span data-id="crumb-${i}" class="${i === parts.length - 1 ? 'cur' : ''}"${st.pressed === 'crumb-' + i ? ' style="color:#fff"' : ''}>${esc(p)}</span>`; });
    return h + `<span class="grow"></span><span class="ib">${icon('folder')}</span></div>`;
  }
  const COLL_H = 54;
  function collector(st) {
    const c = st.coll; if (!c || c.show <= 0.001) return '';
    const chips = c.items.map(it => `<span class="chip" style="opacity:${f3(it.k)};transform:translateY(${f2((1 - it.k) * -8)}px)">${esc(it.n)}<em>${it.e || gb(it.s)}</em>${icon('x', 'x')}</span>`).join('');
    const pressed = st.pressed === 'btn-trash' ? ';background:rgba(255,102,102,.22)' : '';
    return `<div style="height:${f2(c.show * COLL_H)}px;margin-top:${f2(-14 * (1 - c.show))}px;opacity:${f3(clamp(c.show * 1.4))};flex:none"><div class="card coll" data-id="coll" style="height:${COLL_H}px">${icon('tray', 'tray')}<div class="ct"><small>Collector</small><b class="num">${c.count} ${c.count === 1 ? 'item' : 'items'}  ·  ${c.size.toFixed(1)} GB</b></div>` +
      `<div class="chips">${chips}</div><button class="quiet">Clear</button><button class="quiet red" data-id="btn-trash" style="flex:none${pressed}">${icon('trash')}Move to Trash</button></div></div>`;
  }
  function rows(st, items, total) {
    const first = items[0].s / total;
    return items.map((it, i) => {
      const col = i < 9 ? PAL[i] : REST, f = it.s / total, kind = it.k || 'folder', hid = !!it.h;
      const tint = kind === 'folder' && !hid ? '#4DBFFF' : kind === 'video' ? '#8C5CFF' : 'rgba(255,255,255,.55)';
      const tag = hid ? `<span class="tag">${icon('eye-slash')}</span>` : '';
      const coll = (st.collected || []).includes(it.n);
      const hot = st.hotRow === i ? (st.hotK == null ? 1 : st.hotK) : 0;
      const k = st.rowReveal ? st.rowReveal(i) : 1, gone = st.rowGone ? st.rowGone(it) : 0;
      const prs = st.pressed === 'col-' + i;
      let acts;
      if (kind === 'small' || kind === 'hidden') acts = `<span class="ib none"></span>` + (kind === 'small' ? `<span class="ib">${icon('folder')}</span>` : `<span class="ib none"></span>`);
      else acts = (coll ? `<span class="ib amber" data-id="col-${i}">${icon('tray')}</span>` : `<span class="ib" data-id="col-${i}" style="background:rgba(255,255,255,${f3((prs ? 0.18 : 0.06) * hot)});color:rgba(255,255,255,${f3(0.55 * hot)})">${icon('tray-arrow-down')}</span>`) + `<span class="ib">${icon(kind === 'folder' ? 'folder' : 'magnifying-glass')}</span>`;
      const chev = kind === 'folder' ? icon('caret-right', 'chev') : '<span class="chev"></span>';
      const sty = `opacity:${f3(k * Math.pow(1 - gone, 2.5))};transform:translateY(${f2((1 - k) * 8)}px);` + (gone > 0 ? `height:${f2(40 * (1 - gone))}px;padding-top:${f2(8 * (1 - gone))}px;padding-bottom:${f2(8 * (1 - gone))}px;margin-top:${f2(-2 * gone)}px;overflow:hidden;` : '') + (hot > 0 ? `background:rgba(255,255,255,${f3(0.08 * hot)});` : '');
      return `<div class="row${hid ? ' hid' : ''}" data-id="row-${i}" style="${sty}flex:none"><i class="dot" style="background:${col}"></i><span class="ric" style="color:${tint}">${icon(KICON[kind] || 'folder')}</span><span class="rn"><span>${esc(it.n)}</span>${tag}</span>` +
        `<div class="meter"><i style="width:${Math.max(2, Math.round(f * 100 / first * k))}%;background:${col}"></i></div><span class="rs">${gb(it.s)}</span><span class="rp">${pct(f)}</span>${acts}${chev}</div>`;
    }).join('');
  }
  function mapBody(st, D) {
    const node = D.node(st.drive, st.path || []), items = node.items, total = node.total, sl = slices(items);
    const hot = st.hot, hk = st.hk || 0;
    let center;
    if (hot != null && hk > 0.5) { const it = hot < 9 ? items[hot] : { n: 'Everything else', s: sl[9].v }; center = `<div class="cl" style="color:${sl[hot].col}">${esc(it.n)}</div><div class="cv">${gb(it.s)}</div><div class="cs">${pct(it.s / total)} of this folder</div>`; }
    else center = `<div class="cl dim">${esc(node.name)}</div><div class="cv">${gb(total)}</div><div class="cs">${items.length} ${items.length === 1 ? 'item' : 'items'}</div>`;
    const ca = st.centerAlpha == null ? 1 : st.centerAlpha;
    return `<div class="card dcard">${donut(sl, { size: st.L.donut || 320, hot, hk, reveal: st.reveal })}<div class="center" style="opacity:${f3(ca)}">${center}</div></div><div class="card list">${rows(st, items, total)}</div>`;
  }
  let rid = 0;
  function ring(frac, label, sub, sweep) {
    const r = 83, c = 95, L = 2 * Math.PI * r, gid = 'rg' + (++rid);
    const sp = sweep == null ? '' : `<circle cx="${c}" cy="${c}" r="${r + 13}" fill="none" stroke="#40D9FF" stroke-width="3" stroke-linecap="round" stroke-dasharray="${(2 * Math.PI * (r + 13) * 0.18).toFixed(1)} 999" transform="rotate(${f2(sweep)} ${c} ${c})"/>`;
    return `<div class="ringw"><svg width="216" height="216" viewBox="-13 -13 216 216"><defs><linearGradient id="${gid}" x1="0" y1="0" x2="1" y2="1"><stop stop-color="#8C5CFF"/><stop offset="1" stop-color="#40D9FF"/></linearGradient></defs>` +
      `<circle cx="${c}" cy="${c}" r="${r}" fill="none" stroke="rgba(255,255,255,.08)" stroke-width="13"/>` +
      (frac > 0.004 ? `<circle cx="${c}" cy="${c}" r="${r}" fill="none" stroke="url(#${gid})" stroke-width="13" stroke-linecap="round" stroke-dasharray="${(L * frac).toFixed(1)} ${L.toFixed(1)}" transform="rotate(-90 ${c} ${c})"/>` : '') +
      `${sp}</svg><div class="center"><div class="cv num">${label}</div><div class="cs">${sub}</div></div></div>`;
  }
  const facts = (title, list) => `<div class="ctitle">${title}</div>` + list.map(([k, v]) => `<div class="fact"><span>${k}</span><b>${v}</b></div>`).join('');
  function scanBody(st, D) {
    const v = D.vols[st.drive], s = st.scan, paths = v.paths, n = paths.length, off = Math.floor(s.p * v.ticks);
    const el = Math.floor(s.p * v.elapsed), mm = Math.floor(el / 60), ss = String(el % 60).padStart(2, '0');
    const left = `<div class="card hero">${ring(s.p, gb(v.used * s.p), 'mapped', 205 + s.t * 300)}<div class="it">Mapping ${esc(v.name)}</div><div class="ip">You can keep working. Other drives can scan at the same time.</div><button class="quiet">Cancel</button></div>`;
    let tick = ''; for (let i = 0; i < 6; i++) tick += `<div class="tk" style="opacity:${(1 - i * 0.15).toFixed(2)}">${esc(paths[(off + n * 100 - i) % n])}</div>`;
    const right = `<div class="card list plain">` + facts('This scan', [['Mapped so far', gb(v.used * s.p)], ['Files', int(v.fileCount * s.p)], ['Progress', Math.round(s.p * 100) + '%'], ['Elapsed', mm + ':' + ss], ['Folders without access', '0']]) + `<div class="ctitle gap">Reading now</div>${tick}</div>`;
    return left + right;
  }
  function idleBody(st, D) {
    const v = D.vols[st.drive], pr = st.pressed === 'btn-scan' ? ';filter:brightness(.88)' : '';
    const left = `<div class="card hero">${ring(v.frac, Math.round(v.frac * 100) + '%', 'used')}<div class="it">See what's filling ${esc(v.name)}</div><div class="ip">Stowmap reads every folder, hidden ones included, and draws the result as a map you can click through.</div><button class="glow" data-id="btn-scan" style="flex:none${pr}">${icon('magnifying-glass')}Scan ${esc(v.name)}</button></div>`;
    const gets = [['chart-donut', 'Map', 'The biggest folders as slices. Click one to go inside.'], ['tree-structure', 'Tree', 'Every folder as an outline, with search.'], ['stack', 'File Types', 'Space by kind and by extension.'], ['ranking', 'Largest Files', 'The 250 biggest files on the drive.']];
    const right = `<div class="card list plain">` + facts('This drive', v.facts) + `<div class="ctitle gap">What you get</div>` + gets.map(([ic, t, d]) => `<div class="get"><span class="gi">${icon(ic)}</span><span><b>${t}</b><small>${d}</small></span></div>`).join('') + `</div>`;
    return left + right;
  }

  // ---------- Tool pages: Duplicates, Copy & Verify, Integrity. They use the full width beside the rail. ----------
  const seg = (items, active, cls = '') => `<div class="seg ${cls}">` + items.map((n, i) => `<span class="${i === active ? 'on' : ''}">${n}</span>`).join('') + '</div>';
  const pr = (st, id, css) => st.pressed === id ? css : '';
  const xbtn = `<span class="ib hx">${icon('x')}</span>`;
  const toolHead = (title, sub, right) => `<div class="head"><div class="ht"><div class="h1">${title}</div><div class="hs">${sub}</div></div><div class="hr">${right || ''}${xbtn}</div></div>`;
  const hash32 = i => { let x = (i + 1) * 2654435761 >>> 0; x ^= x >>> 15; x = Math.imul(x, 2246822519) >>> 0; x ^= x >>> 13; x = Math.imul(x, 3266489917) >>> 0; return (x ^ (x >>> 16)) >>> 0; };
  const fileAt = j => ({ n: `A00${3 + Math.floor(j / 14)}_C${String(j % 14 + 1).padStart(3, '0')}_1107KT.braw`, p: `11 Lakeshore Wedding/A-Cam/Card 0${3 + Math.floor(j / 14)}`, s: 3 + (hash32(j) % 92) / 10, h: hash32(j * 7 + 3).toString(16).padStart(8, '0') });
  const pctS = f => Math.floor(clamp(f) * 100) + '%';

  // ---- rail: STORAGE (Disk Map, with Duplicates under it) and FILE TOOLS (Copy & Verify, Proxies, Integrity, Test Drive; 1.7)
  // st.rail = { map|dups|copy|proxies|integ|drive: fraction } for the items that are busy
  function railRing(f, size, r, sel) {
    const L = 2 * Math.PI * r, c = size / 2;
    return `<svg class="rring" width="${size}" height="${size}" viewBox="0 0 ${size} ${size}"><circle cx="${c}" cy="${c}" r="${r}" fill="none" stroke="rgba(255,255,255,.15)" stroke-width="2.5"/>` +
      `<circle cx="${c}" cy="${c}" r="${r}" fill="none" stroke="${sel ? '#fff' : '#40D9FF'}" stroke-width="2.5" stroke-linecap="round" stroke-dasharray="${f2(L * Math.max(0.03, clamp(f)))} ${f2(L)}" transform="rotate(-90 ${c} ${c})"/></svg>`;
  }
  function rail(st) {
    const sel = st.view === 'copy' ? 'copy' : st.view === 'dups' ? 'dups' : st.view === 'integ' ? 'integ' : 'map', busy = st.rail || {};
    const item = (k, label, ic) => {
      const on = sel === k, b = busy[k], p = st.pressed === 'rail-' + k ? ' style="background:rgba(255,255,255,.14)"' : '';
      return `<div class="rit${on ? ' on' : ''}" data-id="rail-${k}"${p}><span class="rtile">${icon(ic)}${b != null ? railRing(b, 44, 20.75) : ''}</span><span class="rlab">${label}</span>${b != null ? `<span class="rpct">${pctS(b)}</span>` : ''}</div>`;
    };
    const sub = () => {
      const on = sel === 'dups', b = busy.dups, p = st.pressed === 'rail-dups' ? ' style="background:rgba(255,255,255,.14)"' : '';
      return `<div class="rsub${on ? ' on' : ''}" data-id="rail-dups"${p}><i class="rjoin"></i><span class="rtile">${icon('copy')}${b != null ? railRing(b, 36, 16.75) : ''}</span><span class="rst"><span class="rlab">Duplicates</span>${b != null ? `<span class="rpct">${pctS(b)}</span>` : ''}</span></div>`;
    };
    return `<nav class="rail"><div class="lights"><b></b><b></b><b></b></div><div class="rgl">Storage</div>${item('map', 'Disk Map', 'chart-pie-slice')}${sub()}` +
      `<div class="rgl gap">File tools</div>${item('copy', 'Copy &amp; Verify', 'tray-arrow-down')}${item('proxies', 'Proxies', 'film-slate')}${item('integ', 'Integrity', 'shield-check')}${item('drive', 'Test Drive', 'gauge')}</nav>`;
  }

  // ---- queue column (shared by Copy & Verify, Duplicates and Integrity)
  // q = { f, status, jobs: [{ title, line, state: 'run'|'wait'|'done', kind, f, sel, k, tone }] }
  const QSYM = { copy: 'arrow-circle-right', check: 'list-checks', integ: 'shield-check', dups: 'copy' };
  function queueCol(st) {
    const q = st.q, busy = q.jobs.some(j => j.state === 'run' || j.state === 'wait');
    const nRun = q.jobs.filter(j => j.state === 'run').length + q.jobs.filter(j => j.state === 'wait').length;
    let h = `<div class="card qcol" style="opacity:${f3(q.show == null ? 1 : q.show)}"><div class="qh"><span>Queue</span>${busy ? `<em class="num">${pctS(q.f)}</em>` : ''}<span class="grow"></span>` +
      (busy && nRun > 1 ? `<button class="quiet red sm">Stop All</button>` : !busy && q.jobs.length ? `<button class="quiet sm" data-id="q-clear">Clear</button>` : '') + `</div>`;
    if (busy) h += `<div class="meter qbar"><i style="width:${f2(clamp(q.f) * 100)}%"></i></div><div class="qst num">${q.status}</div>`;
    if (!q.jobs.length) h += `<div class="qempty">Jobs you start appear here. Jobs on separate drives run at the same time; jobs that share a drive or the network take turns.</div>`;
    h += `<div class="qlist">` + q.jobs.map(j => {
      const k = j.k == null ? 1 : j.k, sym = j.state === 'wait' ? 'clock' : j.state === 'done' ? 'check-circle' : QSYM[j.kind];
      const tint = j.state === 'wait' ? 'rgba(255,255,255,.55)' : j.state === 'done' ? '#59E699' : '#40D9FF';
      const barK = j.barK == null ? (j.state === 'run' ? 1 : 0) : j.barK;
      const bar = barK > 0.001 ? `<div class="meter qjb" style="height:${f2(4 * barK)}px;opacity:${f3(barK)};margin-bottom:${f2(5 * barK - 5)}px"><i style="width:${f2(clamp(j.f) * 100)}%"></i></div>` : '';
      return `<div class="qrow${j.sel ? ' on' : ''}" style="opacity:${f3(k)};transform:translateY(${f2((1 - k) * -10)}px)"><div class="qr1"><span style="color:${tint}">${icon(sym)}</span><span class="qt">${esc(j.title)}</span><span class="grow"></span>${j.state !== 'run' ? `<span class="qx">${icon('x')}</span>` : ''}</div>${bar}<div class="qline num">${j.line}</div></div>`;
    }).join('') + `</div></div>`;
    return h;
  }
  const qToggle = st => { const q = st.q, on = !!(q && st.qOpen !== false), busy = q && q.jobs.some(j => j.state !== 'done');
    return q ? `<button class="quiet${on ? ' cy' : ''}" data-id="q-toggle">${icon('sidebar-simple')}${busy && !on ? 'Queue ' + pctS(q.f) : 'Queue'}</button>` : ''; };
  const withQueue = (st, body) => `<div class="wq"><div class="wqm">${body}</div>${st.q && st.qOpen !== false ? queueCol(st) : ''}</div>`;
  const detailW = st => st.L.W - 105 - 44 - (st.q && st.qOpen !== false ? 278 : 0);

  // ---- Copy & Verify
  function copySetup(st, D) {
    const C = st.copy.data || D.copy;
    const src = C.sources.map(x => `<div class="crow"><span class="sic" style="color:#4DBFFF">${icon('folder')}</span><span class="fn"><b>${esc(x.n)}</b>${loc(D, C.from, x.p)}</span><span class="csz"><b>${gb(x.s)}</b><small>${x.c} files</small></span><span class="ib ghostx">${icon('x')}</span></div>`).join('');
    const left = `<div class="card pane"><div class="phead"><b>From</b><span>${C.sources.length} items  ·  ${C.total} GB</span><span class="grow"></span><button class="quiet sm">${icon('plus')}Add…</button></div>${src}<div class="drop">${icon('tray-arrow-down')}<span>Drop files or folders here</span></div></div>`;
    const dst = C.dests.map(d => `<div class="dest">${tile(D, d.k)}<div class="dtx"><div class="dl1"><b>${esc(D.vols[d.k].name)}</b><small>${esc(d.p)}</small></div><div class="meter two"><i style="width:${(d.used * 100).toFixed(1)}%"></i><i class="add" style="width:${Math.max(d.add * 100, 1.2).toFixed(1)}%"></i></div><div class="dl2"><span>${d.free}</span><span>${d.after}</span></div></div><span class="ib ghostx">${icon('x')}</span></div>`).join('');
    const right = `<div class="card pane"><div class="phead"><b>To</b><span>${C.dests.length} of 3 destinations</span></div><div class="dests">${dst}</div><div class="drop">${icon('plus-circle')}<span>Add Destination…</span><small>Up to three.</small></div></div>`;
    const menu = (l, v) => `<div class="opt"><small>${l}</small><button class="quiet">${v}${icon('caret-up-down', 'cd')}</button></div>`;
    const sw = (l, on) => `<div class="opt"><small>${l}</small><span class="sw${on ? ' on' : ''}"><i></i></span></div>`;
    const opts = `<div class="card opts">` + menu('Checksum', 'xxHash64') + menu('Verify', 'Destination') + menu('If a file exists', 'Skip') + sw('Hidden files', false) + sw('Checksum list', true) + `</div>`;
    const busy = st.copy.busy, lbl = busy ? icon('queue') + 'Add to Queue' : icon('arrow-circle-right') + 'Start Copy';
    const foot = `<div class="go"><div class="sum"><b>${C.files} files  ·  ${C.total} GB to ${C.dests.length} destination${C.dests.length > 1 ? 's' : ''}</b><span>Each file is written under a temporary name until it is complete.</span></div><button class="glow xl" data-id="btn-start" style="flex:none${pr(st, 'btn-start', ';filter:brightness(.88)')}">${lbl}</button></div>`;
    return `<div class="split">${left}${right}</div>` + opts + foot;
  }
  // SwiftUI SpeedGraph: guides at thirds, area cyan 40% -> violet 10% -> clear, 2 px line violet -> cyan, 7 px end dot
  function graph(vals, w, h, gid) {
    const top = Math.max(...vals, 1) * 1.15, n = vals.length;
    const pts = vals.map((v, i) => [i / Math.max(n - 1, 1) * w, h - v / top * (h - 4) - 2]);
    const line = smooth(pts.length > 1 ? pts : [[0, h - 2], [0.1, h - 2]]), [ex, ey] = pts[pts.length - 1] || [0, h - 2];
    return `<svg class="sgraph" width="${w}" height="${h}" viewBox="0 0 ${w} ${h}"><defs><linearGradient id="gl${gid}" gradientUnits="userSpaceOnUse" x1="0" x2="${w}" y1="0" y2="0"><stop stop-color="#8C5CFF"/><stop offset="1" stop-color="#40D9FF"/></linearGradient>` +
      `<linearGradient id="ga${gid}" x1="0" x2="0" y1="0" y2="1"><stop stop-color="#40D9FF" stop-opacity=".40"/><stop offset=".6" stop-color="#8C5CFF" stop-opacity=".10"/><stop offset="1" stop-color="#8C5CFF" stop-opacity="0"/></linearGradient></defs>` +
      [1, 2].map(i => `<line x1="0" x2="${w}" y1="${f2(h * i / 3)}" y2="${f2(h * i / 3)}" stroke="rgba(255,255,255,.05)"/>`).join('') +
      (pts.length > 1 ? `<path d="${line}L${f2(ex)} ${h}L0 ${h}Z" fill="url(#ga${gid})"/><path d="${line}" fill="none" stroke="url(#gl${gid})" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>` +
      `<circle cx="${f2(ex)}" cy="${f2(ey)}" r="6" fill="rgba(64,217,255,.25)"/><circle cx="${f2(ex)}" cy="${f2(ey)}" r="3.5" fill="#40D9FF"/>` : '') + `</svg>`;
  }
  function smooth(pts) {
    let d = `M${pts[0][0].toFixed(1)} ${pts[0][1].toFixed(1)}`;
    for (let i = 0; i < pts.length - 1; i++) {
      const p0 = pts[Math.max(i - 1, 0)], p1 = pts[i], p2 = pts[i + 1], p3 = pts[Math.min(i + 2, pts.length - 1)];
      d += `C${(p1[0] + (p2[0] - p0[0]) / 6).toFixed(1)} ${(p1[1] + (p2[1] - p0[1]) / 6).toFixed(1)} ${(p2[0] - (p3[0] - p1[0]) / 6).toFixed(1)} ${(p2[1] - (p3[1] - p1[1]) / 6).toFixed(1)} ${p2[0].toFixed(1)} ${p2[1].toFixed(1)}`;
    }
    return d;
  }
  const series = (fn, tf, N = 72) => { const v = []; const last = Math.max(tf, 0.004); for (let i = 0; i <= N; i++) { const x = i / N * last; v.push(fn(x)); } return v; };
  // sample speed curve (MB/s) over the whole job, x in 0..1: quick ramp, steady run, two small-file dips
  const speedAt = x => Math.max(0, 405 * (1 - Math.exp(-x * 30)) + 16 * Math.sin(x * 38) + 9 * Math.sin(x * 97 + 1) - 150 * Math.exp(-Math.pow((x - 0.3) / 0.03, 2)) - 95 * Math.exp(-Math.pow((x - 0.62) / 0.026, 2)));
  // the app's 200 pt ring: outer (13 wide) = this job, inner (6 wide) = the whole queue or files checked
  function ring200(outer, inner, center, gid, o = {}) {
    const ro = o.ro || 83.5, wo = o.wo || 13, ri = o.ri || 71, wi = o.wi || 6, Lo = 2 * Math.PI * ro, Li = 2 * Math.PI * ri;
    const arc = (r, w, L, f, col) => `<circle cx="100" cy="100" r="${r}" fill="none" stroke="${col}" stroke-width="${w}" stroke-linecap="round" stroke-dasharray="${f2(L * Math.max(0.002, clamp(f)))} ${f2(L)}" transform="rotate(-90 100 100)"/>`;
    return `<div class="r200"><svg width="200" height="200" viewBox="0 0 200 200"><defs><linearGradient id="rg${gid}" x1="0" y1="0" x2="1" y2="1"><stop stop-color="#8C5CFF"/><stop offset="1" stop-color="#40D9FF"/></linearGradient></defs>` +
      `<circle cx="100" cy="100" r="${ro}" fill="none" stroke="rgba(255,255,255,.07)" stroke-width="${wo}"/><circle cx="100" cy="100" r="${ri}" fill="none" stroke="rgba(255,255,255,.07)" stroke-width="${wi}"/>` +
      arc(ro, wo, Lo, outer, o.outerCol || `url(#rg${gid})`) + arc(ri, wi, Li, inner, '#59E699') + `</svg><div class="center">${center}</div></div>`;
  }
  const cell = (l, v, n) => `<div class="sc"><small>${l}</small><b>${v}</b><span>${n}</span></div>`;
  const mmss = s => Math.floor(s / 60) + ':' + String(Math.floor(s % 60)).padStart(2, '0');
  const SPLIT = 0.74;
  // st.copy = { phase: 'run', tf } with tf the fraction of the whole job (copy until SPLIT, then the rest of verifying)
  function copyRun(st, D) {
    const C = st.copy.data || D.copy, tf = clamp(st.copy.tf), copying = tf < SPLIT, qf = st.q ? st.q.f : tf;
    const cp = clamp(tf / SPLIT), vp = copying ? cp * 0.7 : lerp(0.7, 1, (tf - SPLIT) / (1 - SPLIT));
    const speed = Math.round(speedAt(tf)), files = Math.floor(C.filesN * cp), W = detailW(st), gw = W - 36 - 222;
    const center = `<div class="p36"><span class="num">${Math.floor(tf * 100)}</span><em>%</em></div><div class="ph"${copying ? '' : ' style="color:#59E699"'}>${copying ? 'Copying' : 'Verifying'}</div><div class="qp num">Queue ${pctS(qf)}</div>`;
    const left = C.seconds * (1 - tf);
    const key = (c, t) => `<span><i style="background:${c}"></i>${t}</span>`;
    const hero = `<div class="card crun">${ring200(tf, qf, center, 'c')}<div class="rside"><div class="spd2"><b class="num">${speed}</b><span>MB/s</span><span class="grow"></span><div class="key2">${key('linear-gradient(135deg,#8C5CFF,#40D9FF)', 'Copied ' + pctS(cp))}<em>whole job</em>${key('#40D9FF', 'Verified ' + pctS(vp))}${key('#59E699', 'Queue ' + pctS(qf))}</div></div>` +
      graph(series(speedAt, tf), gw, 96, 'c') + `<div class="cells">${cell('Copied', gb(C.total * cp), `of ${C.total} GB`)}${cell('Files', int(files), 'of ' + int(C.filesN))}${cell('Time left', left >= 60 ? Math.ceil(left / 60) + ' min' : 'under a minute', 'with verifying')}${cell('Elapsed', mmss(C.seconds * tf), 'started 2:16 PM')}</div></div></div>`;
    const lanes = C.dests.map((d, i) => { const lv = Math.min(cp, i ? Math.pow(vp, 1.3) : vp);
      return `<div class="lane2"><div class="vic" style="color:#40D9FF">${icon('hard-drive')}</div><div class="ln2"><b>${esc(D.vols[d.k].name)}</b><small>${esc(d.p)}</small></div><div class="lb"><div class="meter copy"><i style="width:${f2(cp * 100)}%"></i></div><div class="meter ver"><i style="width:${f2(lv * 100)}%"></i></div></div><div class="lst"><b class="num">${copying ? 'Writing ' + Math.round(speed * (i ? 0.97 : 1)) + ' MB/s' : 'Written'}</b><small class="num">Verified ${int(C.filesN * lv)} of ${int(files)}</small></div></div>`; }).join('');
    // the list ticks a few files a second; each tick everything moves down one row (Next -> current -> finished)
    const tick = tf * C.ticks, j = Math.floor(tick), fr = tick - j, slide = 1 - E.out(clamp(fr / 0.32));
    const fc = copying ? 'Copying' : 'Verifying', col = copying ? '#40D9FF' : '#59E699';
    let rows = '';
    for (const u of [j + 2, j + 1]) { const f = fileAt(u); rows += `<div class="cf2 wait"${u === j + 2 ? ` style="opacity:${f3(1 - slide)}"` : ''}><span class="ric">${icon('clock')}</span><span class="cn">${f.n}</span><span class="grow"></span><div class="meter"><i style="width:0"></i></div><span class="rs">${gb(f.s)}</span><span class="cst">Next</span></div>`; }
    { const f = fileAt(j); rows += `<div class="cf2 now"><span class="ric" style="color:${col}">${icon(copying ? 'arrow-circle-right' : 'shield-check')}</span><span class="cn">${f.n}</span><span class="grow"></span><div class="meter"><i style="width:${f2(fr * 100)}%;background:${col}"></i></div><span class="rs">${gb(f.s)}</span><span class="cst num" style="color:${col}">${fc} ${Math.floor(fr * 100)}%</span></div>`; }
    for (let k = 1; k <= 12 && j - k >= 0; k++) { const f = fileAt(j - k);
      rows += `<div class="cf2 done"><span class="ric" style="color:#8C5CFF">${icon('file')}</span><span class="cn">${f.n}</span><span class="grow"></span><small class="fp">…/${f.p.split('/').slice(-2).join('/')}</small><span class="rs">${gb(f.s)}</span><span class="hash">${f.h}</span>${icon('check-circle', 'okc')}</div>`; }
    const filesCard = `<div class="card files2"><div class="fh"><span>Files</span><span class="grow"></span><em class="num">${int(files)} of ${int(C.filesN)}</em></div><div class="fl2"><div style="transform:translateY(${f2(-slide * 28)}px)">${rows}</div></div></div>`;
    return hero + `<div class="card lanes2">${lanes}</div>` + filesCard;
  }
  function copyDone(st, D) {
    const C = st.copy.data || D.copy, k = st.copy.k == null ? 1 : st.copy.k;
    const center = `<div style="transform:scale(${f3(0.6 + 0.4 * k)});opacity:${f3(k)}">${icon('check-fat', 'dcheck')}</div>`;
    const sv = (l, v) => `<div class="sv"><small>${l}</small><b>${v}</b></div>`;
    const btns = `<div class="btns2"><button class="quiet">${icon('folder')}Show in Finder</button><button class="quiet">${icon('file-text')}Show Checksum List</button><button class="quiet cy" data-id="btn-new" style="flex:none${pr(st, 'btn-new', ';background:rgba(64,217,255,.24)')}">${icon('plus')}New Copy</button></div>`;
    const hero = `<div class="card cdone"><div class="dring"><svg width="170" height="170" viewBox="0 0 170 170"><circle cx="85" cy="85" r="78" fill="none" stroke="rgba(89,230,153,.25)" stroke-width="14"/><circle cx="85" cy="85" r="78" fill="none" stroke="#59E699" stroke-width="14" stroke-linecap="round" stroke-dasharray="${f2(2 * Math.PI * 78 * (0.75 + 0.25 * k))} 999" transform="rotate(-90 85 85)" style="filter:drop-shadow(0 0 8px rgba(89,230,153,.45))"/></svg><div class="center">${center}</div></div>` +
      `<div class="dside"><div class="dt2">All ${int(C.filesN)} files verified</div><div class="dp2">Every copy was read back from the disk and its checksum matches the source.</div><div class="svs">${sv('Copied', C.total + ' GB')}${sv('Took', C.time)}${sv('Average', C.avg)}${sv('Checksum', 'xxHash64')}</div>${btns}</div></div>`;
    let rows = ''; const jj = Math.floor(C.ticks) + 1;
    for (let i = 1; i <= 14; i++) { const f = fileAt(jj - i); rows += `<div class="cf2 res">${icon('check-circle', 'okc')}<span class="cn">${f.p}/${f.n}</span><span class="grow"></span><span class="hash">${f.h}</span><span class="rs">${gb(f.s)}</span></div>`; }
    return hero + `<div class="card files2"><div class="fh"><span class="ctl">${icon('copy')}Files</span></div><div class="fl2">${rows}</div></div>`;
  }
  function copyPage(st, D) {
    const c = st.copy, J = c.job || D.queue.copy, run = c.phase === 'run';
    const sub = c.phase === 'setup' ? 'Copy files to one or more drives and prove each copy with a checksum.' : `${esc(J.title)}  ·  ${esc(J.detail)}`;
    const right = (run ? `<button class="quiet">${icon('pause')}Pause</button><button class="quiet red">${icon('stop')}Stop</button>` : '') +
      seg([icon('arrow-circle-right') + 'New Copy', icon('list-checks') + 'Check a Copy'], 0, 'gtabs') + qToggle(st);
    const body = c.phase === 'setup' ? copySetup(st, D) : c.phase === 'done' ? copyDone(st, D) : copyRun(st, D);
    return { head: toolHead('Copy &amp; Verify', sub, right), body: withQueue(st, `<div class="wqb" style="${st.detailFade || ''}">${body}</div>`) };
  }

  // ---- Duplicates. st.dups = { finding: 0..1 | null, found, tau, ver: { setIndex: 0..1 | 'done' }, side, waiting, explain }
  function lookIn(st, D) {
    const roots = st.lookIn || [['mac', true, '2h ago'], ['ssd', true, 'saved yesterday'], ['nas', true, 'saved 3 days ago'], ['fold', true, '2h ago']];
    return `<div class="lookin"><span class="lil">Look in</span>` + roots.map(([k, on, ago]) => `<span class="lic${on ? ' on' : ''}">${on ? icon('check-square', 'tick') : '<i class="box"></i>'}<b>${esc(D.vols[k].name)}</b><small>${ago}</small></span>`).join('') + `</div>`;
  }
  function dupsPage(st, D) {
    const U = D.dups, d = st.dups || {};
    let btn;
    if (d.waiting) btn = `<span class="qwait">Waiting in the queue</span>`;
    else if (d.finding != null) btn = `<button class="quiet">Cancel</button>`;
    else btn = `<button class="glow sm" data-id="btn-find" style="flex:none${pr(st, 'btn-find', ';filter:brightness(.88)')}">${icon(st.qBusy ? 'queue' : 'copy')}${st.qBusy ? 'Add to Queue' : d.found ? 'Check Again' : 'Find Duplicates'}</button>`;
    const right = `<button class="quiet">${icon('funnel')}10 MB and up, 1 filter${icon('caret-down', 'cd')}</button>` + btn + qToggle(st);
    let sub = U.idle, body;
    if (d.finding != null) sub = d.finding < 0.4 ? 'Reading maps…' : 'Comparing files…';
    if (d.found) sub = U.summary;
    const active = d.finding != null || (d.ver && Object.values(d.ver).some(v => v !== 'done'));
    const pf = d.finding != null ? d.finding : (d.ver && d.ver[0] != null && d.ver[0] !== 'done' ? d.ver[0] : 0);
    const pbar = `<div class="meter scan tpb" style="opacity:${active ? 1 : 0}"><i style="width:${f2(pf * 100)}%"></i></div>`;
    if (!d.found) {
      const bar = d.finding != null ? `<div class="meter scan" style="width:220px"><i style="width:${f2(d.finding * 100)}%"></i></div>` : '';
      body = `<div class="card list tree dups dempty" style="opacity:${f3(d.pa == null ? 1 : d.pa)}"><span class="gi" style="width:44px;height:44px;border-radius:13px">${icon('copy')}</span><div class="it">${d.finding != null ? 'Looking for matching folders' : 'Find folders that hold the same files'}</div><div class="ip" style="margin-top:-4px">${U.prompt}</div>${bar}</div>`;
    } else {
      const sets = U.sets.map((s, i) => {
        const k = E.out(clamp(((d.tau == null ? 9 : d.tau) - i * 0.07) / 0.45));
        const ls = s.locs.map(([dk, p], li) => { const c = d.side && d.side[0] === i && d.side[1] === li, id = `side-${i}-${li}`;
          return `<div class="dloc">${badge(D, dk)}<small>${esc(p)}</small><span class="ib sm${c ? ' amber' : ''}" data-id="${id}"${pr(st, id, ' style="background:rgba(255,255,255,.18)"')}>${icon(c ? 'tray' : 'tray-arrow-down')}</span></div>`; }).join('');
        const v = (d.ver || {})[i]; let slot;
        if (v === 'done') slot = `<span class="pill g">${icon('seal-check')}Verified identical</span>`;
        else if (v != null) slot = `<div class="vprog"><div class="meter work"><i style="width:${f2(v * 100)}%"></i></div><span class="num">${Math.round(v * 100)}%</span><button class="quiet sm">Stop</button></div>`;
        else slot = `<button class="quiet" data-id="ver-${i}" style="flex:none${pr(st, 'ver-' + i, ';background:rgba(255,255,255,.2)')}">${icon('shield-check')}Verify</button>`;
        const free = s.per * (s.locs.length - 1);
        return `<div class="dset" style="opacity:${f3(k)};transform:translateY(${f2((1 - k) * 10)}px)"><div class="drow"><span class="car">${icon('caret-right')}</span><span class="sic" style="color:#4DBFFF">${icon('folder')}</span><div class="dbody"><b class="dt">${esc(s.n)}</b>${ls}</div>` +
          `<div class="dstat"><b>${gb(free)} to free</b><small>${s.files} files  ·  ${gb(s.per)} per copy</small></div><div class="dver">${slot}</div><span class="ib">${icon('prohibit')}</span></div></div>`;
      }).join('');
      body = `<div class="card list tree dups">${sets}</div>`;
    }
    return { head: toolHead('Duplicates', sub, right), body: pbar + lookIn(st, D) + withQueue(st, `<div class="wqb" style="${st.detailFade || ''}">${body}</div>`) + collector(st) };
  }

  // ---- Integrity (design/integrity/build.py, the app's IntegrityViews)
  const IR = '#FF6666', IA = '#FFC74D', IG = '#59E699';
  const IST = { bad: ['x-circle', IR], sus: ['warning', IA], ok: ['check-circle', IG], list: ['seal-check', IG], fixed: ['check-circle', IG] };
  // r = { st: 'bad'|'sus'|'ok'|'list'|'fixed', n, folder, fmt, size, v, k (0..1 arrival), h (0..1 height), open (0..1), pill }
  function irow(r, D, extra = '') {
    const [ic, col] = IST[r.st], vcol = r.st === 'bad' || r.st === 'sus' ? col : r.st === 'fixed' ? IG : 'rgba(255,255,255,.6)';
    const pill = r.pill ? `<span class="pill g sm" style="opacity:${f3(r.pill)}">${icon('seal-check')}Restored</span>` : '';
    return `<div class="irow${r.open ? ' open' : ''}" data-id="${r.id || ''}" ${extra}><span class="ks" style="color:${col}">${icon(ic)}</span><span class="cn"><span>${esc(r.n)}</span>${pill}</span>` +
      `<small class="fp">…/${esc(r.folder)}</small><span class="fmt">${r.fmt}</span><span class="rs">${r.size}</span><span class="vd" style="color:${vcol}">${r.v}</span></div>`;
  }
  // a list of rows that can arrive (k) and open room for themselves (h): rows below are carried by the height
  const rowWrap = (r, html, pitch = 30) => r.h == null || r.h >= 1 ? html : `<div style="height:${f2(pitch * r.h)}px;overflow:hidden;flex:none"><div style="opacity:${f3(r.k == null ? 1 : r.k)}">${html}</div></div>`;
  function integRun(st, D) {
    const I = D.integ, g = st.integ, p = clamp(g.p), files = g.files;
    const W = detailW(st), gw = W - 42 - 226;
    const iSpeed = x => Math.max(0, 106 * (1 - Math.exp(-x * 30)) + 3.5 * Math.sin(x * 52) + 2.5 * Math.sin(x * 131 + 1) - 52 * Math.exp(-Math.pow((x - .30) / .03, 2)) - 38 * Math.exp(-Math.pow((x - .62) / .028, 2)) - 14 * Math.exp(-Math.pow((x - .9) / .05, 2)));
    const sp = iSpeed(p), ff = files / I.files;
    const center = `<div class="p36"><span class="num">${Math.floor(p * 100)}</span><em>%</em></div><div class="ph">Checking</div><div class="qp num">${pctS(ff)} of files</div>`;
    const secs = 8460 * p, left = 8460 * (1 - p);
    const lm = Math.max(1, Math.round(left / 60)), tl = lm >= 60 ? `${Math.floor(lm / 60)} hr${lm % 60 ? ` ${lm % 60} min` : ''}` : lm + ' min';
    const el = secs >= 3600 ? `${Math.floor(secs / 3600)}:${String(Math.floor(secs % 3600 / 60)).padStart(2, '0')}:${String(Math.floor(secs % 60)).padStart(2, '0')}` : mmss(secs);
    const key = (c, t) => `<span><i style="background:${c}"></i>${t}</span>`;
    const hero = `<div class="card crun">${ring200(p, ff, center, 'i')}<div class="rside"><div class="spd2"><b class="num">${sp.toFixed(1)}</b><span>MB/s</span><span class="grow"></span><div class="key2">${key('linear-gradient(135deg,#8C5CFF,#40D9FF)', 'Read ' + pctS(p))}${key('#59E699', `Files ${int(files)} of ${int(I.files)}`)}</div></div>` +
      graph(series(iSpeed, p), gw, 90, 'i') + `<div class="cells">${cell('Checked', int(files), `of ${int(I.files)} files`)}${cell('Read', Math.round(I.gb * p) + ' GB', `of ${I.gb} GB`)}${cell('Time left', p < 0.03 ? 'Working it out' : tl, 'at the current pace')}${cell('Elapsed', el, '4 at a time')}</div></div></div>`;
    const cur = I.current[g.cur % I.current.length], cf = g.curF;
    const now = `<div class="nowc2"><div class="vic" style="color:#8C5CFF">${icon('film-strip')}</div><div class="ln2"><b>${cur[0]}</b><small class="num">ProRes 422 HQ  ·  Parsing frames ${int(cur[2] * cf)} of ${int(cur[2])}</small></div><span class="grow"></span><div class="meter work"><i style="width:${f2(cf * 100)}%"></i></div><span class="rs">${cur[1]}</span></div>`;
    const rows = g.rows.map(r => rowWrap(r, irow(r, D))).join('');
    const lst = `<div class="card ilist2"><div class="ltitle"><span>Found so far</span><span class="grow"></span>${seg([`Problems <em>${g.problems}</em>`, `All <em>${int(files)}</em>`], 1)}</div>${rows}</div>`;
    return hero + now + lst;
  }
  function integDone(st, D) {
    const I = D.integ, g = st.integ;
    const C = [[g.good, 'Good', 'Every frame parsed or matched', 'check-circle', IG], ['83', 'Read only', 'No format check for this type', 'eye', 'rgba(255,255,255,.75)'], ['1', 'Suspect', 'Plays, but may be cut short', 'warning', IA], [g.damaged, 'Damaged', 'Needs a clean copy', 'x-circle', IR]];
    const summary = '<div class="card isum">' + C.map(([n, l, s, ic, c]) => `<div class="icnt"><span class="ci" style="color:${c}">${icon(ic)}</span><div class="cl1"><b>${n}</b><span style="color:${c}">${l}</span></div><small>${s}</small></div>`).join('') + '</div>';
    const r0 = g.first, o = g.open || 0, rs = g.restore || {};
    let body = '';
    if (o > 0.001) {
      const card = (tone, ic, col, head, k, path, detail, buttons) => `<div class="pc ${tone}"><span class="ks" style="color:${col}">${icon(ic)}</span><div class="pcm"><div class="pch" style="color:${col}">${head}</div>${loc(D, k, path)}<div class="pcd">${detail}</div></div><div class="pcb">${buttons}</div></div>`;
      const finder = `<button class="quiet">${icon('magnifying-glass')}Show in Finder</button>`;
      const pend = rs.pending || 0;
      const rbtn = `<button class="glow sm rbtn" data-id="btn-replace" style="flex:none${pr(st, 'btn-replace', ';filter:brightness(.88)')}"><span class="rbl" style="opacity:${f3(1 - pend)}">${icon('arrow-clockwise')}Replace with This Copy</span><span class="rbp" style="opacity:${f3(pend)}"><span class="spin wh" style="transform:rotate(${f2((rs.spin || 0) % 360)}deg)"></span>Replacing…</span></button>`;
      const good = card('good', 'check-circle', IG, 'Good copy — use this one', I.good_copy[0], I.good_copy[1], I.good_copy[2], rbtn + finder);
      const bad = card('bad', 'x-circle', IR, 'Also damaged', I.bad_copy[0], I.bad_copy[1], I.bad_copy[2], finder);
      body = `<div class="rx2"><div class="rsec"><div class="rlab">What’s wrong</div><div class="rsent">Frames 2,114–2,160 are zeros, the first at 1:28 (1.4 GB in).</div><div class="rq">Checked by parsing every frame.</div></div>` +
        `<div class="rsec"><div class="rlab">Other copies of this file</div><div class="rexp">Stowmap looked for files with the same name on Macintosh HD, LaCie 5TB Shuttle and Cold Storage, checked each one the same way, and compared it with this file.</div>${good}${bad}` +
        `<div class="rnote">Replace with This Copy puts the good copy where the damaged file was and keeps the damaged one beside it as <span class="nw">“A003_C004_1103QH (damaged).mov”</span>.</div></div></div>`;
      body = `<div style="height:${f2(g.bodyH * E.io(o))}px;overflow:hidden"><div style="opacity:${f3(clamp((o - 0.45) / 0.55))}">${body}</div></div>`;
    }
    const first = `<div class="xrow2" data-id="irow-0" style="background:rgba(255,255,255,${f3(0.05 * Math.max(o, g.hover || 0))})">${irow(r0, D)}${body}</div>`;
    const rows = first + I.others.map(([s, n, f, fmt, sz, v]) => irow({ st: s, n, folder: f, fmt, size: sz, v }, D)).join('');
    const lst = `<div class="card ilist2 res"><div class="ltitle"><span>Files</span><span class="grow"></span>${seg([`Problems <em>${g.problemsN}</em>`, 'All <em>1,284</em>'], 0)}</div>${rows}</div>`;
    const src = (tl, name, sub, note, tone = '') => `<div class="bsrc">${tl}<div class="ln2"><b>${name}</b><small>${sub}</small></div><span class="bn ${tone}">${note}</span></div>`;
    const backups = `<div class="card bcard"><div class="ltitle"><span>Where other copies are looked for</span><span class="grow"></span><em class="lnote">Matched by name, size and date</em></div>` +
      src(`<div class="vic" style="color:#FFC74D">${icon('hard-drives')}</div>`, 'Cold Storage', '/2026/Brace Homes', '1,284 of 1,284 files have a copy', 'g') +
      src(`<div class="vic" style="color:#B380FF">${icon('usb')}</div>`, 'LaCie 5TB Shuttle', '/Brace Homes', '612 of 1,284 files have a copy') +
      src(`<div class="vic" style="color:rgba(255,255,255,.7)">${icon('file-text')}</div>`, 'Brace Homes 3 Nov.mhl', 'Silverstack checksum list  ·  02_CLIENTS', 'Checked 512 files against it') + `</div>`;
    return summary + lst + backups;
  }
  function integPage(st, D) {
    const g = st.integ, I = D.integ, run = g.phase === 'run';
    const sub = run ? `Checking ${I.folder}  ·  ${int(I.files)} files  ·  every frame parsed` : `Finished  ·  ${int(I.files)} files in 2 hr 21 min  ·  ${g.attention}`;
    const right = run ? `<button class="quiet">${icon('pause')}Pause</button><button class="quiet red">${icon('stop')}Stop</button>` + qToggle(st)
      : `<button class="quiet cy">${icon('file-text')}Show Report</button><span class="xmenu">${icon('export')}Export${icon('caret-down', 'cd')}</span><button class="quiet">${icon('folder')}Change Folders</button><button class="glow sm" data-id="btn-again" style="flex:none${pr(st, 'btn-again', ';filter:brightness(.88)')}">${icon('shield-check')}Check Again</button>` + qToggle(st);
    let body;
    if (g.phase === 'setup') body = integSetup(st, D);
    else body = run ? integRun(st, D) : integDone(st, D);
    if (g.phase === 'setup') return { head: toolHead('Integrity', 'Checks every file for damage: video frame by frame, pictures decoded, archives against their own checksums.', qToggle(st)), body: withQueue(st, `<div class="wqb">${body}</div>`) };
    return { head: toolHead('Integrity', sub, right), body: withQueue(st, `<div class="wqb" style="${st.detailFade || ''}">${body}</div>`) };
  }
  function integSetup(st, D) {
    const g = st.integ, I = D.integ;
    const fold = `<div class="card pane"><div class="phead"><b>Folders to check</b><span class="grow"></span><button class="quiet sm">Add…</button></div><div class="crow"><span class="sic" style="color:#40D9FF">${icon('folder')}</span><span class="fn"><b>${I.folder}</b>${loc(D, 'cli', '/2026')}</span><span class="csz"><b>${I.gb} GB</b><small>${int(I.files)} files</small></span><span class="ib ghostx">${icon('x')}</span></div></div>`;
    const back = `<div class="card pane"><div class="phead"><b>Other copies</b><span>optional</span><span class="grow"></span><button class="quiet sm">Add…</button></div><div class="crow"><span class="sic" style="color:#40D9FF">${icon('folder')}</span><span class="fn"><b>Brace Homes</b>${loc(D, 'cold', '/2026')}</span><span class="csz"><b>836 GB</b><small>1,284 files</small></span><span class="ib ghostx">${icon('x')}</span></div></div>`;
    const how = [['list-checks', 'Checksum lists first', 'An MHL or checksum list in the folder is the strongest proof. Every file it covers is checksummed and compared.'],
      ['film-strip', 'Video, frame by frame', 'Every frame is found through the file’s index and checked against its codec. Finds cut-off recordings and zeroed blocks.'],
      ['image', 'Pictures and documents', 'Photos and raw files decoded in full; PNG and ZIP-based files checked against their own checksums.'],
      ['file', 'Everything else', 'Every byte is read, which finds unreadable sectors and files that are only zeros.']];
    const chk = (on, t, d) => `<div class="ick"><span class="cbx${on ? ' on' : ''}">${on ? icon('check') : ''}</span><span><b>${t}</b><small>${d}</small></span></div>`;
    const opts = `<div class="icks">` + chk(false, 'Also decode every video frame', 'Plays each clip through macOS’s own decoders, as an editing app would. Much slower; uses the processor.') +
      chk(true, 'Save a report (PDF) when the check finishes', 'What each file showed, with the footage details and a contact sheet. Saved in the checked folder, or in Documents › Stowmap Reports for camera cards and read-only drives.') + `</div>`;
    const card = `<div class="card ihow"><div class="ctitle">How each file is checked</div>` + how.map(([ic, t, d]) => `<div class="get"><span class="gi">${icon(ic)}</span><span><b>${t}</b><small>${d}</small></span></div>`).join('') + opts + `</div>`;
    const lbl = st.qBusy ? icon('queue') + 'Add to Queue' : icon('shield-check') + 'Check Files';
    const foot = `<div class="go"><div class="sum"><span>Nothing in the folders is changed. Files are only read.</span></div><button class="glow xl" data-id="btn-check" style="flex:none${pr(st, 'btn-check', ';filter:brightness(.88)')}">${lbl}</button></div>`;
    return `<div class="split isplit">${fold}${back}</div>${card}${foot}`;
  }

  // state: { L:{W,H,donut}, drive, view:'map'|'scan'|'idle'|'copy'|'dups'|'integ', path, hot, hk, hotRow, hotK, reveal, rowReveal, rowGone,
  //          collected, coll, scan:{p,t}, scanning, scanned, pressed, bodyAlpha, splitAlpha, pills, rail, q, qOpen, copy, dups, integ }
  function appHTML(st, D) {
    rid = 0;
    const L = st.L, v = D.vols[st.drive];
    const ba = st.bodyAlpha == null ? 1 : st.bodyAlpha, sa = st.splitAlpha == null ? 1 : st.splitAlpha;
    const fade = a => `opacity:${f3(a)};transform:translateY(${f2((1 - a) * 8)}px)`;
    let inner;
    if (st.view === 'copy' || st.view === 'dups' || st.view === 'integ') {
      const o = st.view === 'dups' ? dupsPage(st, D) : st.view === 'integ' ? integPage(st, D) : copyPage(st, D);
      return `<section class="win tool" style="width:${L.W}px;height:${L.H}px">${rail(st)}<main class="main"><div class="bodyw" style="${fade(ba)}">${o.head}${o.body}</div></main></section>`;
    }
    if (st.view === 'map') inner = tabs(0) + crumbs(st, [v.name].concat(st.path || [])) + `<div class="split" style="${fade(sa)}">${mapBody(st, D)}</div>` + collector(st);
    else inner = `<div class="split">${st.view === 'scan' ? scanBody(st, D) : idleBody(st, D)}</div>`;
    return `<section class="win" style="width:${L.W}px;height:${L.H}px">${rail(st)}${sidebar(st, D)}<main class="main">${header(st, D)}<div class="bodyw" style="${fade(ba)}">${inner}</div></main></section>`;
  }
  const CSS_EXTRA = `.win{border-radius:0!important;box-shadow:none!important;position:absolute;left:0;top:0}
.bodyw{flex:1;min-height:0;display:flex;flex-direction:column;gap:14px}
.side .brand{padding-top:40px}
.head .hr{display:flex;align-items:center;gap:8px}
.ib.hx{width:26px;height:26px}.ib.hx .i{width:11px;height:11px}
/* rail */
.rail{width:105px;flex:none;background:rgba(0,0,0,.30);border-right:1px solid rgba(255,255,255,.06);position:relative;padding:46px 10px 0;display:flex;flex-direction:column;align-items:stretch}
.rail .lights{top:13px;left:13px}
.rgl{font-size:9.5px;font-weight:600;color:rgba(255,255,255,.35);text-transform:uppercase;letter-spacing:.02em;padding:0 0 6px 4px;line-height:1.2}
.rgl.gap{margin-top:14px}
.rit{width:84px;border-radius:12px;display:flex;flex-direction:column;align-items:center;padding:9px 0 8px;gap:6px}
.rit+.rit{margin-top:4px}
.rit.on,.rsub.on{background:rgba(255,255,255,.09)}
.rtile{position:relative;width:34px;height:34px;border-radius:10px;background:rgba(255,255,255,.08);display:grid;place-items:center;color:#fff;flex:none}
.rit.on .rtile,.rsub.on .rtile{background:linear-gradient(135deg,#8C5CFF,#40D9FF)}
.rtile .i{width:16px;height:16px}
.rring{position:absolute;left:50%;top:50%;transform:translate(-50%,-50%);display:block}
.rlab{font-size:11px;font-weight:600;color:rgba(255,255,255,.7);white-space:nowrap;line-height:1.15}
.rit.on .rlab,.rsub.on .rlab{color:#fff}
.rpct{font-size:10px;font-weight:600;color:#40D9FF;font-variant-numeric:tabular-nums;line-height:1;margin-top:-2px}
.rit.on .rpct,.rsub.on .rpct{color:#fff}
.rsub{position:relative;width:84px;display:flex;flex-direction:column;align-items:center;gap:4px;padding:7px 0;border-radius:10px;margin-top:4px}
.rsub .rtile{width:26px;height:26px;border-radius:8px}.rsub .rtile .i{width:12px;height:12px}
.rsub .rlab{font-size:10.5px}
.rst{display:flex;flex-direction:column;align-items:center;gap:2px}
.rsub .rpct{margin:0;font-size:9.5px}
.rjoin{position:absolute;left:41.5px;top:-6px;width:1px;height:8px;background:rgba(255,255,255,.15)}
/* page with queue */
.wq{flex:1;min-height:0;display:flex;gap:14px;align-items:stretch}
.wqm{flex:1;min-width:0;display:flex;flex-direction:column}
.wqb{flex:1;min-height:0;display:flex;flex-direction:column;gap:14px}
.qcol{width:264px;flex:none;padding:10px;display:flex;flex-direction:column;gap:8px;overflow:hidden}
.qh{display:flex;align-items:center;gap:6px;padding:2px 4px 0;font-size:13px;font-weight:700;min-height:26px}
.qh em{font-style:normal;color:#59E699}
.qbar{height:5px;margin:0 4px;flex:none}.qbar i{background:#59E699}
.qst{font-size:11px;color:rgba(255,255,255,.55);padding:0 4px;line-height:1.35}
.qempty{font-size:11.5px;line-height:1.45;color:rgba(255,255,255,.55);padding:2px 4px}
.qlist{display:flex;flex-direction:column;gap:4px}
.qrow{padding:7px 8px;border-radius:9px;background:rgba(255,255,255,.035);display:flex;flex-direction:column;gap:5px;flex:none}
.qrow.on{background:rgba(255,255,255,.10)}
.qr1{display:flex;align-items:center;gap:7px;font-size:12px;font-weight:600;min-width:0}
.qr1>span:first-child{width:14px;display:grid;place-items:center;flex:none}.qr1 .i{width:12px;height:12px}
.qt{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.qx{width:16px;height:16px;display:grid;place-items:center;color:rgba(255,255,255,.55);flex:none}.qx .i{width:8px;height:8px}
.qjb{flex:none}.qjb i{background:#40D9FF}
.qline{font-size:10.5px;color:rgba(255,255,255,.55);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.qwait{font-size:12px;font-weight:600;color:rgba(255,255,255,.55)}
.seg.gtabs{width:290px}.seg.gtabs span{flex:1;justify-content:center;padding:7px 10px}
.quiet.cy .i{color:#40D9FF}
/* copy running (CopyRunningView) */
.crun{display:flex;align-items:center;gap:22px;padding:18px;flex:none}
.r200{position:relative;width:200px;height:200px;flex:none}.r200 svg{display:block}
.p36{display:flex;align-items:baseline;gap:2px}.p36 span{font-size:36px;font-weight:700;letter-spacing:-.03em;line-height:1}
.p36 em{font-style:normal;font-size:16px;font-weight:600;color:rgba(255,255,255,.55)}
.r200 .ph{font-size:12.5px;margin-top:5px}
.qp{font-size:11px;font-weight:500;color:rgba(89,230,153,.85);margin-top:5px}
.spd2{display:flex;align-items:flex-start;gap:8px}
.spd2 b{font-size:34px;font-weight:700;letter-spacing:-.02em;line-height:1}
.spd2>span:nth-child(2){font-size:14px;font-weight:600;color:rgba(255,255,255,.55);align-self:flex-end;margin-bottom:3px}
.key2{display:flex;align-items:center;gap:10px;padding-top:8px;font-size:11px;font-weight:500;color:rgba(255,255,255,.8);font-variant-numeric:tabular-nums;white-space:nowrap}
.key2 span{display:flex;align-items:center;gap:6px}.key2 i{width:8px;height:8px;border-radius:50%}
.key2 em{font-style:normal;font-size:10.5px;color:rgba(255,255,255,.4)}
.sgraph{display:block;margin:8px 0 12px}
.cells{display:grid;grid-template-columns:repeat(4,1fr)}
.sc{display:flex;flex-direction:column;gap:4px;padding-left:10px;box-shadow:-1px 0 0 rgba(255,255,255,.08);min-width:0}
.sc:first-child{padding-left:0;box-shadow:none}
.sc small{font-size:11px;font-weight:500;color:rgba(255,255,255,.55);letter-spacing:0}
.sc b{font-size:15px;font-weight:700;font-variant-numeric:tabular-nums;white-space:nowrap}
.sc span{font-size:11px;color:rgba(255,255,255,.45);white-space:nowrap}
.lanes2{padding:4px 12px;flex:none}
.lane2{display:grid;grid-template-columns:32px 150px minmax(0,1fr) 150px;align-items:center;gap:12px;padding:8px 0}
.lane2+.lane2{box-shadow:0 -1px 0 rgba(255,255,255,.06)}
.lane2 .vic{background:rgba(255,255,255,.07)}
.lb{display:flex;flex-direction:column;gap:5px}
.lst{display:flex;flex-direction:column;gap:2px;text-align:right}.lst b{font-size:12px;font-weight:600}.lst small{font-size:11px;font-weight:500;color:#59E699;letter-spacing:0}
.files2{flex:1;min-height:0;padding:8px;display:flex;flex-direction:column;overflow:hidden}
.fh{display:flex;align-items:center;padding:6px 10px 4px;font-size:12px;font-weight:600;color:rgba(255,255,255,.55)}
.fh em{font-style:normal;font-weight:400}
.fh .ctl{display:flex;align-items:center;gap:6px;font-size:11px;text-transform:uppercase}.fh .ctl .i{width:11px;height:11px}
.fl2{flex:1;min-height:0;overflow:hidden;-webkit-mask-image:linear-gradient(#000 calc(100% - 44px),transparent);mask-image:linear-gradient(#000 calc(100% - 44px),transparent)}
.cf2{display:flex;align-items:center;gap:10px;height:28px;padding:0 10px;font-size:12.5px;flex:none}
.cf2 .ric{width:18px;display:grid;place-items:center;flex:none}.cf2 .ric .i{width:12px;height:12px}
.cf2 .cn{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;min-width:0}
.cf2 .meter{width:120px;height:5px;flex:none}
.cf2 .rs{width:68px;font-size:12px;flex:none}
.cf2 .cst{width:104px;text-align:right;font-size:11px;font-weight:600;flex:none;white-space:nowrap}
.cf2.wait{color:rgba(255,255,255,.55)}.cf2.wait .ric{color:rgba(255,255,255,.35)}.cf2.wait .cst{color:rgba(255,255,255,.35);font-weight:500}.cf2.wait .rs{font-weight:500}
.cf2.now{height:30px;border-radius:8px;background:rgba(255,255,255,.07);margin:0 0 0}.cf2.now .cn{font-weight:600}
.cf2 .fp{width:120px;font-size:11px;font-weight:400;color:rgba(255,255,255,.4);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;flex:none;letter-spacing:0}
.cf2 .hash{width:70px;flex:none}
.cf2 .okc{width:12px;height:12px;color:#59E699;flex:none}
.cf2.res{height:27px}.cf2.res .rs{width:76px}
.cdone{display:flex;align-items:center;gap:26px;padding:22px;flex:none}
.dring{position:relative;width:170px;height:170px;flex:none}.dring svg{display:block;overflow:visible}
.dcheck{width:58px;height:58px;color:#59E699}
.dside{display:flex;flex-direction:column;gap:10px;min-width:0}
.dt2{font-size:26px;font-weight:700;letter-spacing:-.02em}
.dp2{font-size:13px;line-height:1.4;color:rgba(255,255,255,.55)}
.svs{display:flex;gap:26px}.sv{display:flex;flex-direction:column;gap:3px}.sv small{font-size:11px;font-weight:500;letter-spacing:0}.sv b{font-size:15px;font-weight:700;font-variant-numeric:tabular-nums}
.btns2{display:flex;gap:8px}
/* duplicates */
.tpb{height:4px;margin:-6px 0 -4px;flex:none}
.lookin{display:flex;align-items:center;gap:6px;flex:none;white-space:nowrap}
.lil{font-size:11px;font-weight:600;color:rgba(255,255,255,.55);margin-right:2px}
.lic{display:flex;align-items:center;gap:6px;padding:5px 9px;border-radius:8px;background:rgba(255,255,255,.03);font-size:12px}
.lic.on{background:rgba(255,255,255,.08)}
.lic b{color:rgba(255,255,255,.55)}.lic.on b{color:#fff}
.lic small{font-size:10.5px;font-weight:400;color:rgba(255,255,255,.35);letter-spacing:0}
.lic .tick{width:13px;height:13px;color:#40D9FF}
.lic .box{width:11px;height:11px;border-radius:3px;box-shadow:inset 0 0 0 1.5px rgba(255,255,255,.45);margin:1px}
.dempty{align-items:center;justify-content:center;gap:12px;-webkit-mask-image:none!important;mask-image:none!important}
/* integrity (design/integrity/build.py) */
.nowc2{display:flex;align-items:center;gap:12px;padding:8px 14px 8px 10px;border-radius:10px;background:rgba(255,255,255,.07);flex:none}
.nowc2 .vic{width:30px;height:30px}
.nowc2 .ln2 b{font-size:12.5px}.nowc2 .ln2 small{font-size:11px;color:rgba(255,255,255,.55)}
.nowc2 .meter{width:160px;height:5px}.nowc2 .rs{width:72px;font-size:12px}
.ilist2{flex:1;min-height:0;overflow:hidden;padding:6px 8px 8px;display:flex;flex-direction:column;gap:0;-webkit-mask-image:linear-gradient(#000 calc(100% - 48px),transparent calc(100% - 4px));mask-image:linear-gradient(#000 calc(100% - 48px),transparent calc(100% - 4px))}
.ilist2.res{-webkit-mask-image:none;mask-image:none;flex:none}
.bcard{flex:1;min-height:0;overflow:hidden;padding:4px 8px 6px;display:flex;flex-direction:column}
.lnote{font-style:normal;font-size:11px;font-weight:500;color:rgba(255,255,255,.45);padding-right:6px}
.bsrc{display:grid;grid-template-columns:32px minmax(0,1fr) auto;align-items:center;gap:12px;padding:6px 16px 6px 10px;flex:none}
.bsrc+.bsrc{box-shadow:0 -1px 0 rgba(255,255,255,.06)}
.bn{font-size:11.5px;font-weight:500;color:rgba(255,255,255,.6);font-variant-numeric:tabular-nums;white-space:nowrap}.bn.g{color:#59E699}
.ltitle{display:flex;align-items:center;gap:10px;padding:4px 4px 8px 10px;font-size:13px;font-weight:700}
.ltitle .seg span{padding:6px 12px;font-size:11.5px}
.ltitle .seg em{font-style:normal;font-weight:500;color:rgba(255,255,255,.5);margin-left:2px;font-variant-numeric:tabular-nums}
.ltitle .seg span.on em{color:rgba(255,255,255,.8)}
.irow{display:grid;grid-template-columns:14px 236px 120px 92px 58px minmax(0,1fr);align-items:center;gap:12px;height:30px;padding:0 10px;border-radius:8px;font-size:12px;flex:none}
.irow .cn{display:flex;align-items:center;gap:6px;min-width:0;white-space:nowrap}.irow .cn>span:first-child{overflow:hidden;text-overflow:ellipsis}
.irow .fp{font-size:11px;font-weight:400;color:rgba(255,255,255,.4);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;letter-spacing:0}
.irow .ks .i{width:14px;height:14px}
.irow.open .cn{font-weight:600}
.fmt{font-size:11px;font-weight:500;color:rgba(255,255,255,.55);white-space:nowrap}
.vd{font-size:11.5px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.irow .rs{font-size:12px}
.pill.sm{padding:2px 7px;font-size:10px;gap:4px}.pill.sm .i{width:10px;height:10px}
.isum{display:grid;grid-template-columns:repeat(4,1fr);flex:none;padding:14px 0}
.icnt{display:grid;grid-template-columns:32px 1fr;column-gap:10px;row-gap:3px;align-items:center;padding:0 12px;box-shadow:-1px 0 0 rgba(255,255,255,.08)}
.icnt:first-child{box-shadow:none}
.icnt .ci{grid-row:1/3;width:32px;height:32px;border-radius:10px;background:rgba(255,255,255,.07);display:grid;place-items:center}.icnt .ci .i{width:18px;height:18px}
.cl1{display:flex;align-items:baseline;gap:8px;align-self:end}
.cl1 b{font-size:26px;font-weight:700;letter-spacing:-.02em;line-height:1;font-variant-numeric:tabular-nums}
.cl1 span{font-size:13px;font-weight:600}
.icnt small{font-size:11px;font-weight:400;color:rgba(255,255,255,.5);letter-spacing:0;align-self:start;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.xrow2{border-radius:12px;margin-bottom:4px;flex:none}
.rx2{padding:2px 16px 14px 36px;display:flex;flex-direction:column;gap:14px}
.rsec{display:flex;flex-direction:column}
.rlab{font-size:11.5px;font-weight:600;color:rgba(255,255,255,.55);margin-bottom:5px}
.rsent{font-size:14px;font-weight:500;line-height:1.35;color:#fff;font-variant-numeric:tabular-nums}
.rq{font-size:11.5px;line-height:1.35;color:rgba(255,255,255,.45);margin-top:4px}
.rexp{font-size:12.5px;line-height:1.45;color:rgba(255,255,255,.75);max-width:720px;margin-bottom:10px}
.pc{display:grid;grid-template-columns:16px minmax(0,1fr) auto;align-items:center;column-gap:12px;padding:12px 12px 12px 14px;border-radius:10px}
.pc+.pc{margin-top:8px}
.pc>.ks{align-self:start;margin-top:1px}.pc .ks .i{width:16px;height:16px}
.pc.good{background:rgba(89,230,153,.08);box-shadow:inset 0 0 0 1px rgba(89,230,153,.24)}
.pc.bad{background:rgba(255,102,102,.06);box-shadow:inset 0 0 0 1px rgba(255,102,102,.18)}
.pcm{display:flex;flex-direction:column;gap:6px;min-width:0}
.pch{font-size:14px;font-weight:600;line-height:1.3}
.pcm .loc small{font-size:11.5px;color:rgba(255,255,255,.6)}
.pcd{font-size:12.5px;line-height:1.4;color:rgba(255,255,255,.82)}
.pcb{display:flex;align-items:center;gap:8px}
.rnote{font-size:11.5px;line-height:1.45;color:rgba(255,255,255,.5);margin-top:10px;max-width:760px}.rnote .nw{white-space:nowrap}
.rbtn{display:grid!important}.rbtn>span{grid-area:1/1;display:flex;align-items:center;gap:6px;justify-content:center}
.spin.wh{border-color:rgba(255,255,255,.35);border-top-color:#fff;width:12px;height:12px}
.isplit{flex:none;height:150px}
.ihow{flex:1;min-height:0;padding:8px 8px 12px;display:flex;flex-direction:column;gap:2px}
.icks{display:flex;flex-direction:column;gap:10px;margin:6px 10px 0;padding-top:12px;box-shadow:0 -1px 0 rgba(255,255,255,.07)}
.ick{display:flex;align-items:flex-start;gap:10px}.ick .cbx{margin-top:2px}
.ick span:last-child{display:flex;flex-direction:column;gap:2px}
.ick b{font-size:12.5px;font-weight:600}.ick small{font-size:11.5px;font-weight:400;color:rgba(255,255,255,.55)}
.xmenu{display:inline-flex;align-items:center;gap:6px;font-size:12.5px;font-weight:600;color:rgba(255,255,255,.85);padding:0 4px;flex:none}
.xmenu .i{width:13px;height:13px}.xmenu .cd{width:9px;height:9px;opacity:.6}
/* Dock (DockProgress) */
.dock{position:absolute;padding:10px 12px 14px;border-radius:24px;background:rgba(48,48,58,.62);box-shadow:inset 0 0 0 1px rgba(255,255,255,.16),0 14px 32px -8px rgba(0,0,0,.7);backdrop-filter:blur(24px) saturate(1.4);-webkit-backdrop-filter:blur(24px) saturate(1.4)}
.dock .dic{position:relative;display:block}
.dock .dic img{display:block}
.dock .dtrk{position:absolute;left:10%;width:80%;bottom:7%;height:10.5%;border-radius:99px;background:rgba(0,0,0,.78);box-shadow:inset 0 0 0 1px rgba(255,255,255,.35)}
.dock .dtrk i{position:absolute;left:1.8%;top:17%;bottom:17%;border-radius:99px;background:rgb(77,217,255)}
.dock .ddot{width:5px;height:5px;border-radius:50%;background:rgba(255,255,255,.75);margin:6px auto -8px}`;
  window.Stow = { appHTML, CSS_EXTRA, E, clamp, lerp, gb, pct, int, PAL, icon, sliceMid, slices, bezier };
})();
