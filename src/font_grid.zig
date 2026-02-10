/// Thin wrapper that initializes ghostty's font subsystem:
/// Library -> Collection -> SharedGrid -> Shaper.
///
/// This provides everything needed for glyph rendering and text shaping
/// without adding any abstraction over ghostty's font module.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ghostty = @import("ghostty");
const font = ghostty.font;

const FontGrid = @This();

/// The FreeType library handle (or noop on CoreText-only platforms).
library: font.Library,

/// The SharedGrid is the main entry point for glyph rendering.
/// It owns the CodepointResolver (which owns the Collection),
/// the glyph/codepoint caches, and the atlas textures.
grid: font.SharedGrid,

/// The text shaper (HarfBuzz or CoreText depending on backend).
shaper: font.Shaper,

/// The allocator used for initialization (needed for deinit).
alloc: Allocator,

/// Named return type for cellSize().
pub const CellSize = struct { width: u32, height: u32 };

pub fn init(
    alloc: Allocator,
    font_size_points: f32,
    font_size_dpi: u16,
) !FontGrid {
    // 1. Initialize the font library (FreeType handle + mutex).
    var lib = try font.Library.init(alloc);
    errdefer lib.deinit();

    const size: font.face.DesiredSize = .{
        .points = font_size_points,
        .xdpi = font_size_dpi,
        .ydpi = font_size_dpi,
    };

    const face_opts: font.face.Options = .{ .size = size };

    // 2. Build collection, resolver, and grid.
    //
    // Ownership transfers make errdefer tricky here:
    //   - collection.add() takes ownership of a face on success
    //   - SharedGrid.init() takes ownership of the resolver (and its collection)
    //
    // We use a helper function to build the grid in one shot. On error before
    // SharedGrid.init succeeds, the helper cleans up collection/resolver/faces.
    // On error after SharedGrid.init succeeds, only grid.deinit is needed.
    var grid = try initGrid(alloc, lib, size, face_opts);
    errdefer grid.deinit(alloc);

    // 5. Create a Shaper for text shaping.
    var shaper = try font.Shaper.init(alloc, .{});
    errdefer shaper.deinit();

    return .{
        .library = lib,
        .grid = grid,
        .shaper = shaper,
        .alloc = alloc,
    };
}

/// Build collection + resolver + SharedGrid, handling ownership transfers safely.
///
/// Face ownership: collection.add() takes ownership on success. We use
/// catch-and-cleanup so that on add failure the face is deinited by us,
/// and on success the collection owns it (no lingering errdefer).
///
/// Resolver/Collection ownership: SharedGrid.init() takes ownership of the
/// resolver (and its collection) on success. The errdefer for collection
/// only fires if we haven't yet transferred ownership to the grid.
fn initGrid(
    alloc: Allocator,
    lib: font.Library,
    size: font.face.DesiredSize,
    face_opts: font.face.Options,
) !font.SharedGrid {
    var collection = font.Collection.init();
    errdefer collection.deinit(alloc);

    collection.load_options = .{ .library = lib, .size = size };

    // Add each face using catch-and-cleanup pattern.
    // On success, collection owns the face — no errdefer needed for the face.
    // On add failure, we deinit the face ourselves and propagate the error;
    // the collection errdefer handles any previously-added faces.
    try addFace(&collection, alloc, lib, font.embedded.regular, face_opts, .regular);
    try addFace(&collection, alloc, lib, font.embedded.bold, face_opts, .bold);
    try addFace(&collection, alloc, lib, font.embedded.italic, face_opts, .italic);
    try addFace(&collection, alloc, lib, font.embedded.bold_italic, face_opts, .bold_italic);

    // Build resolver and grid. SharedGrid.init takes ownership of the
    // resolver (and thus the collection). If it succeeds, we must NOT
    // run collection's errdefer — so we return the grid directly.
    // If SharedGrid.init fails, it does NOT take ownership, so the
    // errdefer on collection handles cleanup.
    const resolver: font.CodepointResolver = .{ .collection = collection };
    const grid = try font.SharedGrid.init(alloc, resolver);

    // Success — grid now owns everything. Prevent collection errdefer
    // from firing by returning before the scope ends. (The errdefer
    // only fires on error return, and we're doing a normal return here.)
    return grid;
}

/// Init a single Face and add it to the collection. On success, the collection
/// owns the face. On failure, the face is cleaned up before the error propagates.
fn addFace(
    collection: *font.Collection,
    alloc: Allocator,
    lib: font.Library,
    source: [:0]const u8,
    face_opts: font.face.Options,
    style: font.Style,
) !void {
    var face = try font.Face.init(lib, source, face_opts);
    _ = collection.add(alloc, face, .{ .style = style, .fallback = false, .size_adjustment = .none }) catch |err| {
        face.deinit();
        return err;
    };
}

/// Clean up all font resources in reverse order of initialization.
pub fn deinit(self: *FontGrid) void {
    self.shaper.deinit();
    self.grid.deinit(self.alloc);
    // Note: library is NOT owned by the grid/collection — we deinit it here.
    self.library.deinit();
}

/// Return the font metrics (cell dimensions, decoration positions, etc.).
pub fn metrics(self: *FontGrid) font.Metrics {
    return self.grid.metrics;
}

