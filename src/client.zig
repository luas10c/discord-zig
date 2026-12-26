const std = @import("std");
const schema = @import("./schema.zig");
const util = @import("./util.zig");
const fetch_mod = @import("./fetch.zig");
const session = @import("./session.zig");
const gateway = @import("./gateway.zig");
const events = @import("./events.zig");
const websockets = @import("./websockets.zig");
const cache_mod = @import("./cache.zig");
const guild_mod = @import("./guild.zig");
const channel_mod = @import("./channel.zig");
const user_mod = @import("./user.zig");
const attachment_mod = @import("./attachment.zig");
const poll_mod = @import("./poll.zig");
const message_mod = @import("./message.zig");
const intents_mod = @import("./intents.zig");
const permission_mod = @import("./permission.zig");
const slash_mod = @import("./slash.zig");
const voice_mod = @import("./voice.zig");
const collector_mod = @import("./collector.zig");
const cdn_mod = @import("./cdn.zig");
const formatters_mod = @import("./formatters.zig");

pub const GatewayIntentBits = intents_mod.GatewayIntentBits;

pub const base_url: []const u8 = "https://discord.com/api/v10";
pub const user_agent: []const u8 = "DiscordBot (https://github.com/discord-zig, 0.0.0)";

pub const RateLimit = struct {
    limit: ?u64 = null,
    remaining: ?u64 = null,
    reset_after: ?f64 = null,
    bucket: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    global: bool = false,
};

pub const Response = struct {
    status: std.http.Status,
    status_code: u16,
    rate_limit: RateLimit,
    retry_after: ?f64,
    body: []u8,
    head_bytes: []u8 = @constCast(&[_]u8{}),

    pub fn deinit(self: *const Response, allocator: std.mem.Allocator) void {
        allocator.free(self.head_bytes);
        allocator.free(self.body);
    }
};

pub const ApiError = error{
    Unauthorized,
    Forbidden,
    NotFound,
    RateLimited,
    ServerError,
    UnexpectedStatus,
    InvalidResponseBody,
} || std.mem.Allocator.Error || std.http.Client.RequestError || std.http.Client.Request.ReceiveHeadError || std.Io.Writer.Error || std.Uri.ParseError;

