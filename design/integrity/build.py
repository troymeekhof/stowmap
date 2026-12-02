#!/usr/bin/env python3
"""Builds design/integrity/integrity.html: the Integrity page (checks a folder for corrupted files).
States: ?s=setup | running | results | row.  Shares ../interface.css and ../icons (Phosphor fill) with the main mock.
Window: the 104 px rail (../rail.py) and no drive sidebar, as in the app since 1.5.2."""
import math, os, html

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
ICON_DIR = os.path.join(ROOT, "icons")

def icon(name, cls=""):
    svg = open(os.path.join(ICON_DIR, f"{name}-fill.svg")).read()
    path = svg[svg.index("<path"):svg.rindex("</svg>")]
    return f'<svg class="i {cls}" viewBox="0 0 256 256" aria-hidden="true">{path}</svg>'

R, A, G, C = "#FF6666", "#FFC74D", "#59E699", "#40D9FF"
DRV = {"02_CLIENTS": ("network", "#59EBA6"), "Cold Storage": ("hard-drives", "#FFC74D"), "LaCie 5TB Shuttle": ("usb", "#B380FF")}

def badge(name):
    ic, col = DRV[name]
    return f'<span class="badge"><i style="color:{col}">{icon(ic)}</i>{name}</span>'

def loc(drive, path):
    return f'<span class="loc">{badge(drive)}<small>{html.escape(path)}</small></span>'

def seg(items, active):
    return '<div class="seg">' + "".join(f'<span class="{"on" if i == active else ""}">{n}</span>' for i, n in enumerate(items)) + '</div>'

def tool_head(title, sub, right=""):
    return f'<div class="head"><div class="ht"><div class="h1">{title}</div><div class="hs">{sub}</div></div><div class="hr">{right}</div></div>'

# ---------- rail ----------
import sys; sys.path.insert(0, ROOT)
import rail as RAIL

def rail(busy=None):
    """busy: fraction shown on the Integrity item while a check runs."""
    return RAIL.rail(icon, "Integrity", {"Integrity": busy} if busy is not None else None)

# ---------- hero parts ----------
def smooth(pts):
    d = [f'M{pts[0][0]:.1f} {pts[0][1]:.1f}']
    for i in range(len(pts) - 1):
        p0 = pts[max(i - 1, 0)]; p1 = pts[i]; p2 = pts[i + 1]; p3 = pts[min(i + 2, len(pts) - 1)]
        c1 = (p1[0] + (p2[0] - p0[0]) / 6, p1[1] + (p2[1] - p0[1]) / 6); c2 = (p2[0] - (p3[0] - p1[0]) / 6, p2[1] - (p3[1] - p1[1]) / 6)
        d.append(f'C{c1[0]:.1f} {c1[1]:.1f} {c2[0]:.1f} {c2[1]:.1f} {p2[0]:.1f} {p2[1]:.1f}')
    return "".join(d)

def speed_series(n=48, end=41.2):
    """Read speed over the whole check so far (MB/s): ramp, ~105 on big clips, dips on folders of small files."""
    v = []
    for i in range(n):
        t = i / (n - 1)
        b = 106 * (1 - math.exp(-t * 30)) + 3.5 * math.sin(i * 1.1) + 2.5 * math.sin(i * 2.7 + 1)
        b -= 52 * math.exp(-((t - .30) / .03) ** 2) + 38 * math.exp(-((t - .62) / .028) ** 2) + 14 * math.exp(-((t - .9) / .05) ** 2)
        v.append(max(b, 0))
    v[-1] = end; v[-2] = (v[-3] + end) / 2
    return v

