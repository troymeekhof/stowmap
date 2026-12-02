# Stowmap — see what's filling every drive on your Mac

Native SwiftUI disk-space analyzer for macOS 13+ (Apple Silicon + Intel). Internal SSDs, external
drives and NAS shares, each drawn as a map you can click through. It costs nothing, and the only
thing it sends over the network is its own update check.

**Website:** https://troymeekhof.github.io/stowmap/

## Download

**[Download Stowmap.dmg](https://github.com/troymeekhof/stowmap/releases/latest/download/Stowmap.dmg)** — macOS 13 Ventura or newer.

1. Open the DMG and drag **Stowmap** into **Applications**, then open it.
2. First launch only: macOS will warn that it can't verify the app. Click **Done**, then go to
   **System Settings → Privacy & Security** and click **Open Anyway**.
3. Optional, for complete results: **System Settings → Privacy & Security → Full Disk Access** →
   turn on Stowmap, then rescan. Without it macOS hides Mail, Messages, Safari and parts of
   `~/Library` from every app.

Stowmap checks for a new version once a day. Gear menu → **Check for Updates…** checks right away.

## What it does

- **Every drive in one sidebar.** Startup disk, other internal volumes, USB / Thunderbolt / SD
  drives and network shares (SMB, AFP, NFS), each with a live used/free bar. Drives appear and
  disappear as you plug them in. Any folder can be scanned too (button, ⌘O, or drag it onto the window).
- **Map.** A donut chart of the current folder: the biggest items as slices, a ranked list beside
  it. Hover to read sizes, click to go in, breadcrumbs or ⌘↑ to come back.
- **Hidden items included.** Dot-folders and Finder-hidden items are scanned and labelled. One
  toggle folds them away.
- **Hidden space.** The gap between what macOS reports as used and what a scan can reach
  (snapshots, purgeable data, protected system files) is shown as its own entry, so totals match Finder.
- **Finder shortcuts on every row.** Open the folder, reveal the file, Quick Look, copy path,
  open in Terminal (right-click).
- **Tree.** The whole hierarchy as an expandable outline with sizes and percent bars, plus search by name.
- **File Types.** Space by category (Video, Images, Audio, Documents, Code & Data, Archives,
  Apps, System) and by extension, with file counts.
- **Copy & Verify.** Copies files and folders to up to three destinations at once and proves each copy
  with a checksum (xxHash64, MD5 or SHA-256). Each file is written under a temporary name and renamed
  only when complete; existing files are never replaced unless you choose Replace. Writes an MHL and a
  plain checksum list. **Check a Copy** compares a folder with its copy and lists what is missing,
  different or extra.
- **Offload report.** Tick one box and each destination gets a one-page PDF: what was copied, where,
  whether every file verified, and the footage technicals (codec, resolution, frame rate, timecode, audio,
  colour) with a contact sheet. Long card lists continue on extra pages.
- **Camera metadata.** Reports name each camera body (model, serial, lenses, ISO/EI range, shutter, white balance)
  and put a settings line under every contact-sheet frame ("EI 800 · 180° · 5600K · 35mm T2"). Read from what the
  camera wrote: Sony and Canon clip XML, Panasonic P2 XML, ARRI, Blackmagic, iPhone and other QuickTime metadata,
  Blackmagic `.sidecar` files, DJI `.SRT` telemetry, RED/ARRI/Canon clip names (reel), and EXIF in stills. Nothing
  is guessed; raw formats with closed headers (R3D, BRAW, ARRIRAW) only give what their sidecars and names say.
- **Proxies for DaVinci Resolve.** ProRes 422 Proxy / LT or H.264 at half, quarter, 1080 or 720, written to a
  `Proxy` folder beside each clip with the same name, timecode, length and audio channels, so Resolve links
  them on import. Run them after a verified copy or on any folder. Camera raw (BRAW, R3D, ARRIRAW) is left
  alone; Resolve plays it natively.
- **JPEGs from raw photos.** On the Proxies screen, or ticked in Copy & Verify: each raw photo (DNG and Apple
  ProRAW, CR2/CR3, NEF, ARW, RAF, ORF, RW2, PEF, SRW, 3FR, IIQ and more) is developed with macOS's own raw engine
  and the camera's defaults, at full size, 4K or 2K, in sRGB or Display P3, and saved in a `JPEG` folder beside
  it (or a folder you choose) with its EXIF, GPS and IPTC. Never overwrites; cameras macOS can't decode yet are
  noted; CinemaDNG clips are skipped.
- **Contact sheet look.** Log footage in the offload and integrity report contact sheets is shown the way it
  will look graded: a Rec.709 look built from the camera's published log curve and gamut (S-Log2/3, LogC3/4,
  V-Log, C-Log/2/3, Apple Log, F-Log/2, Blackmagic Film Gen 5, RED Log3G10), as shot, or through your own
  .cube LUT. HLG and PQ are tone mapped to SDR. The report says which look was used. Proxies are never changed.
- **Dailies.** H.264 review copies (up to 1920 wide, stereo AAC) with the look baked in and burn-ins: clip name,
  running source timecode, your own text ("For review") and the date. After a verified copy or on any folder,
  saved in Movies › Stowmap Dailies or a Google Drive, Dropbox, OneDrive or iCloud Drive folder, which that
  app then uploads.
- **Offload presets.** Save destinations, folder naming (`{date}`, `{card}`, `{n}` reel numbers) and copy
  settings as a preset. When a matching camera card is plugged in, Stowmap offers the preset, or starts it on
  its own. With Eject when verified, the card is ejected only after every file is verified on every
  destination, then you're told it's safe to format.
