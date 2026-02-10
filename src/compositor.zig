/// Composites terminal state into an RGBA pixel image.
///
/// This is the core rendering code: it reads cells from a terminal's
/// viewport, resolves colors and styles, shapes text with the font
/// subsystem, and composites glyph bitmaps onto a z2d.Surface.
///
/// The algorithm is a CPU port of ghostty's GPU rebuildRow() approach:
/// for each row we fill cell backgrounds, shape text into glyph runs,
/// composite glyph bitmaps from the atlas, then draw decorations
/// (underline, strikethrough, overline) as sprite glyphs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ghostty = @import("ghostty");
const FontGrid = @import("font_grid.zig");
const font = ghostty.font;
const terminal = ghostty.Terminal;
const page = ghostty.page;
const z2d = ghostty.z2d;
const Style = ghostty.Style;
const RGB = ghostty.color.RGB;

pub const Compositor = struct {
    /// Default foreground color.
    fg: RGB,
    /// Default background color.
    bg: RGB,
    /// Terminal dimensions in columns and rows.
    cols: u16,
    rows: u16,

    pub fn init(fg: RGB, bg: RGB, cols: u16, rows: u16) Compositor {
        return .{ .fg = fg, .bg = bg, .cols = cols, .rows = rows };
    }

    /// Render the terminal viewport to an RGBA surface.
    pub fn render(
        self: *const Compositor,
        alloc: Allocator,
        t: *terminal,
        font_grid: *FontGrid,
    ) !z2d.Surface {
        const m = font_grid.metrics();
        const cw: u32 = m.cell_width;
        const ch: u32 = m.cell_height;
        const width_pixels: i32 = @intCast(@as(u32, self.cols) * cw);
        const height_pixels: i32 = @intCast(@as(u32, self.rows) * ch);

        // Create surface filled with default background.
        var surface = try z2d.Surface.initPixel(
            .{ .rgba = .{ .r = self.bg.r, .g = self.bg.g, .b = self.bg.b, .a = 255 } },
            alloc,
            width_pixels,
            height_pixels,
        );
        errdefer surface.deinit(alloc);

        // Get the pixel buffer for direct access.
        const buf = surface.image_surface_rgba.buf;
        const surf_width: usize = @intCast(surface.getWidth());

        // Build a RenderState so we can iterate viewport rows with
        // resolved styles and graphemes.
        var rs: ghostty.RenderState = .empty;
        defer rs.deinit(alloc);
        try rs.update(alloc, t);

        const palette = &rs.colors.palette;

        const row_data = rs.row_data.slice();
        const row_cells_arr = row_data.items(.cells);

        for (0..rs.rows) |y| {
            const cells: *const std.MultiArrayList(ghostty.RenderState.Cell) = &row_cells_arr[y];
            if (cells.len == 0) continue;
            const slice = cells.slice();
            const raw_cells = slice.items(.raw);
            const styles = slice.items(.style);

            const cell_y: u32 = @intCast(y);
            const pixel_y_base: u32 = cell_y * ch;

            // ── Phase 1: Fill cell backgrounds ──────────────────────
            for (0..@min(raw_cells.len, self.cols)) |x| {
                const cell = &raw_cells[x];

                // Skip spacer tails — their wide char already covers them.
                if (cell.wide == .spacer_tail) continue;

                const cell_style: Style = if (cell.hasStyling()) styles[x] else .{};

                // Resolve background color.
                const bg_rgb: RGB = bg_rgb: {
                    var bg_c: RGB = rs.colors.background;
                    if (cell_style.bg(cell, palette)) |c| bg_c = c;
                    if (cell_style.flags.inverse) {
                        // When inverse, bg becomes the fg color.
                        break :bg_rgb cell_style.fg(.{
                            .default = rs.colors.foreground,
                            .palette = palette,
                        });
                    }
                    break :bg_rgb bg_c;
                };

                const cell_x: u32 = @intCast(x);
                const px_base: u32 = cell_x * cw;

                // Wide characters occupy 2 cells, so fill 2 cell widths.
                const fill_width: u32 = if (cell.wide == .wide) cw * 2 else cw;

                // Only fill if bg differs from default (optimization).
                if (bg_rgb.r != rs.colors.background.r or bg_rgb.g != rs.colors.background.g or bg_rgb.b != rs.colors.background.b) {
                    for (0..ch) |dy| {
                        const py = pixel_y_base + @as(u32, @intCast(dy));
                        if (py >= @as(u32, @intCast(height_pixels))) break;
                        for (0..fill_width) |dx| {
                            const px = px_base + @as(u32, @intCast(dx));
                            if (px >= @as(u32, @intCast(width_pixels))) break;
                            const idx = @as(usize, py) * surf_width + @as(usize, px);
                            buf[idx] = .{ .r = bg_rgb.r, .g = bg_rgb.g, .b = bg_rgb.b, .a = 255 };
                        }
                    }
                }
            }

            // ── Phase 2: Shape text and composite glyphs ────────────
            var run_it = font_grid.shaper.runIterator(.{
                .grid = &font_grid.grid,
                .cells = slice,
            });

            while (try run_it.next(alloc)) |run| {
                const shaped_cells = try font_grid.shaper.shape(run);
                for (shaped_cells) |sc| {
                    const cell_x_idx: usize = @as(usize, run.offset) + @as(usize, sc.x);
                    if (cell_x_idx >= @min(raw_cells.len, self.cols)) continue;

                    const cell = &raw_cells[cell_x_idx];
                    const cell_style: Style = if (cell.hasStyling()) styles[cell_x_idx] else .{};

                    // Skip invisible cells.
                    if (cell_style.flags.invisible) continue;

                    // Skip spacer tails — the wide char handles them.
                    if (cell.wide == .spacer_tail) continue;

                    // Resolve fg color for glyph rendering.
                    // When inverse, the glyph color is the original bg.
                    const fg_rgb: RGB = if (cell_style.flags.inverse)
                        cell_style.bg(cell, palette) orelse rs.colors.background
                    else
                        cell_style.fg(.{
                            .default = rs.colors.foreground,
                            .palette = palette,
                        });

                    const alpha: u8 = if (cell_style.flags.faint) 65 else 255;

                    // Render the glyph. Best-effort: a missing or failed glyph
                    // should not abort the entire row render.
                    const glyph_render = font_grid.grid.renderGlyph(
                        alloc,
                        run.font_index,
                        sc.glyph_index,
                        .{
                            .grid_metrics = m,
                            .cell_width = if (cell.wide == .wide) 2 else 1,
                        },
                    ) catch continue;

                    const glyph = glyph_render.glyph;
                    if (glyph.width == 0 or glyph.height == 0) continue;

                    // Calculate glyph position.
                    const cell_px_x: i32 = @as(i32, @intCast(cell_x_idx)) * @as(i32, @intCast(cw));
                    const cell_px_y: i32 = @as(i32, @intCast(pixel_y_base));

                    // Y: baseline is cell_baseline pixels from the bottom of the cell.
                    // offset_y is from baseline, positive = up.
                    // pixel_y = cell_top + (cell_height - cell_baseline) - offset_y
                    const glyph_x: i32 = cell_px_x + glyph.offset_x + @as(i32, sc.x_offset);
                    const baseline_y: i32 = cell_px_y + @as(i32, @intCast(ch)) - @as(i32, @intCast(m.cell_baseline));
                    const glyph_y: i32 = baseline_y - glyph.offset_y + @as(i32, sc.y_offset);

                    // Composite glyph bitmap onto surface.
                    compositeGlyph(
                        buf,
                        surf_width,
                        @intCast(width_pixels),
                        @intCast(height_pixels),
                        &font_grid.grid,
                        glyph_render,
                        glyph_x,
                        glyph_y,
                        fg_rgb,
                        alpha,
                    );
                }
            }

            // ── Phase 3: Draw decorations ───────────────────────────
            for (0..@min(raw_cells.len, self.cols)) |x| {
                const cell = &raw_cells[x];
                const cell_style: Style = if (cell.hasStyling()) styles[x] else .{};

                if (cell_style.flags.invisible) continue;
                if (cell.wide == .spacer_tail) continue;

                // Resolve decoration color.
                var fg_rgb: RGB = cell_style.fg(.{
                    .default = rs.colors.foreground,
                    .palette = palette,
                });
                if (cell_style.flags.inverse) {
                    fg_rgb = cell_style.bg(cell, palette) orelse rs.colors.background;
                }

                const cell_px_x: i32 = @as(i32, @intCast(x)) * @as(i32, @intCast(cw));
                const cell_px_y: i32 = @as(i32, @intCast(pixel_y_base));
                const cell_width: u2 = if (cell.wide == .wide) 2 else 1;
                const dec_alpha: u8 = if (cell_style.flags.faint) 65 else 255;

                // Underline
                if (cell_style.flags.underline != .none) {
                    const ul_color = cell_style.underlineColor(palette) orelse fg_rgb;
                    const sprite_tag: font.Sprite = switch (cell_style.flags.underline) {
                        .none => unreachable,
                        .single => .underline,
                        .double => .underline_double,
                        .dotted => .underline_dotted,
                        .dashed => .underline_dashed,
                        .curly => .underline_curly,
                    };
                    renderDecoration(
                        alloc,
                        buf,
                        surf_width,
                        @intCast(width_pixels),
                        @intCast(height_pixels),
                        &font_grid.grid,
                        m,
                        sprite_tag,
                        cell_px_x,
                        cell_px_y,
                        cell_width,
                        ul_color,
                        dec_alpha,
                    );
                }

                // Strikethrough
                if (cell_style.flags.strikethrough) {
                    renderDecoration(
                        alloc,
                        buf,
                        surf_width,
                        @intCast(width_pixels),
                        @intCast(height_pixels),
                        &font_grid.grid,
                        m,
                        .strikethrough,
                        cell_px_x,
                        cell_px_y,
                        cell_width,
                        fg_rgb,
                        dec_alpha,
                    );
                }

                // Overline
                if (cell_style.flags.overline) {
                    renderDecoration(
                        alloc,
                        buf,
                        surf_width,
                        @intCast(width_pixels),
                        @intCast(height_pixels),
                        &font_grid.grid,
                        m,
                        .overline,
                        cell_px_x,
                        cell_px_y,
                        cell_width,
                        fg_rgb,
                        dec_alpha,
                    );
                }
            }
        }

        font_grid.shaper.endFrame();

        return surface;
    }
};

