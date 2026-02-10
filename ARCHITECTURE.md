# tuimg Architecture

A CLI tool that reads terminal input (`.ansi` files, piped data, etc.) and renders them to PNG images — essentially a headless terminal emulator that outputs to image files instead of a window.

## Ghostty Codebase Analysis

Ghostty is a modern terminal emulator written in Zig. The parts relevant to tuimg are analyzed below.

### Terminal Subsystem (`src/terminal/`)

The terminal subsystem is the most relevant part. It implements a full VT-series terminal emulator and is already extracted as a standalone library called **libghostty-vt** (`src/lib_vt.zig`).

| File | Purpose |
|---|---|
| `Parser.zig` | VT-series escape/control sequence parser. State machine based on [vt100.net](https://vt100.net/emu/dec_ansi_parser). Emits `Action` unions (print, execute, csi_dispatch, esc_dispatch, osc_dispatch, dcs_hook/put/unhook, apc). |
| `stream.zig` | Wraps the parser. Feeds raw bytes in, emits high-level semantic `Action`s (cursor_up, set_mode, erase_display, scroll_up, sgr attributes, etc.). Uses SIMD acceleration for fast scanning of printable ASCII runs. |
| `Terminal.zig` | The core terminal emulation structure. Holds grid state, cursor, modes, scrolling region, colors, tabstops, mouse state, and flags. Processes semantic actions from the stream to mutate terminal state. |
| `Screen.zig` | Screen buffer holding cursor position/style, page list, selection, charset state, kitty keyboard/graphics state, and semantic prompt state. |
| `ScreenSet.zig` | Manages the primary and alternate screen buffers. |
| `page.zig` | Memory-efficient page-based storage for terminal content. Each `Page` is a contiguous block of memory containing rows, cells, styles, grapheme data, and hyperlinks. |
| `PageList.zig` | Linked list of pages providing scrollback history. Supports viewport tracking and row iteration. |
| `color.zig` | 256-color palette (`Palette`), `RGB` type, `DynamicPalette` (supports set/reset per-index), `DynamicRGB` (overridable default), and named color constants (the standard 16 ANSI colors + 6x6x6 cube + grayscale ramp). |
| `style.zig` | Cell styling: `Style` struct with `fg_color`, `bg_color`, `underline_color`, and `Flags` (bold, italic, faint, blink, inverse, invisible, strikethrough, overline, underline type). Styles are stored in a ref-counted set and referenced by ID from cells. **`Style.fg()` and `Style.bg()` resolve palette/RGB/default colors with bold-bright mapping, which is all the color resolution we need.** |
| `sgr.zig` | SGR (Select Graphic Rendition) attribute parsing. Parses CSI params into `Attribute` union (bold, italic, faint, underline, colors in 8/256/RGB, inverse, strikethrough, overline, etc.). |
| `render.zig` | **`RenderState`** — converts terminal state into a form suitable for rendering. Handles dirty tracking, row iteration, cell style resolution (copies resolved `Style` per cell), grapheme extraction, cursor viewport mapping, and selection bounds. This is the bridge between terminal state and any renderer. |
| `charsets.zig` | Character set translation tables (DEC special graphics, etc.). |
| `modes.zig` | Terminal modes (DEC private modes, ANSI modes). Packed bitfield storage. |
| `ansi.zig` | ANSI constants: cursor styles, protected mode, status display, device attributes. |
| `csi.zig` | CSI command implementations (erase display/line, device status reports, size reports). |
| `osc.zig` | OSC (Operating System Command) parsing — titles, colors, hyperlinks, semantic prompts. |
| `kitty.zig` | Kitty protocol extensions (keyboard, graphics). |

**Key data flow:**

```
Raw bytes → Parser → Stream (semantic actions) → Terminal (state mutation) → Screen/PageList (storage)
```

**`RenderState.update()`** (`render.zig:262`) converts `Terminal` + `Screen` state into renderable rows of `RenderState.Cell`s. Each cell carries:
- `raw`: the raw `page.Cell` data (codepoint, wide flag, style ID)
- `style`: the resolved `Style` struct (fg/bg/underline colors, flags)
- `grapheme`: extra codepoints for grapheme clusters

This is the complete state extraction layer. Color resolution to concrete RGB values then uses `Style.fg()` and `Style.bg()` at render time — exactly what ghostty's renderer does in `generic.zig`'s `rebuildRow()`.

### Font Subsystem (`src/font/`)

The font subsystem handles discovery, loading, shaping, and rasterization. **tuimg reuses this entire subsystem** rather than wrapping FreeType/HarfBuzz directly.

| File | Purpose |
|---|---|
| `main.zig` | Root of font module. Exports all public types. Defines `Style` (regular/bold/italic/bold_italic), `Presentation` (text/emoji), compile-time `options.backend`. |
| `backend.zig` | Compile-time font backend selection: `freetype`, `fontconfig_freetype`, `coretext`, `coretext_freetype`, `coretext_harfbuzz`, `coretext_noshape`, `web_canvas`. Default: CoreText on macOS, fontconfig+freetype on Linux. |
| `library.zig` | Font library initialization. `FreetypeLibrary` wraps a FreeType `Library` handle + mutex. `NoopLibrary` for CoreText (no global state needed). |
| `discovery.zig` | Font discovery. `Descriptor` specifies family, style, codepoint, size, bold/italic/monospace flags, variations. `Fontconfig` implementation on Linux, `CoreText` on macOS. |
| `Collection.zig` | Ordered collection of font faces by style (regular/bold/italic/bold_italic). Supports both loaded and deferred faces. Handles size adjustment and scaling between primary and fallback fonts. |
| `DeferredFace.zig` | A font face that hasn't been fully loaded yet — stores just enough info for codepoint lookup. |
| `CodepointResolver.zig` | Maps codepoints to fonts. Searches collection by style, handles codepoint overrides, **sprite codepoints** (transparent!), presentation preferences, and fallback font discovery. |
| `face.zig` | Font face abstraction. `DesiredSize` (points + DPI → pixels), `Variation` (OpenType variable font axes), `RenderOptions` (grid metrics, constraints, thickening). |
| `face/freetype.zig` | FreeType font face implementation. Loads TTF/OTF via FreeType, creates HarfBuzz font handle, renders glyphs to bitmaps. `renderGlyph()` produces a `Glyph` with bitmap data written to an `Atlas`. |
| `face/coretext.zig` | CoreText font face implementation (macOS). Same interface as freetype face. |
| `shape.zig` | Text shaping. `Shaper` (HarfBuzz or CoreText), `TextRun` (contiguous run of same font/style), `RunIterator` (iterates cells into runs), `Cell` (shaped glyph with position). **`RunIterator` already accepts `RenderState.Cell` slices as input.** |
| `shaper/harfbuzz.zig` | HarfBuzz shaping implementation. Takes a `TextRun`, returns array of `shape.Cell` with glyph indices and offsets. |
| `shaper/run.zig` | `RunIterator` — iterates over terminal cells and groups them into `TextRun`s based on font changes, style breaks, cursor position, and selection boundaries. |
| `Atlas.zig` | Texture atlas (rectangle bin packing). Stores rendered glyph bitmaps in **plain CPU memory** (`[]u8`). Formats: grayscale, BGR, BGRA. GPU renderers copy this to GPU textures, but we read it directly. |
| `Glyph.zig` | Rendered glyph metadata: width, height, bearings (offset_x, offset_y), atlas coordinates. |
| `Metrics.zig` | Font metrics: `cell_width`, `cell_height`, `cell_baseline`, `underline_position/thickness`, `strikethrough_position/thickness`, `overline_position/thickness`, `box_thickness`. Computed from `FaceMetrics` (ascent, descent, line gap, cell width). |
| `SharedGrid.zig` | **The main entry point for glyph rendering.** Thread-safe shared grid state. Caches codepoint→font and glyph→render mappings. Owns atlas textures. `renderGlyph()` returns a `Render` with a `Glyph` (bitmap metadata) and `Presentation` (text vs emoji → which atlas to read). |
| `sprite/` | Built-in sprite rendering for box drawing characters, braille, powerline symbols, text decorations (underlines, strikethrough, overline, cursors). |
| `sprite/canvas.zig` | 2D drawing primitives (Point, Box, Line, Rect, Triangle) using the z2d library. |
| `sprite/Face.zig` | Sprite face — "quacks like a font face" for integration with the Collection/CodepointResolver. **Sprites are transparent**: when `SharedGrid.renderGlyph()` is called for a box-drawing codepoint, the `CodepointResolver` automatically routes to the sprite face. No special handling needed by the caller. |

**Key data flow:**

```
Codepoint → CodepointResolver (find font or sprite) → Collection (get face) → Face.renderGlyph() → Atlas (bitmap in CPU memory)
Text cells → RunIterator (group into runs) → Shaper.shape() → [shape.Cell] (glyph indices + offsets)
```

### Renderer Subsystem (`src/renderer/`)

The renderer takes terminal state + font glyphs and produces visual output. **tuimg does NOT reuse the renderer directly** — it is GPU-centric and tightly coupled to windowed app runtimes. However, we port the cell-iteration algorithm from `rebuildRow()`.

| File | Purpose |
|---|---|
| `generic.zig` | The main renderer logic (~3300 lines). Parameterized on a `GraphicsAPI` type (Metal/OpenGL/WebGL). `rebuildCells()` iterates rows, `rebuildRow()` processes each cell. **This is the algorithm we port to CPU compositing.** |
| `cell.zig` | Cell content management. `Contents` stores bg_cells (flat array) and fg_rows (ArrayListCollection of CellText). |
| `Metal.zig` / `OpenGL.zig` / `WebGL.zig` | GPU backend implementations. |
| `State.zig` | Renderer state shared between threads (terminal lock, config, etc.). |
| `Overlay.zig` | **Uses `z2d.Surface` for CPU-side RGBA drawing.** Demonstrates the pattern tuimg uses: draw into a z2d RGBA surface, then export/read the pixel data. |

**Why the GPU renderer cannot be reused as a pixel buffer backend:**

The `GraphicsAPI` interface expects GPU primitives (Targets, Buffers, Textures, Samplers, RenderPasses, Pipelines). The actual pixel compositing (alpha blending glyphs, background fills, sRGB handling) happens in Metal/GLSL **fragment shaders**, not in Zig code. Implementing a software `GraphicsAPI` would mean writing a software GPU rasterizer that reimplements every shader — far harder than a direct CPU compositor.

The renderer also depends on `apprt.Surface`, `renderer.Thread`, `xev` event loop, and `configpkg` — all assumptions of a windowed application.

**What we port from `rebuildRow()`** (the algorithm, not the code):

1. For each cell in a row, get the raw cell and resolved style from `RenderState`
2. Call `Style.bg()` with the cell and palette to get background RGB (or null for default)
3. Call `Style.fg()` with the style, palette, default fg, and bold config to get foreground RGB
4. Handle `inverse` flag: swap fg/bg
5. Handle `invisible` flag: skip foreground rendering
6. Handle `faint` flag: reduce fg alpha
7. Use `RunIterator` to group cells into `TextRun`s
8. Use `Shaper.shape()` to get glyph indices + offsets per run
9. Use `SharedGrid.renderGlyph()` to get glyph bitmaps from the atlas
10. Draw underlines/overline/strikethrough via sprite glyphs from `SharedGrid`

Instead of building GPU vertex buffers (step 6 in the GPU path), we directly composite onto a `z2d.Surface`.

### Build System & Dependencies

Ghostty's build system (`build.zig`, `src/build/`) manages many dependencies:

| Dependency | Purpose | Used by tuimg? |
|---|---|---|
| **freetype** (`pkg/freetype/`) | Font rasterization | ✅ via font module |
| **harfbuzz** (`pkg/harfbuzz/`) | Text shaping | ✅ via font module |
| **fontconfig** (`pkg/fontconfig/`) | Font discovery (Linux) | ✅ via font module |
| **libpng** (`pkg/libpng/`) | PNG support (used by freetype) | ✅ transitive |
| **zlib** (`pkg/zlib/`) | Compression (used by libpng, freetype) | ✅ transitive |
| **z2d** (zig dependency) | 2D drawing for sprites, RGBA surfaces, PNG export | ✅ direct |
| **uucode** (zig dependency) | Unicode/grapheme break support | ✅ via ghostty-vt |

**libghostty-vt** is the standalone terminal library exposed as the `ghostty-vt` Zig module. It includes: Parser, Stream, Terminal, Screen, PageList, colors, styles, SGR, modes, **RenderState**, and all terminal emulation logic. It does **not** include font or rendering code.

The **font module** is not currently exposed as a standalone Zig module by ghostty. Exposing it (as `ghostty-font` or similar) is a prerequisite for tuimg — see Step 2 below.

### Key Types for tuimg

From `ghostty-vt` (already available):
- `Terminal` — the emulator. Init with cols/rows, feed bytes via `vtStream()`.
- `Screen` — access cursor, pages, cells.
- `page.Cell` — a single cell: codepoint, wide flag, styling flag, style ID.
- `page.Row` — a row of cells with semantic prompt info.
- `Style` — resolved style with `fg()`, `bg()`, `underlineColor()` methods.
- `color.RGB` — 8-bit RGB color.
- `color.Palette` — 256-color array.
- `RenderState` — pre-computed renderable view of terminal state (rows of `RenderState.Cell`).
- `Attribute.Underline` — underline style enum (none, single, double, dotted, dashed, curly).

From ghostty's font module (needs to be exposed):
- `SharedGrid` — the main entry point: codepoint→font resolution, glyph rendering, atlas management.
- `Collection` — manages font faces across styles (regular/bold/italic/bold_italic).
- `CodepointResolver` — maps codepoints to fonts or sprites.
- `Shaper` — text shaping (HarfBuzz or CoreText).
- `shape.RunIterator` — groups `RenderState.Cell` slices into `TextRun`s.
- `shape.Cell` — shaped glyph with `x`, `glyph_index`, `x_offset`, `y_offset`.
- `Atlas` — glyph bitmap storage (CPU memory).
- `Glyph` — rendered glyph metadata: width, height, bearings, atlas coordinates.
- `Metrics` — cell dimensions, decoration positions/thicknesses.
- `Sprite` — sprite enum for decoration glyphs (underline, strikethrough, etc.).
- `sprite.Face` — built-in sprite renderer (box drawing, braille, powerline, decorations).

From z2d (ghostty dependency):
- `z2d.Surface` — RGBA pixel buffer with compositing operations.
- `z2d.png_exporter.writeToPNGFile()` — PNG encoding.

---

## tuimg Design

### Overview

```
ANSI escape sequences (file/stdin)
        │
        ▼
┌──────────────────────────────────────────────────┐
│  ghostty-vt                                      │
│  Terminal + Stream → RenderState                  │
│  (parse, emulate, extract renderable cell state)  │
└──────────────────┬───────────────────────────────┘
                   │  RenderState.Cell rows
                   │  (raw cells + resolved styles + graphemes)
                   ▼
┌──────────────────────────────────────────────────┐
│  ghostty font module                             │
│  SharedGrid + Shaper + RunIterator               │
│  (shape text runs, rasterize glyphs to atlas,    │
│   sprites handled transparently)                 │
└──────────────────┬───────────────────────────────┘
                   │  Glyph bitmaps in Atlas (CPU memory)
                   │  + shaped Cell positions
                   ▼
┌──────────────────────────────────────────────────┐
│  Compositor (NEW — the only significant new code)│
│  Port of rebuildRow() algorithm from generic.zig │
│  Style.fg()/bg() for color resolution            │
│  Blend glyph alpha × fg color onto z2d Surface   │
│  Fill cell backgrounds, draw decorations         │
└──────────────────┬───────────────────────────────┘
                   │  z2d.Surface (RGBA pixel buffer)
                   ▼
┌──────────────────────────────────────────────────┐
│  z2d.png_exporter                                │
│  Encode to PNG, write to file/stdout             │
└──────────────────────────────────────────────────┘
```

**Design principle:** Reuse ghostty code for everything except CPU pixel compositing. Terminal emulation, state extraction, color resolution, font loading, glyph rasterization, text shaping, sprite rendering, and PNG encoding are all handled by existing ghostty code and dependencies. The only new rendering code is the compositor, which ports the cell-iteration algorithm from `generic.zig`'s `rebuildRow()` and composites directly onto a `z2d.Surface`.

### Cross-Ghostty Parity Testing Strategy

- Maintain a golden set of `.ansi` fixtures and expected PNG outputs generated by ghostty for the same font, size, and terminal dimensions.
- For each fixture, render with tuimg and compare pixel output byte-for-byte against the ghostty PNG (no tolerance).
- Include fixtures that cover:
  - Grapheme clusters (ZWJ sequences, combining marks, variation selectors)
  - Color emoji and mixed text/emoji runs
  - All SGR attributes and underline styles
  - Wide characters and mixed-width text
  - Box drawing, braille, and powerline sprites
  - Cursor styles and inversion
- Run these comparisons in CI to guarantee parity regressions are caught immediately.
- Since tuimg uses the same `SharedGrid`, `Shaper`, `sprite.Face`, and `RenderState` as ghostty, pixel-level parity is achievable — the only divergence surface is the compositor's blending, which should produce identical results to ghostty's fragment shaders for opaque backgrounds.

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

#### Step 6: Polish & Edge Cases

**Goal:** Handle remaining edge cases and improve quality.

**Tasks:**
- Automatic terminal size detection (fit to content, crop to visible area, skip blank trailing rows/cols)
- Theme support (load ghostty-compatible color schemes)
- Multiple font styles: configure bold/italic faces in the `Collection` (separate font files or synthetic)
- Font discovery: use `font.discovery` (fontconfig on Linux, CoreText on macOS) to find fonts by family name instead of requiring explicit file paths
- Large file handling (streaming input, memory limits)
- Error messages for missing fonts, bad input, etc.
- Performance: only render visible viewport
- Kitty graphics protocol support (inline images)

**Verification:**
```sh
# Full test suite
zig build test

# Visual regression tests with known .ansi files
./test/run_visual_tests.sh
```

---

### Dependency Strategy

We use **ghostty as a single Zig dependency** for everything:
- `ghostty-vt` — terminal emulation, `RenderState`, color/style resolution
- `ghostty-font` (to be exposed) — `SharedGrid`, `Collection`, `Shaper`, `RunIterator`, sprites, `Atlas`, `Metrics`
- **z2d** (transitive via ghostty) — RGBA pixel surfaces, compositing, PNG export
- **freetype**, **harfbuzz**, **fontconfig** (transitive via ghostty) — font rasterization/shaping/discovery

We do **not** bring in separate copies of any dependency that ghostty already vendors. This ensures version consistency and avoids duplication.

### File Structure

```
tuimg/
├── build.zig
├── build.zig.zon
├── ARCHITECTURE.md
├── AGENTS.md
├── src/
│   ├── main.zig          # CLI entry point, argument parsing
│   ├── pipeline.zig      # Orchestrates full render pipeline
│   ├── font_grid.zig     # Thin wrapper: init ghostty font subsystem (Library → Collection → SharedGrid → Shaper)
│   └── compositor.zig    # THE core new code: port of rebuildRow() algorithm, composites onto z2d.Surface
└── test/
    ├── fixtures/         # .ansi test files
    └── expected/         # Expected PNG outputs for visual regression
```

**Note how small this is.** By reusing ghostty's terminal emulation (`ghostty-vt`), font subsystem (`ghostty-font`), and 2D graphics (`z2d`), tuimg only needs:
- `main.zig` — CLI + I/O
- `pipeline.zig` — orchestration (init terminal → feed input → extract state → init fonts → composite → export PNG)
- `font_grid.zig` — font system initialization (configure `Collection` from CLI args, build `SharedGrid`)
- `compositor.zig` — the CPU compositing algorithm (~300-500 lines), the only significant new rendering code
