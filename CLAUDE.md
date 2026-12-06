# Stowmap — project notes for Claude Code

Native SwiftUI **disk-space analyzer** for macOS 13+ (universal). Owner: Troy Meekhof (Mid-July Media).
Sibling of Pulse (`troymeekhof/pulse`): same stack, same visual language, same release flow.
Separate product. Original name, icon and UI; never borrow another app's name, look or assets.

Troy prefers brief, actionable answers. Don't over-explain; ask only on real decisions.

## Layout

See the Files table in README.md. Key types:
- `FileNode` (Model.swift): the scan tree. Built on worker threads; each folder node is mutated only
  by the worker that owns it. Kinds: folder, file, smallFiles (per-folder roll-up of files < 128 KB),
  hiddenSpace (volume-used minus scanned, added at the root).
- `ScanContext` / `DiskScanner` (DiskScanner.swift): OperationQueue + DispatchGroup walker.
  Folders shallower than `parallelDepth` get their own worker. Dedupe by (dev, inode) for hard links
  and directories (firmlinks). On the startup disk `/System/Volumes` is walked last.
- `ScanSession` (AppModel.swift): one per sidebar entry: phase, result, focus folder, collector.
- `ScanStore`: per-volume saved index in `~/Library/Application Support/Stowmap/Index` (JSON + lzfse,
  entries under ~1 MB rolled up).

## Features (as of 1.9)

Sidebar: search across scanned drives, Duplicates, Copy & Verify, drive list, Scan All Drives, Leave Feedback.
- Maps (Map / Tree / File Types / Largest Files), Collector → Trash, or confirmed permanent delete on
  volumes without a Trash. A network share's map shows only that share's contents.
- Duplicates (Tools.swift): same length → sampled fingerprint → optional full verify. Results are rolled
  up into matching folders. Filters: minimum size, skip system/app files (default on), ignored folders.
  `SystemPaths.isProtected` blocks collecting macOS's own files everywhere.
- Copy & Verify (Transfer.swift, TransferModel.swift, Views/TransferViews.swift): up to three
  destinations, xxHash64/MD5/SHA-256, temp-name writes then rename, conflict policies, MHL + plain
  checksum lists, pause/stop. Check a Copy compares two folders.
- Queue (TransferModel.swift): `QueueJob` rows; each running job is a `JobRun` (own engine, timer, live
  state). `advance()` starts every waiting job whose devices (`Hardware.deviceKey`: physical disk, or
  "network" for any share) are free, up to `maxTogether`; a job never jumps an earlier one waiting for the
  same device. The queue is a column beside the form; picking a job shows it in full. `DockProgress` draws
  the queue bar on the Dock icon. Listing uses `DirLister.bulk`, a level at a time in parallel.
- Rail (`TopTabs`, MainViews.swift), 104 pt, two groups: Storage (Disk Map, with Duplicates under it) and File tools
  (Copy & Verify, Proxies, Integrity, Test Drive; Proxies (3 tabs) and Test Drive screens in Views/ToolPanes.swift); larger tiles, names always shown, a progress ring around a busy tile.
  The sidebar is drives only. Duplicates has a tick box per scanned drive (`dupExcluded`).
- Integrity (Integrity.swift, IntegrityMedia.swift, IntegrityScan.swift, IntegrityModel.swift,
  Views/IntegrityViews.swift): checks every file under chosen folders. Order: checksum list (MHL 1.x,
  ASC MHL, plain lists) → format check (MOV/MP4 frame by frame for ProRes/H.264/HEVC/DNx/MJPEG, MXF KLV
  walk, ImageIO decode + PNG CRCs + JPEG markers, ZIP/gzip CRCs, RIFF/IFF, PDFKit, SQLite integrity_check)
  → read every byte. Frame rules tripped by ~every frame are treated as an odd writer, not damage.
  `IOMeter` times drive waits for the bottleneck line. `CopyHunt` finds copies by name (maps + backup
  folders), compares bytes, restores in place keeping "Name (damaged).ext". Self-test: SelfTestIntegrity.swift.