def spark(vals, w, h=84, vmax=125):
    pad = 7
    pts = [(pad + i / (len(vals) - 1) * (w - 2 * pad), h - 6 - v / vmax * (h - 14)) for i, v in enumerate(vals)]
    line = smooth(pts); ex, ey = pts[-1]
    gy = h - 6 - 50 / vmax * (h - 14), h - 6 - 100 / vmax * (h - 14)
    grid = "".join(f'<line x1="0" x2="{w}" y1="{y:.1f}" y2="{y:.1f}" stroke="rgba(255,255,255,.06)"/>' for y in gy)
    return (f'<svg class="spark" width="{w}" height="{h}" viewBox="0 0 {w} {h}"><defs>'
            f'<linearGradient id="spl" x1="0" x2="1" y1="0" y2="0"><stop stop-color="#8C5CFF"/><stop offset="1" stop-color="#40D9FF"/></linearGradient>'
            f'<linearGradient id="spf" x1="0" x2="0" y1="0" y2="1"><stop stop-color="#40D9FF" stop-opacity=".30"/><stop offset="1" stop-color="#8C5CFF" stop-opacity="0"/></linearGradient></defs>'
            f'{grid}<line x1="0" x2="{w}" y1="{h-.5}" y2="{h-.5}" stroke="rgba(255,255,255,.10)"/>'
            f'<path d="{line}L{ex:.1f} {h}L{pts[0][0]:.1f} {h}Z" fill="url(#spf)"/>'
            f'<path d="{line}" fill="none" stroke="url(#spl)" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/>'
            f'<circle cx="{ex:.1f}" cy="{ey:.1f}" r="8" fill="rgba(64,217,255,.22)"/><circle cx="{ex:.1f}" cy="{ey:.1f}" r="4" fill="#40D9FF" stroke="#12121a" stroke-width="1.5"/></svg>')

def ring(bytes_, files, center):
    """200 px. Outer r88 w14 = bytes checked (violet to cyan). Inner r72 w5 = files checked (green). From 12 o'clock, clockwise."""
    S, c, ro, ri = 200, 100, 88, 72
    Lo, Li = 2 * math.pi * ro, 2 * math.pi * ri
    arc = lambda r, w, L, f, col: (f'<circle cx="{c}" cy="{c}" r="{r}" fill="none" stroke="{col}" stroke-width="{w}" stroke-linecap="round" '
                                   f'stroke-dasharray="{L*f:.1f} {L:.1f}" transform="rotate(-90 {c} {c})"/>')
    return (f'<div class="iring"><svg width="{S}" height="{S}" viewBox="0 0 {S} {S}"><defs><linearGradient id="irg" x1="0" y1="0" x2="1" y2="1"><stop stop-color="#8C5CFF"/><stop offset="1" stop-color="#40D9FF"/></linearGradient></defs>'
            f'<circle cx="{c}" cy="{c}" r="{ro}" fill="none" stroke="rgba(255,255,255,.07)" stroke-width="14"/>'
            f'<circle cx="{c}" cy="{c}" r="{ri}" fill="none" stroke="rgba(255,255,255,.07)" stroke-width="5"/>'
            f'{arc(ro, 14, Lo, bytes_, "url(#irg)")}{arc(ri, 5, Li, files, G)}</svg><div class="center">{center}</div></div>')

def stat(label, value, sub):
    return f'<div class="st"><small>{label}</small><b>{value}</b><span>{sub}</span></div>'

# ---------- result rows ----------
FMT = {"mov": "ProRes 422 HQ", "mxf": "XAVC Intra", "wav": "WAV", "jpg": "JPEG", "arw": "Sony RAW"}
ST = {"bad": ("x-circle", R), "sus": ("warning", A), "ok": ("check-circle", G), "list": ("seal-check", G)}

def head_trunc(p, n=40):
    """Drop leading folders until the path fits, as the app's head truncation does."""
    parts = p.split("/")
    while len("/".join(parts)) > n - 2 and len(parts) > 1: parts = parts[1:]
    return p if len(parts) == len(p.split("/")) else "…/" + "/".join(parts)

def frow(state, name, folder, fmt, size, verdict, cls=""):
    ic, col = ST[state]
    vcol = col if state in ("bad", "sus") else "rgba(255,255,255,.6)"
    return (f'<div class="irow {cls}"><span class="ks" style="color:{col}">{icon(ic)}</span><span class="cn">{name}</span>'
            f'<small class="fp">{head_trunc(folder)}</small><span class="fmt">{fmt}</span><span class="rs">{size}</span>'
            f'<span class="vd" style="color:{vcol}">{verdict}</span></div>')

