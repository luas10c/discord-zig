const std = @import("std");

pub const Response = struct {
    status: std.http.Status,
    status_code: u16,
    head_bytes: []u8,
    body: []u8,

    pub fn deinit(self: *Response, allocator: std.mem.Allocator) void {
        allocator.free(self.head_bytes);
        allocator.free(self.body);
    }
};

pub const MultipartFile = struct {
    name: []const u8,
    filename: []const u8,
    content_type: []const u8 = "application/octet-stream",
    data: []const u8,
};

pub const MultipartBody = struct {
    body: []u8,
    content_type: []u8,

    pub fn deinit(self: *MultipartBody, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        allocator.free(self.content_type);
    }
};

pub const max_response_body_bytes: usize = 16 * 1024 * 1024;

pub fn multipart(io: std.Io, allocator: std.mem.Allocator, payload_json: []const u8, files: []const MultipartFile) !MultipartBody {
    for (files) |f| {
        if (std.mem.indexOfAny(u8, f.name, "\r\n\"") != null or
            std.mem.indexOfAny(u8, f.filename, "\r\n\"") != null or
            std.mem.indexOfAny(u8, f.content_type, "\r\n") != null)
        {
            return error.InvalidMultipartHeader;
        }
    }
    var boundary_buf: [64]u8 = undefined;
    var boundary_raw: [16]u8 = undefined;
    io.random(&boundary_raw);
    const boundary = try std.fmt.bufPrint(&boundary_buf, "----discord-zig-{x}", .{boundary_raw});

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    const payload_part_fmt = "--{s}\r\nContent-Disposition: form-data; name=\"payload_json\"\r\nContent-Type: application/json\r\n\r\n";
    const file_part_fmt = "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"; filename=\"{s}\"\r\nContent-Type: {s}\r\n\r\n";
    const tail_fmt = "--{s}--\r\n";
    var total: usize = payload_part_fmt.len - 3 + boundary.len + payload_json.len + 2;
    for (files) |f| {
        total += file_part_fmt.len - 12 + boundary.len + f.name.len + f.filename.len + f.content_type.len + f.data.len + 2;
    }
    total += tail_fmt.len - 3 + boundary.len;
    try out.ensureTotalCapacity(total);

    const w = &out.writer;
    try w.print("--{s}\r\nContent-Disposition: form-data; name=\"payload_json\"\r\nContent-Type: application/json\r\n\r\n", .{boundary});
    try w.writeAll(payload_json);
    try w.writeAll("\r\n");
    for (files) |f| {
        try w.print("--{s}\r\nContent-Disposition: form-data; name=\"{s}\"; filename=\"{s}\"\r\nContent-Type: {s}\r\n\r\n", .{ boundary, f.name, f.filename, f.content_type });
        try w.writeAll(f.data);
        try w.writeAll("\r\n");
    }
    try w.print("--{s}--\r\n", .{boundary});

    const content_type = try allocator.print("multipart/form-data; boundary={s}", .{boundary});
    errdefer allocator.free(content_type);
    return .{ .body = try out.toOwnedSlice(), .content_type = content_type };
}

const builtin = @import("builtin");

pub fn isConnectionDead(conn: *std.http.Client.Connection) bool {
    if (builtin.target.os.tag == .windows) return false;
    const fd = conn.stream_reader.stream.socket.handle;
    var pfd = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const rc = std.posix.poll(&pfd, 0) catch return true;
    if (rc != 0) {
        return true;
    }
    return false;
}

pub fn pruneDeadConnections(pool: *std.http.Client.ConnectionPool, io: std.Io) void {
    pool.mutex.lockUncancelable(io);
    defer pool.mutex.unlock(io);

    var it = pool.free.first;
    while (it) |node| {
        const next = node.next;
        const conn: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
        if (isConnectionDead(conn)) {
            pool.free.remove(node);
            pool.free_len -= 1;
            conn.destroy(io);
        }
        it = next;
    }
}