- 1.7 DIT tools:
  - Offload report (OffloadReport.swift reads media, OffloadReportPDF.swift draws; Views/CopyExtraOptions.swift):
    `TransferOptions.report`; made in `JobRun.finished()` before onFinish, written to each destination root.
  - Name prefix (NamePrefix.swift): applied once in the engine's copyFile, so destination path, conflicts,
    FileResult.rel and MHL all use the prefixed name. Check a Copy against a prefixed copy reports names as missing.
  - Resolve proxies (Proxies.swift, ProxyQueue.swift, Views/ProxyViews.swift): `<clipdir>/Proxy/<base>.mov`,
    same timecode/duration/audio channels; an external queue job kind `.proxies`; auto-run after a copy that ends
    `.done` with `options.proxies.enabled`, from the first destination.
  - Offload presets (Presets.swift, CardDetect.swift, OffloadAutomation.swift, Views/PresetViews.swift): JSON in
    Application Support/Stowmap/Presets.json; mount hook in AppModel; ejects only when the job is `.done`, verify
    isn't off, zero problems and no destination dropped out. Source folders that couldn't be listed are problems.
  - Test Drive (DriveCheck.swift, Views/DriveCheckViews.swift): rail screen, sidebar right-click, drive header; history in
    Application Support/Stowmap/DriveTests.json.
- 1.8:
  - Integrity report (IntegrityReport.swift; reuses OffloadReport.Canvas/Ink/analyzeAll/formatCell): `IntegrityModel.report`
    (default on). Written once per check: right away when clean, after the copy hunt when there are problems. Saved in
    each checked folder; camera cards / read-only / unwritable → ~/Documents/Stowmap Reports. Save PDF Report… re-renders.
  - Colour in reports (`OffloadReport.ColorInfo`): primaries, transfer/log, gamut, matrix, range, chroma from format
    description, avcC/hvcC, metadata keys and Sony M01.XML (overrides stream tags). Never guessed from names.
  - Queue: `QueueJob.after` makes a job wait for another (proxies wait for their copy and are queued with it,
    `queueProxies`/`settleProxies`); right-click menu (pause, stop, reorder, Change Settings… for waiting copies);
    `queueSecondsLeft()` lays waiting jobs behind the drives they share.