BASE = "02_CLIENTS/2026/20261103 Brace Homes/"
BAD1 = ("bad", "A003_C004_1103QH.mov", BASE + "A-Cam/Card 02", FMT["mov"], "18.7 GB")
BAD2 = ("bad", "B001_C002_1103.mov", BASE + "B-Cam/Card 01", FMT["mov"], "9.62 GB")
SUS1 = ("sus", "Interview_cam2.mxf", BASE + "Interview/Cam 2", FMT["mxf"], "41.3 GB")
V_BAD1 = "Frames 2,114–2,160 are zeros (1.4 GB in). Plays until 1:28."
V_BAD2 = "Cut off: 212 frames point past the end of the file"
V_SUS1 = "No footer: recording may have stopped early"
GOOD = [("ok", "A003_C003_1103QH.mov", BASE + "A-Cam/Card 02", FMT["mov"], "22.4 GB", "Every frame parsed"),
        ("list", "A002_C011_1103KL.mov", BASE + "A-Cam/Card 01", FMT["mov"], "16.1 GB", "Matches checksum list (Silverstack, 3 Nov)"),
        ("ok", "A002_C010_1103KL.mov", BASE + "A-Cam/Card 01", FMT["mov"], "11.9 GB", "Every frame parsed"),
        ("list", "A002_C009_1103KL.mov", BASE + "A-Cam/Card 01", FMT["mov"], "27.5 GB", "Matches checksum list (Silverstack, 3 Nov)"),
        ("ok", "Interview_cam1.mxf", BASE + "Interview/Cam 1", FMT["mxf"], "38.8 GB", "Every frame parsed"),
        ("ok", "Room_tone_02.wav", BASE + "Audio/Zoom F6", FMT["wav"], "212 MB", "Every frame parsed")]

def running_state():
    center = '<div class="pv">38<em>%</em></div><div class="ph">Checking</div>'
    stats = (stat("Checked", "412", "of 1,284 files") + stat("Read", "318 GB", "of 836 GB") +
             stat("Time left", "about 3 hr 30 min", "at this speed") + stat("Elapsed", "52:10", "started 1:04 PM"))
    hero = (f'<div class="card irun">{ring(.38, 412 / 1284, center)}<div class="rside">'
            f'<div class="spd"><b>41.2</b><span>MB/s</span><span class="grow"></span><div class="key"><span><i class="kc"></i>Read 38%</span><span><i class="kv"></i>Files 412 of 1,284</span></div></div>'
            f'{spark(speed_series(), 775)}<div class="stats4">{stats}</div></div></div>')
    note = (f'<div class="pace">{icon("network")}<span>Limit right now: the network. 02_CLIENTS is answering at 41 MB/s; a 1 Gb/s link usually manages about 100. '
            'The server may be busy, or the Mac may be on Wi-Fi.</span></div>')
    now = (f'<div class="card nowc"><div class="vic" style="color:#8C5CFF">{icon("film-strip")}</div>'
           f'<div class="ln2"><b>A007_C012_1103XY.mov</b><small>ProRes 422 HQ  ·  3840×2160</small></div>'
           f'<div class="nact"><div class="nl"><span>Parsing frames 1,820 of 4,312</span><em>42%</em></div><div class="meter work"><i style="width:42%"></i></div></div>'
           f'<span class="rs nsz">38.2 GB</span><span class="spin"></span></div>')
    rows = (frow(*BAD1, V_BAD1) + frow(*BAD2, V_BAD2) + frow(*SUS1, V_SUS1) + "".join(frow(*g) for g in GOOD))
    lst = (f'<div class="card ilist"><div class="ltitle"><span>Found so far</span><span class="grow"></span>{seg(["Problems <em>3</em>", "All <em>412</em>"], 1)}</div>{rows}</div>')
    ctl = f'<button class="quiet">{icon("pause")}Pause</button><button class="quiet red">{icon("stop")}Stop</button>'
    return (tool_head("Integrity", "Checking 20261103 Brace Homes  ·  1,284 files  ·  every frame parsed", ctl) + hero + note + now + lst)

def done_controls():
    """IntegrityView.trailing when finished: Show Report (once the PDF is saved), the Export menu, Change Folders, Check Again."""
    return (f'<button class="quiet cy">{icon("file-text")}Show Report</button>'
            f'<span class="xmenu">{icon("export")}Export{icon("caret-down","cd")}</span>'
            f'<button class="quiet">{icon("folder")}Change Folders</button>'
            f'<button class="glow sm">{icon("shield-check")}Check Again</button>')

def cbx(on):
    return f'<span class="cbx{" on" if on else ""}">{icon("check") if on else ""}</span>'

