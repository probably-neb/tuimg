# Agent Development Guide

A file for [guiding coding agents](https://agents.md/).

## Commands

- **Build:** `zig build`
- **Run:** `zig build run -- [args]`
- **Test (all):** `zig build test`
- **Test (filtered):** `zig build test -Dtest-filter=<test name>`
- **Formatting:** `zig fmt .`

## Project Overview

tuimg is a CLI tool that reads terminal input (ANSI escape sequences, `.ansi` files, piped data) and renders them to PNG images. It is a headless terminal emulator that outputs to image files instead of a window.

The design principle is to reuse ghostty code for everything except CPU pixel compositing. Terminal emulation, state extraction, color resolution, font loading, glyph rasterization, text shaping, sprite rendering, and PNG encoding are all handled by existing ghostty code and dependencies. The only new rendering code is the compositor.

## Dependencies

- **ghostty-vt** (from ghostty): Terminal emulation (parser, stream, terminal state, screen, colors, styles, SGR, `RenderState`)
- **ghostty font module** (from ghostty, to be exposed): `SharedGrid`, `Collection`, `Shaper`, `RunIterator`, sprites, `Atlas`, `Metrics` — the entire font/shaping/glyph pipeline
- **z2d** (transitive via ghostty): RGBA pixel surfaces (`z2d.Surface`), compositing, PNG export (`z2d.png_exporter`)
- **freetype/harfbuzz/fontconfig** (transitive via ghostty font module): font rasterization, shaping, discovery

## Directory Structure

- `src/` — All Zig source code
  - `main.zig` — CLI entry point, argument parsing
  - `pipeline.zig` — Orchestrates full render pipeline (planned)
  - `font_grid.zig` — Thin wrapper to init ghostty font subsystem: Library → Collection → SharedGrid → Shaper (planned)
  - `compositor.zig` — Core new code: port of ghostty's `rebuildRow()` algorithm, composites onto `z2d.Surface` (planned)
- `test/` — Test fixtures and expected outputs (planned)
- `ARCHITECTURE.md` — Detailed architecture document and implementation plan

## Key Ghostty Types

From `ghostty-vt`:
- `Terminal` — the emulator, init with cols/rows, feed via `vtStream()`
- `RenderState` — pre-computed renderable cells with resolved styles and graphemes
- `Style` — cell style with `fg()`, `bg()`, `underlineColor()` for color resolution
- `color.RGB`, `color.Palette` — color types
- `page.Cell`, `page.Row` — terminal cell/row data

From ghostty font module:
- `SharedGrid` — main entry point: codepoint→font resolution, glyph rendering into atlas
- `Shaper` + `RunIterator` — text shaping, grouping `RenderState.Cell` slices into runs
- `Atlas` — glyph bitmap storage in CPU memory
- `Metrics` — cell dimensions, decoration positions

## Style Guidelines

- Keep code simple and clear; avoid unnecessary abstractions
- Test each module independently with `test` blocks in the source files
- Use `std.testing.allocator` in tests for leak detection
- Prefer `std.debug.print` for diagnostic output over `std.fs.File.stderr()`
- Do NOT reimplement logic that ghostty already provides — use `RenderState` for state extraction, `Style.fg()`/`Style.bg()` for color resolution, `SharedGrid` for glyph rendering, sprite face for box drawing
