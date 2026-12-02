# How this site works

- **`docs/` is the website.** GitHub Pages serves it from the `troymeekhof/stowmap` repo at https://troymeekhof.github.io/stowmap/. Plain static files, no build step on Pages (`.nojekyll`).
- **Pages:** `index.html` (landing page), `privacy/index.html`, `404.html`. Shared `assets/style.css` and `assets/site.js`. `robots.txt`, `sitemap.xml`, `llms.txt`, `site.webmanifest`.
- **Paths are relative** so the site works under `/stowmap/`. The one exception is `404.html`, which GitHub serves at any depth, so it uses `/stowmap/...`. If the site moves to a custom domain, change those to `/...`, add a `CNAME` file, and replace `https://troymeekhof.github.io/stowmap/` in the canonical, Open Graph, JSON-LD, `robots.txt`, `sitemap.xml` and `llms.txt`.
- **Edit pages by hand**, smallest change possible. `_src/build_pages.py` is the script that wrote the first version of the three pages (it keeps the FAQ and its JSON-LD in one list). It is a record, not a generator: if you rerun it, hand edits to those pages are lost.
- **Check before pushing:** `python3 _src/check.py` (links, anchors, JSON-LD, FAQ parity, one h1, image alt and sizes, sitemap, banned phrases, competitor names).
- **Copy rules:** short and plain, no competitor names, facts only from the app. Run new copy through the banned list.
- Add one line to `_src/CHANGELOG.md` with each change.

## Faux UI, stills and videos (`_src/motion/`)

Everything that looks like the app is drawn from the app's interface design (`design/interface.html` and `design/interface.css` in the repo root, plus `design/integrity/build.py` for the Integrity page) and checked against the SwiftUI views in `Sources/Stowmap/Views/`. `interface.css` here is a verbatim copy; `stowmap-ui.js` is a JavaScript port of the design so the same markup can be animated. Parts that are newer than `interface.css` (the rail, the queue column, the running copy view as the app draws it, Integrity, the Dock bar) carry their styles in `Stow.CSS_EXTRA` at the end of `stowmap-ui.js`. If the design changes, copy the CSS again, update the port, and re-render.

- The window: a 104 px rail on the left (Storage: Disk Map with Duplicates under it; File tools: Copy & Verify, Proxies, Integrity, Test Drive since 1.7; a busy item gets a ring and its percent). The drive sidebar appears only on Disk Map pages. Duplicates, Copy & Verify and Integrity use the full width beside the rail, with the 264 px queue column on the right when the queue is open.
- `campaign.json`: brand, copy and sample data (`data.queue` and `data.integ` hold the queue jobs and the Integrity sample). `scenes.js`: the scenes (`hero`, `scan`, `drill`, `collect`, `copy`, `dups`, `integrity`, `queue`), each a pure function of time. `stage.html`: the page that draws one frame (`window.seek(t)`).
- Cameras: `drill`, `collect` show the main pane of a Disk Map page (sidebar and rail off the left edge). `copy`, `dups`, `queue` show a whole tool page at 1.05x (window 1143x947); `integrity` at 1.15x (1043x864). `scan` shows the rail, the sidebar and the left card.
- Render (needs Playwright and ffmpeg):

      python3 -m http.server 8777 -d docs &
      export NODE_PATH=$(npm root -g)
      node docs/_src/motion/render.js hero out/stowmap-launch              # the full cut, with the title card
      node docs/_src/motion/render.js hero out/stowmap-hero --from 2.2     # the cut the page plays
      node docs/_src/motion/render.js copy out/stowmap-copy                # also: dups (-> stowmap-duplicates), scan, drill, collect, integrity, queue
      node docs/_src/motion/still.js og docs/assets/img/og.png
      node docs/_src/motion/still.js hero poster.png --t 9.3 --nocursor 1   # posters: copy 5.5, dups 7.95, scan 6.8, integrity 9.6, queue 4.2, drill 5.0, collect 3.4

  MP4 is H.264 at CRF 24 (the script default). WebM copies: `ffmpeg -i x.mp4 -c:v libvpx-vp9 -crf 34 -b:v 0 -an x.webm`. Posters are a JPEG and a WebP of one frame at the clip's size.
- The stories: `copy`: a copy to LaCie 5TB Shuttle is already running; Add to Queue starts the Lakeshore copy at once because it uses other drives; the ring's inner green track is the whole queue; New Copy at the end. `integrity` (14 s): a folder on the NAS is checked, a clip with zeroed frames turns up, the row opens on a good copy on Cold Storage, Replace with This Copy, the row turns green; Check Again starts the loop. `queue` (12 s): a copy to Footage SSD, an integrity check on the NAS and a duplicate search are added from their pages; the first two run side by side, the search waits for the copy's drives and then starts; the Dock icon's bar shows the queue.
- `offload-*.webp` and `test-drive-*.webp` (1.7) are the design states `copy-card` and `drive-test`, resized, like `integrity-row-*.webp`. `card-memory-*.webp` and `dailies-*.webp` (1.9) are `copy-ledger` and `dailies`. All are WebP at quality 80 (PIL, method 6), 1200 and 2400 wide.
- The copy form in the `copy` and `queue` clips still shows only the five option cells (no proxies, JPEG, dailies or report rows), and the Integrity setup in the `queue` clip has no Contact sheet look row. They were left as they were in 1.9.
- The four tab stills in `assets/img/view-*.webp` are the design's own renders (`design/shots/*.png`), resized. `check-copy-*.webp` and `search-*.webp` are the main pane of the same renders. The `view-*-crop-880` phone crops show no sidebar and were left as they were.
- The numbers inside the window (sizes, speeds, counts, times) are sample data from the design. Clip time is compressed: jobs that take minutes or hours finish in seconds. Page copy states no speed.
- `qc/` holds the contact sheets and the QC report for the current renders.
- Icons are Phosphor (fill), MIT.

Review screenshots go in `.qa/` at the repo root (ignored by git), never in `docs/`.
