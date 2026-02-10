### Implementation Plan

Each step has a clear deliverable and verification procedure.

---

#### Step 0: Project Skeleton ✅

**Goal:** Set up the Zig project with build system and ghostty-vt dependency.

**Status:** Complete. The project builds, imports `ghostty-vt`, parses CLI args, reads input, feeds it through the terminal emulator, and dumps `plainString()` output.

**Files:**
- `build.zig`
- `build.zig.zon`
- `src/main.zig` — CLI entry point with argument parsing

---

#### Step 1: Terminal Emulation ✅

**Goal:** Read input, feed it through ghostty-vt's terminal emulator, and verify correct state.

**Status:** Complete. `Terminal` + `vtStream()` + `plainString()` are working. Tests verify plain text, SGR sequences, and cursor movement.

**Files:**
- `src/main.zig` — terminal init, stream feeding, test blocks

---

#### Step 2: Build System — Expose Ghostty Font Module

**Goal:** Make ghostty's font subsystem available as a Zig module import alongside `ghostty-vt`.

**Context:** Currently, ghostty only exposes `ghostty-vt` for downstream Zig consumers (via `GhosttyZig.zig`). The font module (`src/font/`) and its dependencies (freetype, harfbuzz, fontconfig, z2d, wuffs) are only wired up for ghostty's own executables. tuimg needs these as imports.

**Tasks:**
- Add a `ghostty-font` module to ghostty's `GhosttyZig.zig` (or equivalent), rooted at `src/font/main.zig`
- Wire the font module's dependencies in `SharedDeps.zig`: freetype, harfbuzz, fontconfig (Linux), z2d, wuffs, uucode
- Expose `z2d` as a direct module import for tuimg (needed for `z2d.Surface` and `z2d.png_exporter`)
- Update tuimg's `build.zig` to import `ghostty-font` and `z2d` alongside `ghostty-vt`

**Alternative approach (if upstream changes are not desired):**
- In tuimg's `build.zig`, directly reference ghostty's font source files and wire up the dependencies ourselves using ghostty's vendored packages. This avoids needing changes to ghostty but is more fragile.

**Verification:**
```sh
zig build  # builds successfully with font module imported
```

**Tests:**
- Import `font.SharedGrid`, `font.Collection`, `font.Shaper` — verify they compile
- Initialize a `font.Library` — verify no errors
- Load a font face — verify metrics are computed

**Files:**
- `build.zig` — updated with font module imports
- Upstream: `GhosttyZig.zig` and/or `SharedDeps.zig` changes (if going the module route)

---

#### Step 3: Font System Setup

**Goal:** Initialize ghostty's font subsystem and verify it can load fonts, shape text, and rasterize glyphs.

**Tasks:**
- Initialize `font.Library` (FreetypeLibrary or platform equivalent)
- Set up `font.Collection` with a primary font (user-specified file path or bundled default)
- Configure `font.face.DesiredSize` (points + DPI → pixels) to match ghostty's sizing
- Initialize `font.CodepointResolver` with the collection (this automatically integrates sprites)
- Initialize `font.SharedGrid` from the resolver — this is the main entry point for rendering
- Initialize `font.Shaper` with font features
- Verify that `SharedGrid.renderGlyph()` produces valid glyph bitmaps in the atlas
- Verify that `SharedGrid.cellSize()` returns reasonable cell dimensions

**Verification:**
```sh
zig build test -Dtest-filter="font"
```

**Tests:**
- Load a known font, verify `Metrics.cell_width > 0` and `Metrics.cell_height > 0`
- Resolve codepoint 'A' to a font index via `SharedGrid.getIndex()`
- Render glyph for 'A' via `SharedGrid.renderGlyph()`, verify non-zero width/height
- Verify atlas contains bitmap data at the glyph's coordinates
- Resolve a box-drawing codepoint (e.g., U+2500), verify it routes to sprite face
- Shape "Hello" via `Shaper`, verify glyph count matches
- Initialize `RunIterator` with mock `RenderState.Cell` data, verify runs are produced

**Files:**
- `src/font_grid.zig` — thin setup wrapper: init `Library` → `Collection` → `CodepointResolver` → `SharedGrid` → `Shaper`

---

#### Step 4: Compositor

**Goal:** Composite terminal state into an RGBA pixel image. This is the core new code, porting the algorithm from ghostty's `generic.zig` `rebuildRow()` but writing to a `z2d.Surface` instead of GPU vertex buffers.

**Context:** Ghostty's `rebuildRow()` (lines 2560–3008 of `generic.zig`) iterates cells, resolves colors, shapes text, renders glyphs, and produces positioned glyph references. The actual pixel compositing happens in GPU fragment shaders. Our compositor replaces both `rebuildRow()` and the shaders with direct CPU pixel operations.

**Tasks:**

The compositor takes as input:
- A `RenderState` (populated via `RenderState.update()` from the terminal)
- A `SharedGrid` (for glyph rendering and cell metrics)
- A `Shaper` (for text shaping)
- Configuration: default fg/bg colors, padding, faint opacity

And produces:
- A `z2d.Surface` (RGBA pixel buffer) ready for PNG export

**Per-row algorithm** (mirroring `rebuildRow()`):

1. **Get row data from `RenderState`:**
   - `cells_raw: []page.Cell` — raw cell data
   - `cells_style: []Style` — resolved styles