/// Composite a single glyph bitmap from the atlas onto the surface buffer.
fn compositeGlyph(
    buf: []z2d.pixel.RGBA,
    surf_width: usize,
    surf_w: u32,
    surf_h: u32,
    grid: *font.SharedGrid,
    glyph_render: font.SharedGrid.Render,
    glyph_x: i32,
    glyph_y: i32,
    fg_rgb: RGB,
    alpha: u8,
) void {
    const glyph = glyph_render.glyph;

    // Lock the grid to access atlas data.
    grid.lock.lockShared();
    defer grid.lock.unlockShared();

    const atlas = switch (glyph_render.presentation) {
        .text => &grid.atlas_grayscale,
        .emoji => &grid.atlas_color,
    };
    const depth: u32 = atlas.format.depth();
    const atlas_size: usize = atlas.size;

    for (0..glyph.height) |gy| {
        const py_i: i32 = glyph_y + @as(i32, @intCast(gy));
        if (py_i < 0 or py_i >= @as(i32, @intCast(surf_h))) continue;
        const py: usize = @intCast(py_i);

        for (0..glyph.width) |gx| {
            const px_i: i32 = glyph_x + @as(i32, @intCast(gx));
            if (px_i < 0 or px_i >= @as(i32, @intCast(surf_w))) continue;
            const px: usize = @intCast(px_i);

            const atlas_x = glyph.atlas_x + @as(u32, @intCast(gx));
            const atlas_y = glyph.atlas_y + @as(u32, @intCast(gy));
            const atlas_offset = (@as(usize, atlas_y) * atlas_size + @as(usize, atlas_x)) * depth;

            const buf_idx = py * surf_width + px;
            const dst = &buf[buf_idx];

            if (glyph_render.presentation == .text) {
                // Grayscale: 1 byte per pixel = alpha value.
                if (atlas_offset >= atlas.data.len) continue;
                const glyph_alpha_raw = atlas.data[atlas_offset];
                if (glyph_alpha_raw == 0) continue;

                // Apply faint modifier.
                const glyph_alpha: u16 = (@as(u16, glyph_alpha_raw) * @as(u16, alpha)) / 255;

                // Alpha blend: result = (src_a * src + (255 - src_a) * dst) / 255
                const sa: u16 = glyph_alpha;
                const inv_sa: u16 = 255 - sa;
                dst.r = @intCast((@as(u16, fg_rgb.r) * sa + @as(u16, dst.r) * inv_sa) / 255);
                dst.g = @intCast((@as(u16, fg_rgb.g) * sa + @as(u16, dst.g) * inv_sa) / 255);
                dst.b = @intCast((@as(u16, fg_rgb.b) * sa + @as(u16, dst.b) * inv_sa) / 255);
                dst.a = @intCast(@min(255, @as(u16, dst.a) + sa));
            } else {
                // Color emoji: 4 bytes BGRA per pixel.
                if (atlas_offset + 4 > atlas.data.len) continue;
                const b_val = atlas.data[atlas_offset];
                const g_val = atlas.data[atlas_offset + 1];
                const r_val = atlas.data[atlas_offset + 2];
                const a_val = atlas.data[atlas_offset + 3];
                if (a_val == 0) continue;

                const sa: u16 = (@as(u16, a_val) * @as(u16, alpha)) / 255;
                const inv_sa: u16 = 255 - sa;
                dst.r = @intCast((@as(u16, r_val) * sa + @as(u16, dst.r) * inv_sa) / 255);
                dst.g = @intCast((@as(u16, g_val) * sa + @as(u16, dst.g) * inv_sa) / 255);
                dst.b = @intCast((@as(u16, b_val) * sa + @as(u16, dst.b) * inv_sa) / 255);
                dst.a = @intCast(@min(255, @as(u16, dst.a) + sa));
            }
        }
    }
}

