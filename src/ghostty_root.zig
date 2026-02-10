//! Root source file for tuimg's unified ghostty module.
//!
//! This file is injected alongside ghostty's src/ tree at build time
//! (via addWriteFiles + addCopyDirectory) so that relative @imports to
//! terminal/, font/, build_config.zig, etc. resolve correctly.
//!
//! Everything is in a single Zig module, so there are no file-ownership
//! conflicts between terminal and font source files.

// ── Terminal / VT ──────────────────────────────────────────────────────
const terminal = @import("terminal/main.zig");

pub const color = terminal.color;
pub const kitty = terminal.kitty;
pub const page = terminal.page;
// pub const parse_table = terminal.parse_table;
pub const RenderState = terminal.RenderState;
pub const Style = terminal.Style;
pub const Terminal = terminal.Terminal;

// ── Font ───────────────────────────────────────────────────────────────
pub const font = @import("font/main.zig");

// ── z2d (RGBA surfaces, PNG export) ────────────────────────────────────
pub const z2d = @import("z2d");

pub const std_options: @import("std").Options = .{};