2. **Fill cell backgrounds:**
   - For each cell, call `style.bg(cell, &palette)` to get the background RGB (or null → use default bg)
   - Handle `inverse` flag: if set and no covering glyph, use `style.fg()` as bg
   - Fill the cell rectangle on the z2d surface

3. **Shape text and render glyphs:**
   - Create `RunIterator` from the `RenderState.Cell` slice and `SharedGrid`
   - For each `TextRun`, call `Shaper.shape(run)` to get `[]shape.Cell`
   - For each shaped cell, call `SharedGrid.renderGlyph()` to get atlas bitmap + metadata

4. **For each cell, resolve foreground:**
   - Call `style.fg(.{ .default = fg_color, .palette = &palette })` for the fg RGB
   - Handle `inverse`: if set, use `bg_style orelse default_bg` as fg
   - Handle `invisible`: skip foreground rendering entirely
   - Handle `faint`: reduce alpha (configurable, ghostty default is 65/255)

5. **Composite glyph bitmaps:**
   - Read glyph bitmap from the atlas (grayscale for text, BGRA for emoji)
   - For grayscale: blend `fg_color` with alpha = `glyph_alpha * fg_alpha` onto the surface
   - For color emoji: blend BGRA pixels directly
   - Position using glyph bearings (offset_x, offset_y) + shaper offsets (x_offset, y_offset)

6. **Draw text decorations** (using sprite glyphs from `SharedGrid`):
   - **Underlines** (below text): map `style.flags.underline` to the appropriate `font.Sprite` enum value (`.underline`, `.underline_double`, `.underline_dotted`, `.underline_dashed`, `.underline_curly`), render via `SharedGrid.renderGlyph()` with the sprite index, blend with underline color (`style.underlineColor(&palette) orelse fg`)
   - **Overline** (above text): render `.overline` sprite if `style.flags.overline` is set
   - **Strikethrough** (above text): render `.strikethrough` sprite if `style.flags.strikethrough` is set

7. **Handle wide characters:**
   - Skip `spacer_tail` cells (the glyph is rendered from the `wide` cell, spanning 2 cell widths)
   - Use `cell.gridWidth()` for constraint width

8. **Handle cursor rendering:**
   - If cursor is visible in viewport, render cursor sprite (block/underline/bar) at cursor position

**Verification:**
```sh
echo "Hello World" | zig build run -- -o hello.png
# Visually inspect: text on dark background

echo -e "\x1b[31mRed\x1b[32mGreen\x1b[34mBlue\x1b[0m" | zig build run -- -o colors.png
# Visually inspect: colored text

echo -e "\x1b[4munderline\x1b[0m \x1b[9mstrike\x1b[0m" | zig build run -- -o deco.png
# Visually inspect: decorations

printf '┌──────┐\n│ test │\n└──────┘\n' | zig build run -- -o box.png
# Visually inspect: clean box drawing

zig build test -Dtest-filter="compos"
```

**Tests:**
- Render single character, verify non-zero pixels in expected cell region
- Render colored text, verify pixel colors match expected fg RGB
- Render inverse text, verify fg/bg swap in pixel output
- Render underlined text, verify underline pixels present at expected y position
- Render box drawing, verify sprites produce connected lines
- Render wide character, verify it spans 2 cell widths
- Render faint text, verify reduced alpha
- Render invisible text, verify no foreground pixels

**Files:**
- `src/compositor.zig` — the core compositing logic (~300-500 lines)

---

#### Step 5: Full Pipeline Integration

**Goal:** Wire everything together into a working CLI tool with PNG output.

**Tasks:**
- CLI argument parsing:
  - `-o <file>` output path (default: stdout)
  - `-f <font>` font file path (optional; default bundled font)
  - `-s <size>` font size in points (default: 14)
  - `--cols <n>` terminal width (default: 80)
  - `--rows <n>` terminal height (default: 24)
  - `--bg <color>` default background color (default: #1e1e2e)
  - `--fg <color>` default foreground color (default: #cdd6f4)
  - `--padding <px>` padding around terminal content
  - `[file]` input file (default: stdin)
- Full pipeline orchestration:
  1. Parse CLI args
  2. Read input bytes from file or stdin
  3. Initialize `Terminal` with cols/rows, set default fg/bg, feed input via `vtStream()`
  4. Create `RenderState`, call `update()` from the terminal
  5. Initialize font system (`Library` → `Collection` → `SharedGrid` → `Shaper`)
  6. Create compositor, render `RenderState` → `z2d.Surface`
  7. Write surface to PNG via `z2d.png_exporter.writeToPNGFile()`
- Font selection: if `-f` is omitted, use a bundled font file (JetBrains Mono from ghostty's vendored copy, or a fallback)

**Verification:**
```sh
# Basic usage
echo "Hello, World!" | zig build run -- -o test.png
file test.png  # "PNG image data, ..."

# ANSI file
cat some_art.ansi | zig build run -- -o art.png

# Custom settings
zig build run -- -f /path/to/font.ttf -s 16 --cols 120 --rows 40 -o output.png < input.ansi

zig build test
```

**Files:**
- `src/main.zig` — updated CLI with full pipeline
- `src/pipeline.zig` — orchestrates init → emulate → render → export

---