- 1.9:
  - Card memory (CardLedger.swift, Views/CardLedgerViews.swift, SelfTestCardLedger.swift): JSON in Application
    Support/Stowmap/CardLedger.json (≤100 cards, ≤150k files, ≤40 offloads per card). `JobRun.finished()` calls
    `CardLedger.recordFinished` for every copy; `LedgerCore.records` keeps, per card volume (`CardDetect.isCardVolume`),
    the files in every destination's manifest (verify not off), keyed by path from the card root; copies store the plan
    rel (before NamePrefix). Recognised by volume UUID, else same name + ≥90% files by rel/size/mtime (then adopts the
    new UUID). Checked on mount and at launch via OffloadAutomation's hooks; only camera cards (CardDetect.detect) or
    drives offloaded mostly whole; destination drives skipped. `assess` stats copies on mounted destinations (15 s cap);
    unplugged ones count from the ledger with a note. States: safe / partly / never / changed / missingCopies.
    Banner on Copy & Verify (Offload New Files → `TransferModel.enqueueExact`, same layout/prefix/hash as the last
    offload), sidebar badge, notification on mount unless a preset started or offered (`OffloadAutomation.hasActivity`).
  - JPEGs from raw photos (RawPhotos.swift `PhotoMaker`, PhotoQueue.swift `PhotoJobs`, Views/PhotoViews.swift; self-test
    SelfTestPhotos.swift with a hand-made linear DNG): CIRAWFilter with camera defaults, orientation applied to the
    pixels (JPEG tagged 1), EXIF/TIFF/GPS/IPTC copied, thumbnail embedded; `<rawdir>/JPEG/<base>.jpg` or a chosen
    folder. Never overwrites: an xattr `com.stowmap.photo-source` (name|size|mtime) marks which raw a JPEG came from;
    same photo → "already had a JPEG", different photo → " 2". 2–4 renders at once. External queue kind `.photos`,
    queued with its copy (`queuePhotos`/`settlePhotos`, like proxies). `TransferOptions.photos` uses
    `@DefaultIfMissing` so presets saved before it still load. Settle runs before `advance()` when a copy ends,
    so a dependent job whose copy failed never starts. `PhotoJPEGSection` is the JPEGs tab of ProxiesView.
  - Camera metadata (CameraMeta.swift, pure; CameraMetaPDF.swift draws; self-test SelfTestCameraMeta.swift):
    `CameraInfo` (body, serial, firmware, reel/scene/take, ISO/EI, shutter angle/speed, WB/tint, ND, lens, focal, iris,
    focus, sensor/project fps → `offSpeed`, record format, look, GPS, date, operator; `fields` = ordered list for a
    later ALE/CSV export). `CameraMeta.read(path:avAsset:)`: Sony M01.XML / same-stem XML (Canon) / P2 CLIP XML →
    AVFoundation metadata keys through the `aliases` table (squashed suffix match; vendor key space names the maker)
    → DJI .SRT → BRAW .sidecar JSON → clip names (RED .RDC, A001C001_YYMMDD, BMD A001_MMDDhhmm_C001). Stills: ImageIO.
    First source to fill a field wins. `OffloadReport.Clip.cameraInfo`, set in `analyze` (inside the per-file timeout).
    Reports: "Camera:" line per body in Footage (replaces "Shot on"), settings line under contact-sheet captions,
    settings on the end of the Format cell only when it fits at normal size. Not read: R3D/BRAW/ARRIRAW/CRM/N-RAW
    headers, MXF KLV, GoPro GPMF.
  - Look (LookTransform.swift, Views/LookViews.swift): `LogCurve` (published inverse curves; each knows whether its
    formula takes 10-bit code/1023 or video-range "IRE"), `Gamut` (published xy primaries, all D65; matrices built at
    run time), Narkowicz ACES-fit tone map, sRGB encode, baked once per (curve, gamut, range) into a 33³ cube run by
    CIColorCube in a colour-managed-off CIContext. Unsupported curves (D-Log, D-Log M, N-Log, BMD Film Gen 1–4) stay
    flat and are named. `CubeFile` parses .cube (1D/3D, DOMAIN_*, sizes > 64 resampled). Contact-sheet look is
    `LookSetting.contactSheet` (UserDefaults `contactSheetLook`), applied in `OffloadReport.analyze` after the Sony
    XML is read; `Clip.look` feeds `LookTransform.reportLine` under both contact sheets. Never applied to proxies.
  - Dailies (Dailies.swift, DailiesQueue.swift, Views/DailiesViews.swift): external queue kind `.dailies`, settings in
    `TransferModel.dailies` (UserDefaults `dailiesSettings`, not in TransferOptions so presets stay decodable);
    `queueDailies(after:)` / `settleDailies` like proxies (form copies only, not presets). H.264 ≤ 1920 wide, AAC
    stereo from the first audio track, burn-ins via CoreText boxes composited in CoreImage. `<folder>/<clip>.mp4`,
    hidden temp name, " 2" on clashes. `CloudFolders` lists ~/Library/CloudStorage + iCloud Drive (no network).
    UI: the rail's Proxies screen has three tabs (Proxies for Resolve / Dailies / JPEGs from Raw); title follows the tab.
  - Queue fix: a finished copy now settles its waiting proxies/dailies before `advance()` (before, advance could start
    them first, even after a failed copy, and a duplicate proxies job was queued).