/// Render a decoration sprite (underline, strikethrough, overline) at a cell position.
fn renderDecoration(
    alloc: Allocator,
    buf: []z2d.pixel.RGBA,
    surf_width: usize,
    surf_w: u32,
    surf_h: u32,
    grid: *font.SharedGrid,
    m: font.Metrics,
    sprite: font.Sprite,
    cell_px_x: i32,
    cell_px_y: i32,
    cell_width: u2,
    color: RGB,
    alpha: u8,
) void {
    // Best-effort: if the decoration sprite fails to render, skip it
    // rather than aborting the entire compositing pass.
    const glyph_render = grid.renderGlyph(
        alloc,
        font.sprite_index,
        @intFromEnum(sprite),
        .{
            .cell_width = cell_width,
            .grid_metrics = m,
        },
    ) catch return;

    const glyph = glyph_render.glyph;
    if (glyph.width == 0 or glyph.height == 0) return;

    // Decoration sprites are positioned at the cell origin + offset.
    const glyph_x: i32 = cell_px_x + glyph.offset_x;
    const glyph_y: i32 = cell_px_y + @as(i32, @intCast(m.cell_height)) - @as(i32, @intCast(m.cell_baseline)) - glyph.offset_y;

    compositeGlyph(
        buf,
        surf_width,
        surf_w,
        surf_h,
        grid,
        glyph_render,
        glyph_x,
        glyph_y,
        color,
        alpha,
    );
}

