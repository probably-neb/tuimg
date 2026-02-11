# Agent Development Guide

A file for [guiding coding agents](https://agents.md/).

## Commands

- **Build:** `zig build`
- **Run:** `zig build run -- [args]`
- **Test (all):** `zig build test`
- **Test (filtered):** `zig build test -Dtest-filter=<test name>`
- **Formatting:** `zig fmt .`

## Golden Tests

Golden tests compare rendered PNG output against expected `.png` files in `src/tests/cases/`. When investigating rendering issues:

1. Run `zig build test` — a failing golden test will print the actual vs expected byte sizes and write both images to `src/tests/failed-cases/` for visual inspection.
2. Inspect `src/tests/failed-cases/<name>_actual.png` and `src/tests/failed-cases/<name>_expected.png` to understand the difference.
3. After fixing the issue, update the golden image: `cp src/tests/failed-cases/<name>_actual.png src/tests/cases/<name>.png`
4. Re-run `zig build test` to confirm all tests pass.

Do **not** manually render images with `zig build run` to debug golden test failures — the test harness handles rendering with the correct options and writes the comparison images automatically.

## Project Overview

tuimg is a CLI tool that reads terminal input (ANSI escape sequences, `.ansi` files, piped data) and renders them to PNG images. It is a headless terminal emulator that outputs to image files instead of a window.

The design principle is to reuse ghostty code for everything except CPU pixel compositing. Terminal emulation, state extraction, color resolution, font loading, glyph rasterization, text shaping, sprite rendering, and PNG encoding are all handled by existing ghostty code and dependencies. The only new rendering code is the compositor.

## Ghostty Integration

tuimg depends on an **unmodified** ghostty source archive fetched from GitHub (URL dependency in `build.zig.zon`). No patches or source changes to ghostty are required. To update the ghostty version, change the commit hash in the URL and run `zig fetch <new-url>` to get the updated hash.

The build system constructs a single unified Zig module from ghostty's source by:

1. Copying ghostty's `src/` into a build-cache staging directory via `addWriteFiles` + `addCopyDirectory`
2. Injecting `ghostty_root.zig` (embedded via `@embedFile`) alongside the copy — this file sits at the same level as `terminal/`, `font/`, `build_config.zig`, etc., so all relative `@import`s resolve correctly
3. Creating one Zig module rooted there, avoiding file-ownership conflicts between terminal and font source files
4. Wiring up all named imports (`build_options`, `terminal_options`, `freetype`, `harfbuzz`, `z2d`, `uucode`, unicode tables, embedded fonts, platform deps)

The `ghostty_root.zig` entry point re-exports terminal types (mirroring ghostty's `lib_vt.zig`), the font namespace, and z2d. Source files import it as `@import("ghostty")`.

Transitive dependencies (freetype, harfbuzz, fontconfig, z2d, wuffs, uucode, embedded fonts, etc.) are accessed through ghostty's dependency tree via `ghostty_dep.builder.lazyDependency(...)`. Unicode tables are generated at build time by compiling and running ghostty's `props-unigen` and `symbols-unigen` executables.

One notable build setting: `kitty_graphics = true` in `terminal_options`. This is required because ghostty's `font/shaper/run.zig` unconditionally accesses `terminal.kitty.graphics.unicode.placeholder`. With kitty_graphics disabled, `graphics` is an empty struct and compilation fails. Zig's lazy analysis ensures none of the heavy kitty graphics code is actually compiled — only the placeholder constant (`0x10EEEE`) is resolved.

Old patch-based approaches are archived in `patches/` for reference but are not used.

## Dependencies

All dependencies come through the ghostty dependency — tuimg has no other external deps:

- **ghostty terminal module**: Terminal emulation (parser, stream, terminal state, screen, colors, styles, SGR, `RenderState`)
- **ghostty font module**: `SharedGrid`, `Collection`, `Shaper`, `RunIterator`, sprites, `Atlas`, `Metrics` — the entire font/shaping/glyph pipeline
- **z2d** (transitive via ghostty): RGBA pixel surfaces (`z2d.Surface`), compositing, PNG export (`z2d.png_exporter`)
- **freetype/harfbuzz/fontconfig** (transitive via ghostty): font rasterization, shaping, discovery

## Directory Structure

- `src/` — All Zig source code
  - `main.zig` — CLI entry point, argument parsing, full pipeline orchestration
  - `ghostty_root.zig` — Entry point for the unified ghostty module (embedded into the build via `@embedFile`, not imported directly)
  - `font_grid.zig` — Thin wrapper to init ghostty font subsystem: Library → Collection → SharedGrid → Shaper
  - `compositor.zig` — Core new code: port of ghostty's `rebuildRow()` algorithm, composites onto `z2d.Surface`
- `patches/` — Archived patch files from the previous approach (not used)
- `ARCHITECTURE.md` — Detailed architecture document and implementation plan

## Implementation Status

### Complete

- **Project skeleton** — Build system, ghostty dependency, CLI arg parsing
- **Terminal emulation** — `Terminal` + `vtStream()` feeding, `RenderState` extraction
- **Ghostty font module integration** — Entirely via `build.zig`, no ghostty modifications
- **Font system setup** (`font_grid.zig`) — `Library` → `Collection` → `CodepointResolver` → `SharedGrid` → `Shaper` initialization, embedded JetBrains Mono faces (regular/bold/italic/bold-italic), glyph rendering, sprite routing, text shaping
- **Compositor** (`compositor.zig`) — Cell background fills, text shaping + glyph compositing, underline/strikethrough/overline decorations via sprite glyphs, inverse/faint/invisible handling, wide character support
- **Full pipeline** (`main.zig`) — CLI → terminal emulation → font init → compositor → PNG output. Working end-to-end with options: `--cols`, `--rows`, `--fg`, `--bg`, `--font-size`, `-o`/`--output`, input file or stdin

### Planned (from ARCHITECTURE.md Step 6)

- Automatic terminal size detection (fit to content, crop blank trailing rows/cols)
- Theme support (load ghostty-compatible color schemes)
- Font discovery via fontconfig/CoreText (find fonts by family name)
- Custom font file path (`-f` flag)
- Padding around terminal content
- Color emoji compositing (current compositor handles grayscale glyphs only)
- Cursor rendering
- Large file handling (streaming input, memory limits)
- Kitty graphics protocol support (inline images)
- Visual regression test suite with golden `.ansi` fixtures

## Key Ghostty Types

From the terminal module:
- `Terminal` — the emulator, init with cols/rows, feed via `vtStream()`
- `RenderState` — pre-computed renderable cells with resolved styles and graphemes
- `Style` — cell style with `fg()`, `bg()`, `underlineColor()` for color resolution
- `color.RGB`, `color.Palette` — color types
- `page.Cell`, `page.Row` — terminal cell/row data

From the font module:
- `SharedGrid` — main entry point: codepoint→font resolution, glyph rendering into atlas
- `Shaper` + `RunIterator` — text shaping, grouping `RenderState.Cell` slices into runs
- `Atlas` — glyph bitmap storage in CPU memory
- `Metrics` — cell dimensions, decoration positions
- `font.Sprite` — enum for decoration sprites (underline, strikethrough, overline variants)

## Style Guidelines

- Keep code simple and clear; avoid unnecessary abstractions
- Test each module independently with `test` blocks in the source files
- Use `std.testing.allocator` in tests for leak detection
- Prefer `std.debug.print` for diagnostic output over `std.fs.File.stderr()`
- Do NOT reimplement logic that ghostty already provides — use `RenderState` for state extraction, `Style.fg()`/`Style.bg()` for color resolution, `SharedGrid` for glyph rendering, sprite face for box drawing
