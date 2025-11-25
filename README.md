# zigger

AI code generation as a Zig build step. Write a spec, run `zig build gen`, get working code.

## Quick Start

```bash
# In any Zig project:
curl -sL https://raw.githubusercontent.com/mattneel/zigger/master/zigger | bash -s init "http server with graceful shutdown"

# Or clone the script:
./zigger init "JSON parser with streaming support"

# Generate code:
zig build gen

# TDD mode (write failing tests first):
zig build gen -Dtdd=true
```

## What it does

1. Reads your `SPEC.md`
2. Runs Claude CLI to implement it
3. Runs `zig build test`
4. If tests fail, feeds errors back to Claude
5. Repeats until tests pass (max 10 iterations)

## Requirements

- Zig 0.16+
- [Claude CLI](https://claude.ai/download) installed and authenticated
- `ANTHROPIC_API_KEY` set (or Claude CLI configured)

## How it works

The build step shows live progress:
```
$ zig build gen -Dtdd=true
[1/1] zigger TDD: Read SPEC.md
[1/1] zigger TDD: Edit root.zig
[1/1] zigger: Implementing signal handlers
[1/1] zigger: Bash: zig build test
[1/1] zigger: done (2 iter)
```

## Manual Installation

If you prefer not to use the init script:

1. Clone zigger:
```bash
git clone https://github.com/mattneel/zigger deps/zigger
```

2. Add to `build.zig.zon`:
```zig
.dependencies = .{
    .zigger = .{ .path = "deps/zigger" },
},
```

3. Add to `build.zig`:
```zig
const zigger = @import("zigger");

// Inside build():
const tdd = b.option(bool, "tdd", "TDD mode") orelse false;
const gen_step = b.step("gen", "Generate code from SPEC.md");
gen_step.dependOn(zigger.addAgentStep(b, .{ .spec = b.path("SPEC.md"), .tdd_mode = tdd }));
```

4. Create `SPEC.md` with your requirements.

## License

MIT
