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
