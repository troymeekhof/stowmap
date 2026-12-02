"""The left rail, shared by build.py and integrity/build.py.
104 px wide. Two groups: Storage (Disk Map, with Duplicates as its sub-item) and File tools (Copy & Verify, Proxies, Integrity,
Test Drive; 1.7). The sub-item is stacked like the main items (26 px tile, label under it), as TopTabs draws it.
Selected item: gradient icon tile and a white 9% plate on the whole button. Busy item: a 2.5 px cyan ring around its tile and
its percent on a second line under the label."""

ITEMS = {"Disk Map": "chart-pie-slice", "Duplicates": "copy", "Copy & Verify": "tray-arrow-down", "Proxies": "film-slate",
         "Integrity": "shield-check", "Test Drive": "gauge"}


def _ring(frac):
    """Rounded-square progress ring hugging the 34 px tile (3 px outside it), from the top centre, clockwise."""
    s, r = 41, 13            # 41 px box, ring path is a 38.5 px rounded square (radius 13) inset by half the stroke
    o = 1.25
    w = s - 2 * o
    d = (f"M{s/2:.2f} {o}H{s-o-r:.2f}A{r} {r} 0 0 1 {s-o:.2f} {o+r:.2f}V{s-o-r:.2f}A{r} {r} 0 0 1 {s-o-r:.2f} {s-o:.2f}"
         f"H{o+r:.2f}A{r} {r} 0 0 1 {o:.2f} {s-o-r:.2f}V{o+r:.2f}A{r} {r} 0 0 1 {o+r:.2f} {o:.2f}Z")
    return (f'<svg class="rring" width="{s}" height="{s}" viewBox="0 0 {s} {s}">'
            f'<path d="{d}" fill="none" stroke="rgba(255,255,255,.15)" stroke-width="2.5"/>'
            f'<path d="{d}" fill="none" stroke="#40D9FF" stroke-width="2.5" stroke-linecap="round" pathLength="100" '
            f'stroke-dasharray="{frac*100:.2f} 100"/></svg>')


def rail(icon, sel, busy=None):
    """sel: any key of ITEMS. busy: {item: fraction}."""
    busy = busy or {}

    def main(n):
        on = " on" if n == sel else ""
        f = busy.get(n)
        ring = _ring(f) if f is not None else ""
        pct = f'<span class="rpct">{f*100:.0f}%</span>' if f is not None else ""
        return (f'<div class="rb{on}"><span class="rt">{icon(ITEMS[n])}{ring}</span>'
                f'<span class="rl">{n.replace("&", "&amp;")}</span>{pct}</div>')

    on = " on" if sel == "Duplicates" else ""
    sub = (f'<div class="rsub{on}"><i class="rjoin"></i><span class="rst">{icon(ITEMS["Duplicates"])}</span>'
           f'<span class="rsl">Duplicates</span></div>')
    return ('<nav class="rail"><div class="lights"><b></b><b></b><b></b></div>'
            f'<div class="rgrp"><div class="rgl">Storage</div>{main("Disk Map")}{sub}</div>'
            f'<div class="rgrp"><div class="rgl">File tools</div>{main("Copy & Verify")}{main("Proxies")}{main("Integrity")}{main("Test Drive")}</div></nav>')


CSS = """
/* ---- rail (1.6) ---- */
.win{position:relative}
.rail{width:104px;flex:none;background:rgba(0,0,0,.30);border-right:1px solid rgba(255,255,255,.06);display:flex;flex-direction:column;gap:14px;padding-top:46px;position:relative}
.rail .lights{top:13px;left:13px}
.rgrp{display:flex;flex-direction:column;align-items:center;gap:4px}
.rgl{align-self:stretch;padding:0 14px 2px;font-size:9.5px;font-weight:600;line-height:1.2;letter-spacing:.02em;text-transform:uppercase;color:rgba(255,255,255,.35)}
.rb{width:84px;border-radius:12px;display:flex;flex-direction:column;align-items:center;padding:9px 0 8px}
.rb.on{background:rgba(255,255,255,.09)}
.rt{position:relative;width:34px;height:34px;border-radius:10px;background:rgba(255,255,255,.08);display:grid;place-items:center;color:#fff;flex:none}
.rb.on .rt,.rsub.on .rst{background:linear-gradient(135deg,#8C5CFF,#40D9FF)}
.rt .i{width:16px;height:16px}
.rring{position:absolute;left:-3.5px;top:-3.5px;overflow:visible}
.rl{margin-top:6px;font-size:11px;font-weight:600;line-height:1.25;color:rgba(255,255,255,.7);white-space:nowrap}
.rb.on .rl{color:#fff}
.rpct{margin-top:1px;font-size:10px;font-weight:600;line-height:1.25;color:#40D9FF;font-variant-numeric:tabular-nums}
.rsub{position:relative;width:84px;border-radius:10px;display:flex;flex-direction:column;align-items:center;gap:4px;padding:7px 0}
.rsub.on{background:rgba(255,255,255,.09)}
.rjoin{position:absolute;left:41.5px;top:-6px;width:1px;height:8px;background:rgba(255,255,255,.15)}
.rst{width:26px;height:26px;border-radius:8px;background:rgba(255,255,255,.08);display:grid;place-items:center;color:#fff;flex:none}
.rst .i{width:12px;height:12px}
.rsl{font-size:10.5px;font-weight:600;color:rgba(255,255,255,.7);white-space:nowrap}
.rsub.on .rsl{color:#fff}
"""
