const std = @import("std");
const discord = @import("discord-zig");

test "interaction collector matches custom_id, max, and handles interactions" {
    const allocator = std.testing.allocator;

    var collector = discord.InteractionCollector.init(allocator, .{
        .custom_id = "btn_click",
        .max = 2,
    }, 1000);

    var inter1: discord.schema.Interaction = .{
        .id = "i1",
        .application_id = "app1",
        .data = .{
            .custom_id = "btn_click",
        },
    };

    const inter_other: discord.schema.Interaction = .{
        .id = "i2",
        .application_id = "app1",
        .data = .{
            .custom_id = "btn_different",
        },
    };

    try std.testing.expectEqual(false, collector.handleInteraction(inter_other, 1050));
    try std.testing.expectEqual(@as(u32, 0), collector.collected_count);
    try std.testing.expectEqual(false, collector.ended);

    try std.testing.expectEqual(true, collector.handleInteraction(inter1, 1100));
    try std.testing.expectEqual(@as(u32, 1), collector.collected_count);
    try std.testing.expectEqual(false, collector.ended);

    inter1.id = "i3";
    try std.testing.expectEqual(true, collector.handleInteraction(inter1, 1200));
    try std.testing.expectEqual(@as(u32, 2), collector.collected_count);
    try std.testing.expectEqual(true, collector.ended);
    try std.testing.expectEqualStrings("limit", collector.end_reason);
}

test "interaction collector handles timeout" {
    const allocator = std.testing.allocator;

    var collector = discord.InteractionCollector.init(allocator, .{
        .time_ms = 5000,
    }, 1000);

    try std.testing.expectEqual(false, collector.checkExpired(3000));
    try std.testing.expectEqual(false, collector.ended);

    try std.testing.expectEqual(true, collector.checkExpired(6001));
    try std.testing.expectEqual(true, collector.ended);
    try std.testing.expectEqualStrings("time", collector.end_reason);
}

test "message collector filters, collects owned copies, and ends at max" {
    const allocator = std.testing.allocator;

    var collector = discord.MessageCollector.init(allocator, .{
        .channel_id = "C1",
        .content_contains = "hello",
        .max = 2,
    }, 1000);
    defer collector.deinit();

    const match: discord.schema.Message = .{
        .id = "M1",
        .channel_id = "C1",
        .author = .{ .id = "U1", .username = "ann" },
        .content = "hello world",
    };
    const wrong_channel: discord.schema.Message = .{
        .id = "M2",
        .channel_id = "C2",
        .author = .{ .id = "U1", .username = "ann" },
        .content = "hello world",
    };

    try std.testing.expectEqual(false, collector.handleMessage(wrong_channel, 1100));
    try std.testing.expectEqual(@as(usize, 0), collector.collectedCount());

    try std.testing.expectEqual(true, collector.handleMessage(match, 1200));
    try std.testing.expectEqual(@as(usize, 1), collector.collectedCount());
    try std.testing.expectEqualStrings("hello world", collector.collected.items[0].content);
    try std.testing.expectEqualStrings("ann", collector.collected.items[0].author_username);

    try std.testing.expectEqual(true, collector.handleMessage(match, 1300));
    try std.testing.expect(collector.ended);
    try std.testing.expectEqualStrings("limit", collector.end_reason);
    try std.testing.expectEqual(false, collector.handleMessage(match, 1400));
}

test "reaction collector filters by emoji and message" {
    const allocator = std.testing.allocator;

    var collector = discord.ReactionCollector.init(allocator, .{
        .message_id = "M1",
        .emoji_name = "fire",
        .user_id = "U1",
    }, 1000);
    defer collector.deinit();

    const match: discord.schema.MessageReaction = .{
        .user_id = "U1",
        .channel_id = "C1",
        .message_id = "M1",
        .emoji = .{ .name = "fire" },
    };
    const wrong_emoji: discord.schema.MessageReaction = .{
        .user_id = "U1",
        .channel_id = "C1",
        .message_id = "M1",
        .emoji = .{ .name = "wave" },
    };

    try std.testing.expectEqual(false, collector.handleReaction(wrong_emoji, 1100));
    try std.testing.expectEqual(true, collector.handleReaction(match, 1200));
    try std.testing.expectEqual(@as(usize, 1), collector.collectedCount());
    try std.testing.expectEqualStrings("fire", collector.collected.items[0].emoji_name.?);
}