def setup_state():
    """IntegritySetup: two drop cards, How each file is checked, the decode and report checkboxes (report on by default)."""
    def frow_(drive, name, path, size, files):
        ic, col = DRV[drive]
        return (f'<div class="crow"><span class="sic" style="color:#4DBFFF">{icon("folder")}</span><span class="fn"><b>{name}</b>{loc(drive, path)}</span>'
                f'<span class="csz"><b>{size}</b><small>{files}</small></span><span class="ib ghostx">{icon("x")}</span></div>')
    fold = (f'<div class="card pane"><div class="phead"><b>Folders to check</b><span class="grow"></span><button class="quiet sm">{icon("plus")}Add…</button></div>'
            f'{frow_("02_CLIENTS", "20261103 Brace Homes", "/2026", "836 GB", "1,284 files")}</div>')
    back = (f'<div class="card pane"><div class="phead"><b>Other copies</b><span>optional</span><span class="grow"></span><button class="quiet sm">{icon("plus")}Add…</button></div>'
            f'{frow_("Cold Storage", "Brace Homes", "/2026", "836 GB", "1,284 files")}</div>')
    how = [("list-checks", "Checksum lists first", "An MHL or checksum list in the folder (Stowmap, Silverstack, ShotPut, Hedge) is the strongest proof. Every file it covers is checksummed and compared."),
           ("film-strip", "Video, frame by frame", "QuickTime and MP4: every frame is found through the file’s index and checked against its codec. MXF: every packet walked."),
           ("image", "Pictures and documents", "Photos and camera raw files are decoded in full; PNG and ZIP-based files checked against their built-in checksums; PDFs opened."),
           ("file", "Everything else", "Every byte is read, which finds unreadable sectors and files that are only zeros.")]
    rows = "".join(f'<div class="get"><span class="gi">{icon(ic)}</span><span><b>{t}</b><small>{d}</small></span></div>' for ic, t, d in how)
    def chk(on, t, d):
        return f'<div class="ick">{cbx(on)}<span><b>{t}</b><small>{d}</small></span></div>'
    opts = ('<div class="icks">' +
            chk(False, "Also decode every video frame", "Plays each clip through macOS’s own decoders, as an editing app would. Much slower; uses the processor.") +
            chk(True, "Save a report (PDF) when the check finishes",
                "What each file showed, with the footage details and a contact sheet. Saved in the checked folder, or in Documents › Stowmap Reports for camera cards and read-only drives.") +
            '<div class="xo xin ilook"><span>Contact sheet look</span><button class="quiet mn">Rec.709' + icon("caret-up-down", "cd") + '</button>'
            '<span class="xh">Log clips only. Proxies are never changed.</span></div>'
            '</div>')
    card = f'<div class="card ihow"><div class="ctitle">How each file is checked</div>{rows}{opts}</div>'
    foot = (f'<div class="go"><div class="sum"><span>Nothing in the folders is changed. Files are only read.</span></div>'
            f'<button class="glow xl">{icon("shield-check")}Check Files</button></div>')
    return (tool_head("Integrity", "Checks every file for damage: video frame by frame, pictures decoded, archives against their own checksums.") +
            f'<div class="split isplit">{fold}{back}</div>{card}{foot}')