pub const Rest = struct {
    pub const cdn = cdn_mod.CDN;
    pub const formatters = formatters_mod;

    pub const RouteBucket = struct {
        remaining: u64 = 1,
        reset_at_ms: i64 = 0,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    http: std.http.Client,
    token: []const u8,
    base_url: []const u8 = base_url,
    timeout_ns: ?u64 = default_timeout_ns,
    buckets: std.StringHashMapUnmanaged(RouteBucket) = .empty,
    buckets_mutex: std.Io.Mutex = .init,
    last_request_ms: i64 = 0,
    global_reset_at_ms: i64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, token: []const u8) Rest {
        return .{
            .allocator = allocator,
            .io = io,
            .http = .{ .allocator = allocator, .io = io },
            .token = token,
            .base_url = base_url,
            .timeout_ns = default_timeout_ns,
            .buckets = .empty,
            .last_request_ms = 0,
            .global_reset_at_ms = 0,
        };
    }

    pub fn deinit(self: *Rest) void {
        var it = self.buckets.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.buckets.deinit(self.allocator);
        self.http.deinit();
    }

    pub fn urlFor(self: Rest, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        return allocator.print("{s}{s}", .{ self.base_url, path });
    }

    pub fn authHeader(self: Rest, allocator: std.mem.Allocator) ![]u8 {
        return allocator.print("Bot {s}", .{self.token});
    }

    pub const max_rate_limit_retries: u32 = 3;
    pub const max_retry_wait_ms: u64 = 30000;
    pub const default_timeout_ns: u64 = 15 * std.time.ns_per_s;

    pub const timeout_poll_ms: i64 = 10;
    pub const max_idle_pool_ms: i64 = 25000;

    fn clampedWaitMs(seconds: f64, default_ms: u64) u64 {
        if (!std.math.isFinite(seconds) or seconds <= 0) return default_ms;
        const ms = seconds * 1000.0;
        if (ms >= @as(f64, @floatFromInt(max_retry_wait_ms))) return max_retry_wait_ms;
        return @intFromFloat(ms);
    }

    fn canRetryTransportFailure(method: std.http.Method) bool {
        return switch (method) {
            .GET, .HEAD, .OPTIONS, .TRACE, .PUT, .DELETE => true,
            else => false,
        };
    }

    pub fn request(
        self: *Rest,
        method: std.http.Method,
        path: []const u8,
        json_body: ?[]const u8,
    ) !Response {
        return self.requestFull(method, path, json_body, "application/json", null);
    }

    const ScannedRateLimit = struct {
        limit: ?u64 = null,
        remaining: ?u64 = null,
        reset_after: ?f64 = null,
        bucket: ?[]const u8 = null,
        scope: ?[]const u8 = null,
        global: bool = false,
        retry_after: ?f64 = null,
    };

    fn scanRateLimit(head_bytes: []const u8) ScannedRateLimit {
        var out: ScannedRateLimit = .{};
        var lines = std.mem.splitSequence(u8, head_bytes, "\r\n");
        _ = lines.first();
        while (lines.next()) |line| {
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const key = std.mem.trim(u8, line[0..colon], " \t");
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(key, "x-ratelimit-limit")) {
                out.limit = std.fmt.parseInt(u64, value, 10) catch null;
            } else if (std.ascii.eqlIgnoreCase(key, "x-ratelimit-remaining")) {
                out.remaining = std.fmt.parseInt(u64, value, 10) catch null;
            } else if (std.ascii.eqlIgnoreCase(key, "x-ratelimit-reset-after")) {
                out.reset_after = std.fmt.parseFloat(f64, value) catch null;
            } else if (std.ascii.eqlIgnoreCase(key, "x-ratelimit-bucket")) {
                out.bucket = value;
            } else if (std.ascii.eqlIgnoreCase(key, "x-ratelimit-scope")) {
                out.scope = value;
            } else if (std.ascii.eqlIgnoreCase(key, "x-ratelimit-global")) {
                out.global = true;
            } else if (std.ascii.eqlIgnoreCase(key, "retry-after")) {
                out.retry_after = std.fmt.parseFloat(f64, value) catch null;
            }
        }
        return out;
    }

    fn normalizeRouteBucket(route: []const u8, buf: []u8) []const u8 {
        var o: usize = 0;
        var i: usize = 0;
        while (i < route.len) {
            const c = route[i];
            if (c >= '0' and c <= '9' and i > 0 and route[i - 1] == '/') {
                var j = i + 1;
                while (j < route.len and route[j] >= '0' and route[j] <= '9') : (j += 1) {}
                if (j == route.len or route[j] == '/') {
                    buf[o] = ':';
                    buf[o + 1] = 'i';
                    buf[o + 2] = 'd';
                    o += 3;
                    i = j;
                    continue;
                }
            }
            buf[o] = c;
            o += 1;
            i += 1;
        }
        return buf[0..o];
    }

    pub fn requestFull(
        self: *Rest,
        method: std.http.Method,
        path: []const u8,
        body: ?[]const u8,
        content_type: []const u8,
        audit_reason: ?[]const u8,
    ) !Response {
        var url_stack: [1024]u8 = undefined;
        var url_heap: ?[]u8 = null;
        defer if (url_heap) |h| self.allocator.free(h);
        const url_text: []const u8 = std.fmt.bufPrint(&url_stack, "{s}{s}", .{ self.base_url, path }) catch blk: {
            const h = try self.allocator.print("{s}{s}", .{ self.base_url, path });
            url_heap = h;
            break :blk h;
        };
        var auth_stack: [256]u8 = undefined;
        var auth_heap: ?[]u8 = null;
        defer if (auth_heap) |h| self.allocator.free(h);
        const auth: []const u8 = std.fmt.bufPrint(&auth_stack, "Bot {s}", .{self.token}) catch blk: {
            const h = try self.allocator.print("Bot {s}", .{self.token});
            auth_heap = h;
            break :blk h;
        };

        var headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = auth },
            .{ .name = "User-Agent", .value = user_agent },
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Content-Type", .value = content_type },
            .{ .name = "X-Audit-Log-Reason", .value = audit_reason orelse "" },
        };
        const header_count = if (audit_reason != null) headers.len else headers.len - 1;

        const query_start = std.mem.indexOfScalar(u8, path, '?') orelse path.len;
        const route = path[0..query_start];

        var norm_stack: [512]u8 = undefined;
        var norm_heap: ?[]u8 = null;
        defer if (norm_heap) |h| self.allocator.free(h);
        const bucket_route: []const u8 = if (route.len <= norm_stack.len)
            normalizeRouteBucket(route, &norm_stack)
        else blk: {
            const h = try self.allocator.alloc(u8, route.len);
            norm_heap = h;
            break :blk normalizeRouteBucket(route, h);
        };

        const pre_now = util.nowMs(self.io);
        var pre_wait_ms: u64 = 0;
        {
            self.buckets_mutex.lockUncancelable(self.io);
            defer self.buckets_mutex.unlock(self.io);
            if (pre_now < self.global_reset_at_ms) {
                pre_wait_ms = @max(pre_wait_ms, @as(u64, @intCast(self.global_reset_at_ms - pre_now)));
            }
            if (self.buckets.get(bucket_route)) |b| {
                if (b.remaining == 0 and pre_now < b.reset_at_ms) {
                    pre_wait_ms = @max(pre_wait_ms, @as(u64, @intCast(b.reset_at_ms - pre_now)));
                }
            }
        }
        if (pre_wait_ms > 0) {
            try self.io.sleep(.{ .nanoseconds = @as(i96, pre_wait_ms) * std.time.ns_per_ms }, .awake);
        }

        var attempt: u32 = 0;
        while (true) {
            const now = util.nowMs(self.io);
            var idle_prune = false;
            {
                self.buckets_mutex.lockUncancelable(self.io);
                defer self.buckets_mutex.unlock(self.io);
                idle_prune = self.last_request_ms > 0 and now - self.last_request_ms > max_idle_pool_ms;
            }
            if (idle_prune) {
                fetch_mod.pruneAllConnections(&self.http.connection_pool, self.io);
            }

            const raw_res = if (self.timeout_ns) |ns|
                self.fetchTimed(method, url_text, headers[0..header_count], body, ns)
            else
                fetch_mod.fetch(&self.http, self.allocator, method, url_text, headers[0..header_count], body);

            var raw = raw_res catch |err| {
                if (attempt == 0 and err != error.Timeout and canRetryTransportFailure(method)) {
                    fetch_mod.pruneAllConnections(&self.http.connection_pool, self.io);
                    attempt += 1;
                    continue;
                }
                return err;
            };
            errdefer {
                self.allocator.free(raw.head_bytes);
                self.allocator.free(raw.body);
            }

            {
                self.buckets_mutex.lockUncancelable(self.io);
                defer self.buckets_mutex.unlock(self.io);
                self.last_request_ms = util.nowMs(self.io);
            }

            const scanned = scanRateLimit(raw.head_bytes);
            const rate_limit = RateLimit{
                .limit = scanned.limit,
                .remaining = scanned.remaining,
                .reset_after = scanned.reset_after,
                .bucket = scanned.bucket,
                .scope = scanned.scope,
                .global = scanned.global,
            };

            self.buckets_mutex.lockUncancelable(self.io);
            if (rate_limit.remaining) |rem| {
                const current_now = util.nowMs(self.io);
                const reset_ms: i64 = if (rate_limit.reset_after) |ra|
                    current_now + @as(i64, @intCast(clampedWaitMs(ra, 1000)))
                else
                    current_now + 1000;

                if (self.buckets.getPtr(bucket_route)) |ptr| {
                    ptr.remaining = rem;
                    ptr.reset_at_ms = reset_ms;
                } else {
                    const route_dup = self.allocator.dupe(u8, bucket_route) catch null;
                    if (route_dup) |rd| {
                        self.buckets.put(self.allocator, rd, .{
                            .remaining = rem,
                            .reset_at_ms = reset_ms,
                        }) catch {
                            self.allocator.free(rd);
                        };
                    }
                }
            }

            var retry_after: ?f64 = scanned.retry_after;
            var global_rate_limit = scanned.global;
            if (retry_after == null and raw.status == .too_many_requests) {
                const parsed = std.json.parseFromSlice(struct {
                    retry_after: f64 = 0,
                    global: bool = false,
                }, self.allocator, raw.body, .{ .ignore_unknown_fields = true }) catch null;
                if (parsed) |*p| {
                    var owned = p;
                    defer owned.deinit();
                    retry_after = owned.value.retry_after;
                    global_rate_limit = global_rate_limit or owned.value.global;
                }
            }

            if (raw.status == .too_many_requests and global_rate_limit) {
                const wait_ms: u64 = clampedWaitMs(retry_after orelse 1.0, 1000);
                self.global_reset_at_ms = util.nowMs(self.io) + @as(i64, @intCast(wait_ms));
            }
            self.buckets_mutex.unlock(self.io);
            if (raw.status == .too_many_requests and attempt < max_rate_limit_retries) {
                const wait_ms: u64 = clampedWaitMs(retry_after orelse 1.0, 1000);
                self.allocator.free(raw.head_bytes);
                self.allocator.free(raw.body);
                raw.head_bytes = &.{};
                raw.body = &.{};
                attempt += 1;
                try self.io.sleep(.{ .nanoseconds = @as(i96, wait_ms) * std.time.ns_per_ms }, .awake);
                continue;
            }

            if (raw.status_code < 200 or raw.status_code >= 300) {
                std.log.warn("discord: {s} {s} -> {d}: {s}", .{
                    @tagName(method),
                    path,
                    raw.status_code,
                    raw.body[0..@min(raw.body.len, 200)],
                });
            }

            return .{
                .status = raw.status,
                .status_code = raw.status_code,
                .rate_limit = rate_limit,
                .retry_after = retry_after,
                .body = raw.body,
                .head_bytes = raw.head_bytes,
            };
        }
    }

    const FetchJob = struct {
        http: *std.http.Client,
        allocator: std.mem.Allocator,
        io: std.Io,
        method: std.http.Method,
        url: []const u8,
        headers: []const std.http.Header,
        body: ?[]const u8,
        done: std.Io.Event = .unset,
        result: ?anyerror!fetch_mod.Response = null,
    };

    const CertLoad = struct {
        cache: *websockets.CertCache,
        io: std.Io,
        result: ?anyerror!void = null,
    };

    fn certLoadTask(job: *CertLoad) void {
        job.result = job.cache.ensure(job.io);
    }

    fn fetchTask(job: *FetchJob) void {
        job.result = fetch_mod.fetch(job.http, job.allocator, job.method, job.url, job.headers, job.body);
        job.done.set(job.io);
    }

    fn fetchTimed(
        self: *Rest,
        method: std.http.Method,
        url: []const u8,
        headers: []const std.http.Header,
        body: ?[]const u8,
        timeout_ns: u64,
    ) !fetch_mod.Response {
        var job = FetchJob{
            .http = &self.http,
            .allocator = self.allocator,
            .io = self.io,
            .method = method,
            .url = url,
            .headers = headers,
            .body = body,
        };
        var group: std.Io.Group = .init;
        group.async(self.io, fetchTask, .{&job});
        job.done.waitTimeout(self.io, .{
            .duration = .{
                .raw = .{ .nanoseconds = @as(i96, @intCast(timeout_ns)) },
                .clock = .awake,
            },
        }) catch |err| switch (err) {
            error.Timeout => {
                group.cancel(self.io);
                fetch_mod.pruneAllConnections(&self.http.connection_pool, self.io);
                return error.Timeout;
            },
            error.Canceled => {
                group.cancel(self.io);
                return error.Canceled;
            },
        };
        group.await(self.io) catch {};
        return job.result.?;
    }

    pub fn ensureSuccess(res: Response) ApiError!void {
        switch (res.status) {
            .ok, .created, .accepted, .no_content => return,
            .unauthorized => return error.Unauthorized,
            .forbidden => return error.Forbidden,
            .not_found => return error.NotFound,
            .too_many_requests => return error.RateLimited,
            .internal_server_error, .bad_gateway, .service_unavailable, .gateway_timeout => return error.ServerError,
            else => return error.UnexpectedStatus,
        }
    }

    pub fn getCurrentUser(self: *Rest) !std.json.Parsed(schema.User) {
        const res = try self.request(.GET, "/users/@me", null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.User, self.allocator, res.status_code, res.body);
    }

    pub fn modifyCurrentUser(self: *Rest, options: anytype) !std.json.Parsed(schema.User) {
        const O = @TypeOf(options);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        const str_fields = [_][]const u8{ "username", "avatar", "banner", "bio" };
        inline for (str_fields) |field_name| {
            if (optStr(O, options, field_name)) |v| {
                try jw.objectField(field_name);
                try jw.write(v);
            }
        }
        if (optU32(O, options, "accent_color")) |v| {
            try jw.objectField("accent_color");
            try jw.write(v);
        }
        if (optU32(O, options, "flags")) |v| {
            try jw.objectField("flags");
            try jw.write(v);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const res = try self.request(.PATCH, "/users/@me", body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.User, self.allocator, res.status_code, res.body);
    }

    pub const GroupDmNick = struct {
        user_id: []const u8,
        nick: []const u8,
    };

    pub fn createGroupDm(self: *Rest, access_token: []const u8, recipient_access_tokens: []const []const u8, nicks: []const GroupDmNick) !std.json.Parsed(schema.Channel) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("access_tokens");
        try jw.beginArray();
        for (recipient_access_tokens) |t| try jw.write(t);
        try jw.endArray();
        try jw.objectField("nicks");
        try jw.beginObject();
        for (nicks) |n| {
            try jw.objectField(n.user_id);
            try jw.write(n.nick);
        }
        try jw.endObject();
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        var raw = try self.bearerFetch(.POST, "/users/@me/channels", access_token, body);
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
        return parseBody(schema.Channel, self.allocator, raw.status_code, raw.body);
    }

    pub fn getCurrentUserConnections(self: *Rest, access_token: []const u8) !std.json.Parsed([]schema.Connection) {
        var raw = try self.bearerFetch(.GET, "/users/@me/connections", access_token, null);
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
        return parseBody([]schema.Connection, self.allocator, raw.status_code, raw.body);
    }

    pub const RoleConnectionMetadataEntry = struct {
        key: []const u8,
        value: []const u8,
    };

    pub fn getApplicationRoleConnection(self: *Rest, access_token: []const u8, application_id: []const u8) !std.json.Parsed(schema.ApplicationRoleConnection) {
        const path = try self.allocator.print("/users/@me/applications/{s}/role-connection", .{application_id});
        defer self.allocator.free(path);
        var raw = try self.bearerFetch(.GET, path, access_token, null);
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
        return parseBody(schema.ApplicationRoleConnection, self.allocator, raw.status_code, raw.body);
    }

    pub fn updateApplicationRoleConnection(self: *Rest, access_token: []const u8, application_id: []const u8, platform_name: ?[]const u8, platform_username: ?[]const u8, metadata: []const RoleConnectionMetadataEntry) !std.json.Parsed(schema.ApplicationRoleConnection) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (platform_name) |v| {
            try jw.objectField("platform_name");
            try jw.write(v);
        }
        if (platform_username) |v| {
            try jw.objectField("platform_username");
            try jw.write(v);
        }
        try jw.objectField("metadata");
        try jw.beginObject();
        for (metadata) |m| {
            try jw.objectField(m.key);
            try jw.write(m.value);
        }
        try jw.endObject();
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/users/@me/applications/{s}/role-connection", .{application_id});
        defer self.allocator.free(path);
        var raw = try self.bearerFetch(.PUT, path, access_token, body);
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
        return parseBody(schema.ApplicationRoleConnection, self.allocator, raw.status_code, raw.body);
    }

    pub fn deleteApplicationRoleConnection(self: *Rest, access_token: []const u8, application_id: []const u8) !void {
        const path = try self.allocator.print("/users/@me/applications/{s}/role-connection", .{application_id});
        defer self.allocator.free(path);
        var raw = try self.bearerFetch(.DELETE, path, access_token, null);
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
    }

    pub fn fetchUser(self: *Rest, user_id: []const u8) !std.json.Parsed(schema.User) {
        const path = try self.allocator.print("/users/{s}", .{user_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.User, self.allocator, res.status_code, res.body);
    }

    pub fn createDM(self: *Rest, user_id: []const u8) !std.json.Parsed(schema.Channel) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .recipient_id = user_id }, .{});
        defer self.allocator.free(body);
        const res = try self.request(.POST, "/users/@me/channels", body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Channel, self.allocator, res.status_code, res.body);
    }

    pub fn closeDM(self: *Rest, channel_id: []const u8) !void {
        const path = try self.allocator.print("/users/@me/channels/{s}", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn createMessageWithAttachments(self: *Rest, channel_id: []const u8, content: []const u8, attachments: []const attachment_mod.Attachment) !std.json.Parsed(schema.Message) {
        var names: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (names.items) |n| self.allocator.free(n);
            names.deinit(self.allocator);
        }
        var parts: std.ArrayListUnmanaged(fetch_mod.MultipartFile) = .empty;
        defer parts.deinit(self.allocator);
        for (attachments, 0..) |a, i| {
            const name = try self.allocator.print("files[{d}]", .{i});
            try names.append(self.allocator, name);
            try parts.append(self.allocator, a.toMultipart(name));
        }
        var payload_map: std.json.ObjectMap = .empty;
        defer {
            if (payload_map.get("attachments")) |v| {
                var arr = v.array;
                for (arr.items) |*m| {
                    var obj = m.object;
                    obj.deinit(self.allocator);
                }
                arr.deinit();
            }
            payload_map.deinit(self.allocator);
        }
        try payload_map.put(self.allocator, "content", .{ .string = content });
        try payload_map.put(self.allocator, "attachments", .{ .array = std.json.Array.init(self.allocator) });
        const attach_val = payload_map.getPtr("attachments").?;
        for (attachments, 0..) |a, i| {
            var map: std.json.ObjectMap = .empty;
            errdefer map.deinit(self.allocator);
            try map.put(self.allocator, "id", .{ .integer = @intCast(i) });
            try map.put(self.allocator, "filename", .{ .string = a.filename });
            if (a.description) |d| try map.put(self.allocator, "description", .{ .string = d });
            try attach_val.array.append(.{ .object = map });
        }
        const payload = try std.json.Stringify.valueAlloc(self.allocator, std.json.Value{ .object = payload_map }, .{});
        defer self.allocator.free(payload);
        var mp = try fetch_mod.multipart(self.io, self.allocator, payload, parts.items);
        defer mp.deinit(self.allocator);
        const path = try self.allocator.print("/channels/{s}/messages", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.POST, path, mp.body, mp.content_type, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn createMessageWithFiles(self: *Rest, channel_id: []const u8, content: []const u8, files: []const fetch_mod.MultipartFile) !std.json.Parsed(schema.Message) {
        const payload = try std.json.Stringify.valueAlloc(self.allocator, .{ .content = content }, .{});
        defer self.allocator.free(payload);
        var mp = try fetch_mod.multipart(self.io, self.allocator, payload, files);
        defer mp.deinit(self.allocator);
        const path = try self.allocator.print("/channels/{s}/messages", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.POST, path, mp.body, mp.content_type, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub const MessageReference = struct {
        message_id: []const u8,
        channel_id: ?[]const u8 = null,
        kind: u8 = 0,
        fail_if_not_exists: ?bool = null,
    };

    pub const MessageCreate = struct {
        content: ?[]const u8 = null,
        flags: u32 = 0,
        embeds: []const schema.Embed = &.{},
        components: []const schema.Component = &.{},
        stickers: []const []const u8 = &.{},
        reference: ?MessageReference = null,
        poll: ?schema.PollCreate = null,
    };

    pub fn messageCreateBody(allocator: std.mem.Allocator, opts: MessageCreate) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
        try jw.beginObject();
        if (opts.content) |c| {
            try jw.objectField("content");
            try jw.write(c);
        }
        if (opts.flags != 0) {
            try jw.objectField("flags");
            try jw.write(opts.flags);
        }
        if (opts.embeds.len > 0) {
            try jw.objectField("embeds");
            try jw.write(opts.embeds);
        }
        if (opts.components.len > 0) {
            try jw.objectField("components");
            try jw.write(opts.components);
        }
        if (opts.stickers.len > 0) {
            try jw.objectField("sticker_ids");
            try jw.write(opts.stickers);
        }
        if (opts.reference) |r| {
            try jw.objectField("message_reference");
            try jw.beginObject();
            try jw.objectField("message_id");
            try jw.write(r.message_id);
            if (r.channel_id) |c| {
                try jw.objectField("channel_id");
                try jw.write(c);
            }
            if (r.kind != 0) {
                try jw.objectField("type");
                try jw.write(r.kind);
            }
            if (r.fail_if_not_exists) |f| {
                try jw.objectField("fail_if_not_exists");
                try jw.write(f);
            }
            try jw.endObject();
        }
        if (opts.poll) |p| {
            try jw.objectField("poll");
            try jw.write(p);
        }
        try jw.endObject();
        return out.toOwnedSlice();
    }

    pub fn createRichMessage(self: *Rest, channel_id: []const u8, opts: MessageCreate) !std.json.Parsed(schema.Message) {
        const body = try messageCreateBody(self.allocator, opts);
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/messages", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn replyTo(self: *Rest, channel_id: []const u8, message_id: []const u8, content: []const u8) !std.json.Parsed(schema.Message) {
        return self.createRichMessage(channel_id, .{
            .content = content,
            .reference = .{ .message_id = message_id },
        });
    }

    pub fn forwardMessage(self: *Rest, target_channel_id: []const u8, src_channel_id: []const u8, message_id: []const u8) !std.json.Parsed(schema.Message) {
        return self.createRichMessage(target_channel_id, .{
            .reference = .{ .message_id = message_id, .channel_id = src_channel_id, .kind = 1 },
        });
    }

    pub fn setSuppressEmbeds(self: *Rest, channel_id: []const u8, message_id: []const u8, suppress: bool) !std.json.Parsed(schema.Message) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .flags = if (suppress) message_mod.suppress_embeds else @as(u32, 0) }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/messages/{s}", .{ channel_id, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn createMessage(self: *Rest, channel_id: []const u8, content: []const u8) !std.json.Parsed(schema.Message) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .content = content }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/messages", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn registerGlobalCommands(self: *Rest, application_id: []const u8, body: []const u8) !std.json.Parsed([]schema.ApplicationCommand) {
        const path = try self.allocator.print("/applications/{s}/commands", .{application_id});
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.ApplicationCommand, self.allocator, res.status_code, res.body);
    }

    pub fn registerGuildCommands(self: *Rest, application_id: []const u8, guild_id: []const u8, body: []const u8) !std.json.Parsed([]schema.ApplicationCommand) {
        const path = try self.allocator.print("/applications/{s}/guilds/{s}/commands", .{ application_id, guild_id });
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.ApplicationCommand, self.allocator, res.status_code, res.body);
    }

    pub fn listApplicationCommands(self: *Rest, application_id: []const u8) !std.json.Parsed([]schema.ApplicationCommand) {
        const path = try self.allocator.print("/applications/{s}/commands", .{application_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.ApplicationCommand, self.allocator, res.status_code, res.body);
    }

    pub fn getApplicationCommand(self: *Rest, application_id: []const u8, command_id: []const u8) !std.json.Parsed(schema.ApplicationCommand) {
        const path = try self.allocator.print("/applications/{s}/commands/{s}", .{ application_id, command_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ApplicationCommand, self.allocator, res.status_code, res.body);
    }

    pub fn editApplicationCommand(self: *Rest, application_id: []const u8, command_id: []const u8, body: []const u8) !std.json.Parsed(schema.ApplicationCommand) {
        const path = try self.allocator.print("/applications/{s}/commands/{s}", .{ application_id, command_id });
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ApplicationCommand, self.allocator, res.status_code, res.body);
    }

    pub fn deleteApplicationCommand(self: *Rest, application_id: []const u8, command_id: []const u8) !void {
        const path = try self.allocator.print("/applications/{s}/commands/{s}", .{ application_id, command_id });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn listGuildApplicationCommands(self: *Rest, application_id: []const u8, guild_id: []const u8) !std.json.Parsed([]schema.ApplicationCommand) {
        const path = try self.allocator.print("/applications/{s}/guilds/{s}/commands", .{ application_id, guild_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.ApplicationCommand, self.allocator, res.status_code, res.body);
    }

    pub fn createGuildApplicationCommand(self: *Rest, application_id: []const u8, guild_id: []const u8, body: []const u8) !std.json.Parsed(schema.ApplicationCommand) {
        const path = try self.allocator.print("/applications/{s}/guilds/{s}/commands", .{ application_id, guild_id });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ApplicationCommand, self.allocator, res.status_code, res.body);
    }

    pub fn getGuildApplicationCommand(self: *Rest, application_id: []const u8, guild_id: []const u8, command_id: []const u8) !std.json.Parsed(schema.ApplicationCommand) {
        const path = try self.allocator.print("/applications/{s}/guilds/{s}/commands/{s}", .{ application_id, guild_id, command_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ApplicationCommand, self.allocator, res.status_code, res.body);
    }

    pub fn editGuildApplicationCommand(self: *Rest, application_id: []const u8, guild_id: []const u8, command_id: []const u8, body: []const u8) !std.json.Parsed(schema.ApplicationCommand) {
        const path = try self.allocator.print("/applications/{s}/guilds/{s}/commands/{s}", .{ application_id, guild_id, command_id });
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ApplicationCommand, self.allocator, res.status_code, res.body);
    }

    pub fn deleteGuildApplicationCommand(self: *Rest, application_id: []const u8, guild_id: []const u8, command_id: []const u8) !void {
        const path = try self.allocator.print("/applications/{s}/guilds/{s}/commands/{s}", .{ application_id, guild_id, command_id });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn fetchCommandPermissions(self: *Rest, application_id: []const u8, guild_id: []const u8) !std.json.Parsed([]schema.CommandPermissions) {
        const path = try self.allocator.print("/applications/{s}/guilds/{s}/commands/permissions", .{ application_id, guild_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.CommandPermissions, self.allocator, res.status_code, res.body);
    }

    pub fn fetchSingleCommandPermissions(self: *Rest, application_id: []const u8, guild_id: []const u8, command_id: []const u8) !std.json.Parsed(schema.CommandPermissions) {
        const path = try self.allocator.print("/applications/{s}/guilds/{s}/commands/{s}/permissions", .{ application_id, guild_id, command_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.CommandPermissions, self.allocator, res.status_code, res.body);
    }

    pub fn setCommandPermissions(self: *Rest, application_id: []const u8, guild_id: []const u8, command_id: []const u8, permissions: []const schema.CommandPermissionEntry) !std.json.Parsed(schema.CommandPermissions) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .permissions = permissions }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/applications/{s}/guilds/{s}/commands/{s}/permissions", .{ application_id, guild_id, command_id });
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.CommandPermissions, self.allocator, res.status_code, res.body);
    }

    pub fn respondInteraction(self: *Rest, interaction_id: []const u8, token: []const u8, body: []const u8) !void {
        const path = try self.allocator.print("/interactions/{s}/{s}/callback", .{ interaction_id, token });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    fn sendMultipart(self: *Rest, method: std.http.Method, path: []const u8, payload_json: []const u8, files: []fetch_mod.MultipartFile) !Response {
        var mp = try fetch_mod.multipart(self.io, self.allocator, payload_json, files);
        defer mp.deinit(self.allocator);
        return self.requestFull(method, path, mp.body, mp.content_type, null);
    }

    pub fn respondInteractionMultipart(self: *Rest, interaction_id: []const u8, token: []const u8, payload_json: []const u8, files: []fetch_mod.MultipartFile) !void {
        const path = try self.allocator.print("/interactions/{s}/{s}/callback", .{ interaction_id, token });
        defer self.allocator.free(path);
        const res = try self.sendMultipart(.POST, path, payload_json, files);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn editOriginalInteractionMultipart(self: *Rest, application_id: []const u8, token: []const u8, payload_json: []const u8, files: []fetch_mod.MultipartFile) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/webhooks/{s}/{s}/messages/@original", .{ application_id, token });
        defer self.allocator.free(path);
        const res = try self.sendMultipart(.PATCH, path, payload_json, files);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn followUpMultipart(self: *Rest, application_id: []const u8, token: []const u8, payload_json: []const u8, files: []fetch_mod.MultipartFile) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/webhooks/{s}/{s}", .{ application_id, token });
        defer self.allocator.free(path);
        const res = try self.sendMultipart(.POST, path, payload_json, files);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn editOriginalInteractionResponse(self: *Rest, application_id: []const u8, token: []const u8, body: []const u8) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/webhooks/{s}/{s}/messages/@original", .{ application_id, token });
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn respondInteractionWithResponse(self: *Rest, interaction_id: []const u8, token: []const u8, body: []const u8) !std.json.Parsed(schema.InteractionCallbackResponse) {
        const path = try self.allocator.print("/interactions/{s}/{s}/callback?with_response=true", .{ interaction_id, token });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.InteractionCallbackResponse, self.allocator, res.status_code, res.body);
    }

    pub fn getOriginalInteractionResponse(self: *Rest, application_id: []const u8, token: []const u8) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/webhooks/{s}/{s}/messages/@original", .{ application_id, token });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn followUp(self: *Rest, application_id: []const u8, token: []const u8, body: []const u8) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/webhooks/{s}/{s}", .{ application_id, token });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn deleteInitialResponse(self: *Rest, application_id: []const u8, token: []const u8) !void {
        const path = try self.allocator.print("/webhooks/{s}/{s}/messages/@original", .{ application_id, token });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn deleteFollowUp(self: *Rest, application_id: []const u8, token: []const u8, message_id: []const u8) !void {
        const path = try self.allocator.print("/webhooks/{s}/{s}/messages/{s}", .{ application_id, token, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn createWebhook(self: *Rest, channel_id: []const u8, name: []const u8) !std.json.Parsed(schema.Webhook) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .name = name }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/webhooks", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Webhook, self.allocator, res.status_code, res.body);
    }

    pub fn fetchWebhook(self: *Rest, webhook_id: []const u8) !std.json.Parsed(schema.Webhook) {
        const path = try self.allocator.print("/webhooks/{s}", .{webhook_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Webhook, self.allocator, res.status_code, res.body);
    }

    pub fn fetchWebhookWithToken(self: *Rest, webhook_id: []const u8, token: []const u8) !std.json.Parsed(schema.Webhook) {
        const path = try self.allocator.print("/webhooks/{s}/{s}", .{ webhook_id, token });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Webhook, self.allocator, res.status_code, res.body);
    }

    pub fn editWebhookWithToken(self: *Rest, webhook_id: []const u8, token: []const u8, name: ?[]const u8, reason: ?[]const u8) !std.json.Parsed(schema.Webhook) {
        const body = if (name) |n|
            try std.json.Stringify.valueAlloc(self.allocator, .{ .name = n }, .{})
        else
            try self.allocator.dupe(u8, "{}");
        defer self.allocator.free(body);
        const path = try self.allocator.print("/webhooks/{s}/{s}", .{ webhook_id, token });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Webhook, self.allocator, res.status_code, res.body);
    }

    pub fn getFollowUpMessage(self: *Rest, application_id: []const u8, token: []const u8, message_id: []const u8) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/webhooks/{s}/{s}/messages/{s}", .{ application_id, token, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn editWebhook(self: *Rest, webhook_id: []const u8, name: ?[]const u8, reason: ?[]const u8) !std.json.Parsed(schema.Webhook) {
        const body = if (name) |n|
            try std.json.Stringify.valueAlloc(self.allocator, .{ .name = n }, .{})
        else
            try self.allocator.dupe(u8, "{}");
        defer self.allocator.free(body);
        const path = try self.allocator.print("/webhooks/{s}", .{webhook_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Webhook, self.allocator, res.status_code, res.body);
    }

    pub fn deleteWebhook(self: *Rest, webhook_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/webhooks/{s}", .{webhook_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn deleteWebhookWithToken(self: *Rest, webhook_id: []const u8, token: []const u8) !void {
        const path = try self.allocator.print("/webhooks/{s}/{s}", .{ webhook_id, token });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn executeWebhookGithub(self: *Rest, webhook_id: []const u8, token: []const u8, body: []const u8) !void {
        const path = try self.allocator.print("/webhooks/{s}/{s}/github", .{ webhook_id, token });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn executeWebhookSlack(self: *Rest, webhook_id: []const u8, token: []const u8, body: []const u8) !void {
        const path = try self.allocator.print("/webhooks/{s}/{s}/slack", .{ webhook_id, token });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn executeWebhook(self: *Rest, webhook_id: []const u8, token: []const u8, body: []const u8) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/webhooks/{s}/{s}?wait=true", .{ webhook_id, token });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn getWebhookMessage(self: *Rest, webhook_id: []const u8, token: []const u8, message_id: []const u8) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/webhooks/{s}/{s}/messages/{s}", .{ webhook_id, token, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn editWebhookMessage(self: *Rest, webhook_id: []const u8, token: []const u8, message_id: []const u8, body: []const u8) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/webhooks/{s}/{s}/messages/{s}", .{ webhook_id, token, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn deleteWebhookMessage(self: *Rest, webhook_id: []const u8, token: []const u8, message_id: []const u8) !void {
        const path = try self.allocator.print("/webhooks/{s}/{s}/messages/{s}", .{ webhook_id, token, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn getMessage(self: *Rest, channel_id: []const u8, message_id: []const u8) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/channels/{s}/messages/{s}", .{ channel_id, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn listMessages(self: *Rest, channel_id: []const u8, limit: u32) !std.json.Parsed([]schema.Message) {
        const path = try self.allocator.print("/channels/{s}/messages?limit={d}", .{ channel_id, limit });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn editMessage(self: *Rest, channel_id: []const u8, message_id: []const u8, content: []const u8) !std.json.Parsed(schema.Message) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .content = content }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/messages/{s}", .{ channel_id, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn deleteMessage(self: *Rest, channel_id: []const u8, message_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/channels/{s}/messages/{s}", .{ channel_id, message_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn deleteMessagesBulk(self: *Rest, channel_id: []const u8, message_ids: []const []const u8) !void {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .messages = message_ids }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/messages/bulk-delete", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn react(self: *Rest, channel_id: []const u8, message_id: []const u8, emoji: []const u8) !void {
        const encoded = try util.encodeEmoji(self.allocator, emoji);
        defer self.allocator.free(encoded);
        const path = try self.allocator.print("/channels/{s}/messages/{s}/reactions/{s}/@me", .{ channel_id, message_id, encoded });
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn unreact(self: *Rest, channel_id: []const u8, message_id: []const u8, emoji: []const u8) !void {
        const encoded = try util.encodeEmoji(self.allocator, emoji);
        defer self.allocator.free(encoded);
        const path = try self.allocator.print("/channels/{s}/messages/{s}/reactions/{s}/@me", .{ channel_id, message_id, encoded });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn deleteUserReaction(self: *Rest, channel_id: []const u8, message_id: []const u8, emoji: []const u8, user_id: []const u8) !void {
        const encoded = try util.encodeEmoji(self.allocator, emoji);
        defer self.allocator.free(encoded);
        const path = try self.allocator.print("/channels/{s}/messages/{s}/reactions/{s}/{s}", .{ channel_id, message_id, encoded, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn deleteAllReactions(self: *Rest, channel_id: []const u8, message_id: []const u8) !void {
        const path = try self.allocator.print("/channels/{s}/messages/{s}/reactions", .{ channel_id, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn deleteAllReactionsForEmoji(self: *Rest, channel_id: []const u8, message_id: []const u8, emoji: []const u8) !void {
        const encoded = try util.encodeEmoji(self.allocator, emoji);
        defer self.allocator.free(encoded);
        const path = try self.allocator.print("/channels/{s}/messages/{s}/reactions/{s}", .{ channel_id, message_id, encoded });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn listReactionUsers(self: *Rest, channel_id: []const u8, message_id: []const u8, emoji: []const u8, limit: u32) !std.json.Parsed([]schema.User) {
        const encoded = try util.encodeEmoji(self.allocator, emoji);
        defer self.allocator.free(encoded);
        const path = try self.allocator.print("/channels/{s}/messages/{s}/reactions/{s}?limit={d}", .{ channel_id, message_id, encoded, limit });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.User, self.allocator, res.status_code, res.body);
    }

    pub fn awaitUserReaction(self: *Rest, channel_id: []const u8, message_id: []const u8, emoji: []const u8, user_id: []const u8, timeout_ms: i64, poll_ms: i64) !bool {
        const start = util.nowMs(self.io);
        while (util.nowMs(self.io) - start < timeout_ms) {
            var users = try self.listReactionUsers(channel_id, message_id, emoji, 25);
            defer users.deinit();
            for (users.value) |u| {
                if (std.mem.eql(u8, u.id, user_id)) return true;
            }
            self.io.sleep(.{ .nanoseconds = @as(i96, poll_ms) * std.time.ns_per_ms }, .awake) catch {};
        }
        return false;
    }

    pub fn awaitMessage(self: *Rest, channel_id: []const u8, author_id: []const u8, after_id: []const u8, timeout_ms: i64, poll_ms: i64) !?std.json.Parsed(schema.Message) {
        const after = std.fmt.parseInt(u64, after_id, 10) catch 0;
        const start = util.nowMs(self.io);
        while (util.nowMs(self.io) - start < timeout_ms) {
            var list = try self.listMessages(channel_id, 10);
            defer list.deinit();
            var i = list.value.len;
            while (i > 0) {
                i -= 1;
                const m = list.value[i];
                const id = std.fmt.parseInt(u64, m.id, 10) catch continue;
                if (id > after and std.mem.eql(u8, m.author.id, author_id)) {
                    const msg = try self.getMessage(channel_id, m.id);
                    return msg;
                }
            }
            self.io.sleep(.{ .nanoseconds = @as(i96, poll_ms) * std.time.ns_per_ms }, .awake) catch {};
        }
        return null;
    }

    pub fn pinMessage(self: *Rest, channel_id: []const u8, message_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/channels/{s}/messages/pins/{s}", .{ channel_id, message_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PUT, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn unpinMessage(self: *Rest, channel_id: []const u8, message_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/channels/{s}/messages/pins/{s}", .{ channel_id, message_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn listPinnedMessages(self: *Rest, channel_id: []const u8, before: ?[]const u8, limit: u32) !std.json.Parsed(schema.PinsList) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        try out.writer.print("/channels/{s}/messages/pins?limit={d}", .{ channel_id, limit });
        if (before) |b| try out.writer.print("&before={s}", .{b});
        const path = try out.toOwnedSlice();
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.PinsList, self.allocator, res.status_code, res.body);
    }

    pub fn typing(self: *Rest, channel_id: []const u8) !void {
        const path = try self.allocator.print("/channels/{s}/typing", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn followAnnouncementChannel(self: *Rest, channel_id: []const u8, webhook_channel_id: []const u8, reason: ?[]const u8) !std.json.Parsed(schema.FollowedChannel) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .webhook_channel_id = webhook_channel_id }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/followers", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.POST, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.FollowedChannel, self.allocator, res.status_code, res.body);
    }

    pub fn addGroupDmRecipient(self: *Rest, channel_id: []const u8, user_id: []const u8, access_token: []const u8, nick: ?[]const u8) !std.json.Parsed(schema.Channel) {
        const body = if (nick) |n|
            try std.json.Stringify.valueAlloc(self.allocator, .{ .access_token = access_token, .nick = n }, .{})
        else
            try std.json.Stringify.valueAlloc(self.allocator, .{ .access_token = access_token }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/recipients/{s}", .{ channel_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Channel, self.allocator, res.status_code, res.body);
    }

    pub fn removeGroupDmRecipient(self: *Rest, channel_id: []const u8, user_id: []const u8) !void {
        const path = try self.allocator.print("/channels/{s}/recipients/{s}", .{ channel_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn getChannelMemberPermissions(self: *Rest, channel_id: []const u8, user_id: []const u8, implicit: ?bool) !std.json.Parsed(schema.PermissionsResponse) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        try out.writer.print("/channels/{s}/permissions/member/{s}", .{ channel_id, user_id });
        if (implicit) |v| try out.writer.print("?implicit={s}", .{if (v) "true" else "false"});
        const path = try out.toOwnedSlice();
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.PermissionsResponse, self.allocator, res.status_code, res.body);
    }

    pub fn getChannelRolePermissions(self: *Rest, channel_id: []const u8, role_id: []const u8, implicit: ?bool) !std.json.Parsed(schema.PermissionsResponse) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        try out.writer.print("/channels/{s}/permissions/role/{s}", .{ channel_id, role_id });
        if (implicit) |v| try out.writer.print("?implicit={s}", .{if (v) "true" else "false"});
        const path = try out.toOwnedSlice();
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.PermissionsResponse, self.allocator, res.status_code, res.body);
    }

    pub fn fetchJoinedPrivateArchivedThreads(self: *Rest, channel_id: []const u8, before: ?[]const u8, limit: u32) !std.json.Parsed(schema.ThreadListActive) {
        const path = if (before) |b|
            try self.allocator.print("/channels/{s}/users/@me/threads/archived/private?before={s}&limit={d}", .{ channel_id, b, limit })
        else
            try self.allocator.print("/channels/{s}/users/@me/threads/archived/private?limit={d}", .{ channel_id, limit });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ThreadListActive, self.allocator, res.status_code, res.body);
    }

    pub fn crosspost(self: *Rest, channel_id: []const u8, message_id: []const u8) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/channels/{s}/messages/{s}/crosspost", .{ channel_id, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn createPollMessage(self: *Rest, channel_id: []const u8, create: schema.PollCreate) !std.json.Parsed(schema.Message) {
        const body = try poll_mod.createBody(self.allocator, create);
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/messages", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn endPoll(self: *Rest, channel_id: []const u8, message_id: []const u8) !std.json.Parsed(schema.Message) {
        const path = try self.allocator.print("/channels/{s}/polls/{s}/expire", .{ channel_id, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Message, self.allocator, res.status_code, res.body);
    }

    pub fn fetchPollAnswerVoters(self: *Rest, channel_id: []const u8, message_id: []const u8, answer_id: u64, after: ?[]const u8, limit: u32) !std.json.Parsed(schema.PollAnswerVoters) {
        const path = if (after) |a|
            try self.allocator.print("/channels/{s}/polls/{s}/answers/{d}?after={s}&limit={d}", .{ channel_id, message_id, answer_id, a, limit })
        else
            try self.allocator.print("/channels/{s}/polls/{s}/answers/{d}?limit={d}", .{ channel_id, message_id, answer_id, limit });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.PollAnswerVoters, self.allocator, res.status_code, res.body);
    }

    pub fn getChannel(self: *Rest, channel_id: []const u8) !std.json.Parsed(schema.Channel) {
        const path = try self.allocator.print("/channels/{s}", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Channel, self.allocator, res.status_code, res.body);
    }

    pub fn createGuildChannel(self: *Rest, guild_id: []const u8, name: []const u8, kind: schema.ChannelType) !std.json.Parsed(schema.Channel) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .name = name, .type = @backingInt(kind) }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/channels", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Channel, self.allocator, res.status_code, res.body);
    }

    pub fn editChannel(self: *Rest, channel_id: []const u8, name: ?[]const u8, topic: ?[]const u8, reason: ?[]const u8) !std.json.Parsed(schema.Channel) {
        const body = if (name) |n|
            if (topic) |t|
                try std.json.Stringify.valueAlloc(self.allocator, .{ .name = n, .topic = t }, .{})
            else
                try std.json.Stringify.valueAlloc(self.allocator, .{ .name = n }, .{})
        else if (topic) |t|
            try std.json.Stringify.valueAlloc(self.allocator, .{ .topic = t }, .{})
        else
            try self.allocator.dupe(u8, "{}");
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Channel, self.allocator, res.status_code, res.body);
    }

    pub fn deleteChannel(self: *Rest, channel_id: []const u8, reason: ?[]const u8) !std.json.Parsed(schema.Channel) {
        const path = try self.allocator.print("/channels/{s}", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Channel, self.allocator, res.status_code, res.body);
    }

    fn optStr(comptime O: type, options: O, comptime name: []const u8) ?[]const u8 {
        if (@hasField(O, name)) return @field(options, name);
        return null;
    }

    fn optU32(comptime O: type, options: O, comptime name: []const u8) ?u32 {
        if (@hasField(O, name)) return @field(options, name);
        return null;
    }

    fn optBool(comptime O: type, options: O, comptime name: []const u8) ?bool {
        if (@hasField(O, name)) return @field(options, name);
        return null;
    }

    pub fn isString(comptime T: type) bool {
        const info = @typeInfo(T);
        return switch (info) {
            .pointer => |p| switch (p.size) {
                .slice => p.child == u8,
                .one => switch (@typeInfo(p.child)) {
                    .array => |a| a.child == u8,
                    else => false,
                },
                else => false,
            },
            .array => |a| a.child == u8,
            else => false,
        };
    }

    pub fn parsePermissionValue(val: anytype) u64 {
        const T = @TypeOf(val);
        if (T == u64 or T == comptime_int) {
            return @as(u64, @intCast(val));
        }
        if (comptime isString(T)) {
            const str: []const u8 = if (@typeInfo(T) == .array) &val else val;
            return std.fmt.parseInt(u64, str, 10) catch 0;
        }
        const info = @typeInfo(T);
        switch (info) {
            .optional => {
                if (val) |unwrapped| {
                    return parsePermissionValue(unwrapped);
                } else {
                    return 0;
                }
            },
            .pointer => |p| switch (p.size) {
                .slice => {
                    var bits: u64 = 0;
                    for (val) |item| {
                        bits |= parsePermissionValue(item);
                    }
                    return bits;
                },
                .one => return parsePermissionValue(val.*),
                else => return 0,
            },
            .array => {
                var bits: u64 = 0;
                for (val) |item| {
                    bits |= parsePermissionValue(item);
                }
                return bits;
            },
            .@"struct" => {
                if (info.@"struct".is_tuple) {
                    var bits: u64 = 0;
                    inline for (info.@"struct".field_names) |field_name| {
                        bits |= parsePermissionValue(@field(val, field_name));
                    }
                    return bits;
                }
                return 0;
            },
            .@"enum" => {
                return @backingInt(val);
            },
            else => return 0,
        }
    }

    pub fn writeOverwriteItem(jw: anytype, item: anytype) !void {
        const IT = @TypeOf(item);
        try jw.beginObject();

        if (@hasField(IT, "id")) {
            const id_val = item.id;
            const IdT = @TypeOf(id_val);
            try jw.objectField("id");
            if (IdT == u64 or IdT == comptime_int) {
                var buf: [32]u8 = undefined;
                const str = try std.fmt.bufPrint(&buf, "{d}", .{id_val});
                try jw.write(str);
            } else if (comptime isString(IdT)) {
                const str: []const u8 = if (@typeInfo(IdT) == .array) &id_val else id_val;
                try jw.write(str);
            } else {
                try jw.write(id_val);
            }
        }

        const item_type: u8 = if (@hasField(IT, "kind")) blk: {
            const K = @TypeOf(item.kind);
            break :blk if (K == schema.OverwriteType) @backingInt(item.kind) else @as(u8, @intCast(item.kind));
        } else if (@hasField(IT, "type")) blk: {
            const TP = @TypeOf(item.type);
            break :blk if (TP == schema.OverwriteType) @backingInt(item.type) else @as(u8, @intCast(item.type));
        } else 0;
        try jw.objectField("type");
        try jw.write(item_type);

        var allow_buf: [32]u8 = undefined;
        const allow_str: []const u8 = if (@hasField(IT, "allow")) blk: {
            const AT = @TypeOf(item.allow);
            if (comptime isString(AT)) {
                break :blk if (@typeInfo(AT) == .array) &item.allow else item.allow;
            }
            const bits = parsePermissionValue(item.allow);
            break :blk std.fmt.bufPrint(&allow_buf, "{d}", .{bits}) catch "0";
        } else "0";
        try jw.objectField("allow");
        try jw.write(allow_str);

        var deny_buf: [32]u8 = undefined;
        const deny_str: []const u8 = if (@hasField(IT, "deny")) blk: {
            const DT = @TypeOf(item.deny);
            if (comptime isString(DT)) {
                break :blk if (@typeInfo(DT) == .array) &item.deny else item.deny;
            }
            const bits = parsePermissionValue(item.deny);
            break :blk std.fmt.bufPrint(&deny_buf, "{d}", .{bits}) catch "0";
        } else "0";
        try jw.objectField("deny");
        try jw.write(deny_str);

        try jw.endObject();
    }

    pub fn writePermissionOverwrites(jw: anytype, overwrites: anytype) !void {
        try jw.beginArray();
        const OT = @TypeOf(overwrites);
        const info = @typeInfo(OT);
        switch (info) {
            .pointer => |p| switch (p.size) {
                .slice => {
                    for (overwrites) |item| {
                        try writeOverwriteItem(jw, item);
                    }
                },
                .one => {
                    const child_info = @typeInfo(p.child);
                    if (child_info == .array) {
                        for (overwrites.*) |item| {
                            try writeOverwriteItem(jw, item);
                        }
                    } else if (child_info == .@"struct" and child_info.@"struct".is_tuple) {
                        inline for (child_info.@"struct".field_names) |field_name| {
                            try writeOverwriteItem(jw, @field(overwrites.*, field_name));
                        }
                    } else {
                        try writeOverwriteItem(jw, overwrites.*);
                    }
                },
                else => {},
            },
            .array => {
                for (overwrites) |item| {
                    try writeOverwriteItem(jw, item);
                }
            },
            .@"struct" => {
                if (info.@"struct".is_tuple) {
                    inline for (info.@"struct".field_names) |field_name| {
                        try writeOverwriteItem(jw, @field(overwrites, field_name));
                    }
                } else {
                    try writeOverwriteItem(jw, overwrites);
                }
            },
            else => {},
        }
        try jw.endArray();
    }

    pub fn parseChannelType(val: anytype) schema.ChannelType {
        const T = @TypeOf(val);
        if (T == schema.ChannelType) {
            return val;
        }
        const info = @typeInfo(T);
        if (info == .enum_literal) {
            const tag_name = @tagName(val);
            if (@hasDecl(schema.ChannelType, tag_name)) {
                return @field(schema.ChannelType, tag_name);
            }
            if (std.meta.stringToEnum(schema.ChannelType, tag_name)) |matched| {
                return matched;
            }
            return .GuildText;
        }
        if (info == .int or info == .comptime_int) {
            return @fromBackingInt(std.math.cast(u8, val) orelse return .GuildText);
        }
        if (info == .@"enum") {
            return @fromBackingInt(std.math.cast(u8, @backingInt(val)) orelse return .GuildText);
        }
        return .GuildText;
    }

    pub fn createChannel(self: *Rest, guild_id: []const u8, options: anytype) !std.json.Parsed(schema.Channel) {
        const O = @TypeOf(options);
        const name = optStr(O, options, "name") orelse return error.InvalidChannelOptions;
        if (name.len == 0) return error.InvalidChannelOptions;
        const kind: schema.ChannelType = if (@hasField(O, "type"))
            parseChannelType(options.type)
        else if (@hasField(O, "kind"))
            parseChannelType(options.kind)
        else
            .GuildText;
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(name);
        try jw.objectField("type");
        try jw.write(@backingInt(kind));
        if (optStr(O, options, "topic")) |v| {
            try jw.objectField("topic");
            try jw.write(v);
        }
        if (optBool(O, options, "nsfw")) |v| {
            try jw.objectField("nsfw");
            try jw.write(v);
        }
        if (optStr(O, options, "parent_id") orelse optStr(O, options, "parentId") orelse optStr(O, options, "parent")) |v| {
            try jw.objectField("parent_id");
            try jw.write(v);
        }
        if (optU32(O, options, "user_limit") orelse optU32(O, options, "userLimit")) |v| {
            try jw.objectField("user_limit");
            try jw.write(v);
        }
        if (optU32(O, options, "bitrate")) |v| {
            try jw.objectField("bitrate");
            try jw.write(v);
        }
        if (optU32(O, options, "rate_limit_per_user") orelse optU32(O, options, "rateLimitPerUser")) |v| {
            try jw.objectField("rate_limit_per_user");
            try jw.write(v);
        }
        if (@hasField(O, "permission_overwrites")) {
            try jw.objectField("permission_overwrites");
            try writePermissionOverwrites(&jw, options.permission_overwrites);
        } else if (@hasField(O, "permissionOverwrites")) {
            try jw.objectField("permission_overwrites");
            try writePermissionOverwrites(&jw, options.permissionOverwrites);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/channels", .{guild_id});
        defer self.allocator.free(path);
        const audit_reason = optStr(O, options, "reason");
        const res = try self.requestFull(.POST, path, body, "application/json", audit_reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Channel, self.allocator, res.status_code, res.body);
    }

    fn editChannelFullBody(allocator: std.mem.Allocator, options: anytype) ![]u8 {
        const O = @TypeOf(options);
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (optStr(O, options, "name")) |v| {
            try jw.objectField("name");
            try jw.write(v);
        }
        if (optStr(O, options, "topic")) |v| {
            try jw.objectField("topic");
            try jw.write(v);
        }
        if (optBool(O, options, "nsfw")) |v| {
            try jw.objectField("nsfw");
            try jw.write(v);
        }
        if (optStr(O, options, "parent_id") orelse optStr(O, options, "parentId") orelse optStr(O, options, "parent")) |v| {
            try jw.objectField("parent_id");
            try jw.write(v);
        }
        if (optU32(O, options, "user_limit") orelse optU32(O, options, "userLimit")) |v| {
            try jw.objectField("user_limit");
            try jw.write(v);
        }
        if (optU32(O, options, "bitrate")) |v| {
            try jw.objectField("bitrate");
            try jw.write(v);
        }
        if (optU32(O, options, "rate_limit_per_user") orelse optU32(O, options, "rateLimitPerUser")) |v| {
            try jw.objectField("rate_limit_per_user");
            try jw.write(v);
        }
        if (@hasField(O, "permission_overwrites")) {
            try jw.objectField("permission_overwrites");
            try writePermissionOverwrites(&jw, options.permission_overwrites);
        } else if (@hasField(O, "permissionOverwrites")) {
            try jw.objectField("permission_overwrites");
            try writePermissionOverwrites(&jw, options.permissionOverwrites);
        }
        try jw.endObject();
        return out.toOwnedSlice();
    }

    pub fn editChannelFull(self: *Rest, channel_id: []const u8, options: anytype, reason: ?[]const u8) !std.json.Parsed(schema.Channel) {
        const O = @TypeOf(options);
        const body = try editChannelFullBody(self.allocator, options);
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}", .{channel_id});
        defer self.allocator.free(path);
        const audit_reason = reason orelse optStr(O, options, "reason");
        const res = try self.requestFull(.PATCH, path, body, "application/json", audit_reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Channel, self.allocator, res.status_code, res.body);
    }

    pub fn editChannelFullVoid(self: *Rest, channel_id: []const u8, options: anytype, reason: ?[]const u8) !void {
        const O = @TypeOf(options);
        const body = try editChannelFullBody(self.allocator, options);
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}", .{channel_id});
        defer self.allocator.free(path);
        const audit_reason = reason orelse optStr(O, options, "reason");
        const res = try self.requestFull(.PATCH, path, body, "application/json", audit_reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn setChannelPermissions(self: *Rest, channel_id: []const u8, overwrites: anytype, reason: ?[]const u8) !std.json.Parsed(schema.Channel) {
        return self.editChannelFull(channel_id, .{ .permission_overwrites = overwrites }, reason);
    }

    pub fn listGuildChannels(self: *Rest, guild_id: []const u8) !std.json.Parsed([]schema.Channel) {
        const path = try self.allocator.print("/guilds/{s}/channels", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Channel, self.allocator, res.status_code, res.body);
    }

    pub fn createInvite(self: *Rest, channel_id: []const u8, max_age: u32, max_uses: u32) !std.json.Parsed(schema.Invite) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .max_age = max_age, .max_uses = max_uses }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/invites", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Invite, self.allocator, res.status_code, res.body);
    }

    pub fn fetchInvites(self: *Rest, channel_id: []const u8) !std.json.Parsed([]schema.Invite) {
        const path = try self.allocator.print("/channels/{s}/invites", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Invite, self.allocator, res.status_code, res.body);
    }

    pub fn fetchGuildInvites(self: *Rest, guild_id: []const u8) !std.json.Parsed([]schema.Invite) {
        const path = try self.allocator.print("/guilds/{s}/invites", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Invite, self.allocator, res.status_code, res.body);
    }

    pub fn deleteInvite(self: *Rest, code: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/invites/{s}", .{code});
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn startThreadFromMessage(self: *Rest, channel_id: []const u8, message_id: []const u8, name: []const u8, auto_archive_minutes: u32) !std.json.Parsed(schema.Channel) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .name = name, .auto_archive_duration = auto_archive_minutes }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/messages/{s}/threads", .{ channel_id, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Channel, self.allocator, res.status_code, res.body);
    }

    pub fn startThread(self: *Rest, channel_id: []const u8, name: []const u8, kind: schema.ChannelType, auto_archive_minutes: u32) !std.json.Parsed(schema.Channel) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .name = name, .type = @backingInt(kind), .auto_archive_duration = auto_archive_minutes }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/threads", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Channel, self.allocator, res.status_code, res.body);
    }

    pub fn joinThread(self: *Rest, channel_id: []const u8) !void {
        const path = try self.allocator.print("/channels/{s}/thread-members/@me", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn leaveThread(self: *Rest, channel_id: []const u8) !void {
        const path = try self.allocator.print("/channels/{s}/thread-members/@me", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn addThreadMember(self: *Rest, channel_id: []const u8, user_id: []const u8) !void {
        const path = try self.allocator.print("/channels/{s}/thread-members/{s}", .{ channel_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn removeThreadMember(self: *Rest, channel_id: []const u8, user_id: []const u8) !void {
        const path = try self.allocator.print("/channels/{s}/thread-members/{s}", .{ channel_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn getThreadMember(self: *Rest, channel_id: []const u8, user_id: []const u8, with_member: bool) !std.json.Parsed(schema.ThreadMember) {
        const path = if (with_member)
            try self.allocator.print("/channels/{s}/thread-members/{s}?with_member=true", .{ channel_id, user_id })
        else
            try self.allocator.print("/channels/{s}/thread-members/{s}", .{ channel_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ThreadMember, self.allocator, res.status_code, res.body);
    }

    pub fn listThreadMembers(self: *Rest, channel_id: []const u8, limit: u32, with_member: bool) !std.json.Parsed([]schema.ThreadMember) {
        const path = if (limit > 0)
            try self.allocator.print("/channels/{s}/thread-members?limit={d}&with_member={}", .{ channel_id, limit, with_member })
        else
            try self.allocator.print("/channels/{s}/thread-members", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.ThreadMember, self.allocator, res.status_code, res.body);
    }

    pub fn setThreadArchived(self: *Rest, channel_id: []const u8, archived: bool) !std.json.Parsed(schema.Channel) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .archived = archived }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Channel, self.allocator, res.status_code, res.body);
    }

    pub fn fetchActiveThreads(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.ThreadListActive) {
        const path = try self.allocator.print("/guilds/{s}/threads/active", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ThreadListActive, self.allocator, res.status_code, res.body);
    }

    pub fn getGuild(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.Guild) {
        const path = try self.allocator.print("/guilds/{s}", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Guild, self.allocator, res.status_code, res.body);
    }

    pub fn listGuilds(self: *Rest, limit: u32) !std.json.Parsed([]schema.Guild) {
        const path = try self.allocator.print("/users/@me/guilds?limit={d}", .{limit});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Guild, self.allocator, res.status_code, res.body);
    }

    pub fn leaveGuild(self: *Rest, guild_id: []const u8) !void {
        const path = try self.allocator.print("/users/@me/guilds/{s}", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn fetchAuditLog(self: *Rest, guild_id: []const u8, limit: u32, action_type: ?u64, user_id: ?[]const u8) !std.json.Parsed(schema.AuditLog) {
        var path_buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&path_buf);
        try w.print("/guilds/{s}/audit-logs?limit={d}", .{ guild_id, limit });
        if (action_type) |a| try w.print("&action_type={d}", .{a});
        if (user_id) |u| try w.print("&user_id={s}", .{u});
        const path = w.buffered();
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.AuditLog, self.allocator, res.status_code, res.body);
    }

    pub fn getOnboarding(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.Onboarding) {
        const path = try self.allocator.print("/guilds/{s}/onboarding", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Onboarding, self.allocator, res.status_code, res.body);
    }

    pub fn editOnboarding(self: *Rest, guild_id: []const u8, enabled: ?bool, default_channel_ids: ?[]const []const u8) !std.json.Parsed(schema.Onboarding) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (enabled) |e| {
            try jw.objectField("enabled");
            try jw.write(e);
        }
        if (default_channel_ids) |ids| {
            try jw.objectField("default_channel_ids");
            try jw.write(ids);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/onboarding", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Onboarding, self.allocator, res.status_code, res.body);
    }

    pub fn fetchTemplates(self: *Rest, guild_id: []const u8) !std.json.Parsed([]schema.Template) {
        const path = try self.allocator.print("/guilds/{s}/templates", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Template, self.allocator, res.status_code, res.body);
    }

    pub fn createTemplate(self: *Rest, guild_id: []const u8, name: []const u8, description: ?[]const u8) !std.json.Parsed(schema.Template) {
        const body = if (description) |d|
            try std.json.Stringify.valueAlloc(self.allocator, .{ .name = name, .description = d }, .{})
        else
            try std.json.Stringify.valueAlloc(self.allocator, .{ .name = name }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/templates", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Template, self.allocator, res.status_code, res.body);
    }

    pub fn getGuildTemplate(self: *Rest, code: []const u8) !std.json.Parsed(schema.Template) {
        const path = try self.allocator.print("/guilds/templates/{s}", .{code});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Template, self.allocator, res.status_code, res.body);
    }

    pub fn syncGuildTemplate(self: *Rest, guild_id: []const u8, code: []const u8) !std.json.Parsed(schema.Template) {
        const path = try self.allocator.print("/guilds/{s}/templates/{s}", .{ guild_id, code });
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Template, self.allocator, res.status_code, res.body);
    }

    pub fn editGuildTemplate(self: *Rest, guild_id: []const u8, code: []const u8, name: ?[]const u8, description: ?[]const u8, reason: ?[]const u8) !std.json.Parsed(schema.Template) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (name) |n| {
            try jw.objectField("name");
            try jw.write(n);
        }
        if (description) |d| {
            try jw.objectField("description");
            try jw.write(d);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/templates/{s}", .{ guild_id, code });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Template, self.allocator, res.status_code, res.body);
    }

    pub fn deleteGuildTemplate(self: *Rest, guild_id: []const u8, code: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/templates/{s}", .{ guild_id, code });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn editGuild(self: *Rest, guild_id: []const u8, options: anytype) !std.json.Parsed(schema.Guild) {
        const O = @TypeOf(options);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (optStr(O, options, "name")) |v| {
            try jw.objectField("name");
            try jw.write(v);
        }
        if (optStr(O, options, "description")) |v| {
            try jw.objectField("description");
            try jw.write(v);
        }
        if (optStr(O, options, "icon")) |v| {
            try jw.objectField("icon");
            try jw.write(v);
        }
        if (optStr(O, options, "banner")) |v| {
            try jw.objectField("banner");
            try jw.write(v);
        }
        if (optStr(O, options, "splash")) |v| {
            try jw.objectField("splash");
            try jw.write(v);
        }
        if (optU32(O, options, "verification_level")) |v| {
            try jw.objectField("verification_level");
            try jw.write(v);
        }
        if (optStr(O, options, "afk_channel_id")) |v| {
            try jw.objectField("afk_channel_id");
            try jw.write(v);
        }
        if (optU32(O, options, "afk_timeout")) |v| {
            try jw.objectField("afk_timeout");
            try jw.write(v);
        }
        if (optStr(O, options, "owner_id")) |v| {
            try jw.objectField("owner_id");
            try jw.write(v);
        }
        if (optStr(O, options, "preferred_locale")) |v| {
            try jw.objectField("preferred_locale");
            try jw.write(v);
        }
        if (optStr(O, options, "system_channel_id")) |v| {
            try jw.objectField("system_channel_id");
            try jw.write(v);
        }
        if (optStr(O, options, "rules_channel_id")) |v| {
            try jw.objectField("rules_channel_id");
            try jw.write(v);
        }
        if (optStr(O, options, "public_updates_channel_id")) |v| {
            try jw.objectField("public_updates_channel_id");
            try jw.write(v);
        }
        if (optU32(O, options, "explicit_content_filter")) |v| {
            try jw.objectField("explicit_content_filter");
            try jw.write(v);
        }
        if (optU32(O, options, "default_message_notifications")) |v| {
            try jw.objectField("default_message_notifications");
            try jw.write(v);
        }
        if (optBool(O, options, "premium_progress_bar_enabled")) |v| {
            try jw.objectField("premium_progress_bar_enabled");
            try jw.write(v);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const reason: ?[]const u8 = if (@hasField(O, "reason")) options.reason else null;
        const path = try self.allocator.print("/guilds/{s}", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Guild, self.allocator, res.status_code, res.body);
    }

    pub fn getMember(self: *Rest, guild_id: []const u8, user_id: []const u8) !std.json.Parsed(schema.GuildMember) {
        const path = try self.allocator.print("/guilds/{s}/members/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn listMembers(self: *Rest, guild_id: []const u8, limit: u32, after: ?[]const u8) !std.json.Parsed([]schema.GuildMember) {
        const path = if (after) |a|
            try self.allocator.print("/guilds/{s}/members?limit={d}&after={s}", .{ guild_id, limit, a })
        else
            try self.allocator.print("/guilds/{s}/members?limit={d}", .{ guild_id, limit });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn editMemberNick(self: *Rest, guild_id: []const u8, user_id: []const u8, nick: ?[]const u8, reason: ?[]const u8) !std.json.Parsed(schema.GuildMember) {
        const body = if (nick) |n|
            try std.json.Stringify.valueAlloc(self.allocator, .{ .nick = n }, .{})
        else
            try std.json.Stringify.valueAlloc(self.allocator, .{ .nick = @as(?[]const u8, null) }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/members/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn editMemberRoles(self: *Rest, guild_id: []const u8, user_id: []const u8, roles: []const []const u8, reason: ?[]const u8) !std.json.Parsed(schema.GuildMember) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .roles = roles }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/members/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn timeoutMember(self: *Rest, guild_id: []const u8, user_id: []const u8, disabled_until: ?[]const u8, reason: ?[]const u8) !std.json.Parsed(schema.GuildMember) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .communication_disabled_until = disabled_until }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/members/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn timeoutMemberDuration(self: *Rest, guild_id: []const u8, user_id: []const u8, duration_seconds: u32, reason: ?[]const u8) !std.json.Parsed(schema.GuildMember) {
        var buf: [32]u8 = undefined;
        const real_now = util.realNowSec(self.io);
        const iso = formatters.formatIso8601(real_now + duration_seconds, &buf);
        return self.timeoutMember(guild_id, user_id, iso, reason);
    }

    pub fn setMemberMute(self: *Rest, guild_id: []const u8, user_id: []const u8, mute: bool, reason: ?[]const u8) !std.json.Parsed(schema.GuildMember) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .mute = mute }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/members/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn setMemberDeaf(self: *Rest, guild_id: []const u8, user_id: []const u8, deaf: bool, reason: ?[]const u8) !std.json.Parsed(schema.GuildMember) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .deaf = deaf }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/members/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn moveMember(self: *Rest, guild_id: []const u8, user_id: []const u8, channel_id: ?[]const u8, reason: ?[]const u8) !std.json.Parsed(schema.GuildMember) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .channel_id = channel_id }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/members/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn disconnectMember(self: *Rest, guild_id: []const u8, user_id: []const u8, reason: ?[]const u8) !std.json.Parsed(schema.GuildMember) {
        return self.moveMember(guild_id, user_id, null, reason);
    }

    pub fn addRole(self: *Rest, guild_id: []const u8, user_id: []const u8, role_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/members/{s}/roles/{s}", .{ guild_id, user_id, role_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PUT, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn removeRole(self: *Rest, guild_id: []const u8, user_id: []const u8, role_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/members/{s}/roles/{s}", .{ guild_id, user_id, role_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn kick(self: *Rest, guild_id: []const u8, user_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/members/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn ban(self: *Rest, guild_id: []const u8, user_id: []const u8, delete_message_seconds: u32, reason: ?[]const u8) !void {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .delete_message_seconds = delete_message_seconds }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/bans/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PUT, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn unban(self: *Rest, guild_id: []const u8, user_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/bans/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn getBan(self: *Rest, guild_id: []const u8, user_id: []const u8) !std.json.Parsed(schema.BanEntry) {
        const path = try self.allocator.print("/guilds/{s}/bans/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.BanEntry, self.allocator, res.status_code, res.body);
    }

    pub fn getGuildPreview(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.GuildPreview) {
        const path = try self.allocator.print("/guilds/{s}/preview", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildPreview, self.allocator, res.status_code, res.body);
    }

    pub fn listBans(self: *Rest, guild_id: []const u8, limit: u32, before: ?[]const u8, after: ?[]const u8) !std.json.Parsed([]schema.BanEntry) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        try out.writer.print("/guilds/{s}/bans?limit={d}", .{ guild_id, limit });
        if (before) |b| try out.writer.print("&before={s}", .{b});
        if (after) |a| try out.writer.print("&after={s}", .{a});
        const path = try out.toOwnedSlice();
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.BanEntry, self.allocator, res.status_code, res.body);
    }

    pub fn getRoleMemberCounts(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.RoleMemberCounts) {
        const path = try self.allocator.print("/guilds/{s}/roles/member-counts", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.RoleMemberCounts, self.allocator, res.status_code, res.body);
    }

    pub fn listGuildVoiceRegions(self: *Rest, guild_id: []const u8) !std.json.Parsed([]schema.VoiceRegion) {
        const path = try self.allocator.print("/guilds/{s}/regions", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.VoiceRegion, self.allocator, res.status_code, res.body);
    }

    pub fn listVoiceRegions(self: *Rest) !std.json.Parsed([]schema.VoiceRegion) {
        const res = try self.request(.GET, "/voice/regions", null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.VoiceRegion, self.allocator, res.status_code, res.body);
    }

    pub fn listIntegrations(self: *Rest, guild_id: []const u8) !std.json.Parsed([]schema.Integration) {
        const path = try self.allocator.print("/guilds/{s}/integrations", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Integration, self.allocator, res.status_code, res.body);
    }

    pub fn deleteIntegration(self: *Rest, guild_id: []const u8, integration_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/integrations/{s}", .{ guild_id, integration_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn modifyIncidentActions(self: *Rest, guild_id: []const u8, invites_disabled_until: ?[]const u8, dms_disabled_until: ?[]const u8) !std.json.Parsed(schema.IncidentsData) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{
            .invites_disabled_until = invites_disabled_until,
            .dms_disabled_until = dms_disabled_until,
        }, .{ .emit_null_optional_fields = true });
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/incident-actions", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.IncidentsData, self.allocator, res.status_code, res.body);
    }

    pub fn getGuildMemberPermissions(self: *Rest, guild_id: []const u8, user_id: []const u8) !std.json.Parsed(schema.PermissionsResponse) {
        const path = try self.allocator.print("/guilds/{s}/permissions/member/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.PermissionsResponse, self.allocator, res.status_code, res.body);
    }

    pub fn getGuildRolePermissions(self: *Rest, guild_id: []const u8, role_id: []const u8) !std.json.Parsed(schema.PermissionsResponse) {
        const path = try self.allocator.print("/guilds/{s}/permissions/role/{s}", .{ guild_id, role_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.PermissionsResponse, self.allocator, res.status_code, res.body);
    }

    pub fn getCurrentUserVoiceState(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.VoiceState) {
        const path = try self.allocator.print("/guilds/{s}/voice-states/@me", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.VoiceState, self.allocator, res.status_code, res.body);
    }

    pub fn getUserVoiceState(self: *Rest, guild_id: []const u8, user_id: []const u8) !std.json.Parsed(schema.VoiceState) {
        const path = try self.allocator.print("/guilds/{s}/voice-states/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.VoiceState, self.allocator, res.status_code, res.body);
    }

    pub fn modifyCurrentUserVoiceState(self: *Rest, guild_id: []const u8, channel_id: ?[]const u8, suppress: ?bool, request_to_speak_timestamp: ?[]const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (channel_id) |c| {
            try jw.objectField("channel_id");
            try jw.write(c);
        }
        if (suppress) |s| {
            try jw.objectField("suppress");
            try jw.write(s);
        }
        if (request_to_speak_timestamp) |t| {
            try jw.objectField("request_to_speak_timestamp");
            try jw.write(t);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/voice-states/@me", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn modifyUserVoiceState(self: *Rest, guild_id: []const u8, user_id: []const u8, channel_id: ?[]const u8, suppress: ?bool) !void {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (channel_id) |c| {
            try jw.objectField("channel_id");
            try jw.write(c);
        }
        if (suppress) |s| {
            try jw.objectField("suppress");
            try jw.write(s);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/voice-states/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn fetchWidgetImage(self: *Rest, guild_id: []const u8) ![]u8 {
        const path = try self.allocator.print("/guilds/{s}/widget.png", .{guild_id});
        defer self.allocator.free(path);
        var res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        const body = res.body;
        res.body = &.{};
        return body;
    }

    pub fn searchGuildMessages(self: *Rest, guild_id: []const u8, options: anytype) !std.json.Parsed(schema.MessageSearchResult) {
        const O = @TypeOf(options);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        try out.writer.print("/guilds/{s}/messages/search", .{guild_id});
        var sep: u8 = '?';
        const appendStr = struct {
            fn f(w: *std.Io.Writer, s: *u8, name: []const u8, value: []const u8) !void {
                try w.print("{c}{s}={s}", .{ s.*, name, value });
                s.* = '&';
            }
        }.f;
        if (optU32(O, options, "limit")) |v| try out.writer.print("{c}limit={d}", .{ sep, v });
        if (optU32(O, options, "limit")) |_| sep = '&';
        if (optU32(O, options, "offset")) |v| {
            try out.writer.print("{c}offset={d}", .{ sep, v });
            sep = '&';
        }
        if (optStr(O, options, "content")) |v| try appendStr(&out.writer, &sep, "content", v);
        if (optStr(O, options, "max_id")) |v| try appendStr(&out.writer, &sep, "max_id", v);
        if (optStr(O, options, "min_id")) |v| try appendStr(&out.writer, &sep, "min_id", v);
        if (optStr(O, options, "sort_by")) |v| try appendStr(&out.writer, &sep, "sort_by", v);
        if (optStr(O, options, "sort_order")) |v| try appendStr(&out.writer, &sep, "sort_order", v);
        if (optBool(O, options, "include_nsfw")) |v| try appendStr(&out.writer, &sep, "include_nsfw", if (v) "true" else "false");
        if (optBool(O, options, "pinned")) |v| try appendStr(&out.writer, &sep, "pinned", if (v) "true" else "false");
        if (optBool(O, options, "mention_everyone")) |v| try appendStr(&out.writer, &sep, "mention_everyone", if (v) "true" else "false");
        const list_fields = [_][]const u8{ "channel_id", "author_id", "author_type", "mentions", "mentions_role_id", "replied_to_user_id", "replied_to_message_id", "has", "embed_type", "embed_provider", "link_hostname", "attachment_filename", "attachment_extension" };
        inline for (list_fields) |field_name| {
            if (@hasField(O, field_name)) {
                for (@field(options, field_name)) |item| {
                    try appendStr(&out.writer, &sep, field_name, item);
                }
            }
        }
        const path = try out.toOwnedSlice();
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.MessageSearchResult, self.allocator, res.status_code, res.body);
    }

    pub fn getRole(self: *Rest, guild_id: []const u8, role_id: []const u8) !std.json.Parsed(schema.Role) {
        const path = try self.allocator.print("/guilds/{s}/roles/{s}", .{ guild_id, role_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Role, self.allocator, res.status_code, res.body);
    }

    pub fn addGuildMember(self: *Rest, guild_id: []const u8, user_id: []const u8, access_token: []const u8, nick: ?[]const u8, roles: []const []const u8, mute: bool, deaf: bool) !?std.json.Parsed(schema.GuildMember) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("access_token");
        try jw.write(access_token);
        if (nick) |n| {
            try jw.objectField("nick");
            try jw.write(n);
        }
        if (roles.len > 0) {
            try jw.objectField("roles");
            try jw.beginArray();
            for (roles) |r| try jw.write(r);
            try jw.endArray();
        }
        try jw.objectField("mute");
        try jw.write(mute);
        try jw.objectField("deaf");
        try jw.write(deaf);
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/members/{s}", .{ guild_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        if (res.status == .no_content) return null;
        return parseBody(schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn listRoles(self: *Rest, guild_id: []const u8) !std.json.Parsed([]schema.Role) {
        const path = try self.allocator.print("/guilds/{s}/roles", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Role, self.allocator, res.status_code, res.body);
    }

    pub fn createRole(self: *Rest, guild_id: []const u8, name: []const u8, reason: ?[]const u8) !std.json.Parsed(schema.Role) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .name = name }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/roles", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.POST, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Role, self.allocator, res.status_code, res.body);
    }

    pub fn editRole(self: *Rest, guild_id: []const u8, role_id: []const u8, options: anytype, reason: ?[]const u8) !std.json.Parsed(schema.Role) {
        const O = @TypeOf(options);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (optStr(O, options, "name")) |v| {
            try jw.objectField("name");
            try jw.write(v);
        }
        if (optU32(O, options, "color")) |v| {
            try jw.objectField("color");
            try jw.write(v);
        }
        if (@hasField(O, "permissions")) {
            const text = try self.allocator.print("{d}", .{options.permissions});
            defer self.allocator.free(text);
            try jw.objectField("permissions");
            try jw.write(text);
        }
        if (optBool(O, options, "hoist")) |v| {
            try jw.objectField("hoist");
            try jw.write(v);
        }
        if (optBool(O, options, "mentionable")) |v| {
            try jw.objectField("mentionable");
            try jw.write(v);
        }
        if (optStr(O, options, "icon")) |v| {
            try jw.objectField("icon");
            try jw.write(v);
        }
        if (optStr(O, options, "unicode_emoji")) |v| {
            try jw.objectField("unicode_emoji");
            try jw.write(v);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/roles/{s}", .{ guild_id, role_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Role, self.allocator, res.status_code, res.body);
    }

    pub const RolePosition = struct {
        id: []const u8,
        position: i32,
    };

    pub fn setRolePositions(self: *Rest, guild_id: []const u8, positions: []const RolePosition) !std.json.Parsed([]schema.Role) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginArray();
        for (positions) |p| {
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(p.id);
            try jw.objectField("position");
            try jw.write(p.position);
            try jw.endObject();
        }
        try jw.endArray();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/roles", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Role, self.allocator, res.status_code, res.body);
    }

    pub fn deleteRole(self: *Rest, guild_id: []const u8, role_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/roles/{s}", .{ guild_id, role_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn listGuildSounds(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.SoundboardList) {
        const path = try self.allocator.print("/guilds/{s}/soundboard-sounds", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.SoundboardList, self.allocator, res.status_code, res.body);
    }

    pub fn createSoundboardSound(self: *Rest, guild_id: []const u8, name: []const u8, file: fetch_mod.MultipartFile, volume: ?f64, reason: ?[]const u8) !std.json.Parsed(schema.SoundboardSound) {
        var payload_map: std.json.ObjectMap = .empty;
        defer payload_map.deinit(self.allocator);
        try payload_map.put(self.allocator, "name", .{ .string = name });
        if (volume) |v| try payload_map.put(self.allocator, "volume", .{ .float = v });
        const payload = try std.json.Stringify.valueAlloc(self.allocator, std.json.Value{ .object = payload_map }, .{});
        defer self.allocator.free(payload);
        var mp = try fetch_mod.multipart(self.io, self.allocator, payload, &.{file});
        defer mp.deinit(self.allocator);
        const path = try self.allocator.print("/guilds/{s}/soundboard-sounds", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.POST, path, mp.body, mp.content_type, reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.SoundboardSound, self.allocator, res.status_code, res.body);
    }

    pub fn deleteSoundboardSound(self: *Rest, guild_id: []const u8, sound_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/soundboard-sounds/{s}", .{ guild_id, sound_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn sendSoundboardSound(self: *Rest, channel_id: []const u8, sound_id: []const u8, source_guild_id: ?[]const u8) !void {
        const body = if (source_guild_id) |g|
            try std.json.Stringify.valueAlloc(self.allocator, .{ .sound_id = sound_id, .source_guild_id = g }, .{})
        else
            try std.json.Stringify.valueAlloc(self.allocator, .{ .sound_id = sound_id }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/send-soundboard-sound", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn editChannelPermissions(self: *Rest, channel_id: []const u8, overwrite_id: []const u8, kind: schema.OverwriteType, allow: u64, deny: u64, reason: ?[]const u8) !void {
        const allow_str = try self.allocator.print("{d}", .{allow});
        defer self.allocator.free(allow_str);
        const deny_str = try self.allocator.print("{d}", .{deny});
        defer self.allocator.free(deny_str);
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .allow = allow_str, .deny = deny_str, .type = @backingInt(kind) }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/permissions/{s}", .{ channel_id, overwrite_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PUT, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn deleteChannelPermissions(self: *Rest, channel_id: []const u8, overwrite_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/channels/{s}/permissions/{s}", .{ channel_id, overwrite_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn getCurrentApplication(self: *Rest) !std.json.Parsed(schema.Application) {
        const res = try self.request(.GET, "/applications/@me", null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Application, self.allocator, res.status_code, res.body);
    }

    pub fn editCurrentApplication(self: *Rest, options: anytype) !std.json.Parsed(schema.Application) {
        const O = @TypeOf(options);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        const str_fields = [_][]const u8{ "cover_image", "icon", "description", "name", "banner", "primary_sku_id", "summary", "privacy_policy_url", "terms_of_service_url", "custom_install_url" };
        inline for (str_fields) |field_name| {
            if (optStr(O, options, field_name)) |v| {
                try jw.objectField(field_name);
                try jw.write(v);
            }
        }
        if (optU64(O, options, "flags")) |v| {
            try jw.objectField("flags");
            try jw.write(v);
        }
        if (optBool(O, options, "message_content_enabled")) |v| {
            try jw.objectField("message_content_enabled");
            try jw.write(v);
        }
        if (optBool(O, options, "user_install")) |v| {
            try jw.objectField("user_install");
            try jw.write(v);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const res = try self.request(.PATCH, "/applications/@me", body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Application, self.allocator, res.status_code, res.body);
    }

    fn optU64(comptime O: type, options: O, comptime name: []const u8) ?u64 {
        if (@hasField(O, name)) return @field(options, name);
        return null;
    }

    fn bearerFetch(self: *Rest, method: std.http.Method, path: []const u8, access_token: []const u8, body: ?[]const u8) !fetch_mod.Response {
        var url_stack: [1024]u8 = undefined;
        var url_heap: ?[]u8 = null;
        defer if (url_heap) |h| self.allocator.free(h);
        const url_text: []const u8 = std.fmt.bufPrint(&url_stack, "{s}{s}", .{ self.base_url, path }) catch blk: {
            const h = try self.allocator.print("{s}{s}", .{ self.base_url, path });
            url_heap = h;
            break :blk h;
        };
        var auth_stack: [512]u8 = undefined;
        var auth_heap: ?[]u8 = null;
        defer if (auth_heap) |h| self.allocator.free(h);
        const auth: []const u8 = std.fmt.bufPrint(&auth_stack, "Bearer {s}", .{access_token}) catch blk: {
            const h = try self.allocator.print("Bearer {s}", .{access_token});
            auth_heap = h;
            break :blk h;
        };
        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = auth },
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = "application/json" },
        };
        return if (self.timeout_ns) |ns|
            self.fetchTimed(method, url_text, &headers, body, ns)
        else
            fetch_mod.fetch(&self.http, self.allocator, method, url_text, &headers, body);
    }

    fn oauth2FormRaw(self: *Rest, client_id: []const u8, client_secret: []const u8, path: []const u8, fields: []const [2][]const u8) !fetch_mod.Response {
        var body_out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer body_out.deinit();
        for (fields, 0..) |f, i| {
            if (i > 0) try body_out.writer.writeAll("&");
            const enc_name = try util.encodeEmoji(self.allocator, f[0]);
            defer self.allocator.free(enc_name);
            const enc_value = try util.encodeEmoji(self.allocator, f[1]);
            defer self.allocator.free(enc_value);
            try body_out.writer.print("{s}={s}", .{ enc_name, enc_value });
        }
        const body = try body_out.toOwnedSlice();
        defer self.allocator.free(body);

        const credentials = try self.allocator.print("{s}:{s}", .{ client_id, client_secret });
        defer self.allocator.free(credentials);
        const encoded_creds = try self.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(credentials.len));
        _ = std.base64.standard.Encoder.encode(encoded_creds, credentials);
        defer self.allocator.free(encoded_creds);
        const auth = try self.allocator.print("Basic {s}", .{encoded_creds});
        defer self.allocator.free(auth);

        const url = try self.allocator.print("{s}{s}", .{ self.base_url, path });
        defer self.allocator.free(url);

        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = auth },
            .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
            .{ .name = "Accept", .value = "application/json" },
        };
        return if (self.timeout_ns) |ns|
            self.fetchTimed(.POST, url, &headers, body, ns)
        else
            fetch_mod.fetch(&self.http, self.allocator, .POST, url, &headers, body);
    }

    pub fn getCurrentAuthorization(self: *Rest, access_token: []const u8) !std.json.Parsed(schema.OAuth2Authorization) {
        var raw = try self.bearerFetch(.GET, "/oauth2/@me", access_token, null);
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
        return parseBody(schema.OAuth2Authorization, self.allocator, raw.status_code, raw.body);
    }

    pub fn exchangeAuthorizationCode(self: *Rest, client_id: []const u8, client_secret: []const u8, code: []const u8, redirect_uri: []const u8) !std.json.Parsed(schema.OAuth2Token) {
        var raw = try self.oauth2FormRaw(client_id, client_secret, "/oauth2/token", &.{
            .{ "grant_type", "authorization_code" },
            .{ "code", code },
            .{ "redirect_uri", redirect_uri },
        });
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
        return parseBody(schema.OAuth2Token, self.allocator, raw.status_code, raw.body);
    }

    pub fn refreshOAuth2Token(self: *Rest, client_id: []const u8, client_secret: []const u8, refresh_token: []const u8) !std.json.Parsed(schema.OAuth2Token) {
        var raw = try self.oauth2FormRaw(client_id, client_secret, "/oauth2/token", &.{
            .{ "grant_type", "refresh_token" },
            .{ "refresh_token", refresh_token },
        });
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
        return parseBody(schema.OAuth2Token, self.allocator, raw.status_code, raw.body);
    }

    pub fn clientCredentialsToken(self: *Rest, client_id: []const u8, client_secret: []const u8, scope: ?[]const u8) !std.json.Parsed(schema.OAuth2Token) {
        var fields_buf: [2][2][]const u8 = undefined;
        fields_buf[0] = .{ "grant_type", "client_credentials" };
        var fields: []const [2][]const u8 = fields_buf[0..1];
        if (scope) |s| {
            fields_buf[1] = .{ "scope", s };
            fields = fields_buf[0..2];
        }
        var raw = try self.oauth2FormRaw(client_id, client_secret, "/oauth2/token", fields);
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
        return parseBody(schema.OAuth2Token, self.allocator, raw.status_code, raw.body);
    }

    pub fn revokeOAuth2Token(self: *Rest, client_id: []const u8, client_secret: []const u8, token: []const u8, token_type_hint: ?[]const u8) !void {
        var fields_buf: [2][2][]const u8 = undefined;
        fields_buf[0] = .{ "token", token };
        var fields: []const [2][]const u8 = fields_buf[0..1];
        if (token_type_hint) |h| {
            fields_buf[1] = .{ "token_type_hint", h };
            fields = fields_buf[0..2];
        }
        var raw = try self.oauth2FormRaw(client_id, client_secret, "/oauth2/token/revoke", fields);
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
    }

    pub fn oauth2AuthorizationUrl(allocator: std.mem.Allocator, client_id: []const u8, redirect_uri: []const u8, scopes: []const []const u8, options: anytype) ![]u8 {
        const O = @TypeOf(options);
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;
        const scope_joined_enc = blk: {
            var joined: std.Io.Writer.Allocating = .init(allocator);
            errdefer joined.deinit();
            for (scopes, 0..) |s, i| {
                if (i > 0) try joined.writer.writeAll(" ");
                try joined.writer.writeAll(s);
            }
            const joined_slice = try joined.toOwnedSlice();
            defer allocator.free(joined_slice);
            break :blk try util.encodeEmoji(allocator, joined_slice);
        };
        defer allocator.free(scope_joined_enc);
        const redirect_enc = try util.encodeEmoji(allocator, redirect_uri);
        defer allocator.free(redirect_enc);
        try w.print("https://discord.com/oauth2/authorize?client_id={s}&response_type=code&redirect_uri={s}&scope={s}", .{ client_id, redirect_enc, scope_joined_enc });
        if (optStr(O, options, "state")) |v| {
            const enc = try util.encodeEmoji(allocator, v);
            defer allocator.free(enc);
            try w.print("&state={s}", .{enc});
        }
        if (optU64(O, options, "permissions")) |v| try w.print("&permissions={d}", .{v});
        if (optStr(O, options, "guild_id")) |v| try w.print("&guild_id={s}", .{v});
        if (optBool(O, options, "disable_guild_select")) |v| {
            if (v) try w.writeAll("&disable_guild_select=true");
        }
        if (optStr(O, options, "prompt")) |v| try w.print("&prompt={s}", .{v});
        if (optU32(O, options, "integration_type")) |v| try w.print("&integration_type={d}", .{v});
        return out.toOwnedSlice();
    }

    pub fn getGateway(self: *Rest) !std.json.Parsed(schema.GatewayBotInfo) {
        const res = try self.request(.GET, "/gateway", null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GatewayBotInfo, self.allocator, res.status_code, res.body);
    }

    pub fn getGatewayBot(self: *Rest) !std.json.Parsed(schema.GatewayBotInfo) {
        const res = try self.request(.GET, "/gateway/bot", null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GatewayBotInfo, self.allocator, res.status_code, res.body);
    }

    pub fn getActivityInstance(self: *Rest, application_id: []const u8, instance_id: []const u8) !std.json.Parsed(schema.ActivityInstance) {
        const path = try self.allocator.print("/applications/{s}/activity-instances/{s}", .{ application_id, instance_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ActivityInstance, self.allocator, res.status_code, res.body);
    }

    pub fn listApplicationEmojis(self: *Rest, application_id: []const u8) !std.json.Parsed([]schema.Emoji) {
        const path = try self.allocator.print("/applications/{s}/emojis", .{application_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Emoji, self.allocator, res.status_code, res.body);
    }

    pub fn getApplicationEmoji(self: *Rest, application_id: []const u8, emoji_id: []const u8) !std.json.Parsed(schema.Emoji) {
        const path = try self.allocator.print("/applications/{s}/emojis/{s}", .{ application_id, emoji_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Emoji, self.allocator, res.status_code, res.body);
    }

    pub fn createApplicationEmoji(self: *Rest, application_id: []const u8, name: []const u8, image: []const u8) !std.json.Parsed(schema.Emoji) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .name = name, .image = image }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/applications/{s}/emojis", .{application_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Emoji, self.allocator, res.status_code, res.body);
    }

    pub fn editApplicationEmoji(self: *Rest, application_id: []const u8, emoji_id: []const u8, name: []const u8) !std.json.Parsed(schema.Emoji) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .name = name }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/applications/{s}/emojis/{s}", .{ application_id, emoji_id });
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Emoji, self.allocator, res.status_code, res.body);
    }

    pub fn deleteApplicationEmoji(self: *Rest, application_id: []const u8, emoji_id: []const u8) !void {
        const path = try self.allocator.print("/applications/{s}/emojis/{s}", .{ application_id, emoji_id });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn listSKUs(self: *Rest, application_id: []const u8) !std.json.Parsed([]schema.SKU) {
        const path = try self.allocator.print("/applications/{s}/skus", .{application_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.SKU, self.allocator, res.status_code, res.body);
    }

    pub fn listSkuSubscriptions(self: *Rest, sku_id: []const u8, user_id: ?[]const u8, limit: u32, before: ?[]const u8, after: ?[]const u8) !std.json.Parsed([]schema.Subscription) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        try out.writer.print("/skus/{s}/subscriptions?limit={d}", .{ sku_id, limit });
        if (user_id) |u| try out.writer.print("&user_id={s}", .{u});
        if (before) |b| try out.writer.print("&before={s}", .{b});
        if (after) |a| try out.writer.print("&after={s}", .{a});
        const path = try out.toOwnedSlice();
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Subscription, self.allocator, res.status_code, res.body);
    }

    pub fn getSkuSubscription(self: *Rest, sku_id: []const u8, subscription_id: []const u8) !std.json.Parsed(schema.Subscription) {
        const path = try self.allocator.print("/skus/{s}/subscriptions/{s}", .{ sku_id, subscription_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Subscription, self.allocator, res.status_code, res.body);
    }

    pub fn getApplicationRoleConnectionMetadata(self: *Rest, application_id: []const u8) !std.json.Parsed([]schema.ApplicationRoleConnectionMetadata) {
        const path = try self.allocator.print("/applications/{s}/role-connections/metadata", .{application_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.ApplicationRoleConnectionMetadata, self.allocator, res.status_code, res.body);
    }

    pub fn updateApplicationRoleConnectionMetadata(self: *Rest, application_id: []const u8, records: []const schema.ApplicationRoleConnectionMetadata) !std.json.Parsed([]schema.ApplicationRoleConnectionMetadata) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, records, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(body);
        const path = try self.allocator.print("/applications/{s}/role-connections/metadata", .{application_id});
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.ApplicationRoleConnectionMetadata, self.allocator, res.status_code, res.body);
    }

    pub fn getApplicationIdentityProfile(self: *Rest, application_id: []const u8, user_id: []const u8, provider_issued_user_id: []const u8) !std.json.Parsed(schema.ApplicationIdentityProfile) {
        const path = try self.allocator.print("/applications/{s}/users/{s}/identities/{s}/profile", .{ application_id, user_id, provider_issued_user_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ApplicationIdentityProfile, self.allocator, res.status_code, res.body);
    }

    pub fn updateApplicationIdentityProfile(self: *Rest, application_id: []const u8, user_id: []const u8, provider_issued_user_id: []const u8, body: []const u8) !void {
        const path = try self.allocator.print("/applications/{s}/users/{s}/identities/{s}/profile", .{ application_id, user_id, provider_issued_user_id });
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn getApplicationIdentitiesByUser(self: *Rest, user_id: []const u8, application_id: []const u8) !std.json.Parsed(schema.ApplicationIdentitiesResponse) {
        const path = try self.allocator.print("/users/{s}/application-identities/{s}", .{ user_id, application_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ApplicationIdentitiesResponse, self.allocator, res.status_code, res.body);
    }

    pub fn getApplicationIdentitiesByExternal(self: *Rest, application_id: []const u8, provider_type: []const u8, provider_issued_user_id: []const u8, provider_id: ?[]const u8) !std.json.Parsed(schema.ApplicationIdentitiesResponse) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        try out.writer.print("/applications/{s}/application-identities/{s}/{s}", .{ application_id, provider_type, provider_issued_user_id });
        if (provider_id) |p| try out.writer.print("?provider_id={s}", .{p});
        const path = try out.toOwnedSlice();
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ApplicationIdentitiesResponse, self.allocator, res.status_code, res.body);
    }

    pub fn deleteApplicationIdentity(self: *Rest, user_id: []const u8, application_id: []const u8, provider_type: []const u8, provider_issued_user_id: []const u8, provider_id: ?[]const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (provider_id) |p| {
            try jw.objectField("provider_id");
            try jw.write(p);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/users/{s}/application-identities/{s}/{s}/{s}/delete", .{ user_id, application_id, provider_type, provider_issued_user_id });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn getEntitlement(self: *Rest, application_id: []const u8, entitlement_id: []const u8) !std.json.Parsed(schema.Entitlement) {
        const path = try self.allocator.print("/applications/{s}/entitlements/{s}", .{ application_id, entitlement_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Entitlement, self.allocator, res.status_code, res.body);
    }

    pub fn listEntitlements(self: *Rest, application_id: []const u8, limit: u32) !std.json.Parsed([]schema.Entitlement) {
        const path = if (limit > 0)
            try self.allocator.print("/applications/{s}/entitlements?limit={d}", .{ application_id, limit })
        else
            try self.allocator.print("/applications/{s}/entitlements", .{application_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Entitlement, self.allocator, res.status_code, res.body);
    }

    pub fn consumeEntitlement(self: *Rest, application_id: []const u8, entitlement_id: []const u8) !void {
        const path = try self.allocator.print("/applications/{s}/entitlements/{s}/consume", .{ application_id, entitlement_id });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn createTestEntitlement(self: *Rest, application_id: []const u8, sku_id: []const u8, owner_id: []const u8, owner_type: u8) !std.json.Parsed(schema.Entitlement) {
        const path = try self.allocator.print("/applications/{s}/entitlements", .{application_id});
        defer self.allocator.free(path);
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{
            .sku_id = sku_id,
            .owner_id = owner_id,
            .owner_type = owner_type,
        }, .{});
        defer self.allocator.free(body);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Entitlement, self.allocator, res.status_code, res.body);
    }

    pub fn deleteTestEntitlement(self: *Rest, application_id: []const u8, entitlement_id: []const u8) !void {
        const path = try self.allocator.print("/applications/{s}/entitlements/{s}", .{ application_id, entitlement_id });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn getGuildEmoji(self: *Rest, guild_id: []const u8, emoji_id: []const u8) !std.json.Parsed(schema.GuildEmoji) {
        const path = try self.allocator.print("/guilds/{s}/emojis/{s}", .{ guild_id, emoji_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildEmoji, self.allocator, res.status_code, res.body);
    }

    pub fn listGuildEmojis(self: *Rest, guild_id: []const u8) !std.json.Parsed([]schema.GuildEmoji) {
        const path = try self.allocator.print("/guilds/{s}/emojis", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.GuildEmoji, self.allocator, res.status_code, res.body);
    }

    pub fn createGuildEmoji(self: *Rest, guild_id: []const u8, name: []const u8, image: []const u8, roles: []const []const u8, reason: ?[]const u8) !std.json.Parsed(schema.GuildEmoji) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{
            .name = name,
            .image = image,
            .roles = roles,
        }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/emojis", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.POST, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildEmoji, self.allocator, res.status_code, res.body);
    }

    pub fn editGuildEmoji(self: *Rest, guild_id: []const u8, emoji_id: []const u8, name: ?[]const u8, roles: ?[]const []const u8, reason: ?[]const u8) !std.json.Parsed(schema.GuildEmoji) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (name) |n| {
            try jw.objectField("name");
            try jw.write(n);
        }
        if (roles) |r| {
            try jw.objectField("roles");
            try jw.write(r);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/emojis/{s}", .{ guild_id, emoji_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildEmoji, self.allocator, res.status_code, res.body);
    }

    pub fn deleteGuildEmoji(self: *Rest, guild_id: []const u8, emoji_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/emojis/{s}", .{ guild_id, emoji_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn getGuildSticker(self: *Rest, guild_id: []const u8, sticker_id: []const u8) !std.json.Parsed(schema.GuildSticker) {
        const path = try self.allocator.print("/guilds/{s}/stickers/{s}", .{ guild_id, sticker_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildSticker, self.allocator, res.status_code, res.body);
    }

    pub fn getSticker(self: *Rest, sticker_id: []const u8) !std.json.Parsed(schema.Sticker) {
        const path = try self.allocator.print("/stickers/{s}", .{sticker_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Sticker, self.allocator, res.status_code, res.body);
    }

    pub fn listStickerPacks(self: *Rest) !std.json.Parsed(schema.StickerPacksResponse) {
        const res = try self.request(.GET, "/sticker-packs", null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.StickerPacksResponse, self.allocator, res.status_code, res.body);
    }

    pub fn getStickerPack(self: *Rest, pack_id: []const u8) !std.json.Parsed(schema.StickerPack) {
        const path = try self.allocator.print("/sticker-packs/{s}", .{pack_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.StickerPack, self.allocator, res.status_code, res.body);
    }

    pub fn listDefaultSoundboardSounds(self: *Rest) !std.json.Parsed([]schema.SoundboardSound) {
        const res = try self.request(.GET, "/soundboard-default-sounds", null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.SoundboardSound, self.allocator, res.status_code, res.body);
    }

    pub fn getInviteTargetUsersJobStatus(self: *Rest, code: []const u8, job_id: ?[]const u8) !std.json.Parsed(schema.InviteTargetUsersJob) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        try out.writer.print("/invites/{s}/target-users/job-status", .{code});
        if (job_id) |j| try out.writer.print("?job_id={s}", .{j});
        const path = try out.toOwnedSlice();
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.InviteTargetUsersJob, self.allocator, res.status_code, res.body);
    }

    pub fn getInviteTargetUsersCsv(self: *Rest, code: []const u8) ![]u8 {
        const path = try self.allocator.print("/invites/{s}/target-users", .{code});
        defer self.allocator.free(path);
        var res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        const body = res.body;
        res.body = &.{};
        return body;
    }

    pub fn addInviteTargetUser(self: *Rest, code: []const u8, user_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/invites/{s}/target-users/{s}", .{ code, user_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PUT, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn removeInviteTargetUser(self: *Rest, code: []const u8, user_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/invites/{s}/target-users/{s}", .{ code, user_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn bulkAddInviteTargetUsers(self: *Rest, code: []const u8, user_ids: []const []const u8) !void {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .user_ids = user_ids }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/invites/{s}/target-users/bulk-add", .{code});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn bulkDeleteInviteTargetUsers(self: *Rest, code: []const u8, user_ids: []const []const u8) !void {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .user_ids = user_ids }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/invites/{s}/target-users/bulk-delete", .{code});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn updateInviteTargetUsers(self: *Rest, code: []const u8, csv_content: []const u8) !void {
        var boundary_raw: [16]u8 = undefined;
        self.io.random(&boundary_raw);
        var boundary_buf: [48]u8 = undefined;
        const boundary = try std.fmt.bufPrint(&boundary_buf, "discord-zig-{x}", .{boundary_raw});
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        const w = &out.writer;
        try w.print("--{s}\r\nContent-Disposition: form-data; name=\"target_users_file\"; filename=\"target-users.csv\"\r\nContent-Type: text/csv\r\n\r\n", .{boundary});
        try w.writeAll(csv_content);
        try w.print("\r\n--{s}--\r\n", .{boundary});
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const content_type = try self.allocator.print("multipart/form-data; boundary={s}", .{boundary});
        defer self.allocator.free(content_type);
        const path = try self.allocator.print("/invites/{s}/target-users", .{code});
        defer self.allocator.free(path);
        const res = try self.requestFull(.PUT, path, body, content_type, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub const LobbyStringEntry = struct {
        key: []const u8,
        value: []const u8,
    };

    pub const LobbyMemberBulkInput = struct {
        id: []const u8,
        metadata: []const LobbyStringEntry = &.{},
        flags: ?u32 = null,
        additional_name: ?[]const u8 = null,
        remove_member: bool = false,
    };

    fn lobbyBearerParsed(self: *Rest, method: std.http.Method, path: []const u8, access_token: []const u8, body: ?[]const u8, comptime T: type) !std.json.Parsed(T) {
        var raw = try self.bearerFetch(method, path, access_token, body);
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
        return parseBody(T, self.allocator, raw.status_code, raw.body);
    }

    fn lobbyBearerVoid(self: *Rest, method: std.http.Method, path: []const u8, access_token: []const u8, body: ?[]const u8) !void {
        var raw = try self.bearerFetch(method, path, access_token, body);
        defer raw.deinit(self.allocator);
        if (raw.status_code < 200 or raw.status_code >= 300) return error.UnexpectedStatus;
    }

    fn writeLobbyMetadataObject(jw: anytype, entries: []const LobbyStringEntry) !void {
        try jw.beginObject();
        for (entries) |e| {
            try jw.objectField(e.key);
            try jw.write(e.value);
        }
        try jw.endObject();
    }

    pub fn createLobby(self: *Rest, access_token: []const u8, body: ?[]const u8) !std.json.Parsed(schema.Lobby) {
        return self.lobbyBearerParsed(.POST, "/lobbies", access_token, body, schema.Lobby);
    }

    pub fn createOrJoinLobby(self: *Rest, access_token: []const u8, body: []const u8) !std.json.Parsed(schema.Lobby) {
        return self.lobbyBearerParsed(.PUT, "/lobbies", access_token, body, schema.Lobby);
    }

    pub fn getLobby(self: *Rest, access_token: []const u8, lobby_id: []const u8) !std.json.Parsed(schema.Lobby) {
        const path = try self.allocator.print("/lobbies/{s}", .{lobby_id});
        defer self.allocator.free(path);
        return self.lobbyBearerParsed(.GET, path, access_token, null, schema.Lobby);
    }

    pub fn modifyLobby(self: *Rest, access_token: []const u8, lobby_id: []const u8, body: []const u8) !std.json.Parsed(schema.Lobby) {
        const path = try self.allocator.print("/lobbies/{s}", .{lobby_id});
        defer self.allocator.free(path);
        return self.lobbyBearerParsed(.PATCH, path, access_token, body, schema.Lobby);
    }

    pub fn deleteLobby(self: *Rest, access_token: []const u8, lobby_id: []const u8) !void {
        const path = try self.allocator.print("/lobbies/{s}", .{lobby_id});
        defer self.allocator.free(path);
        try self.lobbyBearerVoid(.DELETE, path, access_token, null);
    }

    pub fn addLobbyMember(self: *Rest, access_token: []const u8, lobby_id: []const u8, user_id: []const u8, metadata: []const LobbyStringEntry, flags: ?u32, additional_name: ?[]const u8) !std.json.Parsed(schema.LobbyMember) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (metadata.len > 0) {
            try jw.objectField("metadata");
            try writeLobbyMetadataObject(&jw, metadata);
        }
        if (flags) |f| {
            try jw.objectField("flags");
            try jw.write(f);
        }
        if (additional_name) |n| {
            try jw.objectField("additional_name");
            try jw.write(n);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/lobbies/{s}/members/{s}", .{ lobby_id, user_id });
        defer self.allocator.free(path);
        return self.lobbyBearerParsed(.PUT, path, access_token, body, schema.LobbyMember);
    }

    pub fn bulkUpdateLobbyMembers(self: *Rest, access_token: []const u8, lobby_id: []const u8, members: []const LobbyMemberBulkInput) !std.json.Parsed([]schema.LobbyMember) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginArray();
        for (members) |m| {
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(m.id);
            if (m.metadata.len > 0) {
                try jw.objectField("metadata");
                try writeLobbyMetadataObject(&jw, m.metadata);
            }
            if (m.flags) |f| {
                try jw.objectField("flags");
                try jw.write(f);
            }
            if (m.additional_name) |n| {
                try jw.objectField("additional_name");
                try jw.write(n);
            }
            if (m.remove_member) {
                try jw.objectField("remove_member");
                try jw.write(true);
            }
            try jw.endObject();
        }
        try jw.endArray();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/lobbies/{s}/members/bulk", .{lobby_id});
        defer self.allocator.free(path);
        return self.lobbyBearerParsed(.POST, path, access_token, body, []schema.LobbyMember);
    }

    pub fn removeLobbyMember(self: *Rest, access_token: []const u8, lobby_id: []const u8, user_id: []const u8) !void {
        const path = try self.allocator.print("/lobbies/{s}/members/{s}", .{ lobby_id, user_id });
        defer self.allocator.free(path);
        try self.lobbyBearerVoid(.DELETE, path, access_token, null);
    }

    pub fn leaveLobby(self: *Rest, access_token: []const u8, lobby_id: []const u8) !void {
        const path = try self.allocator.print("/lobbies/{s}/members/@me", .{lobby_id});
        defer self.allocator.free(path);
        try self.lobbyBearerVoid(.DELETE, path, access_token, null);
    }

    pub fn linkLobbyChannel(self: *Rest, access_token: []const u8, lobby_id: []const u8, channel_id: ?[]const u8) !std.json.Parsed(schema.Lobby) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (channel_id) |c| {
            try jw.objectField("channel_id");
            try jw.write(c);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/lobbies/{s}/channel-linking", .{lobby_id});
        defer self.allocator.free(path);
        return self.lobbyBearerParsed(.PATCH, path, access_token, body, schema.Lobby);
    }

    pub fn sendLobbyMessage(self: *Rest, access_token: []const u8, lobby_id: []const u8, content: []const u8, metadata: []const LobbyStringEntry, flags: ?u32) !std.json.Parsed(schema.LobbyMessage) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("content");
        try jw.write(content);
        if (metadata.len > 0) {
            try jw.objectField("metadata");
            try writeLobbyMetadataObject(&jw, metadata);
        }
        if (flags) |f| {
            try jw.objectField("flags");
            try jw.write(f);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/lobbies/{s}/messages", .{lobby_id});
        defer self.allocator.free(path);
        return self.lobbyBearerParsed(.POST, path, access_token, body, schema.LobbyMessage);
    }

    pub fn listLobbyMessages(self: *Rest, access_token: []const u8, lobby_id: []const u8, limit: u32) !std.json.Parsed([]schema.LobbyMessage) {
        const path = try self.allocator.print("/lobbies/{s}/messages?limit={d}", .{ lobby_id, limit });
        defer self.allocator.free(path);
        return self.lobbyBearerParsed(.GET, path, access_token, null, []schema.LobbyMessage);
    }

    pub fn updateLobbyMessageModerationMetadata(self: *Rest, lobby_id: []const u8, message_id: []const u8, metadata: []const LobbyStringEntry) !void {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try writeLobbyMetadataObject(&jw, metadata);
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/lobbies/{s}/messages/{s}/moderation-metadata", .{ lobby_id, message_id });
        defer self.allocator.free(path);
        const res = try self.request(.PUT, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn createLobbyChannelInviteForSelf(self: *Rest, access_token: []const u8, lobby_id: []const u8) !std.json.Parsed(schema.LobbyInvite) {
        const path = try self.allocator.print("/lobbies/{s}/members/@me/invites", .{lobby_id});
        defer self.allocator.free(path);
        return self.lobbyBearerParsed(.POST, path, access_token, null, schema.LobbyInvite);
    }

    pub fn createLobbyChannelInviteForUser(self: *Rest, lobby_id: []const u8, user_id: []const u8) !std.json.Parsed(schema.LobbyInvite) {
        const path = try self.allocator.print("/lobbies/{s}/members/{s}/invites", .{ lobby_id, user_id });
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.LobbyInvite, self.allocator, res.status_code, res.body);
    }

    pub fn listGuildStickers(self: *Rest, guild_id: []const u8) !std.json.Parsed([]schema.GuildSticker) {
        const path = try self.allocator.print("/guilds/{s}/stickers", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.GuildSticker, self.allocator, res.status_code, res.body);
    }

    pub fn deleteGuildSticker(self: *Rest, guild_id: []const u8, sticker_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/stickers/{s}", .{ guild_id, sticker_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn createGuildSticker(self: *Rest, guild_id: []const u8, name: []const u8, tags: []const u8, description: []const u8, file: fetch_mod.MultipartFile, reason: ?[]const u8) !std.json.Parsed(schema.GuildSticker) {
        var payload_map: std.json.ObjectMap = .empty;
        defer payload_map.deinit(self.allocator);
        try payload_map.put(self.allocator, "name", .{ .string = name });
        try payload_map.put(self.allocator, "tags", .{ .string = tags });
        try payload_map.put(self.allocator, "description", .{ .string = description });
        const payload = try std.json.Stringify.valueAlloc(self.allocator, std.json.Value{ .object = payload_map }, .{});
        defer self.allocator.free(payload);
        var mp = try fetch_mod.multipart(self.io, self.allocator, payload, &.{file});
        defer mp.deinit(self.allocator);
        const path = try self.allocator.print("/guilds/{s}/stickers", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.POST, path, mp.body, mp.content_type, reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildSticker, self.allocator, res.status_code, res.body);
    }

    pub fn editGuildSticker(self: *Rest, guild_id: []const u8, sticker_id: []const u8, name: ?[]const u8, tags: ?[]const u8, description: ?[]const u8, reason: ?[]const u8) !std.json.Parsed(schema.GuildSticker) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (name) |n| {
            try jw.objectField("name");
            try jw.write(n);
        }
        if (tags) |t| {
            try jw.objectField("tags");
            try jw.write(t);
        }
        if (description) |d| {
            try jw.objectField("description");
            try jw.write(d);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/stickers/{s}", .{ guild_id, sticker_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildSticker, self.allocator, res.status_code, res.body);
    }

    pub fn getScheduledEvent(self: *Rest, guild_id: []const u8, event_id: []const u8) !std.json.Parsed(schema.GuildScheduledEvent) {
        const path = try self.allocator.print("/guilds/{s}/scheduled-events/{s}", .{ guild_id, event_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildScheduledEvent, self.allocator, res.status_code, res.body);
    }

    pub fn listScheduledEvents(self: *Rest, guild_id: []const u8) !std.json.Parsed([]schema.GuildScheduledEvent) {
        const path = try self.allocator.print("/guilds/{s}/scheduled-events", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.GuildScheduledEvent, self.allocator, res.status_code, res.body);
    }

    pub fn createScheduledEvent(self: *Rest, guild_id: []const u8, options: anytype, reason: ?[]const u8) !std.json.Parsed(schema.GuildScheduledEvent) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, options, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/scheduled-events", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.POST, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildScheduledEvent, self.allocator, res.status_code, res.body);
    }

    pub fn editScheduledEvent(self: *Rest, guild_id: []const u8, event_id: []const u8, options: anytype, reason: ?[]const u8) !std.json.Parsed(schema.GuildScheduledEvent) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, options, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/scheduled-events/{s}", .{ guild_id, event_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildScheduledEvent, self.allocator, res.status_code, res.body);
    }

    pub fn deleteScheduledEvent(self: *Rest, guild_id: []const u8, event_id: []const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/scheduled-events/{s}", .{ guild_id, event_id });
        defer self.allocator.free(path);
        const res = try self.request(.DELETE, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn getScheduledEventUsers(
        self: *Rest,
        guild_id: []const u8,
        event_id: []const u8,
        limit: u32,
        with_member: bool,
    ) !std.json.Parsed([]schema.GuildScheduledEventUser) {
        const path = if (limit > 0)
            try self.allocator.print("/guilds/{s}/scheduled-events/{s}/users?limit={d}&with_member={}", .{ guild_id, event_id, limit, with_member })
        else
            try self.allocator.print("/guilds/{s}/scheduled-events/{s}/users", .{ guild_id, event_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.GuildScheduledEventUser, self.allocator, res.status_code, res.body);
    }

    pub fn getAutoModerationRule(self: *Rest, guild_id: []const u8, rule_id: []const u8) !std.json.Parsed(schema.AutoModerationRule) {
        const path = try self.allocator.print("/guilds/{s}/auto-moderation/rules/{s}", .{ guild_id, rule_id });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.AutoModerationRule, self.allocator, res.status_code, res.body);
    }

    pub fn listAutoModerationRules(self: *Rest, guild_id: []const u8) !std.json.Parsed([]schema.AutoModerationRule) {
        const path = try self.allocator.print("/guilds/{s}/auto-moderation/rules", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.AutoModerationRule, self.allocator, res.status_code, res.body);
    }

    pub fn createAutoModerationRule(self: *Rest, guild_id: []const u8, options: anytype, reason: ?[]const u8) !std.json.Parsed(schema.AutoModerationRule) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, options, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/auto-moderation/rules", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.POST, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.AutoModerationRule, self.allocator, res.status_code, res.body);
    }

    pub fn editAutoModerationRule(self: *Rest, guild_id: []const u8, rule_id: []const u8, options: anytype, reason: ?[]const u8) !std.json.Parsed(schema.AutoModerationRule) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, options, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/auto-moderation/rules/{s}", .{ guild_id, rule_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.AutoModerationRule, self.allocator, res.status_code, res.body);
    }

    pub fn deleteAutoModerationRule(self: *Rest, guild_id: []const u8, rule_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/guilds/{s}/auto-moderation/rules/{s}", .{ guild_id, rule_id });
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn fetchArchivedPublicThreads(self: *Rest, channel_id: []const u8, before: ?[]const u8, limit: u32) !std.json.Parsed(schema.ThreadListActive) {
        const path = if (before) |b|
            try self.allocator.print("/channels/{s}/threads/archived/public?before={s}&limit={d}", .{ channel_id, b, limit })
        else
            try self.allocator.print("/channels/{s}/threads/archived/public?limit={d}", .{ channel_id, limit });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ThreadListActive, self.allocator, res.status_code, res.body);
    }

    pub fn fetchArchivedPrivateThreads(self: *Rest, channel_id: []const u8, before: ?[]const u8, limit: u32) !std.json.Parsed(schema.ThreadListActive) {
        const path = if (before) |b|
            try self.allocator.print("/channels/{s}/threads/archived/private?before={s}&limit={d}", .{ channel_id, b, limit })
        else
            try self.allocator.print("/channels/{s}/threads/archived/private?limit={d}", .{ channel_id, limit });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.ThreadListActive, self.allocator, res.status_code, res.body);
    }

    pub fn fetchWelcomeScreen(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.WelcomeScreen) {
        const path = try self.allocator.print("/guilds/{s}/welcome-screen", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.WelcomeScreen, self.allocator, res.status_code, res.body);
    }

    pub fn editWelcomeScreen(self: *Rest, guild_id: []const u8, enabled: ?bool, description: ?[]const u8) !std.json.Parsed(schema.WelcomeScreen) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (enabled) |e| {
            try jw.objectField("enabled");
            try jw.write(e);
        }
        if (description) |d| {
            try jw.objectField("description");
            try jw.write(d);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/welcome-screen", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.WelcomeScreen, self.allocator, res.status_code, res.body);
    }

    pub fn fetchWidget(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.Widget) {
        const path = try self.allocator.print("/guilds/{s}/widget.json", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.Widget, self.allocator, res.status_code, res.body);
    }

    pub fn fetchWidgetSettings(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.WidgetSettings) {
        const path = try self.allocator.print("/guilds/{s}/widget", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.WidgetSettings, self.allocator, res.status_code, res.body);
    }

    pub fn editWidgetSettings(self: *Rest, guild_id: []const u8, enabled: ?bool, channel_id: ?[]const u8, reason: ?[]const u8) !std.json.Parsed(schema.WidgetSettings) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (enabled) |e| {
            try jw.objectField("enabled");
            try jw.write(e);
        }
        if (channel_id) |c| {
            try jw.objectField("channel_id");
            try jw.write(c);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/widget", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.WidgetSettings, self.allocator, res.status_code, res.body);
    }

    pub fn fetchVanityUrl(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.VanityUrl) {
        const path = try self.allocator.print("/guilds/{s}/vanity-url", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.VanityUrl, self.allocator, res.status_code, res.body);
    }

    pub fn getPruneCount(self: *Rest, guild_id: []const u8, days: u32, roles: []const []const u8) !std.json.Parsed(schema.PruneResult) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        try out.writer.print("/guilds/{s}/prune?days={d}", .{ guild_id, days });
        for (roles) |r| try out.writer.print("&include_roles={s}", .{r});
        const path = try out.toOwnedSlice();
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.PruneResult, self.allocator, res.status_code, res.body);
    }

    pub fn beginPrune(self: *Rest, guild_id: []const u8, days: u32, roles: []const []const u8, reason: ?[]const u8) !std.json.Parsed(schema.PruneResult) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("days");
        try jw.write(days);
        if (roles.len > 0) {
            try jw.objectField("include_roles");
            try jw.write(roles);
        }
        if (reason) |r| {
            try jw.objectField("reason");
            try jw.write(r);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/prune", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.POST, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.PruneResult, self.allocator, res.status_code, res.body);
    }

    pub fn searchMembers(self: *Rest, guild_id: []const u8, query: []const u8, limit: u32) !std.json.Parsed([]schema.GuildMember) {
        const encoded = try util.encodeEmoji(self.allocator, query);
        defer self.allocator.free(encoded);
        const path = try self.allocator.print("/guilds/{s}/members/search?query={s}&limit={d}", .{ guild_id, encoded, limit });
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn bulkBan(self: *Rest, guild_id: []const u8, user_ids: []const []const u8, delete_message_seconds: u32, reason: ?[]const u8) !std.json.Parsed(schema.BulkBanResult) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .user_ids = user_ids, .delete_message_seconds = delete_message_seconds }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/bulk-ban", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.POST, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.BulkBanResult, self.allocator, res.status_code, res.body);
    }

    pub fn fetchMe(self: *Rest, guild_id: []const u8) !std.json.Parsed(schema.GuildMember) {
        const path = try self.allocator.print("/users/@me/guilds/{s}/member", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn editMe(self: *Rest, guild_id: []const u8, nick: ?[]const u8) !std.json.Parsed(schema.GuildMember) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .nick = nick }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/members/@me/nick", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn modifyCurrentMember(self: *Rest, guild_id: []const u8, options: anytype) !std.json.Parsed(schema.GuildMember) {
        const O = @TypeOf(options);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (optStr(O, options, "nick")) |v| {
            try jw.objectField("nick");
            try jw.write(v);
        }
        if (@hasField(O, "roles")) {
            try jw.objectField("roles");
            try jw.beginArray();
            for (options.roles) |r| try jw.write(r);
            try jw.endArray();
        }
        if (optBool(O, options, "deaf")) |v| {
            try jw.objectField("deaf");
            try jw.write(v);
        }
        if (optBool(O, options, "mute")) |v| {
            try jw.objectField("mute");
            try jw.write(v);
        }
        if (optStr(O, options, "communication_disabled_until")) |v| {
            try jw.objectField("communication_disabled_until");
            try jw.write(v);
        }
        if (optStr(O, options, "joined_at")) |v| {
            try jw.objectField("joined_at");
            try jw.write(v);
        }
        if (optStr(O, options, "premium_since")) |v| {
            try jw.objectField("premium_since");
            try jw.write(v);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/guilds/{s}/members/@me", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.PATCH, path, body);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.GuildMember, self.allocator, res.status_code, res.body);
    }

    pub fn generateInvite(allocator: std.mem.Allocator, client_id: []const u8, permissions: u64, scopes: []const []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try out.writer.print("https://discord.com/oauth2/authorize?client_id={s}&permissions={d}&scope=", .{ client_id, permissions });
        for (scopes, 0..) |s, i| {
            if (i > 0) try out.writer.writeAll("%20");
            try out.writer.writeAll(s);
        }
        return out.toOwnedSlice();
    }

    pub fn getStageInstance(self: *Rest, channel_id: []const u8) !std.json.Parsed(schema.StageInstance) {
        const path = try self.allocator.print("/stage-instances/{s}", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.StageInstance, self.allocator, res.status_code, res.body);
    }

    pub fn createStageInstance(self: *Rest, channel_id: []const u8, topic: []const u8, privacy_level: u32, reason: ?[]const u8) !std.json.Parsed(schema.StageInstance) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{
            .channel_id = channel_id,
            .topic = topic,
            .privacy_level = privacy_level,
        }, .{});
        defer self.allocator.free(body);
        const res = try self.requestFull(.POST, "/stage-instances", body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.StageInstance, self.allocator, res.status_code, res.body);
    }

    pub fn editStageInstance(self: *Rest, channel_id: []const u8, topic: ?[]const u8, privacy_level: ?u32, reason: ?[]const u8) !std.json.Parsed(schema.StageInstance) {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jw.beginObject();
        if (topic) |t| {
            try jw.objectField("topic");
            try jw.write(t);
        }
        if (privacy_level) |p| {
            try jw.objectField("privacy_level");
            try jw.write(p);
        }
        try jw.endObject();
        const body = try out.toOwnedSlice();
        defer self.allocator.free(body);
        const path = try self.allocator.print("/stage-instances/{s}", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.PATCH, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody(schema.StageInstance, self.allocator, res.status_code, res.body);
    }

    pub fn deleteStageInstance(self: *Rest, channel_id: []const u8, reason: ?[]const u8) !void {
        const path = try self.allocator.print("/stage-instances/{s}", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.DELETE, path, null, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn setVoiceChannelStatus(self: *Rest, channel_id: []const u8, status: []const u8, reason: ?[]const u8) !void {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .status = status }, .{});
        defer self.allocator.free(body);
        const path = try self.allocator.print("/channels/{s}/voice-status", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.requestFull(.PUT, path, body, "application/json", reason);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
    }

    pub fn getChannelWebhooks(self: *Rest, channel_id: []const u8) !std.json.Parsed([]schema.Webhook) {
        const path = try self.allocator.print("/channels/{s}/webhooks", .{channel_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Webhook, self.allocator, res.status_code, res.body);
    }

    pub fn getGuildWebhooks(self: *Rest, guild_id: []const u8) !std.json.Parsed([]schema.Webhook) {
        const path = try self.allocator.print("/guilds/{s}/webhooks", .{guild_id});
        defer self.allocator.free(path);
        const res = try self.request(.GET, path, null);
        defer res.deinit(self.allocator);
        try ensureSuccess(res);
        return parseBody([]schema.Webhook, self.allocator, res.status_code, res.body);
    }
};

pub fn parseBody(comptime T: type, allocator: std.mem.Allocator, status_code: u16, body: []const u8) !std.json.Parsed(T) {
    return schema.parse(T, allocator, body) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            std.log.warn("discord: invalid response body ({any}, status {d}, {d} bytes): {s}", .{ err, status_code, body.len, bodyPreview(body) });
            return error.InvalidResponseBody;
        },
    };
}

fn bodyPreview(body: []const u8) []const u8 {
    return body[0..@min(body.len, 200)];
}

pub const Config = struct {
    intents: u32 = 0,
    cache: cache_mod.Limits = .{},
};

fn Slot(comptime T: type) type {
    return struct {
        on: ?*const fn (*Client, T) void = null,
        once: ?*const fn (*Client, T) void = null,
    };
}

pub const Handlers = struct {
    ready: Slot(schema.Ready) = .{},
    resumed: Slot(void) = .{},
    guild_create: Slot(std.json.Value) = .{},
    guild_update: Slot(std.json.Value) = .{},
    guild_delete: Slot(std.json.Value) = .{},
    channel_create: Slot(schema.Channel) = .{},
    channel_update: Slot(schema.Channel) = .{},
    channel_delete: Slot(schema.Channel) = .{},
    channel_pins_update: Slot(schema.ChannelPinsUpdate) = .{},
    message_create: Slot(schema.Message) = .{},
    message_update: Slot(schema.Message) = .{},
    message_delete: Slot(events.MessageDelete) = .{},
    message_delete_bulk: Slot(schema.MessageDeleteBulk) = .{},
    message_poll_vote_add: Slot(schema.MessagePollVote) = .{},
    message_poll_vote_remove: Slot(schema.MessagePollVote) = .{},
    guild_member_add: Slot(schema.GuildMember) = .{},
    guild_member_update: Slot(schema.GuildMember) = .{},
    guild_member_remove: Slot(events.GuildMemberRemove) = .{},
    guild_members_chunk: Slot(schema.GuildMembersChunk) = .{},
    message_reaction_add: Slot(schema.MessageReaction) = .{},
    message_reaction_remove: Slot(schema.MessageReaction) = .{},
    message_reaction_remove_all: Slot(schema.ReactionRemoveAll) = .{},
    message_reaction_remove_emoji: Slot(schema.ReactionRemoveEmoji) = .{},
    interaction_create: Slot(schema.Interaction) = .{},
    user_update: Slot(std.json.Value) = .{},
    presence_update: Slot(schema.Presence) = .{},
    typing_start: Slot(schema.TypingStart) = .{},
    voice_state_update: Slot(schema.VoiceState) = .{},
    voice_server_update: Slot(schema.VoiceServerUpdate) = .{},
    voice_channel_effect_send: Slot(schema.VoiceChannelEffectSend) = .{},
    webhooks_update: Slot(schema.WebhooksUpdate) = .{},
    invite_create: Slot(schema.Invite) = .{},
    invite_delete: Slot(schema.InviteDelete) = .{},
    guild_ban_add: Slot(schema.GuildBan) = .{},
    guild_ban_remove: Slot(schema.GuildBan) = .{},
    guild_role_create: Slot(schema.Role) = .{},
    guild_role_update: Slot(schema.Role) = .{},
    guild_role_delete: Slot(events.RoleDelete) = .{},
    guild_emojis_update: Slot(schema.GuildEmojisUpdate) = .{},
    guild_stickers_update: Slot(schema.GuildStickersUpdate) = .{},
    guild_integrations_update: Slot(schema.GuildIntegrationsUpdate) = .{},
    guild_audit_log_entry_create: Slot(schema.AuditLogEntry) = .{},
    auto_moderation_rule_create: Slot(schema.AutoModerationRule) = .{},
    auto_moderation_rule_update: Slot(schema.AutoModerationRule) = .{},
    auto_moderation_rule_delete: Slot(schema.AutoModerationRuleDelete) = .{},
    auto_moderation_action_execution: Slot(schema.AutoModerationActionExecution) = .{},
    application_command_permissions_update: Slot(schema.ApplicationCommandPermissionsUpdate) = .{},
    entitlement_create: Slot(schema.Entitlement) = .{},
    entitlement_update: Slot(schema.Entitlement) = .{},
    entitlement_delete: Slot(schema.Entitlement) = .{},
    subscription_create: Slot(schema.Subscription) = .{},
    subscription_update: Slot(schema.Subscription) = .{},
    subscription_delete: Slot(schema.Subscription) = .{},
    guild_scheduled_event_create: Slot(schema.GuildScheduledEvent) = .{},
    guild_scheduled_event_update: Slot(schema.GuildScheduledEvent) = .{},
    guild_scheduled_event_delete: Slot(schema.GuildScheduledEventDelete) = .{},
    guild_scheduled_event_user_add: Slot(schema.GuildScheduledEventUser) = .{},
    guild_scheduled_event_user_remove: Slot(schema.GuildScheduledEventUserRemove) = .{},
    guild_soundboard_sound_create: Slot(schema.SoundboardSound) = .{},
    guild_soundboard_sound_update: Slot(schema.SoundboardSound) = .{},
    guild_soundboard_sound_delete: Slot(schema.SoundboardSoundDelete) = .{},
    guild_soundboard_sounds_update: Slot(schema.GuildSoundboardSoundsUpdate) = .{},
    stage_instance_create: Slot(schema.StageInstance) = .{},
    stage_instance_update: Slot(schema.StageInstance) = .{},
    stage_instance_delete: Slot(schema.StageInstance) = .{},
    thread_create: Slot(std.json.Value) = .{},
    thread_update: Slot(std.json.Value) = .{},
    thread_delete: Slot(std.json.Value) = .{},
    thread_list_sync: Slot(schema.ThreadListSync) = .{},
    thread_members_update: Slot(schema.ThreadMembersUpdate) = .{},
    integration_create: Slot(schema.IntegrationEvent) = .{},
    integration_delete: Slot(schema.IntegrationEvent) = .{},
    integration_update: Slot(schema.IntegrationEvent) = .{},
    voice_channel_status_update: Slot(schema.VoiceChannelStatusUpdate) = .{},
    voice_channel_start_time_update: Slot(schema.VoiceChannelStartTimeUpdate) = .{},
    rate_limited: Slot(schema.RateLimitedEvent) = .{},
    soundboard_sounds: Slot(schema.SoundboardSoundsEvent) = .{},
    channel_info: Slot(schema.ChannelInfoEvent) = .{},
    thread_member_update: Slot(schema.ThreadMemberUpdate) = .{},
    unknown: Slot(std.json.Value) = .{},
};

pub const MemberRequest = struct {
    guild_id: []u8,
    query: []u8,
    limit: u32,
};

pub const SoundboardRequest = struct {
    guild_ids: [][]u8,
};

pub const ChannelInfoRequest = struct {
    guild_id: []u8,
    fields: [][]u8,
};

pub const VoiceRequest = struct {
    guild_id: []u8,
    channel_id: ?[]u8,
    self_mute: bool = false,
    self_deaf: bool = false,
};

pub const OwnedVoiceState = struct {
    guild_id: []u8 = "",
    channel_id: ?[]u8 = null,
    endpoint: ?[]u8 = null,
    token: ?[]u8 = null,
    session_id: ?[]u8 = null,
};

pub const ClientApplication = struct {
    _slot: usize = 0,

    fn client(self: *ClientApplication) *Client {
        return @alignCast(@fieldParentPtr("application", self));
    }

    pub fn fetch(self: *ClientApplication) !std.json.Parsed(schema.Application) {
        return self.client().rest.getCurrentApplication();
    }

    pub fn commands(self: *ClientApplication, application_id: []const u8) slash_mod.ApplicationCommands {
        return slash_mod.ApplicationCommands.init(&self.client().rest, application_id);
    }

    pub fn entitlements(self: *ClientApplication, application_id: []const u8) ApplicationEntitlements {
        return ApplicationEntitlements.init(&self.client().rest, application_id);
    }
};

pub const ApplicationEntitlements = struct {
    rest: *Rest,
    application_id: []const u8,

    pub fn init(rest: *Rest, application_id: []const u8) ApplicationEntitlements {
        return .{ .rest = rest, .application_id = application_id };
    }

    pub fn fetch(self: ApplicationEntitlements, limit: u32) !std.json.Parsed([]schema.Entitlement) {
        return self.rest.listEntitlements(self.application_id, limit);
    }

    pub fn get(self: ApplicationEntitlements, entitlement_id: []const u8) !std.json.Parsed(schema.Entitlement) {
        return self.rest.getEntitlement(self.application_id, entitlement_id);
    }

    pub fn consume(self: ApplicationEntitlements, entitlement_id: []const u8) !void {
        return self.rest.consumeEntitlement(self.application_id, entitlement_id);
    }

    pub fn createTest(self: ApplicationEntitlements, sku_id: []const u8, owner_id: []const u8, owner_type: u8) !std.json.Parsed(schema.Entitlement) {
        return self.rest.createTestEntitlement(self.application_id, sku_id, owner_id, owner_type);
    }

    pub fn deleteTest(self: ApplicationEntitlements, entitlement_id: []const u8) !void {
        return self.rest.deleteTestEntitlement(self.application_id, entitlement_id);
    }
};

pub const Client = struct {
    pub const GatewayIntentBits = intents_mod.GatewayIntentBits;
    pub const cacheWithLimits = cache_mod.cacheWithLimits;
    pub const Options = cache_mod.Options;

    allocator: std.mem.Allocator,
    io: std.Io,
    rest: Rest,
    session: session.Session,
    cache: cache_mod.Cache,
    ca: websockets.CertCache,
    token: ?[]const u8 = null,
    handlers: Handlers = .{},
    member_request: ?MemberRequest = null,
    soundboard_request: ?SoundboardRequest = null,
    channel_info_request: ?ChannelInfoRequest = null,
    voice_request: ?VoiceRequest = null,
    voice_state: ?OwnedVoiceState = null,
    guilds: guild_mod.Guilds = .{},
    channels: channel_mod.Channels = .{},
    users: user_mod.Users = .{},
    user: user_mod.ClientUser = .{},
    application: ClientApplication = .{},
    presence_request: ?gateway.PresenceData = null,
    collectors: std.ArrayListUnmanaged(*collector_mod.InteractionCollector) = .empty,
    message_collectors: std.ArrayListUnmanaged(*collector_mod.MessageCollector) = .empty,
    reaction_collectors: std.ArrayListUnmanaged(*collector_mod.ReactionCollector) = .empty,

    dm_channels: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    user_loaded: bool = false,
    shutdown_requested: std.atomic.Value(bool) = .init(false),
    encoding: websockets.Encoding = .json,
    dave_enabled: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: anytype) Client {
        const C = @TypeOf(config);
        const resolved_intents: u32 = if (@hasField(C, "intents"))
            intents_mod.of(config.intents)
        else
            0;
        const limits: cache_mod.Limits = if (@hasField(C, "cache"))
            cache_mod.parseLimits(config.cache)
        else
            .{};
        const shard = if (@hasField(C, "shard")) config.shard else null;
        const presence = if (@hasField(C, "presence")) config.presence else null;
        const encoding: websockets.Encoding = if (@hasField(C, "encoding")) config.encoding else .json;
        const dave_enabled: bool = if (@hasField(C, "dave_enabled")) config.dave_enabled else false;

        return .{
            .allocator = allocator,
            .io = io,
            .rest = Rest.init(allocator, io, ""),
            .session = session.Session.init(allocator, io, .{
                .token = "",
                .intents = resolved_intents,
                .shard = shard,
                .presence = presence,
            }),
            .cache = cache_mod.Cache.init(allocator, limits),
            .ca = websockets.CertCache.init(allocator),
            .presence_request = presence,
            .encoding = encoding,
            .dave_enabled = dave_enabled,
        };
    }

    pub fn deinit(self: *Client) void {
        for (self.collectors.items) |c| self.allocator.destroy(c);
        self.collectors.deinit(self.allocator);
        for (self.message_collectors.items) |c| {
            c.deinit();
            self.allocator.destroy(c);
        }
        self.message_collectors.deinit(self.allocator);
        for (self.reaction_collectors.items) |c| {
            c.deinit();
            self.allocator.destroy(c);
        }
        self.reaction_collectors.deinit(self.allocator);
        self.dm_channels.deinit(self.allocator);
        if (self.user_loaded) {
            self.allocator.free(self.user.id);
            self.allocator.free(self.user.username);
            self.allocator.free(self.user.discriminator);
            if (self.user.avatar) |a| self.allocator.free(a);
            self.user_loaded = false;
        }
        if (self.member_request) |*r| {
            self.allocator.free(r.guild_id);
            self.allocator.free(r.query);
        }
        if (self.soundboard_request) |*r| {
            for (r.guild_ids) |g| self.allocator.free(g);
            self.allocator.free(r.guild_ids);
        }
        if (self.channel_info_request) |*r| {
            self.allocator.free(r.guild_id);
            for (r.fields) |f| self.allocator.free(f);
            self.allocator.free(r.fields);
        }
        if (self.voice_request) |*r| {
            self.allocator.free(r.guild_id);
            if (r.channel_id) |c| self.allocator.free(c);
        }
        if (self.voice_state) |*vs| {
            self.allocator.free(vs.guild_id);
            if (vs.channel_id) |c| self.allocator.free(c);
            if (vs.endpoint) |e| self.allocator.free(e);
            if (vs.token) |t| self.allocator.free(t);
            if (vs.session_id) |s| self.allocator.free(s);
        }
        self.ca.deinit();
        self.cache.deinit();
        self.session.deinit();
        self.rest.deinit();
        if (self.token) |t| {
            @memset(@constCast(t), 0);
            self.allocator.free(t);
        }
    }

    pub fn login(self: *Client, token: []const u8) !void {
        var owned: ?[]u8 = null;
        errdefer {
            if (owned) |o| {
                @memset(@constCast(o), 0);
                self.allocator.free(o);
            }
            self.rest.token = "";
            self.session.config.token = "";
        }
        self.rest.token = token;
        self.session.config.token = token;

        var cert_job = Rest.CertLoad{ .cache = &self.ca, .io = self.io };
        var cert_group: std.Io.Group = .init;
        cert_group.async(self.io, Rest.certLoadTask, .{&cert_job});
        errdefer {
            cert_group.cancel(self.io);
            cert_group.await(self.io) catch {};
        }
        var me = try self.rest.getCurrentUser();
        defer me.deinit();

        cert_group.await(self.io) catch {};
        if (cert_job.result) |r| r catch {};

        owned = try self.allocator.dupe(u8, token);
        if (self.token) |old| {
            @memset(@constCast(old), 0);
            self.allocator.free(old);
        }
        self.token = owned;
        self.rest.token = owned.?;
        self.session.config.token = owned.?;
        owned = null;
        self.session.clearResume();

        try self.serveForever();
    }

    pub fn stop(self: *Client) void {
        self.shutdown_requested.store(true, .release);
    }

    pub fn destroy(self: *Client) void {
        self.stop();
    }

    pub fn serveForever(self: *Client) !void {
        var attempt: u32 = 0;
        while (true) {
            if (self.shutdown_requested.load(.acquire)) return;
            const started_ms = util.nowMs(self.io);
            self.serveOnce() catch |err| switch (err) {
                error.ClientShutdown => return,
                error.GatewayReconnect,
                error.GatewayReidentify,
                error.ConnectionClosed,
                error.Timeout,
                error.HeartbeatTimeout,
                error.NoHello,
                => {
                    if (self.shutdown_requested.load(.acquire)) return;
                    const nb = util.backoffAfterDrop(attempt, util.nowMs(self.io) - started_ms);
                    attempt = nb.attempt;
                    try self.io.sleep(.{ .nanoseconds = @as(i96, nb.delay_ms) * std.time.ns_per_ms }, .awake);
                    continue;
                },

                error.EndOfStream,
                error.ReadFailed,
                error.WriteFailed,
                error.ConnectionResetByPeer,
                error.SyntaxError,
                error.UnexpectedToken,
                => {
                    if (self.shutdown_requested.load(.acquire)) return;
                    std.log.warn("discord: gateway transport drop ({any}), reconnecting", .{err});
                    const nb = util.backoffAfterDrop(attempt, util.nowMs(self.io) - started_ms);
                    attempt = nb.attempt;
                    try self.io.sleep(.{ .nanoseconds = @as(i96, nb.delay_ms) * std.time.ns_per_ms }, .awake);
                    continue;
                },
                else => return err,
            };
        }
    }

    fn serveOnce(self: *Client) !void {
        var host: []const u8 = websockets.host;
        var port: u16 = websockets.port;
        var path: []const u8 = websockets.path;
        var tls = true;
        if (self.encoding == .etf) path = "/?v=10&encoding=etf";
        if (self.session.resume_url) |u| {
            if (gateway.parseGatewayUrl(u)) |t| {
                host = t.host;
                port = t.port;
                path = t.path;
                tls = t.tls;
            }
        }
        var owned_path: ?[]u8 = null;
        defer if (owned_path) |p| self.allocator.free(p);
        if (self.encoding == .etf) {
            if (std.mem.indexOf(u8, path, "encoding=json")) |idx| {
                const replaced = try self.allocator.alloc(u8, path.len - 1);
                @memcpy(replaced[0 .. idx + "encoding=".len], path[0 .. idx + "encoding=".len]);
                @memcpy(replaced[idx + "encoding=".len ..][0..3], "etf");
                @memcpy(replaced[idx + "encoding=".len + 3 ..], path[idx + "encoding=".len + 4 ..]);
                owned_path = replaced;
                path = replaced;
            }
        }
        var socket = try websockets.connectOptions(self.io, self.allocator, .{
            .host = host,
            .port = port,
            .path = path,
            .tls = tls,
            .ca = &self.ca,
            .encoding = self.encoding,
        });
        defer socket.deinit();
        try self.serve(&socket);
    }

    pub fn serve(self: *Client, socket: *websockets.Socket) !void {
        const s = &self.session;

        socket.setReadTimeout(500);
        var hello_msg: ?websockets.Message = null;
        const hello_deadline = util.nowMs(self.io) + 10000;
        while (hello_msg == null) {
            if (self.shutdown_requested.load(.acquire)) return error.ClientShutdown;
            hello_msg = try socket.read();
            if (hello_msg == null and util.nowMs(self.io) >= hello_deadline) return error.NoHello;
        }
        defer socket.done(hello_msg.?);
        const hello_text = websockets.messageData(hello_msg.?) orelse return error.NoHello;
        s.hb.reset(try gateway.parseHello(self.allocator, hello_text), util.nowMs(self.io));

        if (s.session_id != null) {
            const resume_msg = try s.resumePayload(self.allocator);
            defer self.allocator.free(resume_msg);
            try socket.sendText(resume_msg);
        } else {
            const identify = try s.identifyPayload(self.allocator);
            defer self.allocator.free(identify);
            try socket.sendText(identify);
        }

        socket.setReadTimeout(1000);

        while (true) {
            if (self.shutdown_requested.load(.acquire)) return error.ClientShutdown;
            const maybe = try socket.read();
            if (maybe) |m| {
                defer socket.done(m);
                if (m.type == .close) {
                    if (websockets.closeCode(m)) |code| {
                        std.log.warn("discord: gateway closed connection (code {d}: {s})", .{ code, gateway.closeCodeName(code) });
                        if (gateway.canResume(code)) return error.GatewayReconnect;
                        return error.GatewayClosed;
                    }
                    return error.GatewayReconnect;
                }
                if (websockets.messageData(m)) |data| {
                    try self.handleEnvelope(data);
                }
            }
            switch (try s.hb.poll(util.nowMs(self.io))) {
                .send => {
                    var hb_buf: [32]u8 = undefined;
                    try socket.sendText(gateway.encodeHeartbeatBuf(s.seq, &hb_buf));
                },
                .wait => {},
            }
            if (self.presence_request) |p| {
                const payload = try gateway.encodePresenceUpdate(self.allocator, p);
                defer self.allocator.free(payload);
                try socket.sendText(payload);
                self.presence_request = null;
            }
            if (self.member_request) |r| {
                const payload = try gateway.encodeRequestGuildMembers(self.allocator, r.guild_id, r.query, r.limit);
                defer self.allocator.free(payload);
                try socket.sendText(payload);
                self.allocator.free(r.guild_id);
                self.allocator.free(r.query);
                self.member_request = null;
            }
            if (self.soundboard_request) |r| {
                const payload = try gateway.encodeRequestSoundboardSounds(self.allocator, r.guild_ids);
                defer self.allocator.free(payload);
                try socket.sendText(payload);
                for (r.guild_ids) |g| self.allocator.free(g);
                self.allocator.free(r.guild_ids);
                self.soundboard_request = null;
            }
            if (self.channel_info_request) |r| {
                const payload = try gateway.encodeRequestChannelInfo(self.allocator, r.guild_id, r.fields);
                defer self.allocator.free(payload);
                try socket.sendText(payload);
                self.allocator.free(r.guild_id);
                for (r.fields) |f| self.allocator.free(f);
                self.allocator.free(r.fields);
                self.channel_info_request = null;
            }
            if (self.voice_request) |r| {
                const payload = try gateway.encodeVoiceStateUpdate(self.allocator, r.guild_id, r.channel_id, r.self_mute, r.self_deaf);
                defer self.allocator.free(payload);
                try socket.sendText(payload);
                self.allocator.free(r.guild_id);
                if (r.channel_id) |c| self.allocator.free(c);
                self.voice_request = null;
            }

            const now_ms = util.nowMs(self.io);
            const due_in: i64 = s.hb.next_ms - now_ms;
            const read_timeout: u32 = if (s.hb.requested or due_in <= 0)
                1
            else if (due_in < 1000)
                @intCast(due_in)
            else
                1000;
            socket.setReadTimeout(read_timeout);
        }
    }

    pub fn on(self: *Client, comptime ev: anytype, handler: anytype) void {
        const t = comptime events.normalize(ev);
        const H = *const fn (*Client, events.Payload(t)) void;
        const h: H = handler;
        @field(self.handlers, @tagName(t)).on = h;
    }

    pub fn once(self: *Client, comptime ev: anytype, handler: anytype) void {
        const t = comptime events.normalize(ev);
        const H = *const fn (*Client, events.Payload(t)) void;
        const h: H = handler;
        @field(self.handlers, @tagName(t)).once = h;
    }

    pub fn off(self: *Client, comptime ev: anytype) void {
        const t = comptime events.normalize(ev);
        const slot = &@field(self.handlers, @tagName(t));
        slot.on = null;
        slot.once = null;
    }

    pub fn emit(self: *Client, comptime t: events.Type, payload: events.Payload(t)) void {
        self.dispatch(t, payload);
    }

    pub fn requestGuildMembers(self: *Client, guild_id: []const u8) !void {
        return self.requestGuildMembersQuery(guild_id, "", 0);
    }

    pub fn requestGuildMembersQuery(self: *Client, guild_id: []const u8, query: []const u8, limit: u32) !void {
        if (self.member_request) |*r| {
            self.allocator.free(r.guild_id);
            self.allocator.free(r.query);
        }
        self.member_request = .{
            .guild_id = try self.allocator.dupe(u8, guild_id),
            .query = try self.allocator.dupe(u8, query),
            .limit = limit,
        };
    }

    pub fn requestSoundboardSounds(self: *Client, guild_ids: []const []const u8) !void {
        if (self.soundboard_request) |*r| {
            for (r.guild_ids) |g| self.allocator.free(g);
            self.allocator.free(r.guild_ids);
        }
        const owned = try self.allocator.alloc([]u8, guild_ids.len);
        var filled: usize = 0;
        errdefer {
            for (owned[0..filled]) |g| self.allocator.free(g);
            self.allocator.free(owned);
        }
        while (filled < guild_ids.len) : (filled += 1) {
            owned[filled] = try self.allocator.dupe(u8, guild_ids[filled]);
        }
        self.soundboard_request = .{ .guild_ids = owned };
    }

    pub fn requestChannelInfo(self: *Client, guild_id: []const u8, fields: []const []const u8) !void {
        if (self.channel_info_request) |*r| {
            self.allocator.free(r.guild_id);
            for (r.fields) |f| self.allocator.free(f);
            self.allocator.free(r.fields);
        }
        const owned_fields = try self.allocator.alloc([]u8, fields.len);
        var filled: usize = 0;
        errdefer {
            for (owned_fields[0..filled]) |f| self.allocator.free(f);
            self.allocator.free(owned_fields);
        }
        while (filled < fields.len) : (filled += 1) {
            owned_fields[filled] = try self.allocator.dupe(u8, fields[filled]);
        }
        self.channel_info_request = .{
            .guild_id = try self.allocator.dupe(u8, guild_id),
            .fields = owned_fields,
        };
    }

    pub fn openVoiceSession(self: *Client) !voice_mod.VoiceSession {
        const vs = self.voice_state orelse return error.VoiceNotReady;
        const endpoint = vs.endpoint orelse return error.VoiceNotReady;
        const token = vs.token orelse return error.VoiceNotReady;
        const session_id = vs.session_id orelse return error.VoiceNotReady;
        if (!self.user_loaded) return error.VoiceNotReady;
        var sess = voice_mod.VoiceSession.init(self.allocator, self.io);
        sess.dave_enabled = self.dave_enabled;
        errdefer sess.deinit();
        try sess.connect(endpoint, vs.guild_id, token, session_id, self.user.id);
        return sess;
    }

    pub fn voiceConnection(self: *Client) ?voice_mod.VoiceConnection {
        const vs = self.voice_state orelse return null;
        var conn = voice_mod.VoiceConnection.init(vs.guild_id, vs.channel_id orelse "");
        conn.endpoint = vs.endpoint;
        conn.token = vs.token;
        conn.session_id = vs.session_id;
        return conn;
    }

    fn dispatch(self: *Client, comptime t: events.Type, payload: events.Payload(t)) void {
        const slot = &@field(self.handlers, @tagName(t));
        if (slot.on) |f| f(self, payload);
        if (slot.once) |o| {
            slot.once = null;
            o(self, payload);
        }
    }

    fn dispatchValue(self: *Client, t: events.Type, d: ?std.json.Value) !void {
        const value = d orelse return;
        try self.cache.update(t, value);
        if (t == .ready) {
            var parsed = try std.json.parseFromValue(schema.Ready, self.allocator, value, .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            try self.session.storeReady(parsed.value.session_id, parsed.value.resume_gateway_url);

            const new_id = try self.allocator.dupe(u8, parsed.value.user.id);
            errdefer self.allocator.free(new_id);
            const new_username = try self.allocator.dupe(u8, parsed.value.user.username);
            errdefer self.allocator.free(new_username);
            const new_discriminator = try self.allocator.dupe(u8, parsed.value.user.discriminator);
            errdefer self.allocator.free(new_discriminator);
            const new_avatar: ?[]u8 = if (parsed.value.user.avatar) |a| try self.allocator.dupe(u8, a) else null;
            errdefer if (new_avatar) |a| self.allocator.free(a);
            if (self.user_loaded) {
                self.allocator.free(self.user.id);
                self.allocator.free(self.user.username);
                self.allocator.free(self.user.discriminator);
                if (self.user.avatar) |a| self.allocator.free(a);
            }
            self.user.id = new_id;
            self.user.username = new_username;
            self.user.discriminator = new_discriminator;
            self.user.avatar = new_avatar;
            self.user.bot = parsed.value.user.bot;
            self.user_loaded = true;
        }
        if (t == .voice_server_update) {
            if (std.json.parseFromValue(schema.VoiceServerUpdate, self.allocator, value, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed })) |parsed| {
                var owned = parsed;
                defer owned.deinit();
                const new_guild = self.allocator.dupe(u8, owned.value.guild_id) catch null;
                const new_token = self.allocator.dupe(u8, owned.value.token) catch null;
                const new_endpoint: ?[]u8 = if (owned.value.endpoint) |e| self.allocator.dupe(u8, e) catch null else null;
                if (new_guild != null and new_token != null) {
                    if (self.voice_state) |*vs| {
                        self.allocator.free(vs.guild_id);
                        if (vs.token) |old| self.allocator.free(old);
                        if (vs.endpoint) |old| self.allocator.free(old);
                        vs.guild_id = new_guild.?;
                        vs.token = new_token;
                        vs.endpoint = new_endpoint;
                    } else {
                        self.voice_state = .{
                            .guild_id = new_guild.?,
                            .token = new_token,
                            .endpoint = new_endpoint,
                        };
                    }
                } else {
                    if (new_guild) |g| self.allocator.free(g);
                    if (new_token) |tok| self.allocator.free(tok);
                    if (new_endpoint) |e| self.allocator.free(e);
                }
            } else |_| {}
        }
        if (t == .voice_state_update and self.user_loaded) {
            if (std.json.parseFromValue(schema.VoiceState, self.allocator, value, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed })) |parsed| {
                var owned = parsed;
                defer owned.deinit();
                if (std.mem.eql(u8, owned.value.user_id, self.user.id)) {
                    const new_session: ?[]u8 = if (owned.value.session_id.len > 0) self.allocator.dupe(u8, owned.value.session_id) catch null else null;
                    const new_channel: ?[]u8 = if (owned.value.channel_id) |c| self.allocator.dupe(u8, c) catch null else null;
                    const new_guild: ?[]u8 = if (owned.value.guild_id) |g| self.allocator.dupe(u8, g) catch null else null;
                    if (self.voice_state) |*vs| {
                        if (new_session) |s| {
                            if (vs.session_id) |old| self.allocator.free(old);
                            vs.session_id = s;
                        }
                        if (owned.value.channel_id == null or new_channel != null) {
                            if (vs.channel_id) |old| self.allocator.free(old);
                            vs.channel_id = new_channel;
                        }
                        if (new_guild) |g| {
                            self.allocator.free(vs.guild_id);
                            vs.guild_id = g;
                        }
                    } else if (new_guild != null) {
                        self.voice_state = .{
                            .guild_id = new_guild.?,
                            .channel_id = new_channel,
                            .session_id = new_session,
                        };
                    } else {
                        if (new_session) |s| self.allocator.free(s);
                        if (new_channel) |c| self.allocator.free(c);
                    }
                }
            } else |_| {}
        }
        if (t == .message_create and self.message_collectors.items.len > 0) {
            if (std.json.parseFromValue(schema.Message, self.allocator, value, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed })) |parsed_msg| {
                var owned_msg = parsed_msg;
                defer owned_msg.deinit();
                const now = util.nowMs(self.io);
                var ci: usize = 0;
                while (ci < self.message_collectors.items.len) {
                    const c = self.message_collectors.items[ci];
                    if (c.ended or c.checkExpired(now)) {
                        c.deinit();
                        self.allocator.destroy(c);
                        _ = self.message_collectors.swapRemove(ci);
                        continue;
                    }
                    _ = c.handleMessage(owned_msg.value, now);
                    if (c.ended) {
                        c.deinit();
                        self.allocator.destroy(c);
                        _ = self.message_collectors.swapRemove(ci);
                    } else {
                        ci += 1;
                    }
                }
            } else |_| {}
        }
        if (t == .message_reaction_add and self.reaction_collectors.items.len > 0) {
            if (std.json.parseFromValue(schema.MessageReaction, self.allocator, value, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed })) |parsed_reaction| {
                var owned_reaction = parsed_reaction;
                defer owned_reaction.deinit();
                const now = util.nowMs(self.io);
                var ci: usize = 0;
                while (ci < self.reaction_collectors.items.len) {
                    const c = self.reaction_collectors.items[ci];
                    if (c.ended or c.checkExpired(now)) {
                        c.deinit();
                        self.allocator.destroy(c);
                        _ = self.reaction_collectors.swapRemove(ci);
                        continue;
                    }
                    _ = c.handleReaction(owned_reaction.value, now);
                    if (c.ended) {
                        c.deinit();
                        self.allocator.destroy(c);
                        _ = self.reaction_collectors.swapRemove(ci);
                    } else {
                        ci += 1;
                    }
                }
            } else |_| {}
        }
        if (t == .interaction_create) {
            const slot = &@field(self.handlers, @tagName(.interaction_create));
            const want_collectors = self.collectors.items.len > 0;
            if (want_collectors or slot.on != null or slot.once != null) {
                var parsed_inter = std.json.parseFromValue(schema.Interaction, self.allocator, value, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed }) catch |err| {
                    const raw_json = std.json.Stringify.valueAlloc(self.allocator, value, .{}) catch "<?>";
                    defer if (!std.mem.eql(u8, raw_json, "<?>")) self.allocator.free(raw_json);
                    std.log.warn("discord: failed to parse payload for event interaction_create: {any}\nPayload: {s}", .{ err, raw_json });
                    return;
                };
                defer parsed_inter.deinit();
                if (want_collectors) {
                    const now = util.nowMs(self.io);
                    var ci: usize = 0;
                    while (ci < self.collectors.items.len) {
                        const c = self.collectors.items[ci];
                        if (c.ended or c.checkExpired(now)) {
                            self.allocator.destroy(c);
                            _ = self.collectors.swapRemove(ci);
                            continue;
                        }
                        _ = c.handleInteraction(parsed_inter.value, now);
                        if (c.ended) {
                            self.allocator.destroy(c);
                            _ = self.collectors.swapRemove(ci);
                        } else {
                            ci += 1;
                        }
                    }
                }
                self.dispatch(.interaction_create, parsed_inter.value);
                return;
            }
            return;
        }
        switch (t) {
            inline else => |tag| {
                const slot = &@field(self.handlers, @tagName(tag));
                if (slot.on == null and slot.once == null) return;

                const P = events.Payload(tag);
                if (P == void) {
                    self.dispatch(tag, {});
                    return;
                }

                var parsed = std.json.parseFromValue(P, self.allocator, value, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed }) catch |err| {
                    std.log.warn("discord: failed to parse payload for event {s}: {any}", .{ @tagName(tag), err });
                    return;
                };
                defer parsed.deinit();
                self.dispatch(tag, parsed.value);
            },
        }
    }

    fn eventWanted(self: *Client, t: events.Type) bool {
        if (t == .ready) return true;
        if (t == .message_create and self.message_collectors.items.len > 0) return true;
        if (t == .message_reaction_add and self.reaction_collectors.items.len > 0) return true;
        switch (t) {
            .interaction_create => {
                const slot = &@field(self.handlers, "interaction_create");
                return self.collectors.items.len > 0 or slot.on != null or slot.once != null;
            },
            inline else => |tag| {
                const slot = &@field(self.handlers, @tagName(tag));
                if (slot.on != null or slot.once != null) return true;
                return self.cache.wantsUpdate(t);
            },
        }
    }

    fn handleEnvelope(self: *Client, text: []const u8) !void {
        const s = &self.session;

        const head = gateway.scanEnvelopeHead(self.allocator, text) catch {
            var parsed_head = try gateway.decodeHead(self.allocator, text);
            defer parsed_head.deinit();
            const op_fb = gateway.Op.fromInt(parsed_head.value.op);
            if (op_fb == .Dispatch) {
                s.trackDispatch(parsed_head.value.s);
                const t_fb = events.classify(parsed_head.value.t);
                if (!self.eventWanted(t_fb)) return;
                var env = try gateway.decode(self.allocator, text);
                defer env.deinit();
                try self.dispatchValue(t_fb, env.value.d);
                return;
            }
            return self.handleControlEnvelope(op_fb, text);
        };
        const op = gateway.Op.fromInt(head.op);
        if (op == .Dispatch) {
            s.trackDispatch(head.s);
            const t = events.classify(head.t);
            if (!self.eventWanted(t)) return;
            var env = try gateway.decode(self.allocator, text);
            defer env.deinit();
            try self.dispatchValue(t, env.value.d);
            return;
        }
        return self.handleControlEnvelope(op, text);
    }

    fn handleControlEnvelope(self: *Client, op: gateway.Op, text: []const u8) !void {
        const s = &self.session;
        var env = try gateway.decode(self.allocator, text);
        defer env.deinit();
        switch (op) {
            .heartbeat => {
                s.hb.request();
            },
            .reconnect => {
                return error.GatewayReconnect;
            },
            .invalid_session => {
                if (env.value.d) |d| {
                    switch (d) {
                        .bool => |resumable| {
                            if (resumable) return error.GatewayReconnect;
                        },
                        else => {},
                    }
                }
                self.session.clearResume();
                return error.GatewayReidentify;
            },
            .hello => {
                if (env.value.d) |d| {
                    if (d == .object) {
                        if (d.object.get("heartbeat_interval")) |iv| {
                            const interval: ?u64 = switch (iv) {
                                .integer => |n| if (n >= 0) @intCast(n) else null,
                                .float => |f| if (std.math.isFinite(f) and f >= 0 and f <= 3_600_000.0) @intFromFloat(f) else null,
                                else => null,
                            };
                            if (interval) |ms| s.hb.setInterval(ms);
                        }
                    }
                }
            },
            .heartbeat_ack => {
                s.hb.onAck();
            },
            else => {},
        }
    }

    pub fn joinVoiceChannel(self: *Client, options: anytype) !voice_mod.VoiceConnection {
        const O = @TypeOf(options);
        const guild_id = if (@hasField(O, "guild_id")) options.guild_id else if (@hasField(O, "guildId")) options.guildId else return error.MissingGuildId;
        const channel_id = if (@hasField(O, "channel_id")) options.channel_id else if (@hasField(O, "channelId")) options.channelId else return error.MissingChannelId;
        const self_mute = if (@hasField(O, "self_mute")) options.self_mute else if (@hasField(O, "selfMute")) options.selfMute else false;
        const self_deaf = if (@hasField(O, "self_deaf")) options.self_deaf else if (@hasField(O, "selfDeaf")) options.selfDeaf else false;

        if (self.voice_request) |*r| {
            self.allocator.free(r.guild_id);
            if (r.channel_id) |c| self.allocator.free(c);
        }
        const owned_guild = try self.allocator.dupe(u8, guild_id);
        errdefer self.allocator.free(owned_guild);
        const owned_channel = try self.allocator.dupe(u8, channel_id);
        self.voice_request = .{
            .guild_id = owned_guild,
            .channel_id = owned_channel,
            .self_mute = self_mute,
            .self_deaf = self_deaf,
        };

        var conn = voice_mod.VoiceConnection.init(guild_id, channel_id);
        conn.self_mute = self_mute;
        conn.self_deaf = self_deaf;
        return conn;
    }

    pub fn setPresence(self: *Client, presence: gateway.PresenceData) !void {
        self.session.config.presence = presence;
        self.presence_request = presence;
    }

    pub fn createMessageComponentCollector(self: *Client, options: collector_mod.InteractionCollectorOptions) !*collector_mod.InteractionCollector {
        const col = try self.allocator.create(collector_mod.InteractionCollector);
        errdefer self.allocator.destroy(col);
        col.* = collector_mod.InteractionCollector.init(self.allocator, options, util.nowMs(self.io));
        try self.collectors.append(self.allocator, col);
        return col;
    }

    pub fn createMessageCollector(self: *Client, options: collector_mod.MessageCollectorOptions) !*collector_mod.MessageCollector {
        const col = try self.allocator.create(collector_mod.MessageCollector);
        errdefer self.allocator.destroy(col);
        col.* = collector_mod.MessageCollector.init(self.allocator, options, util.nowMs(self.io));
        try self.message_collectors.append(self.allocator, col);
        return col;
    }

    pub fn createReactionCollector(self: *Client, options: collector_mod.ReactionCollectorOptions) !*collector_mod.ReactionCollector {
        const col = try self.allocator.create(collector_mod.ReactionCollector);
        errdefer self.allocator.destroy(col);
        col.* = collector_mod.ReactionCollector.init(self.allocator, options, util.nowMs(self.io));
        try self.reaction_collectors.append(self.allocator, col);
        return col;
    }

    pub fn leaveVoiceChannel(self: *Client, guild_id: []const u8) !void {
        if (self.voice_request) |*r| {
            self.allocator.free(r.guild_id);
            if (r.channel_id) |c| self.allocator.free(c);
        }
        self.voice_request = .{
            .guild_id = try self.allocator.dupe(u8, guild_id),
            .channel_id = null,
            .self_mute = false,
            .self_deaf = false,
        };
    }
};

fn decodeHexBytes(comptime N: usize, text: []const u8) ?[N]u8 {
    if (text.len != N * 2) return null;
    var out: [N]u8 = undefined;
    for (0..N) |i| {
        const hi = std.ascii.toLower(text[i * 2]);
        const lo = std.ascii.toLower(text[i * 2 + 1]);
        const hv = std.fmt.charToDigit(hi, 16) catch return null;
        const lv = std.fmt.charToDigit(lo, 16) catch return null;
        out[i] = @as(u8, @intCast(hv)) * 16 + @as(u8, @intCast(lv));
    }
    return out;
}

pub fn verifyWebhookSignature(allocator: std.mem.Allocator, public_key_hex: []const u8, signature_hex: []const u8, timestamp: []const u8, body: []const u8) bool {
    const public_key_bytes = decodeHexBytes(32, public_key_hex) orelse return false;
    const signature_bytes = decodeHexBytes(64, signature_hex) orelse return false;
    const public_key = std.crypto.sign.Ed25519.PublicKey.fromBytes(public_key_bytes) catch return false;
    const signature = std.crypto.sign.Ed25519.Signature.fromBytes(signature_bytes);
    const message = allocator.alloc(u8, timestamp.len + body.len) catch return false;
    defer allocator.free(message);
    @memcpy(message[0..timestamp.len], timestamp);
    @memcpy(message[timestamp.len..], body);
    signature.verify(message, public_key) catch return false;
    return true;
}

pub fn parseWebhookEvent(allocator: std.mem.Allocator, body: []const u8) !std.json.Parsed(schema.WebhookEventPayload) {
    return schema.parse(schema.WebhookEventPayload, allocator, body);
}

pub const ShardManager = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    token: []u8,
    shard_count: u32,
    intents: u32,
    limits: cache_mod.Limits = .{},
    presence: ?gateway.PresenceData = null,
    base_url: ?[]u8 = null,
    on_shard: *const fn (shard_index: u32, shard_count: u32, client: *Client) void,
    clients: []*Client = &.{},
    threads: []std.Thread = &.{},
    results: []?anyerror = &.{},
    started: bool = false,
    max_concurrency: u32 = 1,
    identify_delay_ms: u64 = 5000,

    pub fn initRecommended(allocator: std.mem.Allocator, io: std.Io, rest: *Rest, token: []const u8, intents: u32, limits: cache_mod.Limits, presence: ?gateway.PresenceData, on_shard: *const fn (u32, u32, *Client) void) !ShardManager {
        var info = try rest.getGatewayBot();
        defer info.deinit();
        var mgr = try init(allocator, io, token, @max(info.value.shards, 1), intents, limits, presence, on_shard);
        mgr.max_concurrency = @max(info.value.session_start_limit.max_concurrency, 1);
        return mgr;
    }

    pub fn init(allocator: std.mem.Allocator, io: std.Io, token: []const u8, shard_count: u32, intents: u32, limits: cache_mod.Limits, presence: ?gateway.PresenceData, on_shard: *const fn (u32, u32, *Client) void) !ShardManager {
        return .{
            .allocator = allocator,
            .io = io,
            .token = try allocator.dupe(u8, token),
            .shard_count = shard_count,
            .intents = intents,
            .limits = limits,
            .presence = presence,
            .on_shard = on_shard,
        };
    }

    pub fn deinit(self: *ShardManager) void {
        if (self.started) self.join();
        for (self.clients) |c| {
            c.deinit();
            self.allocator.destroy(c);
        }
        self.allocator.free(self.clients);
        self.allocator.free(self.threads);
        self.allocator.free(self.results);
        if (self.base_url) |b| self.allocator.free(b);
        @memset(self.token, 0);
        self.allocator.free(self.token);
        self.* = undefined;
    }

    pub fn client(self: *ShardManager, shard_index: u32) *Client {
        return self.clients[shard_index];
    }

    pub fn shardCount(self: *const ShardManager) u32 {
        return self.shard_count;
    }

    fn shardMain(self: *ShardManager, shard_index: u32) void {
        const c = self.clients[shard_index];
        c.login(self.token) catch |e| {
            self.results[shard_index] = e;
            return;
        };
    }

    pub fn start(self: *ShardManager) !void {
        if (self.started) return error.AlreadyStarted;
        const n = self.shard_count;
        const clients = try self.allocator.alloc(*Client, n);
        var created: usize = 0;
        errdefer {
            for (clients[0..created]) |c| {
                c.deinit();
                self.allocator.destroy(c);
            }
            self.allocator.free(clients);
        }
        errdefer {
            self.allocator.free(self.threads);
            self.threads = &.{};
        }
        errdefer {
            self.allocator.free(self.results);
            self.results = &.{};
        }
        self.threads = try self.allocator.alloc(std.Thread, n);
        self.results = try self.allocator.alloc(?anyerror, n);
        for (self.results) |*r| r.* = null;
        while (created < n) : (created += 1) {
            const c = try self.allocator.create(Client);
            errdefer self.allocator.destroy(c);
            c.* = Client.init(self.allocator, self.io, .{
                .shard = .{ @as(u32, @intCast(created)), n },
                .cache = self.limits,
            });
            c.session.config.intents = self.intents;
            if (self.presence) |p| {
                c.session.config.presence = p;
                c.presence_request = p;
            }
            if (self.base_url) |b| c.rest.base_url = b;
            clients[created] = c;
            self.on_shard(@intCast(created), n, c);
        }
        self.clients = clients;
        self.started = true;
        var spawned: usize = 0;
        errdefer {
            for (self.threads[0..spawned]) |*t| t.join();
            self.started = false;
        }
        while (spawned < n) {
            const batch_end = @min(spawned + self.max_concurrency, n);
            while (spawned < batch_end) : (spawned += 1) {
                self.threads[spawned] = try std.Thread.spawn(.{}, shardMain, .{ self, @as(u32, @intCast(spawned)) });
            }
            if (batch_end < n and self.identify_delay_ms > 0) {
                self.io.sleep(.{ .nanoseconds = @as(i96, @intCast(self.identify_delay_ms)) * std.time.ns_per_ms }, .awake) catch {};
            }
        }
    }

    pub fn stop(self: *ShardManager) void {
        for (self.clients) |c| c.stop();
    }

    pub fn join(self: *ShardManager) void {
        if (!self.started) return;
        for (self.threads) |*t| t.join();
        self.started = false;
    }
};

pub const WebhookClient = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    rest: Rest,
    id: []const u8,
    token: []const u8,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, id: []const u8, token: []const u8) WebhookClient {
        return .{
            .allocator = allocator,
            .io = io,
            .rest = Rest.init(allocator, io, ""),
            .id = id,
            .token = token,
        };
    }

    pub fn deinit(self: *WebhookClient) void {
        self.rest.deinit();
    }

    pub fn send(self: *WebhookClient, content: []const u8) !std.json.Parsed(schema.Message) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .content = content }, .{});
        defer self.allocator.free(body);
        return self.rest.executeWebhook(self.id, self.token, body);
    }

    pub fn sendRich(self: *WebhookClient, opts: Rest.MessageCreate) !std.json.Parsed(schema.Message) {
        const body = try Rest.messageCreateBody(self.allocator, opts);
        defer self.allocator.free(body);
        return self.rest.executeWebhook(self.id, self.token, body);
    }

    pub fn editMessage(self: *WebhookClient, message_id: []const u8, content: []const u8) !std.json.Parsed(schema.Message) {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .content = content }, .{});
        defer self.allocator.free(body);
        return self.rest.editWebhookMessage(self.id, self.token, message_id, body);
    }

    pub fn deleteMessage(self: *WebhookClient, message_id: []const u8) !void {
        return self.rest.deleteWebhookMessage(self.id, self.token, message_id);
    }
};
