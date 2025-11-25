const std = @import("std");

pub fn main() !void {
    var gpa_state: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);

    if (args.len < 2) {
        try printUsage();
        return;
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "init")) {
        try initCommand(gpa);
    } else if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try printUsage();
    } else {
        try printUsage();
        return error.UnknownCommand;
    }
}

fn printUsage() !void {
    var buf: [4096]u8 = undefined;
    var writer = std.fs.File.stderr().writer(&buf);
    const stderr = &writer.interface;
    try stderr.writeAll(
        \\zigger - AI-powered code generation as a build step
        \\
        \\USAGE:
        \\    zigger init       Add zigger to current project
        \\    zigger help       Show this help
        \\
        \\DESCRIPTION:
        \\    zigger adds a build step that runs Claude to implement your SPEC.md
        \\    until all tests pass. Just write a spec, run `zig build gen`.
        \\
        \\QUICK START:
        \\    cd your-project
        \\    zigger init
        \\    # Edit SPEC.md with your requirements
        \\    zig build gen
        \\
    );
}

fn initCommand(gpa: std.mem.Allocator) !void {
    var buf: [4096]u8 = undefined;
    var writer = std.fs.File.stdout().writer(&buf);
    const stdout = &writer.interface;
    const cwd = std.fs.cwd();

    // Check build.zig exists
    cwd.access("build.zig", .{}) catch {
        try stdout.writeAll("error: build.zig not found. Run from a Zig project directory.\n");
        return error.NoBuildZig;
    };

    // Step 1: Ensure build.zig.zon exists and has zigger dependency
    try ensureBuildZigZon(gpa, cwd, stdout);

    // Step 2: Patch build.zig
    try patchBuildZig(gpa, cwd, stdout);

    // Step 3: Create SPEC.md if missing
    try createSpecMd(cwd, stdout);

    try stdout.writeAll(
        \\
        \\✓ zigger initialized!
        \\
        \\Next steps:
        \\  1. Edit SPEC.md with your requirements
        \\  2. Run: zig build gen
        \\
        \\Options:
        \\  zig build gen              # Normal mode
        \\  zig build gen -Dtdd=true   # TDD mode (write tests first)
        \\
    );
}

fn ensureBuildZigZon(gpa: std.mem.Allocator, cwd: std.fs.Dir, stdout: anytype) !void {
    const zon_path = "build.zig.zon";

    // Check if file exists
    if (cwd.openFile(zon_path, .{})) |file| {
        defer file.close();
        const content = try file.readToEndAlloc(gpa, 1024 * 1024);
        defer gpa.free(content);

        // Check if zigger already added
        if (std.mem.indexOf(u8, content, "zigger")) |_| {
            try stdout.writeAll("  build.zig.zon: zigger already present\n");
            return;
        }

        // Need to add zigger to existing .zon
        try addZiggerToZon(gpa, cwd, content, stdout);
    } else |_| {
        // Create new build.zig.zon
        try createBuildZigZon(cwd, stdout);
    }
}

fn createBuildZigZon(cwd: std.fs.Dir, stdout: anytype) !void {
    const content =
        \\.{
        \\    .name = .@"my-project",
        \\    .version = .@"0.0.0",
        \\    .dependencies = .{
        \\        .zigger = .{
        \\            .url = "git+https://github.com/yourusername/zigger",
        \\            .hash = .@"12200000000000000000000000000000000000000000000000000000000000000000",
        \\        },
        \\    },
        \\    .paths = .{""},
        \\}
        \\
    ;

    const file = try cwd.createFile("build.zig.zon", .{});
    defer file.close();
    try file.writeAll(content);
    try stdout.writeAll("  build.zig.zon: created (update .url and .hash after publishing)\n");
}

fn addZiggerToZon(gpa: std.mem.Allocator, cwd: std.fs.Dir, content: []const u8, stdout: anytype) !void {
    // Find .dependencies = .{
    const deps_marker = ".dependencies = .{";
    const deps_idx = std.mem.indexOf(u8, content, deps_marker) orelse {
        // No dependencies section, need more complex patching
        try stdout.writeAll("  build.zig.zon: please add zigger dependency manually\n");
        return;
    };

    const insert_pos = deps_idx + deps_marker.len;
    const zigger_dep =
        \\
        \\        .zigger = .{
        \\            .url = "git+https://github.com/yourusername/zigger",
        \\            .hash = .@"12200000000000000000000000000000000000000000000000000000000000000000",
        \\        },
    ;

    // Build new content
    var new_content = std.ArrayList(u8).init(gpa);
    defer new_content.deinit();
    try new_content.appendSlice(content[0..insert_pos]);
    try new_content.appendSlice(zigger_dep);
    try new_content.appendSlice(content[insert_pos..]);

    // Write back
    const file = try cwd.createFile("build.zig.zon", .{});
    defer file.close();
    try file.writeAll(new_content.items);
    try stdout.writeAll("  build.zig.zon: added zigger dependency\n");
}

