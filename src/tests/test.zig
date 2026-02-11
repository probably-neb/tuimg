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

test "box_drawing" {
    try harness.expectMatchesGolden("box_drawing", .{ .cols = 10 });
}

test "wide_chars" {
    try harness.expectMatchesGolden("wide_chars", .{ .cols = 15 });
}

test "truecolor" {
    try harness.expectMatchesGolden("truecolor", .{ .cols = 30 });
}

test "256_colors" {
    try harness.expectMatchesGolden("256_colors", .{ .cols = 30 });
}

test "decoration_styles" {
    try harness.expectMatchesGolden("decoration_styles", .{ .cols = 55 });
}

test "inverse_faint" {
    try harness.expectMatchesGolden("inverse_faint", .{ .cols = 25 });
}

test "cursor_movement" {
    try harness.expectMatchesGolden("cursor_movement", .{ .cols = 30, .rows = 6 });
}

test "bg_colors" {
    try harness.expectMatchesGolden("bg_colors", .{ .cols = 30 });
}

test "mixed_styles" {
    try harness.expectMatchesGolden("mixed_styles", .{ .cols = 35 });
}

test "overwrite" {
    try harness.expectMatchesGolden("overwrite", .{ .cols = 10 });
}
