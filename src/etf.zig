const std = @import("std");

const max_depth: usize = 100;

pub const DecodeError = error{ EndOfStream, InvalidEtf, UnsupportedTerm, Overflow } || std.mem.Allocator.Error;

const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn byte(self: *Cursor) !u8 {
        if (self.pos >= self.bytes.len) return error.EndOfStream;
        defer self.pos += 1;
        return self.bytes[self.pos];
    }

    fn take(self: *Cursor, n: usize) ![]const u8 {
        if (self.pos + n > self.bytes.len) return error.EndOfStream;
        defer self.pos += n;
        return self.bytes[self.pos .. self.pos + n];
    }

    fn u8v(self: *Cursor) !u8 {
        return self.byte();
    }

    fn u16v(self: *Cursor) !u16 {
        const b = try self.take(2);
        return std.mem.readInt(u16, b[0..2], .big);
    }

    fn u32v(self: *Cursor) !u32 {
        const b = try self.take(4);
        return std.mem.readInt(u32, b[0..4], .big);
    }

    fn i32v(self: *Cursor) !i32 {
        const b = try self.take(4);
        return std.mem.readInt(i32, b[0..4], .big);
    }

    fn f64v(self: *Cursor) !f64 {
        const b = try self.take(8);
        return @bitCast(std.mem.readInt(u64, b[0..8], .big));
    }
};

fn atomValue(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    if (std.mem.eql(u8, bytes, "nil")) return .null;
    if (std.mem.eql(u8, bytes, "true")) return .{ .bool = true };
    if (std.mem.eql(u8, bytes, "false")) return .{ .bool = false };
    return .{ .string = try allocator.dupe(u8, bytes) };
}

fn decodeValue(allocator: std.mem.Allocator, cur: *Cursor, depth: usize) DecodeError!std.json.Value {
    if (depth > max_depth) return error.InvalidEtf;
    const tag = try cur.byte();
    return switch (tag) {
        97 => .{ .integer = try cur.u8v() },
        98 => .{ .integer = try cur.i32v() },
        70 => .{ .float = try cur.f64v() },
        99 => blk: {
            const raw = try cur.take(31);
            const end = std.mem.findScalar(u8, raw, 0) orelse raw.len;
            const text = std.mem.trim(u8, raw[0..end], " ");
            break :blk .{ .float = std.fmt.parseFloat(f64, text) catch return error.InvalidEtf };
        },
        100 => blk: {
            const len = try cur.u16v();
            break :blk try atomValue(allocator, try cur.take(len));
        },
        115 => blk: {
            const len = try cur.u8v();
            break :blk try atomValue(allocator, try cur.take(len));
        },
        118 => blk: {
            const len = try cur.u16v();
            break :blk try atomValue(allocator, try cur.take(len));
        },
        106 => .null,
        104 => blk: {
            const arity = try cur.u8v();
            const arr = try decodeArray(allocator, cur, arity, depth);
            break :blk .{ .array = arr };
        },
        105 => blk: {
            const arity = try cur.u32v();
            const arr = try decodeArray(allocator, cur, arity, depth);
            break :blk .{ .array = arr };
        },
        107 => blk: {
            const len = try cur.u16v();
            const raw = try cur.take(len);
            var printable = true;
            for (raw) |b| {
                if (b >= 128) printable = false;
            }
            if (printable) {
                break :blk .{ .string = try allocator.dupe(u8, raw) };
            }
            var arr = std.json.Array.init(allocator);
            errdefer arr.deinit();
            try arr.ensureTotalCapacity(raw.len);
            for (raw) |b| arr.appendAssumeCapacity(.{ .integer = b });
            break :blk .{ .array = arr };
        },
        108 => blk: {
            const len = try cur.u32v();
            const arr = try decodeArray(allocator, cur, len, depth);
            const tail = try cur.byte();
            if (tail != 106) return error.InvalidEtf;
            break :blk .{ .array = arr };
        },
        109 => blk: {
            const len = try cur.u32v();
            break :blk .{ .string = try allocator.dupe(u8, try cur.take(len)) };
        },
        110 => blk: {
            const n = try cur.u8v();
            break :blk .{ .integer = try decodeBigInt(cur, n) };
        },
        111 => blk: {
            const n = try cur.u32v();
            if (n > 16) return error.InvalidEtf;
            break :blk .{ .integer = try decodeBigInt(cur, n) };
        },
        116 => blk: {
            const arity = try cur.u32v();
            var obj: std.json.ObjectMap = .empty;
            errdefer obj.deinit(allocator);
            try obj.ensureTotalCapacity(allocator, @intCast(arity));
            var i: u32 = 0;
            while (i < arity) : (i += 1) {
                const key_val = try decodeValue(allocator, cur, depth + 1);
                const key = switch (key_val) {
                    .string => |st| st,
                    else => return error.InvalidEtf,
                };
                const val = try decodeValue(allocator, cur, depth + 1);
                obj.putAssumeCapacity(key, val);
            }
            break :blk .{ .object = obj };
        },
        else => return error.UnsupportedTerm,
    };
}