/// Return cell width and height in pixels.
pub fn cellSize(self: *FontGrid) CellSize {
    const m = self.grid.metrics;
    return .{ .width = m.cell_width, .height = m.cell_height };
}

// ── Tests ──────────────────────────────────────────────────────────────

test "init and deinit" {
    const alloc = std.testing.allocator;
    var fg = try FontGrid.init(alloc, 12, 96);
    defer fg.deinit();

    // Verify the grid and shaper are usable (no crashes, no leaks).
    try std.testing.expect(fg.grid.metrics.cell_width > 0);
    try std.testing.expect(fg.grid.metrics.cell_height > 0);
}

test "cell dimensions" {
    const alloc = std.testing.allocator;
    var fg = try FontGrid.init(alloc, 14, 96);
    defer fg.deinit();

    const cs = fg.cellSize();
    try std.testing.expect(cs.width > 0);
    try std.testing.expect(cs.height > 0);

    // At 14pt/96dpi JetBrains Mono, cell width should be reasonable
    // (roughly 8-12 pixels wide, 16-24 pixels tall).
    try std.testing.expect(cs.width >= 5);
    try std.testing.expect(cs.width <= 30);
    try std.testing.expect(cs.height >= 10);
    try std.testing.expect(cs.height <= 50);
}

test "glyph rendering" {
    const alloc = std.testing.allocator;
    var fg = try FontGrid.init(alloc, 12, 96);
    defer fg.deinit();

    // Look up the font index for 'A'.
    const idx = (try fg.grid.getIndex(alloc, 'A', .regular, null)) orelse
        return error.TestUnexpectedResult;

    // The index should not be a special (sprite) font.
    try std.testing.expect(idx.special() == null);

    // Get the glyph index from the face.
    const glyph_index = gi: {
        fg.grid.lock.lockShared();
        defer fg.grid.lock.unlockShared();
        const face = try fg.grid.resolver.collection.getFace(idx);
        break :gi face.glyphIndex('A') orelse return error.TestUnexpectedResult;
    };

    // Render the glyph into the atlas.
    const render = try fg.grid.renderGlyph(
        alloc,
        idx,
        glyph_index,
        .{ .grid_metrics = fg.grid.metrics },
    );

    // Verify the rendered glyph has non-zero dimensions.
    try std.testing.expect(render.glyph.width > 0);
    try std.testing.expect(render.glyph.height > 0);

    // Should be text presentation (not emoji).
    try std.testing.expectEqual(font.Presentation.text, render.presentation);
}

test "sprite routing" {
    const alloc = std.testing.allocator;
    var fg = try FontGrid.init(alloc, 12, 96);
    defer fg.deinit();

    // U+2500 is BOX DRAWINGS LIGHT HORIZONTAL — should route to sprite face.
    const idx = (try fg.grid.getIndex(alloc, 0x2500, .regular, null)) orelse
        return error.TestUnexpectedResult;

    // Verify it routes to the sprite font (special index).
    const special = idx.special() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(font.Collection.Index.Special.sprite, special);
}

test "text shaping" {
    const alloc = std.testing.allocator;
    var fg = try FontGrid.init(alloc, 12, 96);
    defer fg.deinit();

    // Build a minimal set of terminal cells for "Hello".
    // We need to populate a MultiArrayList(RenderState.Cell) slice.
    const text = "Hello";

    var render_cells: std.MultiArrayList(ghostty.RenderState.Cell) = .{};
    defer render_cells.deinit(alloc);

    for (text) |ch| {
        try render_cells.append(alloc, .{
            .raw = raw: {
                var cell: ghostty.page.Cell = .{};
                cell.content_tag = .codepoint;
                cell.content = .{ .codepoint = ch };
                break :raw cell;
            },
            .style = .{},
            .grapheme = &.{},
        });
    }

    // Create a RunIterator to group cells into text runs.
    var run_it = fg.shaper.runIterator(.{
        .grid = &fg.grid,
        .cells = render_cells.slice(),
    });

    // Iterate over runs and shape each one.
    var total_glyphs: usize = 0;
    while (try run_it.next(alloc)) |run| {
        const cells = try fg.shaper.shape(run);
        total_glyphs += cells.len;
    }

    // "Hello" is 5 simple ASCII characters, each should produce one glyph.
    try std.testing.expectEqual(@as(usize, 5), total_glyphs);
}

test "zero font size" {
    const alloc = std.testing.allocator;
    // Zero-point font size: FreeType should reject this during face init
    // or SharedGrid should produce zero metrics. Either way, it must not leak.
    var fg = FontGrid.init(alloc, 0, 96) catch return; // error is acceptable
    defer fg.deinit();
    // If it succeeds, metrics should still be internally consistent.
    const cs = fg.cellSize();
    // Zero-size font: cell dimensions may be zero, but must not be negative
    // (they're u32, so this is guaranteed by the type system).
    _ = cs;
}

test "extremely large font size" {
    const alloc = std.testing.allocator;
    // Very large point size: tests that we don't overflow or crash.
    var fg = FontGrid.init(alloc, 1000, 96) catch return; // error is acceptable
    defer fg.deinit();
    const cs = fg.cellSize();
    // At 1000pt, cells should be very large but finite.
    try std.testing.expect(cs.width > 0);
    try std.testing.expect(cs.height > 0);
}