// ── Tests ──────────────────────────────────────────────────────────────

/// Helper: create a small terminal, feed it some text, and return it.
fn testTerminal(alloc: Allocator, text: []const u8, cols: u16, rows: u16) !terminal {
    var t: terminal = try .init(alloc, .{ .cols = cols, .rows = rows });
    errdefer t.deinit(alloc);

    t.colors.foreground = .init(.{ .r = 0xff, .g = 0xff, .b = 0xff });
    t.colors.background = .init(.{ .r = 0x00, .g = 0x00, .b = 0x00 });

    var stream = t.vtStream();
    defer stream.deinit();
    try stream.nextSlice(text);

    return t;
}

test "surface dimensions match grid" {
    const alloc = std.testing.allocator;

    var fg = try FontGrid.init(alloc, 12, 96);
    defer fg.deinit();

    const cols: u16 = 20;
    const rows: u16 = 5;
    var t = try testTerminal(alloc, "", cols, rows);
    defer t.deinit(alloc);

    const comp = Compositor.init(
        .{ .r = 0xff, .g = 0xff, .b = 0xff },
        .{ .r = 0x00, .g = 0x00, .b = 0x00 },
        cols,
        rows,
    );

    var surface = try comp.render(alloc, &t, &fg);
    defer surface.deinit(alloc);

    const m = fg.metrics();
    try std.testing.expectEqual(@as(i32, @intCast(@as(u32, cols) * m.cell_width)), surface.getWidth());
    try std.testing.expectEqual(@as(i32, @intCast(@as(u32, rows) * m.cell_height)), surface.getHeight());
}