- 1.10 queue: `advance()` lets jobs share a drive that `Hardware` marks `shareable` (SSDs) while their demand (measured
  `liveSpeed`×1.15 after 8 s, else the slowest drive's rate; renders 250 MB/s) stays under 85% of its rate; blocked jobs hold
  only the drives that are short; `maxTogether` 4; re-run every 5 s from `refreshQueue`. Drag to reorder (`moveWaiting(_:before:)`),
  `rendersLast` (UserDefaults `queueRendersLast`, default on), `ejectWhenDone` (`releaseDrives`, ejects a drive when no unfinished
  job uses it and every job on it ended done), `autoRetry` + `retry(_:)` (re-queues in place with conflict skip, `locate` finds a
  card remounted as "NO NAME 1" only when one drive matches; one automatic retry, or on the next mount), `refreshHolds()` keeps an
  fd open on every local external volume an unfinished job uses (released before `onJobFinished` so presets can eject).
  Queue screen: Views/QueueBoardView.swift (`Pane.queue`, rail group Activity). Card notifications carry an Offload action.
  Transfer engine: a read shorter than the source's current size fails the file.
- Pace.swift: what each drive/link should manage; quiet notes only when a job is well under that.
- Network shares are listed with `getattrlistbulk` (DirLister.bulk), falling back to readdir + stat.
- `design/` is the visual source of truth (stageshow-ui mocks; see design/README.md).

## Build, test, release

- `./build.sh --install` / `./build.sh --package` on a Mac (assembles in `$TMPDIR/stowmap-build`).
- **Self-test:** `Stowmap.app/Contents/MacOS/Stowmap --selftest` checks checksums against reference
  values, runs real copies in a temp folder (verify, mismatch, conflicts, lists), Check a Copy, and the
  bulk folder listing. CI runs it on every build; a release cannot publish unless it passes. Extend
  SelfTest.swift whenever the copy engine or scanner listing changes.
- **CI** (`.github/workflows/`): `build.yml` on every push to main; `release.yml` is run by hand
  (inputs: version, notes, runner). It builds, self-tests, publishes the GitHub release, signs with the
  repo secret `SPARKLE_PRIVATE_KEY` and prepends appcast.xml. Use runner `macos-15`; `macos-14` is
  retired and `macos-latest` never gets a machine. GitHub's Mac queue can take 1–15 minutes and
  sometimes cancels; re-run it. Building on Troy's Mac avoids the queue.
- **Never let a build on main fail (Troy's rule).** Every app change goes to the `check` branch first
  (`git push -f origin HEAD:check`): `check.yml` builds and self-tests and never reports as failed (no emails);
  read the `CHECK-RESULT` line and any `FAIL` lines in its log. Only push to main once it says
  build=success test=success. Commit with explicit paths (`git commit <paths>`); never leave files staged
  from a backup, or they ride along into the next commit (that published an unfinished site once).
- `pages.yml` publishes `docs/` to the `gh-pages` branch, which GitHub Pages serves.
- The update feed is cached for five minutes, so the app sees a release a few minutes after it publishes.
- `GlassCapsule` uses macOS 26 Liquid Glass behind `#if compiler(>=6.2)` so older Xcode still builds.

## Updates (free, no Apple Developer Program)

- Repo must stay **public** so Sparkle can fetch `appcast.xml` and release assets anonymously.
- Sparkle 2 via SwiftPM. Daily check; the user is prompted (`SUAutomaticallyUpdate` is false).
- `SUPublicEDKey` is the **same key as Pulse**. The private key is in Troy's login Keychain and in the
  repo secret. Losing it means installed copies can never update.
- `release.sh` still works for releasing from a Mac.
- Ad-hoc signed: first install needs "Open Anyway" once, and macOS forgets Full Disk Access after each
  update. A Developer ID ($99/yr) would fix both.

## Working with Troy

- He tests every release on real drives (Mac SSD, externals, a multi-share NAS on a 1 Gb link) and
  sends screenshots. Nothing has been run by anyone else.
- Say plainly what was compiled, what the self-test covered, and what has never been run.
- Don't publish changes he asked to hold; a queued release builds whatever is newest on main.
- Feedback form: set `StowmapFeedbackEmail` in Info.plist once he gives an address; until then it opens
  a GitHub issue.

## Website

`docs/` is published to GitHub Pages by `pages.yml` (via the `gh-pages` branch). Static, no build step.
Copy must pass the `banned` skill; no competitor names (`docs/_src/check.py` enforces it).
**Standing rule from Troy:** every change to the app's function or layout also updates the website in the
same round: page copy, FAQ and JSON-LD, `llms.txt`, and any stills (`docs/assets/img`, from `design/shots`)
and videos (`docs/_src/motion`) that show the changed screens. Keep `design/` in step with the app first.

## Possible follow-ups

- Suggest near-copy folders automatically (Check a Copy needs both folders picked by hand).
- File Types rows that open the largest files of that type.
- Phone-sized cuts of the site videos.
- Privileged helper for protected folders; list/delete local snapshots.
- Growth over time between scans; age filter.
