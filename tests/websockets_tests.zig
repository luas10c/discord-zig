const std = @import("std");
const websockets = @import("discord-zig").websockets;

test "constants target discord v10 json" {
    try std.testing.expectEqualStrings("gateway.discord.gg", websockets.host);
    try std.testing.expectEqual(@as(u16, 443), websockets.port);
    try std.testing.expectEqualStrings("/?v=10&encoding=json", websockets.path);
}

test "accept key matches rfc6455 vector" {
    var out: [28]u8 = undefined;
    websockets.acceptKey("dGhlIHNhbXBsZSBub25jZQ==", &out);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &out);
}

test "header encoding boundaries" {
    var buf: [10]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0 }, websockets.encodeHeader(0x1, 0, &buf));
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 125 }, websockets.encodeHeader(0x1, 125, &buf));
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 126, 0, 126 }, websockets.encodeHeader(0x1, 126, &buf));
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 126, 0xFF, 0xFF }, websockets.encodeHeader(0x1, 65535, &buf));
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 127, 0, 0, 0, 0, 0, 1, 0, 0 }, websockets.encodeHeader(0x2, 65536, &buf));
}

test "mask roundtrip" {
    var data = [_]u8{ 1, 2, 3, 4, 5, 250, 0, 255 };
    const original = data;
    websockets.applyMask(.{ 10, 20, 30, 40 }, &data);
    try std.testing.expect(!std.mem.eql(u8, &original, &data));
    websockets.applyMask(.{ 10, 20, 30, 40 }, &data);
    try std.testing.expectEqualSlices(u8, &original, &data);
}

test "handshake validation accepts good response" {
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    const response =
        "HTTP/1.1 101 Switching Protocols\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n" ++
        "\r\n";
    try websockets.validateHandshakeResponse(key, response);
}

test "handshake validation rejects wrong accept" {
    const response =
        "HTTP/1.1 101 Switching Protocols\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Accept:AAAAAAAAAAAAAAAAAAAAAAAAAAA=\r\n" ++
        "\r\n";
    try std.testing.expectError(error.InvalidAcceptHeader, websockets.validateHandshakeResponse("dGhlIHNhbXBsZSBub25jZQ==", response));
}

test "handshake validation rejects non-101" {
    try std.testing.expectError(error.InvalidHandshakeResponse, websockets.validateHandshakeResponse("k", "HTTP/1.1 200 OK\r\n\r\n"));
}

test "message data filters control frames" {
    const text = websockets.Message{ .type = .text, .data = @constCast("hi") };
    try std.testing.expectEqualStrings("hi", websockets.messageData(text).?);
    const ping = websockets.Message{ .type = .ping, .data = &.{} };
    try std.testing.expect(websockets.messageData(ping) == null);
}

const MockCtx = struct {
    server: *std.Io.net.Server,
    err: ?anyerror = error.ServerDidNotFinish,
};

fn srvReadFull(io: std.Io, stream: *std.Io.net.Stream, buf: []u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        var pfd = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = try std.posix.poll(&pfd, 10000);
        if (ready == 0) return error.Timeout;
        var data = [_][]u8{buf[off..]};
        const n = try stream.read(io, &data);
        if (n == 0) return error.ConnectionClosed;
        off += n;
    }
}

fn srvWriteAll(io: std.Io, stream: *std.Io.net.Stream, data: []const u8) !void {
    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(data);
    try w.interface.flush();
}

fn srvExtractKey(req: []const u8) ![]const u8 {
    var lines = std.mem.splitSequence(u8, req, "\r\n");
    _ = lines.first();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, "sec-websocket-key")) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return error.MissingKey;
}

const SrvFrame = struct {
    opcode: u8,
    len: usize,
};

fn srvReadFrame(io: std.Io, stream: *std.Io.net.Stream, payload: []u8) !SrvFrame {
    var hb: [2]u8 = undefined;
    try srvReadFull(io, stream, &hb);
    const opcode = hb[0] & 0x0F;
    const masked = hb[1] & 0x80 != 0;
    var len: usize = hb[1] & 0x7F;
    if (len == 126) {
        var eb: [2]u8 = undefined;
        try srvReadFull(io, stream, &eb);
        len = std.mem.readInt(u16, &eb, .big);
    } else if (len == 127) {
        return error.FrameTooLarge;
    }
    if (!masked) return error.ExpectedMask;
    if (len > payload.len) return error.FrameTooLarge;
    var mask: [4]u8 = undefined;
    try srvReadFull(io, stream, &mask);
    try srvReadFull(io, stream, payload[0..len]);
    websockets.applyMask(mask, payload[0..len]);
    return .{ .opcode = opcode, .len = len };
}

