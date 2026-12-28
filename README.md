<a href="https://github.com/MehrzadArianMehr/Strata/releases/latest"><img src="docs/readme/hero.png" width="100%" alt="Strata. Every change. Always a way back."></a>

<p align="center">
  <a href="https://github.com/MehrzadArianMehr/Strata/releases/latest">Download ›</a>&nbsp;&nbsp;&nbsp;&nbsp;<a href="#start">How to start ›</a>
  <br>
  <sub>macOS 15 or later · Intel and Apple Silicon</sub>
</p>

<p align="center">
  <img src="docs/readme/stat-1.png" width="49%" alt="">
  <img src="docs/readme/stat-2.png" width="49%" alt="">
</p>

<br>

Version history for creative projects. Every time you save, Strata keeps a version, tells you what changed, and lets you go back.

## What it does

- **Keeps every save.** Choose the folder that holds your projects and keep working as usual. Saving without a change adds nothing.
- **Tells you what changed.** "Tempo 120 → 126 BPM", "Renamed Ink to Ink lines", "Camera: Focal length 50 mm → 85 mm". You can compare any two versions.
- **Goes back safely.** The current state is kept first, so going back can be undone too. You can also save an old version as a copy beside the project.
- **Variations.** Try another direction, then switch between the two.
- **Shows the project.** A picture, a timeline and the contents of a version, without opening the app that made it.
- **Watches the media.** It lists the files a project uses and which are missing. On the same disk it can keep them too, at no cost until you change or delete them.
- **Stays small.** Versions share the parts that are the same.

## Apps

Strata recognizes the projects of 367 apps. For all of them it keeps versions you can go back to. For these it also tells what changed:

| Field | Apps |
|---|---|
| Music | Ableton Live, Logic Pro, GarageBand, FL Studio, Pro Tools, Cubase, Nuendo, REAPER, Studio One, Bitwig Studio, Audacity, Adobe Audition, Reason, Ardour, Mixbus, Waveform, LMMS, Renoise, Akai MPC, Hydrogen, VCV Rack, Max, DAWproject, MuseScore, Sibelius, Dorico, Finale, Guitar Pro |
| Video and motion | Adobe Premiere Pro, Adobe After Effects, Final Cut Pro, DaVinci Resolve, CapCut, Apple Motion |
| 3D | Blender, Cinema 4D, Maya, Houdini |
| Images | Adobe Photoshop, Adobe Illustrator, Affinity, GIMP, Krita, Procreate, Clip Studio Paint, Pixelmator Pro, Aseprite, OpenRaster |
| Design | Figma, Sketch, Adobe XD, Adobe InDesign |

How much it can tell depends on the format. Files from Ableton Live, Premiere Pro, Photoshop, Blender, Cinema 4D and Max were used for testing. Most other formats were tested with small sample files or written from their documentation, and may show fewer details. Final Cut Pro libraries, `.indd` files and some others reveal little. Exporting `.fcpxml` or `.idml` shows more.

The full list, with a switch for each app, is under **Settings › Apps**.

## Start

1. Download Strata from [Releases](https://github.com/MehrzadArianMehr/Strata/releases), or build it as described below.
2. Choose the folder with your projects, or let **Find My Projects** look for them.
3. Save in your app as always.

The first time you open it, macOS may block it because it isn't notarized by Apple. Then choose **System Settings › Privacy & Security › Open Anyway**. Updates from inside the app don't ask again.

Strata keeps itself up to date: a few times a day it asks GitHub for a new version, checks the download's checksum and signature, and installs it when you're not using the app. Turn this off, or check by hand, in **Settings › Updates**.

## Good to know

- Strata only keeps versions while it runs. Closing the window is fine. You can have it open at login.
- Versions are in a hidden `.strata` folder inside the folder you chose. Nothing leaves your Mac. If the disk fails, they are gone with it, so **this isn't a backup**.
- Close a project in its app before you go back. Otherwise the app may save over it.
- Projects that are databases, such as Audacity's, get a version when you close them in their app.
- **Fewer old versions** in the settings keeps one version a day after a week, and one a week after three months. Named versions always stay.

## Build it

You need the macOS command line developer tools.

```bash
scripts/build-app.sh
```

This makes `dist/Strata.app` for Intel and Apple Silicon. To run the checks:

```bash
swift run -c release -Xswiftc -enable-testing strata-check
```

## License

© 2026 Mehrzad ArianMehr. All rights reserved. You can use the releases and build the source for personal use. Copying, redistributing or reusing the code in another product requires written permission. See [LICENSE](LICENSE).
