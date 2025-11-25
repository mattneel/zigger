//! zigger - A Zig build step that runs a coding agent until tests pass.
//!
//! This library provides `addAgentStep` for build.zig integration.
const std = @import("std");

// ============================================================================
// JSONL Message Types
// ============================================================================

pub const MessageType = enum {
    assistant,
    tool_use,
    tool_result,
    result,
    unknown,
};

pub const ContentItem = struct {
    text: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
};

pub const ParsedMessage = struct {
    type: MessageType,
    content: []ContentItem,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ParsedMessage) void {
        for (self.content) |item| {
            if (item.text) |t| self.allocator.free(t);
            if (item.tool_name) |n| self.allocator.free(n);
        }
        self.allocator.free(self.content);
    }
};

pub const ParseError = error{
    InvalidJson,
    OutOfMemory,
};

/// Parse a single JSONL line from claude CLI output
pub fn parseJsonLine(allocator: std.mem.Allocator, line: []const u8) ParseError!ParsedMessage {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch {
        return error.InvalidJson;
    };
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return error.InvalidJson;

    // Get the type field
    const type_str = if (root.object.get("type")) |t| switch (t) {
        .string => |s| s,
        else => return error.InvalidJson,
    } else return error.InvalidJson;

    const msg_type: MessageType = if (std.mem.eql(u8, type_str, "assistant"))
        .assistant
    else if (std.mem.eql(u8, type_str, "tool_use"))
        .tool_use
    else if (std.mem.eql(u8, type_str, "tool_result"))
        .tool_result
    else if (std.mem.eql(u8, type_str, "result"))
        .result
    else
        .unknown;

    // Build content items based on message type
    var content_list: std.ArrayList(ContentItem) = .empty;
    errdefer content_list.deinit(allocator);

    switch (msg_type) {
        .assistant => {
            // Extract text from message.content[].text
            if (root.object.get("message")) |msg| {
                if (msg == .object) {
                    if (msg.object.get("content")) |content| {
                        if (content == .array) {
                            for (content.array.items) |item| {
                                if (item == .object) {
                                    if (item.object.get("text")) |text_val| {
                                        if (text_val == .string) {
                                            const text_copy = try allocator.dupe(u8, text_val.string);
                                            try content_list.append(allocator, .{ .text = text_copy });
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        },
        .tool_use => {
            // Extract tool name from "name" field
            if (root.object.get("name")) |name_val| {
                if (name_val == .string) {
                    const name_copy = try allocator.dupe(u8, name_val.string);
                    try content_list.append(allocator, .{ .tool_name = name_copy });
                }
            }
        },
        .tool_result, .result, .unknown => {
            // No content extraction needed for these types
        },
    }

    return ParsedMessage{
        .type = msg_type,
        .content = try content_list.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Format output for a parsed message (for TUI display)
pub fn formatMessage(writer: *std.Io.Writer, msg: ParsedMessage) !void {
    switch (msg.type) {
        .assistant => {
            for (msg.content) |item| {
                if (item.text) |text| {
                    try writer.print("  {s}\n", .{text});
                }
            }
        },
        .tool_use => {
            for (msg.content) |item| {
                if (item.tool_name) |name| {
                    // Map tool names to friendly descriptions
                    const icon = "→";
                    const desc = if (std.mem.eql(u8, name, "Read"))
                        "Reading"
                    else if (std.mem.eql(u8, name, "Write"))
                        "Writing"
                    else if (std.mem.eql(u8, name, "Edit"))
                        "Editing"
                    else if (std.mem.eql(u8, name, "Bash"))
                        "Running"
                    else if (std.mem.eql(u8, name, "Glob"))
                        "Searching"
                    else if (std.mem.eql(u8, name, "Grep"))
                        "Searching"
                    else
                        name;
                    try writer.print("  {s} {s}\n", .{ icon, desc });
                }
            }
        },
        .tool_result => {
            // Truncate tool results - just show that something happened
        },
        .result => {
            try writer.print("  ✓ Agent completed\n", .{});
        },
        .unknown => {},
    }
}

/// Process streaming JSONL output and display formatted TUI
pub fn processStreamOutput(allocator: std.mem.Allocator, output: []const u8, writer: *std.Io.Writer) !void {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var msg = parseJsonLine(allocator, line) catch continue;
        defer msg.deinit();
        try formatMessage(writer, msg);
    }
}

// ============================================================================
// Prompt Construction
// ============================================================================

pub const PromptOptions = struct {
    tdd_mode: bool = false,
};

// Common instructions for all prompts
const build_process_rules =
    \\IMPORTANT BUILD PROCESS RULES:
    \\- This runs as a build step. NEVER write code that can hang or block indefinitely.
    \\- All network operations MUST have short timeouts (≤1 second) or be non-blocking.
    \\- Tests MUST fail fast - prefer assertion failures over waiting/blocking.
    \\- NEVER use sleep() or delays in tests except tiny ones (<100ms) for async settling.
    \\- If testing servers/sockets, use non-blocking mode or mock the I/O.
    \\- When in doubt, fail immediately rather than wait.
    \\
    \\
;

/// Build the prompt for claude CLI including spec and error output
pub fn buildPrompt(allocator: std.mem.Allocator, spec_content: []const u8, error_output: ?[]const u8, iteration: u32, options: PromptOptions) ![]const u8 {
    if (error_output) |errors| {
        return std.fmt.allocPrint(allocator,
            \\Iteration {d}.
            \\
            \\{s}The previous attempt failed with these errors. Please fix them:
            \\
            \\{s}
            \\
            \\--- SPECIFICATION ---
            \\{s}
            \\--- END SPECIFICATION ---
            \\
        , .{ iteration, build_process_rules, errors, spec_content });
    } else if (options.tdd_mode) {
        return std.fmt.allocPrint(allocator,
            \\Iteration {d}. TDD MODE.
            \\
            \\{s}First, write failing tests that verify the specification. Do NOT implement
            \\the functionality yet - only write test cases that will fail. Replace any
            \\default placeholder tests from `zig init` with real tests for the spec.
            \\
            \\The tests should:
            \\1. Cover the key requirements from the spec
            \\2. Be specific and descriptive (not generic like "simple test")
            \\3. FAIL when run (since implementation doesn't exist yet)
            \\
            \\--- SPECIFICATION ---
            \\{s}
            \\--- END SPECIFICATION ---
            \\
        , .{ iteration, build_process_rules, spec_content });
    } else {
        return std.fmt.allocPrint(allocator,
            \\Iteration {d}.
            \\
            \\{s}Please implement the following specification:
            \\
            \\--- SPECIFICATION ---
            \\{s}
            \\--- END SPECIFICATION ---
            \\
        , .{ iteration, build_process_rules, spec_content });
    }
}

// ============================================================================
// Agent Runner
// ============================================================================

/// Context for streaming JSONL callback
const StreamContext = struct {
    allocator: std.mem.Allocator,
    writer: ?*std.Io.Writer,
    progress_node: ?std.Progress.Node,
    status_buf: [40]u8 = [_]u8{0} ** 40,
};

/// Extract basename from a file path
fn basename(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| {
        return path[idx + 1 ..];
    }
    return path;
}

/// Format a rich status string from tool name and input
fn formatToolStatus(buf: []u8, name: []const u8, input: ?std.json.Value) []const u8 {
    if (input) |inp| {
        if (inp == .object) {
            // TodoWrite: show current in_progress task
            if (inp.object.get("todos")) |todos| {
                if (todos == .array) {
                    for (todos.array.items) |todo| {
                        if (todo == .object) {
                            if (todo.object.get("status")) |status| {
                                if (status == .string and std.mem.eql(u8, status.string, "in_progress")) {
                                    // Use activeForm if available, else content
                                    const text = if (todo.object.get("activeForm")) |af|
                                        if (af == .string) af.string else null
                                    else
                                        null;
                                    const task = text orelse if (todo.object.get("content")) |c|
                                        if (c == .string) c.string else null
                                    else
                                        null;
                                    if (task) |t| {
                                        const max_task = 30;
                                        const task_str = if (t.len > max_task) t[0..max_task] else t;
                                        return std.fmt.bufPrint(buf, "{s}", .{task_str}) catch name;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            // Read/Write/Edit: show filename
            if (inp.object.get("file_path")) |fp| {
                if (fp == .string) {
                    const file = basename(fp.string);
                    return std.fmt.bufPrint(buf, "{s} {s}", .{ name, file }) catch name;
                }
            }
            // Bash: show command (truncated)
            if (inp.object.get("command")) |cmd| {
                if (cmd == .string) {
                    const max_cmd = 20;
                    const cmd_str = if (cmd.string.len > max_cmd)
                        cmd.string[0..max_cmd]
                    else
                        cmd.string;
                    return std.fmt.bufPrint(buf, "{s}: {s}", .{ name, cmd_str }) catch name;
                }
            }
            // Glob/Grep: show pattern
            if (inp.object.get("pattern")) |pat| {
                if (pat == .string) {
                    const max_pat = 20;
                    const pat_str = if (pat.string.len > max_pat)
                        pat.string[0..max_pat]
                    else
                        pat.string;
                    return std.fmt.bufPrint(buf, "{s} {s}", .{ name, pat_str }) catch name;
                }
            }
        }
    }
    // Fallback: just the tool name
    return std.fmt.bufPrint(buf, "{s}", .{name}) catch name;
}

/// Handle a single JSONL line from Claude, updating display
fn handleStreamLine(line: []const u8, ctx_ptr: *anyopaque) void {
    const ctx: *StreamContext = @ptrCast(@alignCast(ctx_ptr));

    // Try to parse as JSON
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, line, .{}) catch return;
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return;

    const event_type = root.object.get("type") orelse return;
    if (event_type != .string) return;

    const type_str = event_type.string;

    // Extract tool name and input from various message types
    var tool_name: ?[]const u8 = null;
    var tool_input: ?std.json.Value = null;

    if (std.mem.eql(u8, type_str, "assistant")) {
        // Assistant message - extract tool_use from content
        if (root.object.get("message")) |msg| {
            if (msg == .object) {
                if (msg.object.get("content")) |content| {
                    if (content == .array) {
                        for (content.array.items) |item| {
                            if (item == .object) {
                                if (item.object.get("type")) |item_type| {
                                    if (item_type == .string and std.mem.eql(u8, item_type.string, "tool_use")) {
                                        if (item.object.get("name")) |name| {
                                            if (name == .string) {
                                                tool_name = name.string;
                                                tool_input = item.object.get("input");
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, type_str, "content_block_start")) {
        // Tool use starting
        if (root.object.get("content_block")) |block| {
            if (block == .object) {
                if (block.object.get("type")) |block_type| {
                    if (block_type == .string and std.mem.eql(u8, block_type.string, "tool_use")) {
                        if (block.object.get("name")) |name| {
                            if (name == .string) {
                                tool_name = name.string;
                                tool_input = block.object.get("input");
                            }
                        }
                    }
                }
            }
        }
    }

    // Update displays if we found a tool
    if (tool_name) |name| {
        // Format rich status with tool details
        const status = formatToolStatus(&ctx.status_buf, name, tool_input);

        // Update progress node (native build progress)
        if (ctx.progress_node) |node| {
            node.setName(status);
        }

        // Also write to legacy writer if present
        if (ctx.writer) |writer| {
            writer.print("  → {s}\n", .{status}) catch {};
            writer.flush() catch {};
        }
    }
}

pub const RunResult = struct {
    exit_code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

/// Function type for running a command - allows mocking in tests
pub const CommandRunner = *const fn (allocator: std.mem.Allocator, argv: []const []const u8) anyerror!RunResult;

pub const AgentRunner = struct {
    allocator: std.mem.Allocator,
    spec_content: []const u8,
    max_iterations: u32,
    run_command: CommandRunner,
    output_writer: ?*std.Io.Writer = null, // Optional TUI output (legacy)
    log_file: ?std.fs.File = null, // Raw JSONL log file
    tdd_mode: bool = false,
    use_streaming: bool = false, // Use streaming for claude (not for tests)
    progress_node: ?std.Progress.Node = null, // Native build progress

    pub const Result = union(enum) {
        success: u32, // iterations taken
        max_iterations_exceeded,
        claude_not_found,
        spec_not_found,
    };

    /// Run Claude with streaming output for live status updates
    fn runClaudeStreaming(self: *AgentRunner, prompt: []const u8) !RunResult {
        var stream_ctx = StreamContext{
            .allocator = self.allocator,
            .writer = self.output_writer,
            .progress_node = self.progress_node,
        };

        return runCommandStreaming(
            self.allocator,
            &.{
                "claude",
                "-p",
                prompt,
                "--dangerously-skip-permissions",
                "--output-format",
                "stream-json",
                "--verbose",
            },
            handleStreamLine,
            @ptrCast(&stream_ctx),
            self.log_file,
        );
    }

    /// Run the agent loop until tests pass or max iterations reached
    pub fn run(self: *AgentRunner) !Result {
        var iteration: u32 = 1;
        var last_error: ?[]const u8 = null;
        defer if (last_error) |e| self.allocator.free(e);

        // TDD mode: first iteration writes tests, subsequent iterations implement
        var in_tdd_test_phase = self.tdd_mode;

        // Status buffer for progress node
        var status_buf: [std.Progress.Node.max_name_len]u8 = undefined;

        while (iteration <= self.max_iterations) {
            // Update progress node with iteration status
            if (self.progress_node) |node| {
                const mode_suffix = if (in_tdd_test_phase) " TDD" else "";
                const status = std.fmt.bufPrint(&status_buf, "iter {d}/{d}{s}", .{ iteration, self.max_iterations, mode_suffix }) catch "working...";
                node.setName(status);
            }

            // Print iteration header (legacy)
            if (self.output_writer) |w| {
                const mode_str = if (in_tdd_test_phase) " (TDD: writing tests)" else "";
                try w.print("\nzigger: iteration {d}/{d}{s}\n", .{ iteration, self.max_iterations, mode_str });
                try w.flush();
            }

            // Build prompt
            const prompt = try buildPrompt(self.allocator, self.spec_content, last_error, iteration, .{ .tdd_mode = in_tdd_test_phase });
            defer self.allocator.free(prompt);

            // Run claude - use streaming for real usage, mocked runner for tests
            const claude_result = if (self.use_streaming)
                self.runClaudeStreaming(prompt) catch |err| {
                    if (err == error.FileNotFound) return .claude_not_found;
                    return err;
                }
            else
                self.run_command(self.allocator, &.{
                    "claude",
                    "-p",
                    prompt,
                    "--dangerously-skip-permissions",
                    "--output-format",
                    "stream-json",
                    "--verbose",
                }) catch |err| {
                    if (err == error.FileNotFound) return .claude_not_found;
                    return err;
                };
            defer self.allocator.free(claude_result.stdout);
            defer self.allocator.free(claude_result.stderr);

            // Run zig build test
            if (self.output_writer) |w| {
                try w.print("  → Running zig build test\n", .{});
                try w.flush();
            }

            const test_result = try self.run_command(self.allocator, &.{ "zig", "build", "test" });
            defer self.allocator.free(test_result.stdout);
            defer self.allocator.free(test_result.stderr);

            if (test_result.exit_code == 0) {
                if (self.output_writer) |w| {
                    try w.print("  ✓ Tests passed\n", .{});
                    try w.flush();
                }
                return .{ .success = iteration };
            }

            // In TDD mode, failing tests after first iteration is expected
            if (in_tdd_test_phase) {
                if (self.output_writer) |w| {
                    try w.print("  ✓ Failing tests written (TDD phase 1 complete)\n", .{});
                    try w.print("  → Now implementing to make tests pass...\n", .{});
                    try w.flush();
                }
                in_tdd_test_phase = false; // Switch to implementation phase
            } else {
                // Show error summary
                if (self.output_writer) |w| {
                    var lines = std.mem.splitScalar(u8, test_result.stderr, '\n');
                    var line_count: u32 = 0;
                    while (lines.next()) |line| {
                        if (line.len == 0) continue;
                        if (line_count >= 3) {
                            try w.print("  ... (more errors)\n", .{});
                            break;
                        }
                        try w.print("  ✗ {s}\n", .{line});
                        line_count += 1;
                    }
                    try w.flush();
                }
            }

            // Store error for next iteration
            if (last_error) |e| self.allocator.free(e);
            last_error = try self.allocator.dupe(u8, test_result.stderr);

            iteration += 1;
        }

        return .max_iterations_exceeded;
    }
};

/// Callback for streaming output processing
pub const StreamCallback = *const fn (line: []const u8, ctx: *anyopaque) void;

/// Run command with streaming output, calling callback for each line
pub fn runCommandStreaming(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    callback: ?StreamCallback,
    callback_ctx: ?*anyopaque,
    log_file: ?std.fs.File,
) !RunResult {
    var child = std.process.Child.init(argv, allocator);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;

    try child.spawn();

    // Buffer for reading
    var stdout_list: std.ArrayList(u8) = .empty;
    defer stdout_list.deinit(allocator);
    var line_buffer: std.ArrayList(u8) = .empty;
    defer line_buffer.deinit(allocator);

    const stdout_file = child.stdout.?;
    var read_buf: [1024]u8 = undefined;

    // Read and process stdout line by line
    while (true) {
        const n = stdout_file.read(&read_buf) catch break;
        if (n == 0) break;

        // Write to log file
        if (log_file) |f| {
            _ = f.writeAll(read_buf[0..n]) catch {};
        }

        // Accumulate for return value
        try stdout_list.appendSlice(allocator, read_buf[0..n]);

        // Process line by line for callbacks
        for (read_buf[0..n]) |byte| {
            if (byte == '\n') {
                if (callback) |cb| {
                    if (callback_ctx) |ctx| {
                        cb(line_buffer.items, ctx);
                    }
                }
                line_buffer.clearRetainingCapacity();
            } else {
                try line_buffer.append(allocator, byte);
            }
        }
    }

    // Collect stderr too
    var stderr_list: std.ArrayList(u8) = .empty;
    defer stderr_list.deinit(allocator);
    if (child.stderr) |stderr_file| {
        while (true) {
            const n = stderr_file.read(&read_buf) catch break;
            if (n == 0) break;
            try stderr_list.appendSlice(allocator, read_buf[0..n]);
        }
    }

    const term = try child.wait();
    const exit_code: u8 = switch (term) {
        .Exited => |code| code,
        else => 1,
    };

    return RunResult{
        .exit_code = exit_code,
        .stdout = try stdout_list.toOwnedSlice(allocator),
        .stderr = try stderr_list.toOwnedSlice(allocator),
    };
}

/// Default command runner (non-streaming, for zig build test etc)
pub fn realCommandRunner(allocator: std.mem.Allocator, argv: []const []const u8) !RunResult {
    return runCommandStreaming(allocator, argv, null, null, null);
}

// ============================================================================
// Build Step Integration
// ============================================================================

pub const AgentStepOptions = struct {
    spec: std.Build.LazyPath,
    max_iterations: u32 = 10,
    verify_step: ?*std.Build.Step = null,
    tdd_mode: bool = false,
};

pub const AgentStep = struct {
    step: std.Build.Step,
    spec_path: std.Build.LazyPath,
    max_iterations: u32,
    tdd_mode: bool,

    pub fn create(b: *std.Build, options: AgentStepOptions) *AgentStep {
        const self = b.allocator.create(AgentStep) catch @panic("OOM");
        self.* = .{
            .step = std.Build.Step.init(.{
                .id = .custom,
                .name = "zigger agent",
                .owner = b,
                .makeFn = make,
            }),
            .spec_path = options.spec,
            .max_iterations = options.max_iterations,
            .tdd_mode = options.tdd_mode,
        };

        // Add dependency on spec file
        self.spec_path.addStepDependencies(&self.step);

        return self;
    }

    fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
        const self: *AgentStep = @fieldParentPtr("step", step);
        const b = step.owner;

        // Read spec file
        const spec_path = self.spec_path.getPath2(b, &self.step);
        const spec_content = std.fs.cwd().readFileAlloc(spec_path, b.allocator, .unlimited) catch |err| {
            return step.fail("Failed to read spec file '{s}': {}", .{ spec_path, err });
        };

        // Create log file in zig-out/
        std.fs.cwd().makeDir("zig-out") catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return step.fail("Failed to create zig-out directory: {}", .{err}),
        };
        const log_file = std.fs.cwd().createFile("zig-out/zigger.jsonl", .{}) catch |err| {
            return step.fail("Failed to create log file: {}", .{err});
        };
        defer log_file.close();

        // Start a child progress node for the agent
        const mode_suffix = if (self.tdd_mode) " TDD" else "";
        var name_buf: [std.Progress.Node.max_name_len]u8 = undefined;
        const init_name = std.fmt.bufPrint(&name_buf, "zigger{s}", .{mode_suffix}) catch "zigger";
        const agent_node = options.progress_node.start(init_name, self.max_iterations);

        // Run agent with native progress
        var runner = AgentRunner{
            .allocator = b.allocator,
            .spec_content = spec_content,
            .max_iterations = self.max_iterations,
            .run_command = realCommandRunner,
            .log_file = log_file,
            .tdd_mode = self.tdd_mode,
            .use_streaming = true,
            .progress_node = agent_node,
        };

        const result = runner.run() catch |err| {
            return step.fail("Agent runner failed: {}", .{err});
        };

        switch (result) {
            .success => |iterations| {
                // Update progress node with completion
                const done_name = std.fmt.bufPrint(&name_buf, "done ({d} iter)", .{iterations}) catch "done";
                agent_node.setName(done_name);
            },
            .max_iterations_exceeded => {
                return step.fail("zigger: max iterations ({d}) exceeded", .{self.max_iterations});
            },
            .claude_not_found => {
                return step.fail("zigger: claude CLI not found in PATH", .{});
            },
            .spec_not_found => {
                return step.fail("zigger: spec file not found", .{});
            },
        }
    }
};

pub fn addAgentStep(b: *std.Build, options: AgentStepOptions) *std.Build.Step {
    return &AgentStep.create(b, options).step;
}

// ============================================================================
// TESTS
// ============================================================================

// --- JSONL Parsing Tests ---

test "parse assistant message with text content" {
    const input =
        \\{"type":"assistant","message":{"content":[{"type":"text","text":"Hello, I'll help you fix this."}]}}
    ;

    var msg = try parseJsonLine(std.testing.allocator, input);
    defer msg.deinit();

    try std.testing.expectEqual(MessageType.assistant, msg.type);
    try std.testing.expect(msg.content.len > 0);
    try std.testing.expectEqualStrings("Hello, I'll help you fix this.", msg.content[0].text.?);
}

test "parse tool_use message extracts tool name" {
    const input =
        \\{"type":"tool_use","name":"Read","input":{"file_path":"src/main.zig"}}
    ;

    var msg = try parseJsonLine(std.testing.allocator, input);
    defer msg.deinit();

    try std.testing.expectEqual(MessageType.tool_use, msg.type);
    try std.testing.expect(msg.content.len > 0);
    try std.testing.expectEqualStrings("Read", msg.content[0].tool_name.?);
}

test "parse tool_result message" {
    const input =
        \\{"type":"tool_result","content":"file contents here..."}
    ;

    var msg = try parseJsonLine(std.testing.allocator, input);
    defer msg.deinit();

    try std.testing.expectEqual(MessageType.tool_result, msg.type);
}

test "parse result message indicates completion" {
    const input =
        \\{"type":"result","result":"Task completed successfully"}
    ;

    var msg = try parseJsonLine(std.testing.allocator, input);
    defer msg.deinit();

    try std.testing.expectEqual(MessageType.result, msg.type);
}

test "parse unknown message type returns unknown" {
    const input =
        \\{"type":"system","data":"some system message"}
    ;

    var msg = try parseJsonLine(std.testing.allocator, input);
    defer msg.deinit();

    try std.testing.expectEqual(MessageType.unknown, msg.type);
}

test "parse malformed JSON returns error" {
    const input = "not valid json {{{";

    const result = parseJsonLine(std.testing.allocator, input);
    try std.testing.expectError(error.InvalidJson, result);
}

// --- Prompt Construction Tests ---

test "buildPrompt includes spec content" {
    const spec = "# My Spec\nBuild a hello world app.";
    const prompt = try buildPrompt(std.testing.allocator, spec, null, 1, .{});
    defer std.testing.allocator.free(prompt);

    try std.testing.expect(std.mem.indexOf(u8, prompt, "# My Spec") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "Build a hello world app.") != null);
}

test "buildPrompt includes error output when provided" {
    const spec = "# Spec";
    const errors = "src/main.zig:42: error: expected ';'";
    const prompt = try buildPrompt(std.testing.allocator, spec, errors, 2, .{});
    defer std.testing.allocator.free(prompt);

    try std.testing.expect(std.mem.indexOf(u8, prompt, "src/main.zig:42: error: expected ';'") != null);
}

test "buildPrompt includes iteration number" {
    const spec = "# Spec";
    const prompt = try buildPrompt(std.testing.allocator, spec, null, 3, .{});
    defer std.testing.allocator.free(prompt);

    // Should mention this is iteration 3
    try std.testing.expect(std.mem.indexOf(u8, prompt, "3") != null);
}

test "buildPrompt with no errors gives initial instruction" {
    const spec = "# Spec\nImplement feature X";
    const prompt = try buildPrompt(std.testing.allocator, spec, null, 1, .{});
    defer std.testing.allocator.free(prompt);

    // First iteration with no errors should instruct to implement
    try std.testing.expect(std.mem.indexOf(u8, prompt, "implement") != null or
        std.mem.indexOf(u8, prompt, "Implement") != null);
}

test "buildPrompt with errors gives fix instruction" {
    const spec = "# Spec";
    const errors = "error: compilation failed";
    const prompt = try buildPrompt(std.testing.allocator, spec, errors, 2, .{});
    defer std.testing.allocator.free(prompt);

    // Should instruct to fix the errors
    try std.testing.expect(std.mem.indexOf(u8, prompt, "fix") != null or
        std.mem.indexOf(u8, prompt, "Fix") != null);
}

// --- Agent Runner Tests ---

const MockState = struct {
    var call_count: u32 = 0;
    var test_results: []const u8 = &.{0}; // 0 = success
    var claude_should_fail: bool = false;

    fn reset() void {
        call_count = 0;
        test_results = &.{0};
        claude_should_fail = false;
    }
};

fn mockCommandRunner(allocator: std.mem.Allocator, argv: []const []const u8) anyerror!RunResult {
    MockState.call_count += 1;

    // Check if this is claude or zig build test
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "claude")) {
        if (MockState.claude_should_fail) {
            return error.FileNotFound;
        }
        return RunResult{
            .exit_code = 0,
            .stdout = try allocator.dupe(u8, ""),
            .stderr = try allocator.dupe(u8, ""),
        };
    }

    // zig build test - return result based on iteration
    // call_count is 2, 4, 6... for test calls (after claude), so (call_count / 2) - 1 gives 0, 1, 2...
    const idx = (MockState.call_count / 2) - 1;
    const exit_code = if (idx < MockState.test_results.len)
        MockState.test_results[idx]
    else
        0;

    return RunResult{
        .exit_code = exit_code,
        .stdout = try allocator.dupe(u8, ""),
        .stderr = try allocator.dupe(u8, if (exit_code != 0) "error: test failed" else ""),
    };
}

test "AgentRunner success on first try exits immediately" {
    MockState.reset();
    MockState.test_results = &.{0}; // First test passes

    var runner = AgentRunner{
        .allocator = std.testing.allocator,
        .spec_content = "# Test Spec",
        .max_iterations = 10,
        .run_command = mockCommandRunner,
    };

    const result = try runner.run();
    try std.testing.expectEqual(AgentRunner.Result{ .success = 1 }, result);
}

test "AgentRunner retries on test failure" {
    MockState.reset();
    MockState.test_results = &.{ 1, 1, 0 }; // Fail, fail, pass

    var runner = AgentRunner{
        .allocator = std.testing.allocator,
        .spec_content = "# Test Spec",
        .max_iterations = 10,
        .run_command = mockCommandRunner,
    };

    const result = try runner.run();
    try std.testing.expectEqual(AgentRunner.Result{ .success = 3 }, result);
}

test "AgentRunner respects max iterations" {
    MockState.reset();
    MockState.test_results = &.{ 1, 1, 1, 1, 1 }; // Always fail

    var runner = AgentRunner{
        .allocator = std.testing.allocator,
        .spec_content = "# Test Spec",
        .max_iterations = 3,
        .run_command = mockCommandRunner,
    };

    const result = try runner.run();
    try std.testing.expectEqual(AgentRunner.Result.max_iterations_exceeded, result);
}

test "AgentRunner detects missing claude CLI" {
    MockState.reset();
    MockState.claude_should_fail = true;

    var runner = AgentRunner{
        .allocator = std.testing.allocator,
        .spec_content = "# Test Spec",
        .max_iterations = 10,
        .run_command = mockCommandRunner,
    };

    const result = try runner.run();
    try std.testing.expectEqual(AgentRunner.Result.claude_not_found, result);
}

// --- TDD Mode Tests ---

test "buildPrompt TDD mode instructs to write failing tests first" {
    const spec = "# HTTP Server\nBuild a server";
    const prompt = try buildPrompt(std.testing.allocator, spec, null, 1, .{ .tdd_mode = true });
    defer std.testing.allocator.free(prompt);

    // Should mention writing tests first
    try std.testing.expect(std.mem.indexOf(u8, prompt, "test") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "failing") != null or
        std.mem.indexOf(u8, prompt, "fail") != null);
}

test "buildPrompt normal mode does not mention TDD" {
    const spec = "# Spec";
    const prompt = try buildPrompt(std.testing.allocator, spec, null, 1, .{});
    defer std.testing.allocator.free(prompt);

    // Should not mention TDD-specific instructions
    try std.testing.expect(std.mem.indexOf(u8, prompt, "failing test") == null);
}
