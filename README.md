<div align="center">

<img src="docs/images/icon.png" width="160" alt="macRipper app icon">

# macRipper

**Insert a disc. Get a perfectly tagged, organized library.**

A native macOS app that automatically detects, identifies, rips, transcodes and files your DVDs, Blu-rays,
audio CDs and data discs – inspired by the
[Automatic Ripping Machine](https://github.com/automatic-ripping-machine/automatic-ripping-machine),
rebuilt from scratch in SwiftUI with Liquid Glass.

![macOS 26+](https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white)
![Swift](https://img.shields.io/badge/Swift-SwiftUI-F05138?logo=swift&logoColor=white)
![Xcode](https://img.shields.io/badge/Xcode-27-147EFB?logo=xcode&logoColor=white)
[![Latest release](https://img.shields.io/github/v/release/d0minikh/macRipper?label=release)](https://github.com/d0minikh/macRipper/releases)
![Built with Claude Code](https://img.shields.io/badge/vibe%20coded%20with-Claude%20Code-D97757)

[Features](#features) ·
[Installation](#installation) ·
[Usage](#usage) ·
[Configuration](#configuration) ·
[FAQ](#faq--troubleshooting) ·
[Disclaimer](#disclaimer)

</div>

> [!WARNING]
> **This app is vibe coded.** macRipper was written almost entirely by [Claude Code](https://claude.com/claude-code),
> Anthropic's AI coding agent, guided by prompts. It has automated tests and was tried with real hardware, but it
> has not been reviewed line by line by an experienced human developer. Read the [disclaimer](#disclaimer) before
> pointing it at your precious disc collection.

<!-- Screenshots: add images to docs/images and reference them here, e.g.
![macRipper main window](docs/images/main-window.png) -->

---

## Table of contents

- [Why macRipper?](#why-macripper)
- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
- [Usage](#usage)
- [Configuration](#configuration)
- [Audio CDs: tags and covers](#audio-cds-tags-and-covers)
- [Tag Editor: tag the music you already have](#tag-editor-tag-the-music-you-already-have)
- [Vinyl & Tapes: digitize records and cassettes](#vinyl--tapes-digitize-records-and-cassettes)
- [Notifications](#notifications)
- [Web interface and API](#web-interface-and-api)
- [FAQ & troubleshooting](#faq--troubleshooting)
- [Development](#development)
- [Acknowledgements](#acknowledgements)
- [Disclaimer](#disclaimer)

## Why macRipper?

The [Automatic Ripping Machine (ARM)](https://github.com/automatic-ripping-machine/automatic-ripping-machine) is a
fantastic headless ripping server for Linux. macRipper brings the same "insert a disc and walk away" workflow to the
Mac – as a real Mac app instead of a Docker container:

- **No server, no Docker, no udev rules** – disc detection uses macOS' own DiskArbitration.
- **A proper Mac interface** – sidebar, viewer and inspector like Final Cut Pro, an LCD like Logic Pro,
  Liquid Glass panels like Apple Music, menu bar extra, keyboard shortcuts.
- **Metadata you can trust** – MusicBrainz tags and the sharpest available cover art, editable before and after the rip.
- **Tells you about new versions** – macRipper checks GitHub daily, weekly or monthly, for stable versions or betas too, and links to the release page. You can turn this off.
- **Tools managed for you** – MakeMKV, HandBrakeCLI, FFmpeg and Apprise can be installed and updated from inside the app.

## Features

### 💿 Disc detection & identification
- Watches every optical drive and starts a job as soon as a disc is inserted – several drives in parallel.
- Recognizes **DVD, Blu-ray, audio CD and data discs**.
- Finds the real movie title from the volume label or the Blu-ray's `bdmt_*.xml`, then looks it up on
  **OMDb** or **TMDb** (title, year, movie or series, poster).
- A configurable **countdown** before ripping gives you time to correct the title and choose titles or tracks.

### 🎬 DVD & Blu-ray
- Rips with **MakeMKV** – individual titles as MKV or a full decrypted backup.
- Main feature only, minimum/maximum title length and protection against discs with 99 fake titles.
- Transcodes with **HandBrakeCLI** or **FFmpeg**, with separate presets for DVD and Blu-ray picked from a menu
  (HandBrake's built-in presets under their HandBrake names, FFmpeg presets named after the encoder and its
  `-preset`), your own **custom presets** or presets imported from HandBrake, a limit for concurrent transcodes –
  or keeps the MKV untouched.
- Files everything into `movies/`, `tv/` or `unidentified/`, with extras in their own subfolder.

### 🎵 Audio CDs
- Looks the CD up by its **MusicBrainz disc ID** and lets you switch between matching editions.
- Writes **complete, Picard-style tags** to FLAC, ALAC, AAC, MP3 or WAV – including label, catalog number,
  barcode, ISRC, genre and all MusicBrainz IDs.
- Picks the **best cover** from Cover Art Archive and Apple Music (up to 3000 × 3000 px) and stores the original
  without recompression.
- **Edit everything by hand** – album fields, every track title and artist, the cover (drag and drop) – and write
  the changes back to already ripped files, renaming files and folders to match.

### 🏷️ Tag Editor
- Tags **music you already have** – single songs or whole albums, FLAC, Apple Lossless, AAC and MP3.
- Edit one song, a whole album or several albums at once; fields that differ show "Mixed" and take one value for all.
- Add songs and folders with the file dialog or by drag and drop.
- **Look up albums and songs on MusicBrainz**: macRipper matches your files to the release's tracks and lets you
  correct the assignment before anything changes.
- Find the sharpest cover, number tracks, capitalize titles, fill tags from file names and **rename files** after
  their tags – with a preview.
- Nothing is written before you save, and tags macRipper does not manage (lyrics, ReplayGain …) stay in the files.

### 📀 Vinyl & tapes (prototype)
- **Digitizes records and cassettes** through any audio interface, USB turntable or cassette deck.
- Choose the interface, its input source and the inputs (stereo pair or mono), and the **sample rate and bit depth
  the interface supports** (up to 192 kHz / 24-bit); macRipper sets the interface's converters to match.
- Level meters with peak hold and clip lights, input gain (if the interface allows it), listening through the Mac.
- Records a side at a time into a recording; stops by itself at the end of a side if you like.
- **Editor** with zoomable waveform: tracks are found automatically from the gaps (clicks and crackle are
  ignored), boundaries can be dragged, tracks split, joined and removed – with undo.
- Album and song tags, covers and **MusicBrainz lookup** (vinyl and cassette editions first).
- **Exports** tagged FLAC, Apple Lossless, AAC, MP3 or WAV with album normalization, fades, sample rate and bit depth
  conversion (with dither) and optional click, rumble and hiss filters (FFmpeg).

### 🗂️ Data discs
- Creates a 1:1 ISO image of the disc, or a re-mastered ISO via `hdiutil`.

### 🔔 Notifications
- macOS notifications, **Pushover**, Pushbullet, IFTTT, ntfy, JSON webhooks and Apprise – each with its own switch.
- **Custom messages with variables** like `{title}`, `{duration}` or `{error}`.
- A post-job shell script for anything else.

### 🖥️ Interface
- Final Cut-style layout: library sidebar, viewer with tables, inspector with Info / Artwork / File tabs.
- Logic-style LCD in the toolbar with elapsed time, **estimated time remaining** and progress.
- Liquid Glass panels floating over the page, dark pro look by default (light and system appearance available).
- Menu bar extra, optional Dock icon, full keyboard control via the *Disc* menu.
- Optional **web interface** and JSON API to watch jobs from your phone (experimental).

<details>
<summary><b>Feature comparison with ARM</b></summary>

| ARM | macRipper |
| --- | --- |
| udev rule detects inserted discs | DiskArbitration monitoring, multiple drives in parallel |
| Disc types DVD / Blu-ray / audio CD / data | Same (VIDEO_TS, BDMV, `.TOC.plist`, otherwise data) |
| Title lookup from label, OMDb/TMDb | Same, plus `bdmt_*.xml`, label cleanup, movie/series detection, posters |
| `MANUAL_WAIT` | Countdown with editable title, type and title/track selection, "Start Now" |
| MakeMKV `mkv` / `backup` (`RIPMETHOD`) | Same, `MAINFEATURE`, `MINLENGTH`/`MAXLENGTH`, 99-title protection |
| HandBrake / FFmpeg with presets | Same, `MAX_CONCURRENT_TRANSCODES`, `SKIP_TRANSCODE`, `DEST_EXT` |
| RAW → TRANSCODE → COMPLETED | Same, `DELRAWFILES`, extras subfolder |
| abcde + MusicBrainz | MusicBrainz disc ID, full Picard-style tags, best cover, tag editor and re-tagging |
| Data disc → ISO | 1:1 image or `hdiutil makehybrid` |
| Pushbullet, Pushover, IFTTT, Apprise, JSON, bash script | Same + macOS notifications, ntfy, message templates, per-service switches |
| Web UI | Native app, menu bar, optional web interface / JSON API |
| Auto eject | Same, optionally also on failure |

</details>

## Requirements

| | |
| --- | --- |
| **macOS** | 26 (Tahoe) or later – the interface uses Liquid Glass |
| **Hardware** | An optical drive (internal, USB or Thunderbolt). Blu-ray needs a drive MakeMKV supports. |
| **Mac** | Apple silicon or Intel (universal app) |
| **To build** | Only when building from source: Xcode 26 or later, or the Swift toolchain of the Command Line Tools |
| **DVD / Blu-ray** | [MakeMKV](https://www.makemkv.com) |
| **Transcoding** | [HandBrakeCLI](https://handbrake.fr) (or FFmpeg) |
| **Vinyl & tapes** | An audio interface or a USB turntable / cassette deck. A turntable without a USB output needs a phono preamp in front of a line input. |
| **Optional** | [FFmpeg](https://ffmpeg.org) (FFmpeg transcoder, MP3, vinyl and tape filters), [Apprise](https://github.com/caronc/apprise), [Homebrew](https://brew.sh) |

You don't have to install the tools by hand: the **Tools** page in the app installs and updates them (see below).

## Installation

> [!NOTE]
> macRipper 1.0 is the first release after five betas. It is still young software, so keep backups of anything
> important.

### Option A: Download (easiest)

Get the latest version from the [**Releases page**](https://github.com/d0minikh/macRipper/releases). Each release
comes in two flavors – pick one:

| File | How to install |
| --- | --- |
| `macRipper-<version>.dmg` | Open the disk image and drag **macRipper** onto the **Applications** folder. |
| `macRipper-<version>.pkg` | Double-click the installer and follow the steps. It puts macRipper into `/Applications`. |

`SHA256SUMS.txt` lists the checksums, so you can verify a download with
`shasum -a 256 -c SHA256SUMS.txt` in the download folder.

**"macRipper can't be opened" / "Apple could not verify …"** – the releases are not yet signed with an Apple
Developer ID or notarized, so macOS blocks them on the first launch. To allow macRipper once:

1. Try to open the app (or the `.pkg`) and close the warning.
2. Open **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to the macRipper
   message, then confirm with your password or Touch ID.

Alternatively, after copying the app to `/Applications`, remove the download quarantine in Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/macRipper.app
```

To update, install the new version over the old one – your settings, job history and Keychain entries stay in place.

macRipper asks GitHub once a day whether there is a new stable version. If there is, you get a notification and a note at the
bottom of the sidebar, both with a link to the release page. Nothing is downloaded or installed automatically. You can
also use **macRipper → Check for Updates…**.

In **Settings → General → Updates** you choose how often macRipper checks (daily, weekly, monthly or off) and whether it
announces only **Stable** versions or also pre-releases (**Beta**).

### Option B: Build with Xcode

```bash
git clone https://github.com/d0minikh/macRipper.git
cd macRipper
open macRipper.xcodeproj
```

Press **⌘R** to build and run, **⌘U** to run the tests. Xcode puts the finished app into `build/Debug/macRipper.app`
(or `build/Release/macRipper.app` for the Release configuration).

Out of the box the project has no team and signs the app "to run locally", which works fine on your own Mac.
To sign with your own Apple Developer account, keep your team out of the project file and put it into a local,
git-ignored config instead:

```bash
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
```

Then replace the placeholder team ID in `Config/Signing.local.xcconfig` with yours. Don't pick a *Team* under
*Signing & Capabilities* – Xcode would write it into `project.pbxproj`. A signed build keeps a stable signature, so
macOS remembers the permissions you grant macRipper between builds.

<details>
<summary><b>Distributing to other Macs</b></summary>

Use *Product → Archive*, then *Distribute App → Direct Distribution* (Developer ID, notarized). The release
configuration already enables the hardened runtime. macRipper cannot run in the App Sandbox – it reads raw disc
devices, launches MakeMKV/HandBrake/FFmpeg and installs tools – so it is meant for direct distribution, not the
Mac App Store.

</details>

### Option C: Build on the command line

```bash
./scripts/build-app.sh
open build/macRipper.app
```

The script builds a release version with SwiftPM, signs it ad hoc and puts it into `build/`. Keep the bundle ID and
version at the top of the script in sync with the Xcode project.

For a pre-release, also set `PRERELEASE_VERSION` in the script and the Xcode project, e.g. `beta.1` for the tag
`v1.1.0-beta.1`, and empty it again for the finished version. The update check needs it to tell betas apart.

### First launch

1. Open **Tools** in the sidebar and install what's missing:
   - **MakeMKV** is downloaded from makemkv.com and copied to `/Applications`. Before that, macRipper verifies the
     OpenPGP signature of MakeMKV's checksum file and the SHA-256 checksum of the download.
   - **HandBrakeCLI, FFmpeg, Apprise** are installed with Homebrew. If Homebrew itself is missing, the app shows the
     official install command for Terminal.
2. For movie titles and posters, add an **OMDb** or **TMDb** API key in *Settings → Metadata*
   ([OMDb](https://www.omdbapi.com/apikey.aspx), [TMDb](https://www.themoviedb.org/settings/api)).
3. Insert a disc. 🎉

## Usage

1. **Insert a disc.** macRipper detects it, identifies it and selects the new job.
2. **Check the details** during the countdown – title and year for movies, album, tracks and cover for CDs.
   Edit anything in the table or the inspector, or press **Start Now**.
3. **Walk away.** The LCD in the toolbar shows what runs and how long it will take. The disc is ejected when ripping
   is done; transcoding continues in the background so the next disc can go in right away. While a job runs,
   macRipper keeps the Mac from going to sleep on its own (the display may still turn off).
4. **Find your files** in `~/Movies/macRipper/completed`, `~/Music/macRipper` or `~/Documents/macRipper/ISO`.

### Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| ⌘R | Rip inserted disc(s) |
| ⌘E | Eject disc |
| ⌘↩ | Start now (skip the countdown) |
| ⌘. | Abandon job |
| ⇧⌘F | Search metadata |
| ⇧⌘T | Write tags to files (audio CDs) |
| ⇧⌘L | Show log |
| ⌘O | Add music to the Tag Editor |
| ⌘S | Save tags (Tag Editor) |
| ⌥⌘F | Look up on MusicBrainz (Tag Editor) |
| Space | Play / pause (recording editor, waveform selected) |
| ⌘T | Split the track at the playhead (recording editor) |
| ⌘Z / ⇧⌘Z | Undo / redo track edits (recording editor) |
| ⌥⌘I | Show / hide inspector |
| ⌘1 / ⌘2 / ⌘3 / ⌘4 | Drives / Tools / Tag Editor / Vinyl & Tapes |
| ⌘, | Settings |

## Configuration

Everything lives in **Settings (⌘,)**:

| Tab | What you set there |
| --- | --- |
| **General** | Appearance and where the icon shows (Dock, menu bar or both), auto rip, countdown, auto eject, output folders |
| **Video** | Rip method, main feature only, title length limits, transcoder, DVD and Blu-ray presets, custom presets, extras folder |
| **Audio & Data** | Audio format, MusicBrainz lookup, cover art, file name patterns, ISO mode |
| **Metadata** | OMDb / TMDb provider and API keys |
| **Notifications** | Events, message templates, notification services |
| **Advanced** | Tool paths, post-job script, web interface (experimental) |

**Where things are stored**

| What | Where |
| --- | --- |
| Settings | `~/Library/Application Support/macRipper/config.json` |
| API keys, tokens, notification URLs | macOS Keychain (never in `config.json`) |
| Job history | `~/Library/Application Support/macRipper/jobs.json` |
| Job logs | `~/Library/Logs/macRipper/` |

**Default output layout**

```text
~/Movies/macRipper/
├── raw/          MakeMKV output while ripping
├── transcode/    files being transcoded
└── completed/
    ├── movies/Inception (2010)/Inception (2010).mkv
    ├── tv/…
    └── unidentified/…
~/Music/macRipper/Daft Punk/Discovery (2001)/01 - One More Time.flac
~/Documents/macRipper/ISO/BACKUP_2019.iso
```

Audio folder and file names follow patterns with the placeholders `{artist}`, `{albumartist}`, `{trackartist}`,
`{album}`, `{year}`, `{genre}`, `{disc}`, `{track}` and `{title}`.

## Audio CDs: tags and covers

| Tag | FLAC | MP3 | M4A |
| --- | :-: | :-: | :-: |
| Title, artist, album, album artist, date, genre, track/disc number and total, compilation | ✓ | ✓ | ✓ |
| Label, comment, composer | ✓ | ✓ | ✓ |
| Album artist sort | ✓ | ✓ | ✓ |
| Original date, catalog number, barcode, ISRC, country, media | ✓ | ✓ | ✓ |
| MusicBrainz IDs (release, release group, artists, recording, release track, disc ID) | ✓ | ✓ | ✓ |
| Front cover | ✓ | ✓ | ✓ |

FLAC uses Vorbis comments, MP3 ID3v2.4, ALAC/AAC iTunes atoms (with freeform atoms for the extra fields) – field
names follow [MusicBrainz Picard](https://picard.musicbrainz.org).

**Cover art:** macRipper compares the cover of the exact edition and of the album on Cover Art Archive with the
Apple Music artwork and keeps the sharpest square one. The original is saved next to the music as
`cover.jpg` / `cover.png`; for embedding it is used as is up to 3000 px (configurable) and scaled down otherwise.
*Find Covers…* in the inspector shows all candidates, and you can drop any image onto the cover.

**Unknown CDs** are not ripped until you identified them – search MusicBrainz by artist and album, paste a
MusicBrainz release link, or type the tags yourself.

## Tag Editor: tag the music you already have

The **Tag Editor** in the sidebar (⌘3) tidies up music that is already on your Mac – ripped by macRipper or
anything else. It reads and writes FLAC, Apple Lossless/AAC (`.m4a`) and MP3 with the same fields as the table
above.

1. **Add music** with the + button (⌘O) – songs and whole folders, several at once – or drop songs or folders onto
   the Tag Editor or the sidebar. Folders are searched completely. Files are grouped into albums by folder and
   album tag; songs without an album tag form a group per folder. Every album appears in the sidebar.
2. **Edit.** Double-click an album (or choose it in the sidebar) to see its songs. To edit several albums at once –
   for example to set the same genre or label – select them in the cover grid with ⌘-click or ⇧-click (or *Select
   All*); the inspector then edits all their songs. Titles and artists can be edited right in the table; the inspector
   edits everything else. With no song selected, the inspector edits the whole album; with several songs
   selected, fields that differ show *Mixed* – typing a value sets it for all of them.
3. **Look it up.** *Look Up on MusicBrainz* (⌥⌘F) searches for the album, or paste a release link. After you choose
   a release, macRipper assigns your files to its tracks – by title and position, then title, then position, then
   length – and shows the result, so you can correct it before applying. *Look Up Song…* (context menu or
   inspector) finds a single song by title and artist; it gets the tags of the album you choose. The best cover of
   the release can be taken over at the same time.
4. **Covers.** *Find Covers…* shows Cover Art Archive and Apple Music candidates; you can also choose a file or drop
   an image onto the cover. *Save as cover.jpg in Folder* puts the album's cover next to its files.
5. **Tidy up.** The context menu of the table numbers tracks in order, capitalizes titles, fills tags from file
   names like `03 - Artist - Title`, and *Rename Files…* renames files after their tags (with a preview, using the
   file name pattern from Settings).
6. **Save** (⌘S). Changed songs are marked with an orange dot until you save; *Revert Changes* discards edits.

Saving only replaces the fields macRipper manages and keeps everything else in the file – lyrics, ReplayGain,
ratings, other pictures, gapless information. Tags of all three formats are written directly by macRipper, without
FFmpeg; the audio itself is never touched.

## Vinyl & Tapes: digitize records and cassettes

> [!NOTE]
> This part of macRipper is a prototype. Please report what works with your interface and what doesn't.

**Vinyl & Tapes** in the sidebar records from any audio input the Mac knows – an audio interface, a USB turntable
or cassette deck, or the Mac's own input. The first time, macOS asks whether macRipper may use audio inputs
(the same permission as the microphone).

1. **Choose the input.** Pick the interface, its source (for example *Line In*) and the inputs – a stereo pair or a
   single input. Sample rate and bit depth list what the interface supports; macRipper switches the interface to
   them. 96 kHz / 24-bit is a good choice for records; 48 kHz / 24-bit is plenty for cassettes.
2. **Set the level.** Play the loudest part of the record and turn up the gain (on the interface, the preamp or the
   slider, if the interface offers one) until the meters reach about −6 dB. The clip lights turn red when the input
   overloads; click them to reset.
3. **Record.** Choose the medium, optionally type the album title and press the record button, then lower the
   needle or press play. Stop at the end of the side – or let macRipper stop after a chosen length of silence. To
   record side B, choose the recording under *Record Into* (or *Record Next Side* in the editor).
4. **Check the tracks.** The editor opens with the tracks it found in the gaps. Drag their edges, split at the
   playhead (⌘T), add a track for a gap, join or remove tracks; *Detect Tracks…* runs the detection again with other
   settings. Everything can be undone.
5. **Tag.** *Look Up on MusicBrainz* takes over album and song titles (in order across all sides) and the cover; or
   type them into the table and the inspector.
6. **Export.** Choose format, bit depth, sample rate, normalization, fades and – with FFmpeg installed – click,
   rumble and hiss filters in the inspector, then *Export*. The songs land in your music folder with the folder and
   file patterns from Settings and can be opened in the Tag Editor from the sidebar's context menu.

The raw recordings (one CAF file per side, which survives a crash or power cut) stay in
`~/Music/macRipper Recordings` until you move a recording to the Trash; the folder can be changed in
Settings › General.

## Notifications

Pick the events (rip started, job finished, job failed), write your own title and message for each, and turn the
services on or off individually. Variables go in braces – the ⓘ button in the settings lists them all:

```text
macRipper: {title} is ready
{type} finished in {duration}.
```

<details>
<summary><b>All message variables</b></summary>

| Variable | Meaning | Example |
| --- | --- | --- |
| `{title}` | Display title: movie with year, or "Artist – Album" | Inception (2010) |
| `{name}` | Title without the year (album name for CDs) | Inception |
| `{year}` | Release year | 2010 |
| `{type}` | DVD, Blu-ray, Audio CD or Data Disc | Blu-ray |
| `{kind}` | Movie or Series | Movie |
| `{artist}` | Artist (audio CDs) | Daft Punk |
| `{album}` | Album (audio CDs) | Discovery |
| `{label}` | Volume label of the disc | INCEPTION |
| `{status}` | Job status | Finished |
| `{error}` | Error message (failed jobs only) | makemkvcon exited with code 1 |
| `{duration}` | How long the job took | 1 hr, 12 min |
| `{duration_hms}` | Same as h:mm:ss | 1:12:05 |
| `{started}` | When the disc was inserted | 23 Oct 2026, 16:10 |
| `{finished}` | When the job ended | 23 Oct 2026, 17:22 |
| `{titles}` | Number of selected titles or tracks | 1 |
| `{path}` | Output folder or file | ~/Movies/macRipper/completed/movies/Inception (2010) |
| `{drive}` | Name of the optical drive | BD-RE Drive |
| `{imdb}` / `{imdb_url}` | IMDb ID / link | tt1375666 |
| `{host}` | Name of this Mac | Studio |
| `{job_id}` | Unique job ID | DF3294A0-… |

Unknown variables are left as typed, so typos are easy to spot. The JSON webhook receives all variables in its
`job` object. Dates and durations follow your region settings.

</details>

**Post-job script:** *Settings → Advanced* runs a script of your choice after every successful job, with the
arguments title, output path, disc type and status.

## Web interface and API

> [!NOTE]
> The web interface is experimental.

Enable it in *Settings → Advanced*. macRipper then serves a small page with running jobs and the history, plus a
JSON API:

| Request | Description |
| --- | --- |
| `GET /api/jobs` | All jobs as JSON |
| `GET /api/jobs/<id>/log` | Log of a job |
| `POST /api/jobs/<id>/start` | Skip the countdown |
| `POST /api/jobs/<id>/abandon` | Abandon a running job |

Every request needs the access token; the app generates one and offers a link that contains it. `GET` requests take it
as `?token=…` or in the `X-macRipper-Token` header, `POST` requests only in the header, so a page on another site
cannot start or abandon jobs through a link. By default the server only listens on `localhost` – turn on *Allow access
from other devices* to reach it from your phone. The interface uses plain HTTP, so only allow that in a network you
trust.

## FAQ & troubleshooting

<details>
<summary><b>macOS keeps asking whether macRipper may access its Keychain item.</b></summary>

API keys are stored in the Keychain, and the Keychain ties access to the app's code signature. Ad-hoc signed builds
get a new signature with every build, so macOS asks again – choose *Always Allow*. Signing with your own Apple
Developer team (see [Installation](#option-a-xcode-recommended)) gives the app a stable identity and the prompts stop.
</details>

<details>
<summary><b>Ripping a Blu-ray is extremely slow or fails.</b></summary>

That happens inside MakeMKV. Check the job log (⇧⌘L): messages like *"AACS host certificate is revoked by your
drive"* mean the drive's firmware rejects MakeMKV's key. Updating MakeMKV (Tools page) or using a drive supported by
MakeMKV's LibreDrive mode usually helps.
</details>

<details>
<summary><b>A movie ends up in <code>unidentified/</code>.</b></summary>

No OMDb/TMDb key is configured or the label could not be matched. Add a key in *Settings → Metadata*, or search the
title yourself during the countdown (⇧⌘F).
</details>

<details>
<summary><b>The disc is not ejected or the drive is missing.</b></summary>

The job log (⇧⌘L) shows every eject attempt and, if it fails, the reason macOS gives. A drive that has just finished
reading can stay locked for a few seconds, so macRipper retries and forces the unmount if needed. If a drive or disc
is missing after the Mac woke up, click **Refresh Drives** in the toolbar – macRipper also does this by itself a few
seconds after waking. Discs found this way are not ripped automatically; click **Rip** on the Drives page.
</details>

<details>
<summary><b>An audio CD is not found on MusicBrainz.</b></summary>

Search by artist and album, paste a MusicBrainz release link, or enter the tags by hand. The search dialog also
links to MusicBrainz so you can add the disc there – then it will be recognized next time for everyone.
</details>

<details>
<summary><b><code>swift test</code> fails with "plugin for module 'TestingMacros' not found".</b></summary>

The Command Line Tools sometimes lack compiler plugins. Run the tests with Xcode's toolchain:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

or make Xcode the default once: `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`.
</details>

### Known limitations

- Audio CDs are read through the AIFF files macOS provides – there is no secure ripping / AccurateRip verification.
- The 1:1 ISO needs read access to `/dev/rdiskN`; without it the image is re-mastered with `hdiutil`.
- ARM's online CRC64 database for DVD identification is not used.
- Vinyl & tapes is a prototype: recording has not been tested with many interfaces yet, and the restoration filters
  are FFmpeg's general-purpose ones, not a dedicated declicker.
- The Tag Editor identifies music by its tags, file names and lengths – there is no acoustic fingerprinting
  (AcoustID). Its list of loaded files is not kept when you quit the app; macRipper asks first if there are unsaved
  changes.
- The interface is in English; dates and numbers follow your region settings.

## Development

```text
Sources/MacRipper/
├── App/        App entry, menu commands, debug helpers
├── Models/     Job, configuration, audio metadata
├── Rippers/    MakeMKV, transcoding, audio CD and data disc ripping, tag writers
├── Services/   Disc monitor, job pipeline, metadata, covers, notifications, web server, tool installer
└── Views/      SwiftUI interface
Tests/MacRipperTests/   Unit and integration tests (Swift Testing)
scripts/                build-app.sh, make-icon.swift
```

Run the tests with ⌘U in Xcode or `swift test`. Live tests against MusicBrainz, Cover Art Archive and Apple Music
run with `MACRIPPER_NETWORK_TESTS=1`.

Debug builds started from Xcode use the same history and settings as the installed app. Test runs, and launches
with any of the following environment variables (pre-configured but switched off in the Xcode scheme), keep their
data in `~/Library/Application Support/macRipper-Debug` and use a separate Keychain item instead:

| Variable | Effect |
| --- | --- |
| `MACRIPPER_DEMO=1` | Adds sample jobs |
| `MACRIPPER_UPDATE=<version>` | Shows the sidebar note about a new version |
| `MACRIPPER_SELECT=tools\|history` | Opens Tools or the newest history job |
| `MACRIPPER_INSPECTOR=0\|1` | Hides or shows the inspector on launch |
| `MACRIPPER_SETTINGS_TAB=<tab>` | Opens Settings on a tab |
| `MACRIPPER_RIP_PRESENT=1` | Starts jobs for discs that are already inserted |
| `MACRIPPER_SNAPSHOT=/path/prefix` | Saves PNG snapshots of the windows (`MACRIPPER_SNAPSHOT_DELAY` sets the delay) |
| `MACRIPPER_INSPECTOR_WINDOW=info\|artwork\|file` | Shows the inspector in a plain window (snapshots cannot capture Liquid Glass) |
| `MACRIPPER_CLEAR_HISTORY=<seconds>` | Clears the history after a delay |

<details>
<summary><b>Why <code>@ViewState</code> instead of <code>@State</code>?</b></summary>

In the macOS 26+ SDKs SwiftUI's `@State` is a compiler macro whose plugin only ships with Xcode. The alias in
`Views/ViewState.swift` uses the underlying property wrapper, so the project also builds with the Command Line Tools.
</details>

## Acknowledgements

- [Automatic Ripping Machine](https://github.com/automatic-ripping-machine/automatic-ripping-machine) – the idea and
  the feature set this app follows.
- [MakeMKV](https://www.makemkv.com), [HandBrake](https://handbrake.fr), [FFmpeg](https://ffmpeg.org) and
  [Apprise](https://github.com/caronc/apprise) – the tools that do the heavy lifting.
- [MusicBrainz](https://musicbrainz.org) and the [Cover Art Archive](https://coverartarchive.org) – open music
  metadata; please contribute missing discs.
- [OMDb](https://www.omdbapi.com) and [TMDb](https://www.themoviedb.org) – movie metadata.
- [Claude Code](https://claude.com/claude-code) by Anthropic – wrote the code.

## Disclaimer

**Vibe coded with Claude Code.** This project was created by describing features and design wishes in plain
language to [Claude Code](https://claude.com/claude-code), Anthropic's agentic coding tool, which wrote, tested and
debugged the code. The human contribution was the direction, testing with real discs and feedback – not
line-by-line programming. That means:

- The code may contain bugs, edge cases and design decisions nobody has looked at closely.
- It works with your files, external tools and the network. **Keep backups** and try it with discs you can
  re-rip before relying on it.
- The software is provided **"as is", without warranty of any kind**. Use it at your own risk.

**Legal.** Only rip discs you own, and only where the law allows it. In many countries – including Germany, the EU
and the US – circumventing copy protection (e.g. CSS on DVDs or AACS on Blu-rays) is prohibited even for private
copies. You are responsible for complying with the laws that apply to you. MakeMKV is third-party software with its
own license terms.

macRipper is an independent project and is not affiliated with or endorsed by Apple, Anthropic, the Automatic
Ripping Machine project, MakeMKV, HandBrake, MusicBrainz or any other project or service mentioned here.