fn mockServerMain(ctx: *MockCtx) void {
    mockServerRun(ctx) catch |err| {
        ctx.err = err;
        return;
    };
    ctx.err = null;
}

fn mockServerRun(ctx: *MockCtx) !void {
    const io = std.testing.io;
    var stream = try ctx.server.accept(io);
    defer stream.close(io);

    var req_buf: [16384]u8 = undefined;
    var req_len: usize = 0;
    while (true) {
        if (req_len >= req_buf.len) return error.RequestTooLarge;
        var byte: [1]u8 = undefined;
        try srvReadFull(io, &stream, &byte);
        req_buf[req_len] = byte[0];
        req_len += 1;
        if (req_len >= 4 and std.mem.eql(u8, req_buf[req_len - 4 .. req_len], "\r\n\r\n")) break;
    }
    const key = try srvExtractKey(req_buf[0..req_len]);
    var accept: [28]u8 = undefined;
    websockets.acceptKey(key, &accept);
    var resp_buf: [256]u8 = undefined;
    const resp = try std.fmt.bufPrint(&resp_buf, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept});
    try srvWriteAll(io, &stream, resp);

    try srvWriteAll(io, &stream, "\x89\x02hb");
    try srvWriteAll(io, &stream, "\x01\x06hello ");
    try srvWriteAll(io, &stream, "\x80\x05world");

    var saw_pong = false;
    var saw_text = false;
    var payload: [4096]u8 = undefined;
    while (true) {
        const fr = try srvReadFrame(io, &stream, &payload);
        switch (fr.opcode) {
            0xA => {
                if (!std.mem.eql(u8, payload[0..fr.len], "hb")) return error.ScriptMismatch;
                saw_pong = true;
            },
            0x1 => {
                if (!std.mem.eql(u8, payload[0..fr.len], "{\"op\":1}")) return error.ScriptMismatch;
                saw_text = true;
            },
            0x8 => {
                if (!saw_pong or !saw_text) return error.ScriptMismatch;
                return;
            },
            else => return error.UnexpectedOpcode,
        }
    }
}

test "cert cache loads once and frees cleanly" {
    var cache = websockets.CertCache.init(std.testing.allocator);
    try std.testing.expect(!cache.loaded);
    cache.deinit();
    var cache2 = websockets.CertCache.init(std.testing.allocator);
    defer cache2.deinit();
    try cache2.ensure(std.testing.io);
    try std.testing.expect(cache2.loaded);
    try cache2.ensure(std.testing.io);
    try std.testing.expect(cache2.loaded);
}

const CertEnsureWorker = struct {
    cache: *websockets.CertCache,
    err: ?anyerror = null,
};

fn ensureCertCache(worker: *CertEnsureWorker) void {
    worker.cache.ensure(std.testing.io) catch |err| {
        worker.err = err;
    };
}

test "cert cache concurrent ensure is serialized" {
    var cache = websockets.CertCache.init(std.heap.page_allocator);
    defer cache.deinit();
    var workers: [4]CertEnsureWorker = undefined;
    var threads: [4]std.Thread = undefined;
    for (&workers, &threads) |*worker, *thread| {
        worker.* = .{ .cache = &cache };
        thread.* = try std.Thread.spawn(.{}, ensureCertCache, .{worker});
    }
    for (&threads) |*thread| thread.join();
    try std.testing.expect(cache.loaded);
    for (workers) |worker| try std.testing.expect(worker.err == null);
}

test "full duplex against mock server" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var srv: std.Io.net.Server = undefined;
    var chosen: u16 = 0;
    for ([_]u16{ 18441, 18442, 18443 }) |p| {
        var addr = std.Io.net.IpAddress{ .ip4 = .loopback(p) };
        if (std.Io.net.IpAddress.listen(&addr, io, .{ .reuse_address = true })) |s| {
            srv = s;
            chosen = p;
            break;
        } else |_| continue;
    }
    if (chosen == 0) return error.CannotBindTestServer;
    defer srv.deinit(io);

    var ctx = MockCtx{ .server = &srv };
    const thread = try std.Thread.spawn(.{}, mockServerMain, .{&ctx});
    errdefer {
        _ = std.os.linux.shutdown(srv.socket.handle, std.os.linux.SHUT.RDWR);
        thread.join();
    }

    var ca = websockets.CertCache.init(allocator);
    defer ca.deinit();

    var sock: ?websockets.Socket = try websockets.connectOptions(io, allocator, .{
        .host = "127.0.0.1",
        .port = chosen,
        .path = "/?v=10&encoding=json",
        .tls = false,
        .ca = &ca,
    });
    try std.testing.expect(ca.loaded);
    defer if (sock) |*s| s.deinit();
    sock.?.setReadTimeout(5000);

    const msg = (try sock.?.read()) orelse return error.TestUnexpectedNull;
    const text = websockets.messageData(msg) orelse return error.TestExpectedText;
    try std.testing.expectEqualStrings("hello world", text);

    try sock.?.sendText("{\"op\":1}");
    try sock.?.close();
    sock = null;

    _ = std.os.linux.shutdown(srv.socket.handle, std.os.linux.SHUT.RDWR);
    thread.join();
    if (ctx.err) |e| {
        std.debug.print("mock server failed: {any}\n", .{e});
        return error.MockServerFailed;
    }
}