fn decodeArray(allocator: std.mem.Allocator, cur: *Cursor, len: usize, depth: usize) DecodeError!std.json.Array {
    if (len > 1_000_000) return error.InvalidEtf;
    var arr = std.json.Array.init(allocator);
    errdefer arr.deinit();
    try arr.ensureTotalCapacity(len);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        arr.appendAssumeCapacity(try decodeValue(allocator, cur, depth + 1));
    }
    return arr;
}

fn decodeBigInt(cur: *Cursor, digits_len: usize) !i64 {
    const sign = try cur.byte();
    if (digits_len == 0) return 0;
    if (digits_len > 16) return error.Overflow;
    const raw = try cur.take(digits_len);
    var magnitude: u128 = 0;
    var i: usize = digits_len;
    while (i > 0) {
        i -= 1;
        magnitude = (magnitude << 8) | raw[i];
    }
    if (sign == 0) {
        if (magnitude > std.math.maxInt(i64)) return error.Overflow;
        return @intCast(magnitude);
    }
    if (sign != 1) return error.InvalidEtf;
    if (magnitude > @as(u128, 1) << 63) return error.Overflow;
    if (magnitude == @as(u128, 1) << 63) return std.math.minInt(i64);
    return -@as(i64, @intCast(magnitude));
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    var cur = Cursor{ .bytes = bytes };
    if (bytes.len > 0 and bytes[0] == 131) {
        cur.pos = 1;
    }
    const value = try decodeValue(allocator, &cur, 0);
    if (cur.pos != bytes.len) return error.InvalidEtf;
    return value;
}

fn encodeValue(w: *std.Io.Writer, value: std.json.Value, depth: usize) !void {
    if (depth > max_depth) return error.InvalidEtf;
    switch (value) {
        .null => try w.writeByte(106),
        .bool => |b| try encodeAtom(w, if (b) "true" else "false"),
        .integer => |n| try encodeInteger(w, n),
        .float => |f| {
            try w.writeByte(70);
            try w.writeAll(&std.mem.toBytes(std.mem.bigToNative(u64, @bitCast(f))));
        },
        .string => |st| try encodeBinary(w, st),
        .number_string => |st| try encodeBinary(w, st),
        .array => |arr| {
            try w.writeByte(108);
            try w.writeAll(&std.mem.toBytes(std.mem.bigToNative(u32, @intCast(arr.items.len))));
            for (arr.items) |item| try encodeValue(w, item, depth + 1);
            try w.writeByte(106);
        },
        .object => |obj| {
            try w.writeByte(116);
            try w.writeAll(&std.mem.toBytes(std.mem.bigToNative(u32, @intCast(obj.count()))));
            var it = obj.iterator();
            while (it.next()) |kv| {
                try encodeBinary(w, kv.key_ptr.*);
                try encodeValue(w, kv.value_ptr.*, depth + 1);
            }
        },
    }
}

fn encodeAtom(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte(100);
    try w.writeAll(&std.mem.toBytes(std.mem.bigToNative(u16, @intCast(text.len))));
    try w.writeAll(text);
}

fn encodeBinary(w: *std.Io.Writer, bytes: []const u8) !void {
    try w.writeByte(109);
    try w.writeAll(&std.mem.toBytes(std.mem.bigToNative(u32, @intCast(bytes.len))));
    try w.writeAll(bytes);
}

fn encodeInteger(w: *std.Io.Writer, n: i64) !void {
    if (n >= 0 and n <= 255) {
        try w.writeByte(97);
        try w.writeByte(@intCast(n));
        return;
    }
    if (n >= std.math.minInt(i32) and n <= std.math.maxInt(i32)) {
        try w.writeByte(98);
        try w.writeAll(&std.mem.toBytes(std.mem.bigToNative(i32, @intCast(n))));
        return;
    }
    try w.writeByte(110);
    const negative: u8 = if (n < 0) 1 else 0;
    var magnitude: u64 = if (n < 0) @abs(n) else @intCast(n);
    var digits_buf: [8]u8 = undefined;
    var digits_len: usize = 0;
    while (magnitude > 0) {
        digits_buf[digits_len] = @truncate(magnitude & 0xFF);
        digits_len += 1;
        magnitude >>= 8;
    }
    try w.writeByte(@intCast(digits_len));
    try w.writeByte(negative);
    try w.writeAll(digits_buf[0..digits_len]);
}

pub fn encode(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeByte(131);
    try encodeValue(&out.writer, value, 0);
    return out.toOwnedSlice();
}
