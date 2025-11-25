# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

zigger is a Zig build step that runs a coding agent until tests pass. It adds a build step to any Zig project that:
1. Reads SPEC.md for requirements
2. Spawns `claude` CLI in autonomous mode with the spec
3. Runs `zig build test` to verify
4. If tests fail, feeds errors back to claude and retries
5. Stops when tests pass or max iterations reached

## Build Commands

```bash
zig build          # Build the project
zig build run      # Build and run the executable
zig build test     # Run all tests (both module and executable tests)
```

## Project Structure

- `src/root.zig` - Library module (exposed as "zigger" to consumers)
- `src/main.zig` - CLI executable that imports the zigger module
- `build.zig` - Build configuration using Zig 0.16+ conventions
- `SPEC.md` - Product specification for what zigger should implement

## Zig Version

This project requires **Zig 0.16.0** (minimum: 0.16.0-dev.1424). Key differences from older Zig versions:

### I/O API (explicit buffers required)
```zig
var stdout_buffer: [1024]u8 = undefined;
var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
const stdout = &stdout_writer.interface;
try stdout.print("message\n", .{});
try stdout.flush();
```

### ArrayList (unmanaged by default)
```zig
var list: std.ArrayList(i32) = .empty;
defer list.deinit(gpa);
try list.append(gpa, 42);  // allocator passed to each operation
```

### Build system (root_module required)
```zig
const exe = b.addExecutable(.{
    .name = "myapp",
    .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    }),
});
```

See `zig-0.16-llm-context.md` for comprehensive Zig 0.16 migration details.

## Architecture

The library exposes `addAgentStep` for build.zig integration:
```zig
pub fn addAgentStep(
    b: *std.Build,
    options: struct {
        spec: std.Build.LazyPath,
        max_iterations: u32 = 10,
        verify_step: *std.Build.Step = null,
    },
) *std.Build.Step
```

Consumer projects use it like:
```zig
const zigger = @import("zigger");
const agent = zigger.addAgentStep(b, .{
    .spec = b.path("SPEC.md"),
    .max_iterations = 10,
});
const gen_step = b.step("gen", "Generate code from spec");
gen_step.dependOn(agent);
```

## JSONL Parsing

The agent parses streaming JSONL from claude CLI:
- `type: "assistant"` → print `.message.content[].text`
- `type: "tool_use"` → print tool name only
- `type: "tool_result"` → truncate to 3 lines
- `type: "result"` → agent finished