test "compressed frame inflates against mock server" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const MockCompressed = struct {
        fn run(server: *std.Io.net.Server, s_io: std.Io, s_alloc: std.mem.Allocator) !void {
            var stream = try server.accept(s_io);
            defer stream.close(s_io);

            var req_buf: [16384]u8 = undefined;
            var req_len: usize = 0;
            while (true) {
                if (req_len >= req_buf.len) return error.RequestTooLarge;
                var byte: [1]u8 = undefined;
                try srvReadFull(s_io, &stream, &byte);
                req_buf[req_len] = byte[0];
                req_len += 1;
                if (req_len >= 4 and std.mem.eql(u8, req_buf[req_len - 4 .. req_len], "\r\n\r\n")) break;
            }
            if (std.mem.indexOf(u8, req_buf[0..req_len], "permessage-deflate") == null) return error.MissingExtensionOffer;
            const key = try srvExtractKey(req_buf[0..req_len]);
            var accept: [28]u8 = undefined;
            websockets.acceptKey(key, &accept);
            var resp_buf: [384]u8 = undefined;
            const resp = try std.fmt.bufPrint(&resp_buf, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\nSec-WebSocket-Extensions: permessage-deflate; client_no_context_takeover\r\n\r\n", .{accept});
            try srvWriteAll(s_io, &stream, resp);

            const plain = "hello compressed world hello compressed world";
            var out: std.Io.Writer.Allocating = .init(s_alloc);
            defer out.deinit();
            try out.ensureTotalCapacity(8192);
            var window_buf: [65536]u8 = undefined;
            var comp = try std.compress.flate.Compress.init(&out.writer, &window_buf, .raw, .default);
            try comp.writer.writeAll(plain);
            try comp.writer.flush();
            var compressed = try out.toOwnedSlice();
            if (compressed.len >= 4 and std.mem.eql(u8, compressed[compressed.len - 4 ..], "\x00\x00\xff\xff")) {
                compressed = try s_alloc.realloc(compressed, compressed.len - 4);
            }
            defer s_alloc.free(compressed);

            var frame: [256]u8 = undefined;
            frame[0] = 0xC1;
            frame[1] = @intCast(compressed.len);
            @memcpy(frame[2..][0..compressed.len], compressed);
            try srvWriteAll(s_io, &stream, frame[0 .. 2 + compressed.len]);

            var payload: [4096]u8 = undefined;
            while (true) {
                const fr = try srvReadFrame(s_io, &stream, &payload);
                if (fr.opcode == 0x8) return;
            }
        }
    };

    var srv: std.Io.net.Server = undefined;
    var chosen: u16 = 0;
    for ([_]u16{ 18444, 18445, 18446 }) |p| {
        var addr = std.Io.net.IpAddress{ .ip4 = .loopback(p) };
        if (std.Io.net.IpAddress.listen(&addr, io, .{ .reuse_address = true })) |s| {
            srv = s;
            chosen = p;
            break;
        } else |_| continue;
    }
    if (chosen == 0) return error.CannotBindTestServer;
    defer srv.deinit(io);

    const thread = try std.Thread.spawn(.{}, MockCompressed.run, .{ &srv, io, allocator });
    errdefer {
        _ = std.os.linux.shutdown(srv.socket.handle, std.os.linux.SHUT.RDWR);
        thread.join();
    }

    var sock = try websockets.connectOptions(io, allocator, .{
        .host = "127.0.0.1",
        .port = chosen,
        .path = "/?v=10&encoding=json",
        .tls = false,
    });
    sock.setReadTimeout(5000);
    const msg = (try sock.read()) orelse return error.TestUnexpectedNull;
    const text = websockets.messageData(msg) orelse return error.TestExpectedText;
    try std.testing.expectEqualStrings("hello compressed world hello compressed world", text);

    try sock.close();

    _ = std.os.linux.shutdown(srv.socket.handle, std.os.linux.SHUT.RDWR);
    thread.join();
}