def results_state():
    C = [("1,198", "Good", "Every frame parsed or matched", "check-circle", G),
         ("83", "Read only", "No format check for this type", "eye", "rgba(255,255,255,.75)"),
         ("1", "Suspect", "Plays, but may be cut short", "warning", A),
         ("2", "Damaged", "Needs a clean copy", "x-circle", R)]
    summary = '<div class="card isum">' + "".join(
        f'<div class="icnt"><span class="ci" style="color:{c}">{icon(ic)}</span><div class="cl1"><b>{n}</b><span style="color:{c}">{l}</span></div><small>{s}</small></div>'
        for n, l, s, ic, c in C) + '</div>'
    # frames strip: 4,312 frames, zeros at 2,114–2,160
    a0, a1 = 2114 / 4312 * 100, 2160 / 4312 * 100
    strip = (f'<div class="fstrip"><div class="fbar"><i class="okp" style="width:{a0:.2f}%"></i><i class="badp" style="left:{a0:.2f}%;width:{max(a1-a0, .9):.2f}%"></i>'
             f'<i class="okp" style="left:{a1:.2f}%;width:{100-a1:.2f}%"></i></div>'
             f'<div class="fl"><span>0:00</span><span class="fm" style="left:{a0:.2f}%">1:28</span><span>2:59  ·  4,312 frames</span></div></div>')
    cand_a = (f'<div class="cand good"><span class="ks" style="color:{G}">{icon("check-circle")}</span>'
              f'<div class="cmain">{loc("Cold Storage", "/2026/Brace Homes/A003_C004_1103QH.mov")}'
              f'<span class="cv" style="color:{G}">Clean: every frame parsed  ·  differs from the damaged file in 1 place (48 MB)</span></div>'
              f'<button class="quiet">{icon("magnifying-glass")}Show in Finder</button><button class="glow sm">{icon("tray-arrow-down")}Restore</button></div>')
    cand_b = (f'<div class="cand"><span class="ks" style="color:{R}">{icon("x-circle")}</span>'
              f'<div class="cmain">{loc("LaCie 5TB Shuttle", "/Brace Homes/…/A003_C004_1103QH.mov")}'
              f'<span class="cv" style="color:{R}">Same damage: frames 2,114–2,160 are zeros here too</span></div>'
              f'<button class="quiet">{icon("magnifying-glass")}Show in Finder</button></div>')
    body = (f'<div class="xbody"><div class="xs">Frames 2,114–2,160 are zeros, starting 1.4 GB into the file. It plays until 1:28, then stops.</div>{strip}'
            f'<div class="xh">Other copies <em>found on 2 drives</em></div>{cand_a}{cand_b}'
            '<div class="xn">Restore puts the clean copy at the original path and keeps the damaged file as “A003_C004_1103QH (damaged).mov”. Resolve keeps its links.</div></div>')
    first = (f'<div class="xrow">{frow(*BAD1, "47 frames are zeros", "open")}{body}</div>')
    rows = first + frow(*BAD2, V_BAD2) + frow(*SUS1, V_SUS1)
    lst = (f'<div class="card ilist res"><div class="ltitle"><span>Files</span><span class="grow"></span>{seg(["Problems <em>3</em>", "All <em>1,284</em>"], 0)}</div>{rows}</div>')
    ctl = done_controls()
    def src(tile_html, name, sub, note, tone=""):
        return (f'<div class="bsrc">{tile_html}<div class="ln2"><b>{name}</b><small>{sub}</small></div><span class="bn {tone}">{note}</span></div>')
    def dt(d): ic, col = DRV[d]; return f'<div class="vic" style="color:{col}">{icon(ic)}</div>'
    backups = ('<div class="card bcard"><div class="ltitle"><span>Where other copies are looked for</span><span class="grow"></span><em class="lnote">Matched by name, size and date</em></div>' +
               src(dt("Cold Storage"), "Cold Storage", "/2026/Brace Homes", "1,284 of 1,284 files have a copy", "g") +
               src(dt("LaCie 5TB Shuttle"), "LaCie 5TB Shuttle", "/Brace Homes", "612 of 1,284 files have a copy") +
               src(f'<div class="vic" style="color:rgba(255,255,255,.7)">{icon("file-text")}</div>', "Brace Homes 3 Nov.mhl", "Silverstack checksum list  ·  02_CLIENTS", "Checked 512 files against it") + '</div>')
    return tool_head("Integrity", "Finished  ·  1,284 files in 2 hr 21 min  ·  3 need attention", ctl) + summary + lst + backups