- **Card memory.** Stowmap remembers every card it offloads and which files were verified on every
  destination. Plug the card back in and it tells you: offloaded and verified on 2 drives, safe to format;
  214 new clips since the last offload (one click copies only those); or not offloaded yet. It checks the
  copies are still on any destination that's plugged in, and never says safe if verify was off.
- **File name prefix.** Under More options: add something like `A001_` to the front of every copied file so
  clips from different cards never collide.
- **Test Drive.** Right-click any drive: big-file and small-file speed, which codecs it can play and record,
  health from the drive's own monitoring (SMART) where it reports it, format notes (exFAT, FAT32), and a history
  that flags a drive getting slower.
- **Search.** One box (⌘F) finds files and folders by name on every drive you've scanned, largest first.
- **Duplicates.** Finds identical files across drives: same size, then matching samples from the start,
  middle and end, then a full byte-for-byte check when you ask. Always leaves one copy of each set.
- **Largest Files.** The 250 biggest files on the drive, filterable, with a jump to their folder on the map.
- **Collector.** Add items to a list, see what you'd reclaim, move them to the Trash in one step.
  Nothing is deleted permanently; put-back works until you empty the Trash.
- **Saved index.** The last scan of each drive reopens instantly. Rescan with ⌘R.
- **CSV export** of any folder's breakdown.
- **Stays on your Mac.** No account and no telemetry. The update check is the only network request.

## Build from source

```bash
./build.sh --install     # release build → /Applications → launch
./build.sh --package     # universal app → ~/Downloads/Stowmap.dmg
```

Requires Xcode Command Line Tools (`xcode-select --install`).

## How it measures

- Walks the volume with `readdir` + `fstatat` on a worker pool (no Foundation enumerator), and
  never crosses onto another volume.
- Sizes are **allocated** size (blocks on disk), the same basis Finder uses for "on disk".
  iCloud files that aren't downloaded count as zero.
- Hard-linked files are counted once. On the startup disk, the Data volume's firmlinked folders
  (`/Users`, `/Applications`, `/Library`…) are counted once, where you expect to see them.
- Files under 128 KB are grouped per folder as "N small files" to keep memory flat on drives with
  millions of files. Their space is still counted.
- APFS clones (duplicated files that share blocks) are counted at full size each, so a folder full
  of clones can read larger than the space it frees.

## Files

```
Package.swift                         SwiftPM, macOS 13, Sparkle 2
Sources/Stowmap/StowmapApp.swift      @main, window, menu commands, Sparkle updater
Sources/Stowmap/Model.swift           FileNode tree, file-type table, Volume, formatters
Sources/Stowmap/DiskScanner.swift     parallel walker, type stats, largest-files tracking
Sources/Stowmap/Hashing.swift         xxHash64, MD5, SHA-256
Sources/Stowmap/Transfer.swift        copy engine, checksum lists, folder comparison
Sources/Stowmap/TransferModel.swift   Copy & Verify state, speed, time left
Sources/Stowmap/Pace.swift            what each drive or link should manage; slow-pace notes
Sources/Stowmap/SelfTest.swift        `Stowmap --selftest`, run by CI before every release
Sources/Stowmap/OffloadReport*.swift  offload report: footage technicals + PDF drawing
Sources/Stowmap/CameraMeta.swift      camera body/lens/exposure metadata from sidecars, movie keys, EXIF
Sources/Stowmap/CameraMetaPDF.swift   camera lines, contact-sheet settings and table text in the reports
Sources/Stowmap/NamePrefix.swift      file name prefix applied by the copy engine
Sources/Stowmap/Proxies.swift         Resolve proxy encoder (AVAssetReader/Writer, timecode track)
Sources/Stowmap/ProxyQueue.swift      proxy jobs in the copy queue
Sources/Stowmap/RawPhotos.swift       JPEGs from raw photos (CIRAWFilter, metadata copy, never-overwrite naming)
Sources/Stowmap/PhotoQueue.swift      JPEG jobs in the copy queue
Sources/Stowmap/Views/PhotoViews.swift  JPEG card on the Proxies screen, copy-form row, job view
Sources/Stowmap/LookTransform.swift   log curves, camera gamuts, filmic tone map, .cube LUTs → CIColorCube
Sources/Stowmap/Dailies.swift         dailies encoder: look + burn-ins → H.264/AAC MP4; cloud folder list
Sources/Stowmap/DailiesQueue.swift    dailies jobs in the copy queue
Sources/Stowmap/Presets.swift         offload presets, folder templates, preset store
Sources/Stowmap/CardDetect.swift      camera card recognition from folder layout
Sources/Stowmap/OffloadAutomation.swift  card mounted → offer/start preset → eject when verified
Sources/Stowmap/CardLedger.swift      card memory: what each card's offloads verified, safe-to-format checks
Sources/Stowmap/Views/CardLedgerViews.swift  card banner, sidebar badge, offload history sheet
Sources/Stowmap/DriveCheck.swift      Test Drive: speed, diskutil health, codec verdicts, history
Sources/Stowmap/Tools.swift           search and duplicate matching across drives
Sources/Stowmap/AppModel.swift        volume discovery, ScanSession (scan/navigate/collect), saved index, Finder actions
Sources/Stowmap/Views/Theme.swift     colours, Card, buttons, GlassTabs, row pieces
Sources/Stowmap/Views/MainViews.swift window, sidebar, header, idle/scanning states, collector bar
Sources/Stowmap/Views/ToolViews.swift search results and duplicates screens
Sources/Stowmap/Views/Tabs.swift      donut chart, Map / Tree / File Types / Largest Files
Resources/                            Info.plist, Stowmap.icns, make_icon.py
build.sh / release.sh / appcast.xml   build, ship an update, update feed
docs/                                 website (GitHub Pages)
```
