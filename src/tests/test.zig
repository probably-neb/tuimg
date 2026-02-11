const harness = @import("harness.zig");

test "hello" {
    try harness.expectMatchesGolden("hello", .{});
}

test "sgr_colors" {
    try harness.expectMatchesGolden("sgr_colors", .{});
}

test "bold_italic" {
    try harness.expectMatchesGolden("bold_italic", .{ .cols = 30 });
}