def row_state():
    """One damaged row opened, written for someone who has never heard of a checksum."""
    C = [("1,198", "Good", "Every frame parsed or matched", "check-circle", G),
         ("83", "Read only", "No format check for this type", "eye", "rgba(255,255,255,.75)"),
         ("1", "Suspect", "Plays, but may be cut short", "warning", A),
         ("2", "Damaged", "Needs a clean copy", "x-circle", R)]
    summary = '<div class="card isum">' + "".join(
        f'<div class="icnt"><span class="ci" style="color:{c}">{icon(ic)}</span><div class="cl1"><b>{n}</b><span style="color:{c}">{l}</span></div><small>{s}</small></div>'
        for n, l, s, ic, c in C) + '</div>'
    def card(tone, ic, col, head, drive, path, detail, buttons):
        return (f'<div class="pc {tone}"><span class="ks" style="color:{col}">{icon(ic)}</span>'
                f'<div class="pcm"><div class="pch" style="color:{col}">{head}</div>{loc(drive, path)}<div class="pcd">{detail}</div></div>'
                f'<div class="pcb">{buttons}</div></div>')
    finder = f'<button class="quiet">{icon("magnifying-glass")}Show in Finder</button>'
    good = card("good", "check-circle", G, "Good copy — use this one", "Cold Storage", "/2026/Brace Homes/A003_C004_1103QH.mov",
                "Passes every check. Differs from the damaged file only where it is damaged (1 place, 48 MB).",
                f'<button class="glow sm">{icon("arrow-clockwise")}Replace with This Copy</button>' + finder)
    bad = card("bad", "x-circle", R, "Also damaged", "LaCie 5TB Shuttle", "/Brace Homes/A-Cam/Card 02/A003_C004_1103QH.mov",
               "Frames 2,114–2,160 are zeros here too.", finder)
    body = ('<div class="rx">'
            '<div class="rsec"><div class="rlab">What’s wrong</div>'
            '<div class="rsent">Frames 2,114–2,160 are zeros, the first at 1:28 (1.4 GB in).</div>'
            '<div class="rq">Checked by parsing every frame.</div></div>'
            '<div class="rsec"><div class="rlab">Other copies of this file</div>'
            '<div class="rexp">Stowmap looked for files with the same name on Macintosh HD, LaCie 5TB Shuttle and Cold Storage, '
            'checked each one the same way, and compared it with this file.</div>'
            f'{good}{bad}'
            '<div class="rnote">Replace with This Copy puts the good copy where the damaged file was and keeps the damaged one beside it as '
            '<span class="nw">“A003_C004_1103QH (damaged).mov”</span>. Resolve and Premiere keep their links.</div></div>'
            f'<div class="rfoot"><button class="quiet">{icon("folder-plus")}Add a Backup Folder…</button>'
            '<span>Have another copy somewhere else? Add its folder and Stowmap checks it too.</span></div></div>')
    first = f'<div class="xrow">{frow(*BAD1, "47 frames are zeros", "open")}{body}</div>'
    rows = first + frow(*BAD2, V_BAD2) + frow(*SUS1, V_SUS1)
    lst = (f'<div class="card ilist res rowv"><div class="ltitle"><span>Files</span><span class="grow"></span>{seg(["Problems <em>3</em>", "All <em>1,284</em>"], 0)}</div>{rows}</div>')
    ctl = done_controls()
    return tool_head("Integrity", "Finished  ·  1,284 files in 2 hr 21 min  ·  3 need attention", ctl) + summary + lst

