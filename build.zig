const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const run_step = b.step("run", "Run tuimg");
    const test_step = b.step("test", "Run unit tests");

    // Main executable module
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (b.lazyDependency("ghostty", .{})) |ghostty_dep| {
        const ghostty_mod = try build_ghostty_module(b, ghostty_dep, target, optimize);
        exe_mod.addImport("ghostty", ghostty_mod);
    }

    // Executable
    const exe = b.addExecutable(.{
        .name = "tuimg",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    // Run command
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    run_step.dependOn(&run_cmd.step);

    // Tests
    const exe_unit_tests = b.addTest(.{
        .root_module = exe_mod,
    });
    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);
    test_step.dependOn(&run_exe_unit_tests.step);
}

/// Build a unified ghostty module that provides both terminal (VT) and font
/// subsystems. We construct this entirely from tuimg's build system by:
///
/// 1. Copying ghostty's src/ into a WriteFiles staging area
/// 2. Injecting our own root source file (ghostty_root.zig) alongside the copy
/// 3. Creating a single Zig module rooted there, so all relative @imports
///    within ghostty's tree resolve correctly without file-ownership conflicts
/// 4. Wiring up all required named imports (build_options, freetype, etc.)
///
/// This avoids any modifications to ghostty's source tree.
fn build_ghostty_module(
    b: *std.Build,
    ghostty_dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) !*std.Build.Module {
    const ghostty_b = ghostty_dep.builder;

    // ── Stage ghostty sources + our root into a single directory ─────
    const wf = b.addWriteFiles();

    // Copy ghostty's entire src/ tree so relative imports resolve.
    _ = wf.addCopyDirectory(ghostty_dep.path("src"), "", .{});

    // Inject our root file alongside the copied sources. This file lives
    // at the same level as terminal/, font/, build_config.zig, etc.
    const ghostty_root = wf.add("lib_tuimg.zig", @embedFile("src/ghostty_root.zig"));

    // ── Create the unified module ───────────────────────────────────
    const mod = b.createModule(.{
        .root_source_file = ghostty_root,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // ── build_options (mirrors Config.addOptions) ───────────────────
    const build_options = b.addOptions();
    build_options.addOption(bool, "flatpak", false);
    build_options.addOption(bool, "snap", false);
    build_options.addOption(bool, "x11", false);
    build_options.addOption(bool, "wayland", false);
    build_options.addOption(bool, "sentry", false);
    build_options.addOption(bool, "simd", false);
    build_options.addOption(bool, "i18n", false);

    const ApprtRuntime = enum { none, gtk };
    build_options.addOption(ApprtRuntime, "app_runtime", .none);

    const font_backend = fontBackend(target);
    build_options.addOption(FontBackend, "font_backend", font_backend);

    const RendererBackend = enum { opengl, metal, webgl };
    build_options.addOption(RendererBackend, "renderer", if (target.result.os.tag.isDarwin()) .metal else .opengl);

    const ExeEntrypoint = enum { ghostty, helpgen, mdgen_ghostty_1, mdgen_ghostty_5, webgen_config, webgen_actions, webgen_commands };
    build_options.addOption(ExeEntrypoint, "exe_entrypoint", .ghostty);

    const WasmTarget = enum { browser };
    build_options.addOption(WasmTarget, "wasm_target", .browser);
    build_options.addOption(bool, "wasm_shared", false);

    build_options.addOption(std.SemanticVersion, "app_version", .{ .major = 0, .minor = 0, .patch = 0 });
    build_options.addOption([:0]const u8, "app_version_string", "0.0.0-tuimg");

    const ReleaseChannel = enum { tip, stable };
    build_options.addOption(ReleaseChannel, "release_channel", .tip);

    mod.addOptions("build_options", build_options);

    // ── terminal_options (mirrors terminal/build_options.zig) ────────
    const terminal_options = b.addOptions();
    const Artifact = enum { ghostty, lib };
    terminal_options.addOption(Artifact, "artifact", .lib);
    terminal_options.addOption(bool, "c_abi", false);
    terminal_options.addOption(bool, "oniguruma", false);
    terminal_options.addOption(bool, "simd", false);
    terminal_options.addOption(bool, "slow_runtime_safety", false);
    terminal_options.addOption(bool, "kitty_graphics", true);
    terminal_options.addOption(bool, "tmux_control_mode", false);
    mod.addOptions("terminal_options", terminal_options);

    // ── Unicode tables (generated by ghostty's build system) ────────
    const uucode_dep = ghostty_b.dependency("uucode", .{
        .build_config_path = ghostty_dep.path("src/build/uucode_config.zig"),
    });
    const uucode_tables = uucode_dep.namedLazyPath("tables.zig");

    // Build the table generators from ghostty's source
    const props_exe = b.addExecutable(.{
        .name = "props-unigen",
        .root_module = b.createModule(.{
            .root_source_file = ghostty_dep.path("src/unicode/props_uucode.zig"),
            .target = b.graph.host,
        }),
        .use_llvm = true,
    });
    props_exe.root_module.addImport("uucode", uucode_dep.module("uucode"));

    const symbols_exe = b.addExecutable(.{
        .name = "symbols-unigen",
        .root_module = b.createModule(.{
            .root_source_file = ghostty_dep.path("src/unicode/symbols_uucode.zig"),
            .target = b.graph.host,
        }),
        .use_llvm = true,
    });
    symbols_exe.root_module.addImport("uucode", uucode_dep.module("uucode"));

    const props_run = b.addRunArtifact(props_exe);
    const symbols_run = b.addRunArtifact(symbols_exe);

    const tables_wf = b.addWriteFiles();
    const props_output = tables_wf.addCopyFile(props_run.captureStdOut(), "props.zig");
    const symbols_output = tables_wf.addCopyFile(symbols_run.captureStdOut(), "symbols.zig");

    mod.addAnonymousImport("unicode_tables", .{ .root_source_file = props_output });
    mod.addAnonymousImport("symbols_tables", .{ .root_source_file = symbols_output });

    // ── uucode ──────────────────────────────────────────────────────
    if (ghostty_b.lazyDependency("uucode", .{
        .target = target,
        .optimize = optimize,
        .tables_path = uucode_tables,
        .build_config_path = ghostty_dep.path("src/build/uucode_config.zig"),
    })) |dep| {
        mod.addImport("uucode", dep.module("uucode"));
    }

    // ── Freetype ────────────────────────────────────────────────────
    if (ghostty_b.lazyDependency("freetype", .{
        .target = target,
        .optimize = optimize,
        .@"enable-libpng" = true,
    })) |dep| {
        mod.addImport("freetype", dep.module("freetype"));
        mod.linkLibrary(dep.artifact("freetype"));
    }

    // ── Harfbuzz ────────────────────────────────────────────────────
    if (font_backend.hasHarfbuzz()) {
        if (ghostty_b.lazyDependency("harfbuzz", .{
            .target = target,
            .optimize = optimize,
            .@"enable-freetype" = font_backend.hasFreetype(),
            .@"enable-coretext" = font_backend.hasCoretext(),
        })) |dep| {
            mod.addImport("harfbuzz", dep.module("harfbuzz"));
            mod.linkLibrary(dep.artifact("harfbuzz"));
        }
    }

    // ── Fontconfig ──────────────────────────────────────────────────
    if (font_backend.hasFontconfig()) {
        if (ghostty_b.lazyDependency("fontconfig", .{
            .target = target,
            .optimize = optimize,
        })) |dep| {
            mod.addImport("fontconfig", dep.module("fontconfig"));
            mod.linkLibrary(dep.artifact("fontconfig"));
        }
    }

    // ── z2d ─────────────────────────────────────────────────────────
    if (ghostty_b.lazyDependency("z2d", .{
        .target = target,
        .optimize = optimize,
    })) |dep| {
        mod.addImport("z2d", dep.module("z2d"));
    }

    // ── wuffs ───────────────────────────────────────────────────────
    if (ghostty_b.lazyDependency("wuffs", .{
        .target = target,
        .optimize = optimize,
    })) |dep| {
        mod.addImport("wuffs", dep.module("wuffs"));
    }

    // ── oniguruma ───────────────────────────────────────────────────
    if (ghostty_b.lazyDependency("oniguruma", .{
        .target = target,
        .optimize = optimize,
    })) |dep| {
        mod.addImport("oniguruma", dep.module("oniguruma"));
    }

    // ── libxev (Darwin: needed by cf_release_thread via global.zig) ─
    if (ghostty_b.lazyDependency("libxev", .{
        .target = target,
        .optimize = optimize,
    })) |dep| {
        mod.addImport("xev", dep.module("xev"));
    }

    // ── Darwin-specific ─────────────────────────────────────────────
    if (target.result.os.tag.isDarwin()) {
        if (ghostty_b.lazyDependency("zig_objc", .{
            .target = target,
            .optimize = optimize,
        })) |dep| {
            mod.addImport("objc", dep.module("objc"));
        }

        if (ghostty_b.lazyDependency("macos", .{
            .target = target,
            .optimize = optimize,
        })) |dep| {
            mod.addImport("macos", dep.module("macos"));
            mod.linkLibrary(dep.artifact("macos"));
        }
    }

    // ── Embedded fonts ──────────────────────────────────────────────
    if (ghostty_b.lazyDependency("jetbrains_mono", .{})) |jb| {
        mod.addAnonymousImport("jetbrains_mono_regular", .{
            .root_source_file = jb.path("fonts/ttf/JetBrainsMono-Regular.ttf"),
        });
        mod.addAnonymousImport("jetbrains_mono_bold", .{
            .root_source_file = jb.path("fonts/ttf/JetBrainsMono-Bold.ttf"),
        });
        mod.addAnonymousImport("jetbrains_mono_italic", .{
            .root_source_file = jb.path("fonts/ttf/JetBrainsMono-Italic.ttf"),
        });
        mod.addAnonymousImport("jetbrains_mono_bold_italic", .{
            .root_source_file = jb.path("fonts/ttf/JetBrainsMono-BoldItalic.ttf"),
        });
        mod.addAnonymousImport("jetbrains_mono_variable", .{
            .root_source_file = jb.path("fonts/variable/JetBrainsMono[wght].ttf"),
        });
        mod.addAnonymousImport("jetbrains_mono_variable_italic", .{
            .root_source_file = jb.path("fonts/variable/JetBrainsMono-Italic[wght].ttf"),
        });
    }

    if (ghostty_b.lazyDependency("nerd_fonts_symbols_only", .{})) |nf| {
        mod.addAnonymousImport("nerd_fonts_symbols_only", .{
            .root_source_file = nf.path("SymbolsNerdFont-Regular.ttf"),
        });
    }

    return mod;
}

/// Determine the font backend for the current target.
fn fontBackend(target: std.Build.ResolvedTarget) FontBackend {
    return if (target.result.os.tag.isDarwin()) .coretext else .fontconfig_freetype;
}

const FontBackend = enum {
    freetype,
    fontconfig_freetype,
    coretext,
    coretext_freetype,
    coretext_harfbuzz,
    coretext_noshape,
    web_canvas,

    pub fn hasFreetype(self: FontBackend) bool {
        return switch (self) {
            .freetype, .fontconfig_freetype, .coretext_freetype => true,
            else => false,
        };
    }

    pub fn hasCoretext(self: FontBackend) bool {
        return switch (self) {
            .coretext, .coretext_freetype, .coretext_harfbuzz, .coretext_noshape => true,
            else => false,
        };
    }

    pub fn hasFontconfig(self: FontBackend) bool {
        return switch (self) {
            .fontconfig_freetype => true,
            else => false,
        };
    }

    pub fn hasHarfbuzz(self: FontBackend) bool {
        return switch (self) {
            .freetype, .fontconfig_freetype, .coretext_freetype, .coretext_harfbuzz => true,
            else => false,
        };
    }
};