fn patchBuildZig(gpa: std.mem.Allocator, cwd: std.fs.Dir, stdout: anytype) !void {
    const file = try cwd.openFile("build.zig", .{});
    defer file.close();

    const content = try file.readToEndAlloc(gpa, 10 * 1024 * 1024);
    defer gpa.free(content);

    // Check if already patched
    if (std.mem.indexOf(u8, content, "zigger")) |_| {
        try stdout.writeAll("  build.zig: zigger already present\n");
        return;
    }

    var new_content = std.ArrayList(u8).init(gpa);
    defer new_content.deinit();

    // Find where to insert import (after const std = ...)
    const std_import = "@import(\"std\")";
    if (std.mem.indexOf(u8, content, std_import)) |idx| {
        // Find end of that line
        const line_end = std.mem.indexOfScalarPos(u8, content, idx, '\n') orelse content.len;

        try new_content.appendSlice(content[0 .. line_end + 1]);
        try new_content.appendSlice("const zigger = @import(\"zigger\");\n");
        try new_content.appendSlice(content[line_end + 1 ..]);
    } else {
        // Just prepend
        try new_content.appendSlice("const zigger = @import(\"zigger\");\n");
        try new_content.appendSlice(content);
    }

    // Now add the gen step before the final closing brace of build()
    // Find "pub fn build" and then find its closing brace
    const build_content = new_content.items;

    // Look for the last closing brace that ends the build function
    // This is a heuristic - find last "}" before EOF or another "pub fn"
    var insert_pos: usize = build_content.len;

    // Find the test step or last step definition as anchor
    if (std.mem.lastIndexOf(u8, build_content, "b.step(")) |step_idx| {
        // Find the semicolon ending this statement
        if (std.mem.indexOfScalarPos(u8, build_content, step_idx, ';')) |semi| {
            // Find end of line
            if (std.mem.indexOfScalarPos(u8, build_content, semi, '\n')) |nl| {
                insert_pos = nl + 1;
            }
        }
    }

    const gen_step_code =
        \\
        \\    // zigger: AI code generation from SPEC.md
        \\    const tdd = b.option(bool, "tdd", "TDD mode: write failing tests first") orelse false;
        \\    const agent = zigger.addAgentStep(b, .{
        \\        .spec = b.path("SPEC.md"),
        \\        .max_iterations = 10,
        \\        .tdd_mode = tdd,
        \\    });
        \\    const gen_step = b.step("gen", "Generate code from SPEC.md using AI");
        \\    gen_step.dependOn(agent);
        \\
    ;

    // Insert the gen step
    var final_content = std.ArrayList(u8).init(gpa);
    defer final_content.deinit();
    try final_content.appendSlice(build_content[0..insert_pos]);
    try final_content.appendSlice(gen_step_code);
    try final_content.appendSlice(build_content[insert_pos..]);

    // Write back
    const out_file = try cwd.createFile("build.zig", .{});
    defer out_file.close();
    try out_file.writeAll(final_content.items);
    try stdout.writeAll("  build.zig: added zigger import and gen step\n");
}

fn createSpecMd(cwd: std.fs.Dir, stdout: anytype) !void {
    // Check if exists
    cwd.access("SPEC.md", .{}) catch {
        // Create template
        const template =
            \\# Project Specification
            \\
            \\## Overview
            \\
            \\Describe what you want to build here.
            \\
            \\## Requirements
            \\
            \\1. First requirement
            \\2. Second requirement
            \\3. ...
            \\
            \\## API
            \\
            \\```zig
            \\// Define your public API here
            \\pub fn myFunction() !void {
            \\    // ...
            \\}
            \\```
            \\
            \\## Tests
            \\
            \\The implementation should pass all tests in `zig build test`.
            \\
        ;

        const file = try cwd.createFile("SPEC.md", .{});
        defer file.close();
        try file.writeAll(template);
        try stdout.writeAll("  SPEC.md: created template\n");
        return;
    };
    try stdout.writeAll("  SPEC.md: already exists\n");
}

test "simple test" {
    // Basic sanity test
    try std.testing.expect(true);
}