test "render simple text has non-background pixels" {
    const alloc = std.testing.allocator;

    var fg = try FontGrid.init(alloc, 12, 96);
    defer fg.deinit();

    const cols: u16 = 20;
    const rows: u16 = 5;
    var t = try testTerminal(alloc, "Hello", cols, rows);
    defer t.deinit(alloc);

    const bg_color: RGB = .{ .r = 0x00, .g = 0x00, .b = 0x00 };
    const fg_color: RGB = .{ .r = 0xff, .g = 0xff, .b = 0xff };
    const comp = Compositor.init(fg_color, bg_color, cols, rows);

    var surface = try comp.render(alloc, &t, &fg);
    defer surface.deinit(alloc);

    // Verify some pixels are not the background color (text was rendered).
    const buf = surface.image_surface_rgba.buf;
    var non_bg_count: usize = 0;
    for (buf) |px| {
        if (px.r != bg_color.r or px.g != bg_color.g or px.b != bg_color.b) {
            non_bg_count += 1;
        }
    }
    try std.testing.expect(non_bg_count > 0);
}

test "render red text has red pixels" {
    const alloc = std.testing.allocator;

    var fg = try FontGrid.init(alloc, 12, 96);
    defer fg.deinit();

    const cols: u16 = 20;
    const rows: u16 = 5;
    // SGR 31 = red foreground
    var t = try testTerminal(alloc, "\x1b[31mHello\x1b[0m", cols, rows);
    defer t.deinit(alloc);

    const bg_color: RGB = .{ .r = 0x00, .g = 0x00, .b = 0x00 };
    const fg_color: RGB = .{ .r = 0xff, .g = 0xff, .b = 0xff };
    const comp = Compositor.init(fg_color, bg_color, cols, rows);

    var surface = try comp.render(alloc, &t, &fg);
    defer surface.deinit(alloc);

    // Verify some pixels have a red component higher than green and blue
    // (characteristic of red-palette text on black bg).
    // Default palette red is {0xCC, 0x66, 0x66} so we look for pixels
    // where r is meaningfully larger than g and b.
    const buf = surface.image_surface_rgba.buf;
    var red_pixel_count: usize = 0;
    for (buf) |px| {
        if (px.r > 80 and px.r > px.g and px.r > px.b and px.g < px.r) {
            red_pixel_count += 1;
        }
    }
    try std.testing.expect(red_pixel_count > 0);
}