EXTRA = """
.isplit{flex:none;height:150px}
.ihow{flex:1;min-height:0;padding:8px 8px 12px;display:flex;flex-direction:column;gap:2px}
.icks{display:flex;flex-direction:column;gap:10px;margin:6px 10px 0;padding-top:12px;box-shadow:0 -1px 0 rgba(255,255,255,.07)}
.ick{display:flex;align-items:flex-start;gap:10px}
.ick .cbx{margin-top:2px}
.ick span:last-child{display:flex;flex-direction:column;gap:2px}
.ick b{font-size:12.5px;font-weight:600}.ick small{font-size:11.5px;font-weight:400;color:rgba(255,255,255,.55)}
.xmenu{display:inline-flex;align-items:center;gap:6px;font-size:12.5px;font-weight:600;color:rgba(255,255,255,.85);padding:0 4px}
.xmenu .i{width:13px;height:13px}.xmenu .cd{width:9px;height:9px;opacity:.6}
.irun{display:flex;align-items:center;gap:26px;padding:20px 22px 20px 20px;flex:none}
.iring{position:relative;width:200px;height:200px;flex:none}
.iring svg{display:block}
.irun .pv{font-size:48px}.irun .pv em{font-size:22px}
.irun .ph{font-size:12.5px;margin-top:4px}
.irun .spd b{font-size:34px;letter-spacing:-.03em}
.irun .spd>span{font-size:14px}
.irun .spark{margin:10px 0 14px}
.pace .i{width:14px;height:14px}

.nowc{display:grid;grid-template-columns:32px 280px minmax(0,1fr) 70px 14px;align-items:center;gap:14px;padding:10px 16px 10px 12px;flex:none;background:rgba(255,255,255,.08)}
.nowc .ln2 b{font-size:13px}
.nact{display:flex;flex-direction:column;gap:7px;min-width:0}
.nl{display:flex;justify-content:space-between;font-size:11.5px;font-weight:500;color:rgba(255,255,255,.7);font-variant-numeric:tabular-nums}
.nl em{font-style:normal;font-weight:600;color:#40D9FF}
.nowc .meter{height:5px}
.nsz{font-size:12.5px}
.nowc .spin{width:12px;height:12px}

.ilist{flex:1;min-height:0;overflow:hidden;padding:6px 8px 8px;display:flex;flex-direction:column;gap:1px;-webkit-mask-image:linear-gradient(#000 calc(100% - 48px),transparent calc(100% - 4px));mask-image:linear-gradient(#000 calc(100% - 48px),transparent calc(100% - 4px))}
.ilist.res{-webkit-mask-image:none;mask-image:none;flex:none}
.bcard{flex:1;min-height:0;padding:4px 8px 6px;display:flex;flex-direction:column}
.lnote{font-style:normal;font-size:11px;font-weight:500;color:rgba(255,255,255,.45);padding-right:6px}
.bsrc{display:grid;grid-template-columns:32px minmax(0,1fr) auto;align-items:center;gap:12px;padding:5px 16px 5px 10px}
.bsrc+.bsrc{box-shadow:0 -1px 0 rgba(255,255,255,.06)}
.bn{font-size:11.5px;font-weight:500;color:rgba(255,255,255,.6);font-variant-numeric:tabular-nums;white-space:nowrap}
.bn.g{color:#59E699}
.ltitle{display:flex;align-items:center;gap:10px;padding:4px 4px 8px 10px;font-size:13px;font-weight:700}
.ltitle .seg span{padding:6px 12px;font-size:11.5px}
.ltitle .seg em{font-style:normal;font-weight:500;color:rgba(255,255,255,.5);margin-left:2px;font-variant-numeric:tabular-nums}
.ltitle .seg span.on em{color:rgba(255,255,255,.8)}
.irow{display:grid;grid-template-columns:14px 186px minmax(0,1fr) 96px 58px 330px;align-items:center;gap:12px;padding:6px 10px;border-radius:8px;font-size:12px;flex:none}
.irow .cn{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.irow .ks .i,.cand .ks .i{width:14px;height:14px}
.fmt{font-size:11px;font-weight:500;color:rgba(255,255,255,.55);white-space:nowrap}
.vd{font-size:11.5px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.irow .rs{font-size:12px}

.isum{display:grid;grid-template-columns:repeat(4,1fr);flex:none;padding:14px 0}
.icnt{display:grid;grid-template-columns:36px 1fr;column-gap:12px;row-gap:3px;align-items:center;padding:0 18px;box-shadow:-1px 0 0 rgba(255,255,255,.08)}
.icnt:first-child{box-shadow:none}
.icnt .ci{grid-row:1/3}
.cl1{display:flex;align-items:baseline;gap:8px;align-self:end}
.cl1 b{font-size:26px;font-weight:700;letter-spacing:-.02em;line-height:1;font-variant-numeric:tabular-nums}
.cl1 span{font-size:13px;font-weight:600}
.icnt small{font-size:11px;font-weight:400;color:rgba(255,255,255,.5);letter-spacing:0;align-self:start;white-space:nowrap}

.xrow{border-radius:12px;background:rgba(255,255,255,.05);margin-bottom:4px;flex:none}
.xrow .irow.open .cn{font-weight:600}
.xbody{padding:0 16px 14px 36px;display:flex;flex-direction:column}
.xs{font-size:12.5px;line-height:1.4;color:rgba(255,255,255,.85)}
.fstrip{margin:10px 0 12px;max-width:520px}
.fbar{position:relative;height:6px;border-radius:99px;background:rgba(255,255,255,.08)}
.fbar i{position:absolute;top:0;height:100%}
.fbar .okp{background:rgba(89,230,153,.55);border-radius:99px}
.fbar .okp:first-child{left:0}
.fbar .badp{background:#FF6666;top:-3px;height:12px;border-radius:2px;box-shadow:0 0 0 2px #1e1e26}
.fl{position:relative;display:flex;justify-content:space-between;margin-top:7px;font-size:10.5px;font-weight:500;color:rgba(255,255,255,.45);font-variant-numeric:tabular-nums}
.fl .fm{position:absolute;transform:translateX(-50%);color:#FF6666;font-weight:600}
.xh{font-size:11.5px;font-weight:600;color:rgba(255,255,255,.75);margin-bottom:6px}
.xh em{font-style:normal;font-weight:400;color:rgba(255,255,255,.45);margin-left:6px}
.cand{display:grid;grid-template-columns:14px minmax(0,1fr) auto auto;align-items:center;gap:12px;padding:10px 12px;border-radius:10px;background:rgba(0,0,0,.18);box-shadow:inset 0 0 0 1px rgba(255,255,255,.06)}
.cand+.cand{margin-top:6px}
.cand.good{background:rgba(89,230,153,.07);box-shadow:inset 0 0 0 1px rgba(89,230,153,.20)}
.cand:not(.good){grid-template-columns:14px minmax(0,1fr) auto}
.cmain{display:flex;flex-direction:column;gap:6px;min-width:0}
.cmain .loc small{font-size:11.5px;color:rgba(255,255,255,.7)}
.cand .cv{font-size:11.5px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.xn{font-size:11px;line-height:1.45;color:rgba(255,255,255,.5);margin-top:10px}
.rowv{flex:1}
.rx{padding:2px 16px 14px 36px;display:flex;flex-direction:column;gap:14px}
.rsec{display:flex;flex-direction:column}
.rlab{font-size:11.5px;font-weight:600;color:rgba(255,255,255,.55);margin-bottom:5px}
.rsent{font-size:14px;font-weight:500;line-height:1.35;color:#fff;font-variant-numeric:tabular-nums}
.rq{font-size:11.5px;line-height:1.35;color:rgba(255,255,255,.45);margin-top:4px}
.rexp{font-size:12.5px;line-height:1.45;color:rgba(255,255,255,.75);max-width:720px;margin-bottom:10px}
.pc{display:grid;grid-template-columns:16px minmax(0,1fr) auto;align-items:center;column-gap:12px;padding:12px 12px 12px 14px;border-radius:10px}
.pc+.pc{margin-top:8px}
.pc>.ks{align-self:start;margin-top:1px}
.pc .ks .i{width:16px;height:16px}
.pc.good{background:rgba(89,230,153,.08);box-shadow:inset 0 0 0 1px rgba(89,230,153,.24)}
.pc.bad{background:rgba(255,102,102,.06);box-shadow:inset 0 0 0 1px rgba(255,102,102,.18)}
.pcm{display:flex;flex-direction:column;gap:6px;min-width:0}
.pch{font-size:14px;font-weight:600;line-height:1.3}
.pcm .loc small{font-size:11.5px;color:rgba(255,255,255,.6)}
.pcd{font-size:12.5px;line-height:1.4;color:rgba(255,255,255,.82)}
.pcb{display:flex;align-items:center;gap:8px}
.rnote{font-size:11.5px;line-height:1.45;color:rgba(255,255,255,.5);margin-top:10px;max-width:760px}
.rnote .nw{white-space:nowrap}
.rfoot{display:flex;align-items:center;gap:12px;padding-top:12px;box-shadow:0 -1px 0 rgba(255,255,255,.07);font-size:12px;color:rgba(255,255,255,.6)}
"""

CSS = open(os.path.join(ROOT, "interface.css")).read() + RAIL.CSS + EXTRA
STATES = {"setup": (setup_state, None), "running": (running_state, .38), "results": (results_state, None), "row": (row_state, None)}
pages = "".join(f'<section class="win" data-s="{k}">{rail(b)}<main class="main">{fn()}</main></section>' for k, (fn, b) in STATES.items())
doc = f'''<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Stowmap Integrity design</title><meta name="viewport" content="width=device-width,initial-scale=1">
<style>{CSS}</style></head><body>
{pages}
<script>const s=new URLSearchParams(location.search).get("s");if(s){{document.body.classList.add("one");document.querySelectorAll(".win").forEach(w=>w.hidden=w.dataset.s!==s)}}</script>
</body></html>'''
open(os.path.join(HERE, "integrity.html"), "w").write(doc)
print("wrote integrity.html", len(doc))
