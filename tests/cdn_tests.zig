const std = @import("std");
const discord = @import("discord-zig");

test "cdn avatar urls static and animated" {
    const allocator = std.testing.allocator;

    const static_url = try discord.cdn.avatar(allocator, "123", "abcdef123456", .{});
    defer allocator.free(static_url);
    try std.testing.expectEqualStrings("https://cdn.discordapp.com/avatars/123/abcdef123456.png", static_url);

    const anim_url = try discord.cdn.avatar(allocator, "123", "a_animatedhash", .{});
    defer allocator.free(anim_url);
    try std.testing.expectEqualStrings("https://cdn.discordapp.com/avatars/123/a_animatedhash.gif", anim_url);

    const sized_url = try discord.cdn.avatar(allocator, "123", "abcdef123456", .{ .size = 1024, .format = .webp });
    defer allocator.free(sized_url);
    try std.testing.expectEqualStrings("https://cdn.discordapp.com/avatars/123/abcdef123456.webp?size=1024", sized_url);

    const default_av = try discord.cdn.defaultAvatar(allocator, 2);
    defer allocator.free(default_av);
    try std.testing.expectEqualStrings("https://cdn.discordapp.com/embed/avatars/2.png", default_av);
}

test "cdn guild and asset urls" {
    const allocator = std.testing.allocator;

    const icon = try discord.cdn.guildIcon(allocator, "guild1", "iconhash", .{});
    defer allocator.free(icon);
    try std.testing.expectEqualStrings("https://cdn.discordapp.com/icons/guild1/iconhash.png", icon);

    const banner = try discord.cdn.guildBanner(allocator, "guild1", "bannerhash", .{ .size = 512 });
    defer allocator.free(banner);
    try std.testing.expectEqualStrings("https://cdn.discordapp.com/banners/guild1/bannerhash.png?size=512", banner);

    const emoji = try discord.cdn.emoji(allocator, "emoji1", .{});
    defer allocator.free(emoji);
    try std.testing.expectEqualStrings("https://cdn.discordapp.com/emojis/emoji1.png", emoji);

    const sticker = try discord.cdn.sticker(allocator, "sticker1", .{});
    defer allocator.free(sticker);
    try std.testing.expectEqualStrings("https://cdn.discordapp.com/stickers/sticker1.png", sticker);
}

test "cdn remaining endpoints" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ try discord.cdn.applicationIcon(allocator, "A1", "icon1", .{}), "https://cdn.discordapp.com/app-icons/A1/icon1.png" },
        .{ try discord.cdn.applicationCover(allocator, "A1", "cover1", .{}), "https://cdn.discordapp.com/app-icons/A1/cover1.png" },
        .{ try discord.cdn.applicationAsset(allocator, "A1", "asset1", .{}), "https://cdn.discordapp.com/app-assets/A1/asset1.png" },
        .{ try discord.cdn.teamIcon(allocator, "T1", "icon1", .{}), "https://cdn.discordapp.com/team-icons/T1/icon1.png" },
        .{ try discord.cdn.scheduledEventCover(allocator, "E1", "cover1", .{}), "https://cdn.discordapp.com/guild-events/E1/cover1.png" },
        .{ try discord.cdn.guildTagBadge(allocator, "G1", "badge1", .{}), "https://cdn.discordapp.com/guild-tag-badges/G1/badge1.png" },
        .{ try discord.cdn.guildMemberBanner(allocator, "G1", "U1", "ban1", .{}), "https://cdn.discordapp.com/guilds/G1/users/U1/banners/ban1.png" },
        .{ try discord.cdn.avatarDecoration(allocator, "dec1", .{}), "https://cdn.discordapp.com/avatar-decoration-presets/dec1.png" },
        .{ try discord.cdn.stickerPackBanner(allocator, "ban1", .{}), "https://cdn.discordapp.com/app-assets/710982414301790216/store/ban1.png" },
        .{ try discord.cdn.stickerGif(allocator, "S1"), "https://media.discordapp.com/stickers/S1.gif" },
    };
    for (cases) |c| {
        defer allocator.free(c[0]);
        try std.testing.expectEqualStrings(c[1], c[0]);
    }
}

test "cdn animated webp and avif query" {
    const allocator = std.testing.allocator;
    const webp = try discord.cdn.avatar(allocator, "123", "a_animatedhash", .{ .format = .webp });
    defer allocator.free(webp);
    try std.testing.expectEqualStrings("https://cdn.discordapp.com/avatars/123/a_animatedhash.webp?animated=true", webp);

    const sized = try discord.cdn.avatar(allocator, "123", "a_animatedhash", .{ .format = .avif, .size = 256 });
    defer allocator.free(sized);
    try std.testing.expectEqualStrings("https://cdn.discordapp.com/avatars/123/a_animatedhash.avif?size=256&animated=true", sized);

    const static_forced = try discord.cdn.avatar(allocator, "123", "a_animatedhash", .{ .format = .webp, .force_static = true });
    defer allocator.free(static_forced);
    try std.testing.expectEqualStrings("https://cdn.discordapp.com/avatars/123/a_animatedhash.webp", static_forced);
}