test "expanded schema fields parse" {
    const allocator = std.testing.allocator;

    var user = try discord.schema.parse(discord.schema.User, allocator, "{\"id\":\"U\",\"username\":\"ann\",\"banner\":\"b1\",\"accent_color\":123,\"flags\":64,\"premium_type\":2,\"primary_guild\":{\"identity_guild_id\":\"G\",\"identity_enabled\":true,\"tag\":\"ABC\",\"badge\":\"badge1\"}}");
    defer user.deinit();
    try std.testing.expectEqualStrings("b1", user.value.banner.?);
    try std.testing.expectEqual(@as(?u32, 123), user.value.accent_color);
    try std.testing.expectEqual(@as(u64, 64), user.value.flags);
    try std.testing.expectEqualStrings("ABC", user.value.primary_guild.?.tag.?);

    var app = try discord.schema.parse(discord.schema.Application, allocator, "{\"id\":\"A\",\"name\":\"app\",\"verify_key\":\"deadbeef\",\"owner\":{\"id\":\"U2\",\"username\":\"owner\"},\"approximate_guild_count\":9,\"install_params\":{\"scopes\":[\"bot\"],\"permissions\":\"8\"}}");
    defer app.deinit();
    try std.testing.expectEqualStrings("deadbeef", app.value.verify_key);
    try std.testing.expectEqualStrings("owner", app.value.owner.?.username);
    try std.testing.expectEqual(@as(?u32, 9), app.value.approximate_guild_count);
    try std.testing.expectEqualStrings("bot", app.value.install_params.?.scopes[0]);

    var msg = try discord.schema.parse(discord.schema.Message, allocator, "{\"id\":\"M\",\"channel_id\":\"C\",\"author\":{\"id\":\"U\",\"username\":\"u\"},\"content\":\"hi\",\"mentions\":[{\"id\":\"U2\",\"username\":\"bob\"}],\"mention_roles\":[\"R1\"],\"reactions\":[{\"count\":3,\"me\":true,\"emoji\":{\"id\":\"E1\",\"name\":\"fire\"}}],\"pinned\":true,\"type\":0}");
    defer msg.deinit();
    try std.testing.expectEqualStrings("bob", msg.value.mentions[0].username);
    try std.testing.expectEqualStrings("R1", msg.value.mention_roles[0]);
    try std.testing.expectEqual(@as(u32, 3), msg.value.reactions[0].count);
    try std.testing.expect(msg.value.reactions[0].me);
    try std.testing.expect(msg.value.pinned);

    var guild = try discord.schema.parse(discord.schema.Guild, allocator, "{\"id\":\"G\",\"name\":\"srv\",\"verification_level\":2,\"roles\":[{\"id\":\"R\",\"name\":\"mod\",\"permissions\":\"8\"}],\"vanity_url_code\":\"vip\"}");
    defer guild.deinit();
    try std.testing.expectEqual(@as(u8, 2), guild.value.verification_level);
    try std.testing.expectEqualStrings("mod", guild.value.roles[0].name);
    try std.testing.expectEqualStrings("vip", guild.value.vanity_url_code.?);

    var premium_guild = try discord.schema.parse(discord.schema.Guild, allocator, "{\"id\":\"G\",\"name\":\"srv\",\"premium_progress_bar_enabled\":true}");
    defer premium_guild.deinit();
    try std.testing.expect(premium_guild.value.premium_progress_bar_enabled);

    var call_msg = try discord.schema.parse(discord.schema.Message, allocator, "{\"id\":\"M\",\"channel_id\":\"C\",\"author\":{\"id\":\"U\",\"username\":\"u\"},\"call\":{\"participants\":[{\"id\":\"U2\",\"username\":\"bob\"}]},\"snapshot\":{\"flags\":4,\"message\":{\"id\":\"M0\",\"channel_id\":\"C\",\"author\":{\"id\":\"U\",\"username\":\"u\"},\"content\":\"orig\"}}}");
    defer call_msg.deinit();
    try std.testing.expectEqualStrings("bob", call_msg.value.call.?.participants[0].username);
    try std.testing.expectEqualStrings("orig", call_msg.value.snapshot.?.message.?.content);
}
