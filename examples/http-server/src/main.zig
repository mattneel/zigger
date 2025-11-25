const std = @import("std");
const http_server = @import("http_server");

pub fn main() !void {
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
    const stdout = &stdout_writer.interface;

    try stdout.print("HTTP Server with graceful shutdown\n", .{});
    try stdout.print("Features: SIGINT/SIGTERM handling, 30s drain timeout, 503 during drain\n", .{});
    try stdout.flush();

    // Initialize and start the server
    var server = http_server.HttpServer.init();

    // Install signal handlers for graceful shutdown
    try http_server.installSignalHandlers(&server);

    // Start listening
    try server.listen(8080);
}

// ============================================================================
// EXECUTABLE TESTS - Integration tests using the http_server module
// ============================================================================

test "module exports HttpServer type" {
    const ServerType = http_server.HttpServer;
    const server = ServerType.init();
    try std.testing.expectEqual(http_server.ServerState.running, server.state);
}

test "module exports ServerState enum" {
    try std.testing.expectEqual(http_server.ServerState.running, http_server.ServerState.running);
    try std.testing.expectEqual(http_server.ServerState.draining, http_server.ServerState.draining);
    try std.testing.expectEqual(http_server.ServerState.stopped, http_server.ServerState.stopped);
}

// ============================================================================
// FAILING TESTS - These verify implementation requirements
// ============================================================================

test "signal handlers install without error" {
    var server = http_server.HttpServer.init();
    // MUST FAIL until installSignalHandlers is properly implemented
    try http_server.installSignalHandlers(&server);
}

test "handleRequest returns valid HTTP response" {
    var server = http_server.HttpServer.init();
    // MUST FAIL until handleRequest returns actual HTTP response
    const response = try http_server.handleRequest(&server, "/");
    try std.testing.expect(response.len > 0);
}

test "complete graceful shutdown flow with real implementation" {
    // This test documents the expected lifecycle:
    // 1. Server starts in running state
    // 2. Receives signal (simulated by calling shutdown)
    // 3. Transitions to draining state
    // 4. Returns 503 for new requests
    // 5. Eventually stops

    var server = http_server.HttpServer.init();
    try std.testing.expectEqual(http_server.ServerState.running, server.state);

    // Step 1: Install signal handlers - MUST WORK
    try http_server.installSignalHandlers(&server);

    // Step 2: Process request while running - MUST return valid response
    {
        const response = try http_server.handleRequest(&server, "/api/data");
        try std.testing.expect(response.len > 0);
    }

    // Step 3: Receive shutdown signal
    server.shutdown();
    try std.testing.expectEqual(http_server.ServerState.draining, server.state);

    // Step 4: New requests get 503
    {
        const result = http_server.handleRequest(&server, "/api/data");
        try std.testing.expectError(error.ServiceUnavailable, result);
    }

    // Step 5: After drain timeout, server stops
    server.stop();
    try std.testing.expectEqual(http_server.ServerState.stopped, server.state);
}