test "render inverse text swaps colors" {
    const alloc = std.testing.allocator;

    var fg = try FontGrid.init(alloc, 12, 96);
    defer fg.deinit();

    const cols: u16 = 20;
    const rows: u16 = 5;
    // SGR 7 = inverse
    var t = try testTerminal(alloc, "\x1b[7mHi\x1b[0m", cols, rows);
    defer t.deinit(alloc);

    const bg_color: RGB = .{ .r = 0x00, .g = 0x00, .b = 0x00 };
    const fg_color: RGB = .{ .r = 0xff, .g = 0xff, .b = 0xff };
    const comp = Compositor.init(fg_color, bg_color, cols, rows);

    var surface = try comp.render(alloc, &t, &fg);
    defer surface.deinit(alloc);

    // With inverse on black bg / white fg, the cell backgrounds should
    // become white (0xff). Check that we have white-ish background pixels
    // in the first row (where "Hi" is).
    const buf = surface.image_surface_rgba.buf;
    const m = fg.metrics();
    const surf_w: usize = @intCast(surface.getWidth());
    var white_bg_count: usize = 0;
    // Scan the first two cells of the first row.
    for (0..m.cell_height) |dy| {
        for (0..m.cell_width * 2) |dx| {
            const idx = dy * surf_w + dx;
            if (idx < buf.len) {
                const px = buf[idx];
                if (px.r > 200 and px.g > 200 and px.b > 200) {
                    white_bg_count += 1;
                }
            }
        }
    }
    try std.testing.expect(white_bg_count > 0);
}

test "render underline text has pixels in underline region" {
    const alloc = std.testing.allocator;

    var fg = try FontGrid.init(alloc, 12, 96);
    defer fg.deinit();

    const cols: u16 = 20;
    const rows: u16 = 5;
    // SGR 4 = underline
    var t = try testTerminal(alloc, "\x1b[4mHi\x1b[0m", cols, rows);
    defer t.deinit(alloc);

    const bg_color: RGB = .{ .r = 0x00, .g = 0x00, .b = 0x00 };
    const fg_color: RGB = .{ .r = 0xff, .g = 0xff, .b = 0xff };
    const comp = Compositor.init(fg_color, bg_color, cols, rows);

    var surface = try comp.render(alloc, &t, &fg);
    defer surface.deinit(alloc);

    const m = fg.metrics();
    const buf = surface.image_surface_rgba.buf;
    const surf_w: usize = @intCast(surface.getWidth());

    // Count total non-bg pixels in the first two cells of the first row.
    // With underline, there should be more non-bg pixels than just the
    // glyph bodies alone. We scan the entire cell height.
    var total_non_bg: usize = 0;
    for (0..m.cell_height) |dy| {
        for (0..m.cell_width * 2) |dx| {
            const idx = dy * surf_w + dx;
            if (idx < buf.len) {
                const px = buf[idx];
                if (px.r != bg_color.r or px.g != bg_color.g or px.b != bg_color.b) {
                    total_non_bg += 1;
                }
            }
        }
    }

    // Now render the same text without underline and compare.
    var t2 = try testTerminal(alloc, "Hi", cols, rows);
    defer t2.deinit(alloc);

    var surface2 = try comp.render(alloc, &t2, &fg);
    defer surface2.deinit(alloc);

    const buf2 = surface2.image_surface_rgba.buf;
    var total_non_bg_plain: usize = 0;
    for (0..m.cell_height) |dy| {
        for (0..m.cell_width * 2) |dx| {
            const idx = dy * surf_w + dx;
            if (idx < buf2.len) {
                const px = buf2[idx];
                if (px.r != bg_color.r or px.g != bg_color.g or px.b != bg_color.b) {
                    total_non_bg_plain += 1;
                }
            }
        }
    }

    // Underlined text should have strictly more non-bg pixels than plain.
    try std.testing.expect(total_non_bg > total_non_bg_plain);
}
