const std = @import("std");
const ghostty = @import("ghostty");
const FontGrid = @import("../font_grid.zig");
const Compositor = @import("../compositor.zig").Compositor;
const z2d = ghostty.z2d;

pub const Options = struct {
    cols: u16 = 20,
    rows: u16 = 3,
    fg: ghostty.color.RGB = .{ .r = 0xcd, .g = 0xd6, .b = 0xf4 },
    bg: ghostty.color.RGB = .{ .r = 0x1e, .g = 0x1e, .b = 0x2e },
    font_size: f32 = 14,
};

pub fn expectMatchesGolden(comptime name: []const u8, opts: Options) !void {
    const ansi_input = @embedFile("cases/" ++ name ++ ".ansi");
    const expected_png = @embedFile("cases/" ++ name ++ ".png");

    const alloc = std.testing.allocator;

    // Terminal emulation
    var t: ghostty.Terminal = try .init(alloc, .{
        .cols = opts.cols,
        .rows = opts.rows,
    });
    defer t.deinit(alloc);

    t.colors.foreground = .init(opts.fg);
    t.colors.background = .init(opts.bg);

    var stream = t.vtStream();
    defer stream.deinit();
    try stream.nextSlice(ansi_input);

    // Font init
    var fg = try FontGrid.init(alloc, opts.font_size, 96);
    defer fg.deinit();

    // Render
    const comp = Compositor.init(opts.fg, opts.bg, opts.cols, opts.rows);
    var surface = try comp.render(alloc, &t, &fg);
    defer surface.deinit(alloc);

    // Write rendered PNG to a temp file and read it back as bytes.
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();

    const tmp_path = try dir.dir.realpathAlloc(alloc, ".");
    defer alloc.free(tmp_path);

    const actual_path = try std.fmt.allocPrint(alloc, "{s}/actual.png", .{tmp_path});
    defer alloc.free(actual_path);

    try z2d.png_exporter.writeToPNGFile(surface, actual_path, .{});

    const actual_png = try dir.dir.readFileAlloc(alloc, "actual.png", 10 * 1024 * 1024);
    defer alloc.free(actual_png);

    if (std.mem.eql(u8, actual_png, expected_png)) return;

    // Mismatch — dump both files to cwd for visual inspection.
    const cwd = std.fs.cwd();
    cwd.writeFile(.{ .sub_path = name ++ "_actual.png", .data = actual_png }) catch {};
    cwd.writeFile(.{ .sub_path = name ++ "_expected.png", .data = expected_png }) catch {};

    std.debug.print(
        "Golden test '" ++ name ++ "' FAILED: PNG bytes differ (actual {d} bytes, expected {d} bytes)\n" ++
            "Wrote " ++ name ++ "_actual.png and " ++ name ++ "_expected.png to cwd for inspection.\n",
        .{ actual_png.len, expected_png.len },
    );
    return error.TestExpectedEqual;
}