pub fn pruneAllConnections(pool: *std.http.Client.ConnectionPool, io: std.Io) void {
    pool.mutex.lockUncancelable(io);
    defer pool.mutex.unlock(io);

    var it = pool.free.first;
    while (it) |node| {
        const next = node.next;
        const conn: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
        pool.free.remove(node);
        pool.free_len -= 1;
        conn.destroy(io);
        it = next;
    }
}

fn configureSocket(fd: std.posix.fd_t) void {
    if (builtin.target.os.tag == .windows) return;
    const TCP_NODELAY: u32 = 1;
    _ = std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, TCP_NODELAY, &std.mem.toBytes(@as(c_int, 1))) catch {};
    _ = std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.KEEPALIVE, &std.mem.toBytes(@as(c_int, 1))) catch {};
    const timeout = std.posix.timeval{ .sec = 10, .usec = 0 };
    _ = std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, &std.mem.toBytes(timeout)) catch {};
    _ = std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, &std.mem.toBytes(timeout)) catch {};
}

pub fn readBodyAll(allocator: std.mem.Allocator, reader: *std.Io.Reader, content_length: ?u64) ![]u8 {
    if (content_length) |cl| {
        if (cl > max_response_body_bytes) return error.ResponseTooLarge;
    }
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    if (content_length) |cl| {
        list.ensureTotalCapacity(allocator, @intCast(cl)) catch {};
    }
    reader.appendRemaining(allocator, &list, .limited(max_response_body_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.ResponseTooLarge,
        else => return err,
    };
    if (list.items.len > max_response_body_bytes) return error.ResponseTooLarge;
    if (content_length) |cl| {
        if (list.items.len != cl) return error.IncompleteResponse;
    }
    return list.toOwnedSlice(allocator);
}

pub fn fetch(
    http: *std.http.Client,
    allocator: std.mem.Allocator,
    method: std.http.Method,
    url: []const u8,
    extra_headers: []const std.http.Header,
    json_body: ?[]const u8,
) !Response {
    for (extra_headers) |h| {
        if (h.name.len == 0 or std.mem.indexOfAny(u8, h.name, ":\r\n") != null or std.mem.indexOfAny(u8, h.value, "\r\n") != null) {
            return error.InvalidHeaderValue;
        }
    }
    const uri = try std.Uri.parse(url);
    pruneDeadConnections(&http.connection_pool, http.io);
    var req = try http.request(method, uri, .{
        .extra_headers = extra_headers,
        .headers = .{ .accept_encoding = .omit },
        .keep_alive = true,
    });
    defer req.deinit();

    if (req.connection) |conn| {
        configureSocket(conn.stream_reader.stream.socket.handle);
    }

    if (json_body) |body| {
        try req.sendBodyComplete(@constCast(body));
    } else if (method.requestHasBody()) {
        try req.sendBodyComplete(@constCast(@as([]const u8, "")));
    } else {
        try req.sendBodiless();
    }

    var redirect_buffer: [8192]u8 = undefined;
    var head = try req.receiveHead(&redirect_buffer);
    if (head.head.content_encoding != .identity) return error.UnexpectedContentEncoding;
    const head_copy = try allocator.dupe(u8, head.head.bytes);
    errdefer allocator.free(head_copy);

    var body: []u8 = undefined;
    if (head.head.status != .no_content and head.head.status != .not_modified and method != .HEAD) {
        if (head.head.content_length) |cl| {
            if (cl > max_response_body_bytes) return error.ResponseTooLarge;
        }
        var transfer_buffer: [8192]u8 = undefined;
        const reader = head.reader(&transfer_buffer);
        body = try readBodyAll(allocator, reader, head.head.content_length);
    } else {
        req.reader.state = .ready;
        body = try allocator.alloc(u8, 0);
    }

    return .{
        .status = head.head.status,
        .status_code = @backingInt(head.head.status),
        .head_bytes = head_copy,
        .body = body,
    };
}
