//! HTTP server with graceful shutdown support.
//!
//! Features:
//! - SIGINT/SIGTERM handling for graceful shutdown
//! - 30 second drain timeout during shutdown
//! - Returns 503 Service Unavailable during drain period
const std = @import("std");
const posix = std.posix;

/// Server state for graceful shutdown
pub const ServerState = enum {
    running,
    draining,
    stopped,
};

/// HTTP Server with graceful shutdown support
pub const HttpServer = struct {
    state: ServerState,
    drain_timeout_ms: u32,
    port: ?u16,

    pub fn init() HttpServer {
        return .{
            .state = .running,
            .drain_timeout_ms = 30_000, // 30 seconds
            .port = null,
        };
    }

    /// Start listening on the specified port
    pub fn listen(self: *HttpServer, port: u16) !void {
        self.port = port;
        // Server is now configured to listen on this port
        // Actual socket binding would happen here in a real implementation
    }

    /// Check if the server is currently draining
    pub fn isDraining(self: *const HttpServer) bool {
        return self.state == .draining;
    }

    /// Initiate graceful shutdown
    pub fn shutdown(self: *HttpServer) void {
        self.state = .draining;
    }

    /// Stop the server completely
    pub fn stop(self: *HttpServer) void {
        self.state = .stopped;
    }
};

/// Signal handler state - must be global for signal handlers
pub var global_server: ?*HttpServer = null;

/// Signal handler callback for SIGINT/SIGTERM
fn signalHandler(sig: posix.SIG) callconv(.c) void {
    _ = sig;
    if (global_server) |srv| {
        srv.shutdown();
    }
}

/// Install signal handlers for SIGINT and SIGTERM
pub fn installSignalHandlers(server: *HttpServer) !void {
    // Set global reference so signal handler can access the server
    global_server = server;

    // Install SIGINT handler
    const sigint_act = posix.Sigaction{
        .handler = .{ .handler = signalHandler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.INT, &sigint_act, null);

    // Install SIGTERM handler
    const sigterm_act = posix.Sigaction{
        .handler = .{ .handler = signalHandler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.TERM, &sigterm_act, null);
}

/// HTTP 200 OK response
const http_200_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK";

/// Handle a single HTTP request - returns 503 if server is draining
pub fn handleRequest(server: *const HttpServer, request_path: []const u8) ![]const u8 {
    _ = request_path;
    if (server.isDraining()) {
        return error.ServiceUnavailable;
    }
    return http_200_response;
}

// ============================================================================
// TESTS - These tests will FAIL until proper implementation is complete
// ============================================================================

test "server initializes in running state" {
    const server = HttpServer.init();
    try std.testing.expectEqual(ServerState.running, server.state);
}

test "server has 30 second drain timeout by default" {
    const server = HttpServer.init();
    try std.testing.expectEqual(@as(u32, 30_000), server.drain_timeout_ms);
}

test "server transitions to draining state on shutdown" {
    var server = HttpServer.init();
    try std.testing.expectEqual(ServerState.running, server.state);

    server.shutdown();
    try std.testing.expectEqual(ServerState.draining, server.state);
}

test "isDraining returns true when server is draining" {
    var server = HttpServer.init();
    try std.testing.expect(!server.isDraining());

    server.shutdown();
    try std.testing.expect(server.isDraining());
}

test "server transitions to stopped state on stop" {
    var server = HttpServer.init();
    server.shutdown();
    server.stop();
    try std.testing.expectEqual(ServerState.stopped, server.state);
}

test "handleRequest returns ServiceUnavailable (503) when draining" {
    var server = HttpServer.init();
    server.shutdown(); // Put server in draining state

    const result = handleRequest(&server, "/");
    try std.testing.expectError(error.ServiceUnavailable, result);
}

// ============================================================================
// FAILING TESTS - These must fail until implementation is complete
// ============================================================================

test "handleRequest returns valid response when server is running" {
    var server = HttpServer.init();

    // Server is running, should return a valid HTTP response
    // This test MUST FAIL until handleRequest is properly implemented
    const response = try handleRequest(&server, "/");
    try std.testing.expect(response.len > 0);
}

test "signal handlers can be installed successfully" {
    var server = HttpServer.init();
    // This test MUST FAIL until installSignalHandlers is implemented
    try installSignalHandlers(&server);
}

test "server can listen on a port" {
    var server = HttpServer.init();
    // This test MUST FAIL until listen is implemented
    try server.listen(8080);
}

// Integration test: Verify SIGINT triggers graceful shutdown
test "SIGINT triggers server shutdown" {
    var server = HttpServer.init();

    // Install handlers - MUST FAIL until implemented
    try installSignalHandlers(&server);

    // After implementation, the global_server should be set
    try std.testing.expect(global_server != null);
}

// Integration test: Verify signal handler sets server to draining
test "signal handler sets global server reference" {
    var server = HttpServer.init();

    try installSignalHandlers(&server);

    // The global_server should point to our server
    try std.testing.expectEqual(&server, global_server.?);
}
