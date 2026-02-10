const std = @import("std");
const ghostty = @import("ghostty");
const font_grid = @import("font_grid.zig");

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const args = try Args.parse(alloc);
    defer args.deinit(alloc);

    const input = try readInput(alloc, args.input_path);
    defer alloc.free(input);

    var t: ghostty.Terminal = try .init(alloc, .{
        .cols = args.cols,
        .rows = args.rows,
    });
    defer t.deinit(alloc);

    t.colors.foreground = .init(args.fg);
    t.colors.background = .init(args.bg);

    var stream = t.vtStream();
    defer stream.deinit();
    try stream.nextSlice(input);

    const plain = try t.plainString(alloc);
    defer alloc.free(plain);

    std.debug.print("Terminal: {d}x{d}\n", .{ args.cols, args.rows });
    std.debug.print("Input bytes: {d}\n", .{input.len});
    std.debug.print("--- Terminal Content ---\n{s}\n--- End ---\n", .{plain});
}

fn readInput(alloc: std.mem.Allocator, path: ?[]const u8) ![]const u8 {
    if (path) |p| {
        const file = try std.fs.cwd().openFile(p, .{});
        defer file.close();
        return try file.readToEndAlloc(alloc, 10 * 1024 * 1024);
    }
    return try std.fs.File.stdin().readToEndAlloc(alloc, 10 * 1024 * 1024);
}

const Args = struct {
    cols: u16,
    rows: u16,
    fg: ghostty.color.RGB,
    bg: ghostty.color.RGB,
    output_path: ?[]const u8,
    input_path: ?[]const u8,

    const defaults: Args = .{
        .cols = 80,
        .rows = 24,
        .fg = .{ .r = 0xcd, .g = 0xd6, .b = 0xf4 },
        .bg = .{ .r = 0x1e, .g = 0x1e, .b = 0x2e },
        .output_path = null,
        .input_path = null,
    };

    fn deinit(self: *const Args, alloc: std.mem.Allocator) void {
        _ = self;
        _ = alloc;
    }

    fn parse(alloc: std.mem.Allocator) !Args {
        var args_iter = try std.process.argsWithAllocator(alloc);
        defer args_iter.deinit();

        // Skip executable name
        _ = args_iter.next();

        var result = defaults;

        while (args_iter.next()) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                printUsage();
                std.process.exit(0);
            } else if (std.mem.eql(u8, arg, "--cols")) {
                const val = args_iter.next() orelse return error.MissingArgValue;
                result.cols = std.fmt.parseInt(u16, val, 10) catch return error.InvalidArgValue;
            } else if (std.mem.eql(u8, arg, "--rows")) {
                const val = args_iter.next() orelse return error.MissingArgValue;
                result.rows = std.fmt.parseInt(u16, val, 10) catch return error.InvalidArgValue;
            } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
                result.output_path = args_iter.next() orelse return error.MissingArgValue;
            } else if (std.mem.eql(u8, arg, "--fg")) {
                const val = args_iter.next() orelse return error.MissingArgValue;
                result.fg = parseColor(val) orelse return error.InvalidArgValue;
            } else if (std.mem.eql(u8, arg, "--bg")) {
                const val = args_iter.next() orelse return error.MissingArgValue;
                result.bg = parseColor(val) orelse return error.InvalidArgValue;
            } else if (arg[0] != '-') {
                result.input_path = arg;
            } else {
                std.debug.print("Unknown argument: {s}\n", .{arg});
                printUsage();
                std.process.exit(1);
            }
        }

        return result;
    }

    fn printUsage() void {
        std.debug.print(
            \\Usage: tuimg [options] [input-file]
            \\
            \\Render terminal input (ANSI escape sequences) to a PNG image.
            \\
            \\Options:
            \\  -h, --help          Show this help message
            \\  -o, --output <file> Output PNG file (default: stdout)
            \\  --cols <n>          Terminal width in columns (default: 80)
            \\  --rows <n>          Terminal height in rows (default: 24)
            \\  --fg <color>        Default foreground color as #RRGGBB (default: #cdd6f4)
            \\  --bg <color>        Default background color as #RRGGBB (default: #1e1e2e)
            \\
            \\If no input file is given, reads from stdin.
            \\
        , .{});
    }
};

