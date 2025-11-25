# zigger

A Zig build step that runs a coding agent until tests pass.

## Overview

zigger adds a build step to any Zig project that:
1. Reads SPEC.md for requirements
2. Spawns `claude` CLI in autonomous mode with the spec
3. Runs `zig build test` to verify
4. If tests fail, feeds errors back to claude and retries
5. Stops when tests pass or max iterations reached

## Requirements

- Single file: `src/zigger.zig`
- Exposes `addAgentStep` for build.zig integration
- Shells out to `claude` CLI (assumes it's in PATH)
- Parses streaming JSONL output from claude for TUI display
- No external dependencies beyond std

## Public API
```zig
pub fn addAgentStep(
    b: *std.Build,
    options: struct {
        spec: std.Build.LazyPath,
        max_iterations: u32 = 10,
        verify_step: *std.Build.Step = null, // defaults to test step
    },
) *std.Build.Step
```

## Behavior

1. Read spec file content
2. Run initial `zig build test`, capture output
3. Loop:
   - Spawn: `claude --print --output-format stream-json -p <prompt>`
   - Prompt includes: spec content, current error output, instruction to fix
   - Parse JSONL, print condensed progress (tool names, assistant text)
   - Wait for claude to exit
   - Run `zig build test`
   - If exit code 0: success, break
   - If exit code != 0: capture stderr, continue loop
4. Fail build step if max iterations exceeded

## JSONL Parsing

Claude outputs newline-delimited JSON. Each line has a `type` field:

- `type: "assistant"` → print `.message.content[].text`  
- `type: "tool_use"` → print tool name only (e.g., "📂 Reading src/main.zig")
- `type: "tool_result"` → truncate to 3 lines
- `type: "result"` → agent finished

Ignore other message types.

## Output Format
```
zigger: iteration 1/10
  → Reading SPEC.md
  → Writing src/lib.zig
  → Running zig build test
  ✗ src/lib.zig:42: error: expected ';'

zigger: iteration 2/10
  → Reading error output
  → Writing src/lib.zig  
  → Running zig build test
  ✓ 5/5 tests passed

zigger: done in 2 iterations
```

## Error Handling

- If `claude` not found: fail with "claude CLI not installed"
- If SPEC.md missing: fail with "SPEC.md not found"
- If ANTHROPIC_API_KEY not set: claude will fail, surface that error

## Tests

- Test JSONL parsing with sample payloads
- Test prompt construction includes spec and errors
- Test iteration logic (mock subprocess)
- Test max iteration limit respected
- Test success on first try exits immediately

## Usage Example
```zig
// build.zig
const zigger = @import("zigger");

pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{ ... });
    
    const unit_tests = b.addTest(.{ ... });
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    const agent = zigger.addAgentStep(b, .{
        .spec = b.path("SPEC.md"),
        .max_iterations = 10,
    });
    
    const gen_step = b.step("gen", "Generate code from spec");
    gen_step.dependOn(agent);
}
```
```bash
zig build gen
```
