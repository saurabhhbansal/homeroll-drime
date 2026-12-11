# Apple Photos on iOS 26 – measured from a screen recording

Measured from an 82 s recording of Photos on an iPhone (402 × 874 pt, dark mode, 60 fps), frame by frame.
Sizes in points (±1–2 pt), times ±1 frame. Used to bring HomeRoll's interface closer; most items are generic
and suitable for upstream HomeRoll.

## Library ("All")

- **Header**: "Library" 34 pt bold at x 16. Subtitle 15 pt semibold:
  - at the newest end: **"4,600 Items"** (thousands separator);
  - otherwise the **date range of the visible rows**, `DateIntervalFormatter` template `dMMMy`
    ("28 Nov – 4 Dec 2026", "1–28 Nov 2026"), updated continuously while scrolling, swapped without animation.
- Header buttons: filter circle 44 pt, "Select" capsule 81 × 44 pt, 12 pt apart, 16 pt from the edge.
  Photos scroll under a blurred, darkened band down to ≈ 133–140 pt.
- **Grid**: 5 columns, ≈ 79.3 pt tiles, **1 pt gaps**; first row at ≈ 137 pt; the last row ends ≈ 11 pt above the
  bar (≈ 95 pt bottom inset). **No footer** (no count card) and **no blur** at the bottom.
- Video badge ≈ 13 pt semibold, ≈ 5–7 pt inset.

## Bottom bar (all states centred on one line 52 pt above the screen's bottom edge)

| State | Geometry |
| --- | --- |
| Expanded (Collections; Library at its newest end) | tab capsule 190–192 × 62 pt, 21 pt from the left; selected pill ≈ 95–97 × 54, darker than the glass; search circle 62 pt |
| Collapsed (Library scrolled away, Months, Years) | Library circle 48 pt, 28 pt margin; Years/Months/All capsule ≈ 223 × 48, 13 pt gaps, 17 pt regular labels (selection **not** bold), selected pill ≈ 69 × 42 darker; search circle 48–49 pt |
| Search, keyboard down | previous-tab circle 48, field ≈ 226 × 48, X 48 |
| Search, keyboard up | field ≈ 330 × 47 (magnifier, "Search your library…", mic), X 47, 8 pt above the keyboard; no left circle |

- **Collapse**: starts in the first scroll frame away from the newest end (a tiny drag does not):
  pill shrinks leftwards into the 48 pt circle (≈ 85 ms), then the segmented control materialises in place
  (blur → sharp, ≈ 130 ms). ≈ 230 ms total, no overshoot.
- **Expand**: only when the grid is back at its newest end (also via "All" tapped again), ≈ 160 ms;
  not on a mere change of scroll direction.
- **Tab switch**: content cuts in one frame; only the selection "lens" slides (≈ 180–350 ms, liquid, blue spill).
- **Search is a tab**: content cuts; the search circle stretches into the field (X splits off its right end),
  the tab capsule shrinks into a circle with the previous tab's glyph, ≈ 200–270 ms. Suggestion chips
  (44 pt, radius 16) fade in staggered while the keyboard is up.

## Months / Years

- No Library header. Background: the photos heavily blurred and darkened (not black).
- Months: "Nov 2026" 22 pt bold; per month a 362 × 240 key tile, then rows of 3 (117 × 116) or 2 tiles,
  6 pt gaps, radius 12–14, only a day number (17 pt semibold) on each tile.
- Years: cards 362 × 270, 20 pt margins, radius ≈ 14, label 22–24 pt bold, ≈ 32 pt apart, newest at the bottom.
- All → Months: header fades (≈ 50 ms), cross-zoom (≈ 200 ms). Years → All: the year card shrinks into its
  place in the grid while the grid fades in (≈ 300 ms).

## Viewer

- Top: back 44 pt circle (16 pt margin), title capsule ≥ 160 × 44 ("Yesterday" 17 pt semibold, time 13 pt),
  "…" 44 pt.
- While the chrome is visible the photo is fitted **between the top bar and the filmstrip**, not to the screen.
- Filmstrip: thumbs ≈ 20 × 30 pt, 3 pt gaps, radius 2–4, ≈ 20 pt above the toolbar.
- Toolbar: share 48 pt circle, centre capsule 162 × 48 (♡ ⓘ ≡, glyphs ≈ 22 pt, 55 pt apart), trash 48 pt circle,
  28 pt from the sides, bottom edge 28 pt above the screen's edge. Favourite: white heart.fill, no bounce.
- Open: photo flies from its tile (≈ 260–270 ms, no overshoot), grid dims to black (≈ 170 ms) without shrinking,
  chrome cross-fades from t = 0; the tab bar morphs into the toolbar (search circle → trash).
- Close (back): chrome gone in 1 frame, black fades (≈ 100 ms), photo flies back (≈ 230 ms).
- Trash: a glass popover morphs out of the button (≈ 340 ms): message + one red "Delete Photo", no title,
  no Cancel, nothing dimmed; a tap outside only dismisses.
- "…": glass menu grows out of the button (≈ 250–300 ms); top row Copy / Duplicate / Hide, then Start Slideshow,
  Add To ›, Adjust Info ›, Ask Siri.
- Info: swipe up — the photo goes full width and slides up, the info rises inline (not a sheet), ⓘ filled.
- Edit: in place (fade, ≈ 600 ms staged), not a slide-up.

## Collections

- "Collections" 34 pt bold, "…" 44 pt and avatar 44 pt (photo).
- Sections: title 22 pt bold + grey chevron (only when expanded), 28 pt collapse circle, "Edit" ≈ 50 × 27.
- Rows: 16 pt inset, **8 pt gaps**, tile width `(W − 32 − (n − 1)·8) / n` so the next tile peeks in;
  3-up 118 pt, 2-up 181 pt, hero memory 244 pt; radius ≈ 14–16; rows snap.
- "…" menu: first row is a palette (hero / 3-up / 2-up) that keeps the menu open and shows the selection;
  then Show All, Collapse All, Reorder.
- Reorder happens in place (tab bar hidden, "…" + avatar merge into a blue ✓).
- Avatar opens an account sheet (photo + video counts, grouped settings, glass ✕), not a menu.