test "etf frames decode to json text" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const etf = @import("discord-zig").etf;

    const MockEtf = struct {
        fn run(server: *std.Io.net.Server, s_io: std.Io, s_alloc: std.mem.Allocator) !void {
            var stream = try server.accept(s_io);
            defer stream.close(s_io);
            var req_buf: [16384]u8 = undefined;
            var req_len: usize = 0;
            while (true) {
                if (req_len >= req_buf.len) return error.RequestTooLarge;
                var byte: [1]u8 = undefined;
                try srvReadFull(s_io, &stream, &byte);
                req_buf[req_len] = byte[0];
                req_len += 1;
                if (req_len >= 4 and std.mem.eql(u8, req_buf[req_len - 4 .. req_len], "\r\n\r\n")) break;
            }
            const key = try srvExtractKey(req_buf[0..req_len]);
            var accept: [28]u8 = undefined;
            websockets.acceptKey(key, &accept);
            var resp_buf: [256]u8 = undefined;
            const resp = try std.fmt.bufPrint(&resp_buf, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\nSec-WebSocket-Extensions: permessage-deflate; client_no_context_takeover\r\n\r\n", .{accept});
            try srvWriteAll(s_io, &stream, resp);

            var parsed = try std.json.parseFromSlice(std.json.Value, s_alloc, "{\"op\":10,\"d\":{\"heartbeat_interval\":45000}}", .{});
            defer parsed.deinit();
            const etf_bytes = try etf.encode(s_alloc, parsed.value);
            defer s_alloc.free(etf_bytes);

            var comp_out: std.Io.Writer.Allocating = .init(s_alloc);
            defer comp_out.deinit();
            try comp_out.ensureTotalCapacity(8192);
            var window_buf: [65536]u8 = undefined;
            var comp = try std.compress.flate.Compress.init(&comp_out.writer, &window_buf, .raw, .default);
            try comp.writer.writeAll(etf_bytes);
            try comp.finish();
            const compressed = try comp_out.toOwnedSlice();
            defer s_alloc.free(compressed);

            var frame: [512]u8 = undefined;
            frame[0] = 0xC2;
            frame[1] = @intCast(compressed.len);
            @memcpy(frame[2..][0..compressed.len], compressed);
            try srvWriteAll(s_io, &stream, frame[0 .. 2 + compressed.len]);

            var payload: [4096]u8 = undefined;
            while (true) {
                const fr = try srvReadFrame(s_io, &stream, &payload);
                if (fr.opcode == 0x8) return;
                if (fr.opcode == 0x2) {
                    var scratch = std.heap.ArenaAllocator.init(s_alloc);
                    defer scratch.deinit();
                    var decoded = try etf.decode(scratch.allocator(), payload[0..fr.len]);
                    const op = decoded.object.get("op") orelse return error.MissingOp;
                    if (op != .integer or op.integer != 1) return error.ScriptMismatch;
                }
            }
        }
    };

    var srv: std.Io.net.Server = undefined;
    var chosen: u16 = 0;
    for ([_]u16{ 18447, 18448, 18449 }) |p| {
        var addr = std.Io.net.IpAddress{ .ip4 = .loopback(p) };
        if (std.Io.net.IpAddress.listen(&addr, io, .{ .reuse_address = true })) |s| {
            srv = s;
            chosen = p;
            break;
        } else |_| continue;
    }
    if (chosen == 0) return error.CannotBindTestServer;
    defer srv.deinit(io);

    const thread = try std.Thread.spawn(.{}, MockEtf.run, .{ &srv, io, allocator });
    errdefer {
        _ = std.os.linux.shutdown(srv.socket.handle, std.os.linux.SHUT.RDWR);
        thread.join();
    }

    var sock = try websockets.connectOptions(io, allocator, .{
        .host = "127.0.0.1",
        .port = chosen,
        .path = "/?v=10&encoding=etf",
        .tls = false,
        .encoding = .etf,
    });
    sock.setReadTimeout(5000);
    const msg = (try sock.read()) orelse return error.TestUnexpectedNull;
    const text = websockets.messageData(msg) orelse return error.TestExpectedText;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"heartbeat_interval\":45000") != null);

    try sock.sendText("{\"op\":1,\"d\":7}");
    try sock.close();

    _ = std.os.linux.shutdown(srv.socket.handle, std.os.linux.SHUT.RDWR);
    thread.join();
}

test "close code parses big-endian u16" {
    var payload = [_]u8{ 0x0F, 0xA0 };
    const close = websockets.Message{ .type = .close, .data = &payload };
    try std.testing.expectEqual(@as(?u16, 4000), websockets.closeCode(close));
    const short = websockets.Message{ .type = .close, .data = &.{} };
    try std.testing.expect(websockets.closeCode(short) == null);
    const text = websockets.Message{ .type = .text, .data = @constCast("hi") };
    try std.testing.expect(websockets.closeCode(text) == null);
}
