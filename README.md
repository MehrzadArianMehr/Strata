# Strata

<img src="Resources/Strata.png" width="128" alt="A glass folder holding a Mac pointer and a photo on a lavender tile">

An Ableton-first prototype for browsing and restoring project history on macOS 15+.

1. Run `./scripts/build-app.sh` with the macOS command-line developer tools, then open `dist/Strata.app`.
2. Choose the folder containing your `.als` files. Strata creates a `.strata` history folder alongside your project.
3. Save in Ableton. Strata watches nested folders with FSEvents and waits briefly for writes to settle. Identical saves are skipped.
4. Pick a snapshot to see changes in tempo, track names, clip counts, and device chains. Use **Compare with** to compare two saved versions of the same set. When the set exposes Arrangement clip timing, the track preview uses a shared beat axis and reports edits to matching clip IDs. Add a label, reveal a side-by-side copy in Finder, or close the set in Ableton before restoring in place.

The first slice stores full, deduplicated `.als` objects by SHA-256 and indexes snapshots in SQLite. Restores try APFS cloning and fall back to copying. Strata captures the current set before an in-place restore and leaves a file untouched when it can't safely capture it. The menu item keeps watching while the main window is closed; the app must stay running.

**Current scope:** Ableton sets only. The arrangement view falls back to clip counts when timing isn't available. Referenced audio, waveform previews, branches, chunk-level deduplication, and Premiere/After Effects adapters are not included. This prototype is not a substitute for a backup of the original media.

Run `swift run strata-check` to verify the parser, deduplication/restore path and timeline on a temporary Ableton fixture.
