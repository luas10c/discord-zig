const std = @import("std");
const etf = @import("discord-zig").etf;

test "etf roundtrip gateway payload" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"op\":0,\"d\":{\"content\":\"héllo\",\"count\":42,\"big\":5000000000,\"ok\":true,\"nothing\":null,\"ratio\":1.5,\"list\":[1,\"two\",false]},\"s\":7,\"t\":\"MESSAGE_CREATE\"}", .{});
    defer parsed.deinit();
    const value = parsed.value;
    const bytes = try etf.encode(allocator, value);
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(u8, 131), bytes[0]);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var decoded = try etf.decode(scratch.allocator(), bytes);
    const json = try std.json.Stringify.valueAlloc(allocator, decoded, .{});
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"content\":\"héllo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"big\":5000000000") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"ratio\":1.5") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"list\":[1,\"two\",false]") != null);
    try std.testing.expectEqualStrings("MESSAGE_CREATE", decoded.object.get("t").?.string);
}

test "etf decode literals" {
    const allocator = std.testing.allocator;
    const small = [_]u8{ 131, 97, 200 };
    var scratch1 = std.heap.ArenaAllocator.init(allocator);
    defer scratch1.deinit();
    const v1 = try etf.decode(scratch1.allocator(), &small);
    try std.testing.expectEqual(@as(i64, 200), v1.integer);

    const neg = [_]u8{ 131, 98, 0xFF, 0xFF, 0xFF, 0xFE };
    var scratch2 = std.heap.ArenaAllocator.init(allocator);
    defer scratch2.deinit();
    const v2 = try etf.decode(scratch2.allocator(), &neg);
    try std.testing.expectEqual(@as(i64, -2), v2.integer);

    const atom = [_]u8{ 131, 100, 0, 3, 'n', 'i', 'l' };
    var scratch3 = std.heap.ArenaAllocator.init(allocator);
    defer scratch3.deinit();
    const v3 = try etf.decode(scratch3.allocator(), &atom);
    try std.testing.expect(v3 == .null);
}

test "etf rejects garbage" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.EndOfStream, etf.decode(allocator, &[_]u8{ 131, 109, 0, 0, 0, 5, 'a' }));
    try std.testing.expectError(error.UnsupportedTerm, etf.decode(allocator, &[_]u8{ 131, 88, 1, 2, 3 }));
}