fn parseColor(s: []const u8) ?ghostty.color.RGB {
    const hex = if (s.len > 0 and s[0] == '#') s[1..] else s;
    if (hex.len != 6) return null;

    const r = std.fmt.parseInt(u8, hex[0..2], 16) catch return null;
    const g = std.fmt.parseInt(u8, hex[2..4], 16) catch return null;
    const b = std.fmt.parseInt(u8, hex[4..6], 16) catch return null;

    return .{ .r = r, .g = g, .b = b };
}

test "parseColor valid" {
    const c = parseColor("#ff8800").?;
    try std.testing.expectEqual(@as(u8, 0xff), c.r);
    try std.testing.expectEqual(@as(u8, 0x88), c.g);
    try std.testing.expectEqual(@as(u8, 0x00), c.b);
}

test "parseColor without hash" {
    const c = parseColor("aabbcc").?;
    try std.testing.expectEqual(@as(u8, 0xaa), c.r);
    try std.testing.expectEqual(@as(u8, 0xbb), c.g);
    try std.testing.expectEqual(@as(u8, 0xcc), c.b);
}

test "parseColor invalid" {
    try std.testing.expect(parseColor("nope") == null);
    try std.testing.expect(parseColor("#fff") == null);
    try std.testing.expect(parseColor("") == null);
}

test "args defaults" {
    const args = Args.defaults;
    try std.testing.expectEqual(@as(u16, 80), args.cols);
    try std.testing.expectEqual(@as(u16, 24), args.rows);
    try std.testing.expect(args.input_path == null);
    try std.testing.expect(args.output_path == null);
}

test "terminal basic init and feed" {
    const alloc = std.testing.allocator;

    var t: ghostty.Terminal = try .init(alloc, .{
        .cols = 40,
        .rows = 10,
    });
    defer t.deinit(alloc);

    try t.printString("Hello, World!");

    const str = try t.plainString(alloc);
    defer alloc.free(str);

    try std.testing.expect(std.mem.startsWith(u8, str, "Hello, World!"));
}

test "terminal escape sequences via stream" {
    const alloc = std.testing.allocator;

    var t: ghostty.Terminal = try .init(alloc, .{
        .cols = 80,
        .rows = 24,
    });
    defer t.deinit(alloc);

    var stream = t.vtStream();
    defer stream.deinit();

    try stream.nextSlice("\x1b[31mRed\x1b[0m Normal");

    const str = try t.plainString(alloc);
    defer alloc.free(str);

    try std.testing.expect(std.mem.startsWith(u8, str, "Red Normal"));
}

test "terminal cursor movement" {
    const alloc = std.testing.allocator;

    var t: ghostty.Terminal = try .init(alloc, .{
        .cols = 80,
        .rows = 24,
    });
    defer t.deinit(alloc);

    var stream = t.vtStream();
    defer stream.deinit();

    try stream.nextSlice("Line 1\r\n\r\nLine 3");

    const str = try t.plainString(alloc);
    defer alloc.free(str);

    var lines = std.mem.splitScalar(u8, str, '\n');
    const first = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, first, "Line 1"));

    _ = lines.next(); // blank line
    const third = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, third, "Line 3"));
}

test "font module imports" {
    _ = ghostty.font.SharedGrid;
    _ = ghostty.font.Collection;
    _ = ghostty.font.Shaper;
    _ = ghostty.font.Atlas;
    _ = ghostty.font.Metrics;
    _ = ghostty.font.Library;
}

test "z2d accessible through ghostty module" {
    _ = ghostty.z2d;
}

test {
    _ = font_grid;
    _ = @import("compositor.zig");
}
