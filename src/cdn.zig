const std = @import("std");

pub const base_url: []const u8 = "https://cdn.discordapp.com";

pub const ImageFormat = enum {
    png,
    jpg,
    jpeg,
    webp,
    avif,
    gif,

    pub fn extension(self: ImageFormat) []const u8 {
        return @tagName(self);
    }
};

pub const ImageOptions = struct {
    size: ?u16 = null,
    format: ?ImageFormat = null,
    force_static: bool = false,
};

fn resolveFormat(hash: []const u8, options: ImageOptions) []const u8 {
    if (options.format) |f| return f.extension();
    if (!options.force_static and std.mem.startsWith(u8, hash, "a_")) return "gif";
    return "png";
}

fn needsAnimatedQuery(hash: []const u8, options: ImageOptions) bool {
    if (options.force_static) return false;
    if (!std.mem.startsWith(u8, hash, "a_")) return false;
    const f = options.format orelse return false;
    return f == .webp or f == .avif;
}

fn urlWithHash(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const ext = resolveFormat(hash, options);
    var query_buf: [48]u8 = undefined;
    var query_len: usize = 0;
    if (options.size) |s| {
        const written = try std.fmt.bufPrint(&query_buf, "?size={d}", .{s});
        query_len = written.len;
    }
    if (needsAnimatedQuery(hash, options)) {
        const suffix = if (query_len > 0) "&animated=true" else "?animated=true";
        @memcpy(query_buf[query_len..][0..suffix.len], suffix);
        query_len += suffix.len;
    }
    return allocator.print("{s}{s}/{s}.{s}{s}", .{ base_url, prefix, hash, ext, query_buf[0..query_len] });
}

fn urlWithStaticExt(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    options: ImageOptions,
) ![]u8 {
    const ext = if (options.format) |f| f.extension() else "png";
    if (options.size) |s| {
        return allocator.print("{s}{s}.{s}?size={d}", .{ base_url, prefix, ext, s });
    }
    return allocator.print("{s}{s}.{s}", .{ base_url, prefix, ext });
}

pub fn avatar(
    allocator: std.mem.Allocator,
    user_id: []const u8,
    avatar_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/avatars/{s}", .{user_id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, avatar_hash, options);
}

pub fn defaultAvatar(
    allocator: std.mem.Allocator,
    index: u32,
) ![]u8 {
    return allocator.print("{s}/embed/avatars/{d}.png", .{ base_url, index });
}

pub fn guildMemberAvatar(
    allocator: std.mem.Allocator,
    guild_id: []const u8,
    user_id: []const u8,
    avatar_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/guilds/{s}/users/{s}/avatars", .{ guild_id, user_id });
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, avatar_hash, options);
}

pub fn banner(
    allocator: std.mem.Allocator,
    id: []const u8,
    banner_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/banners/{s}", .{id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, banner_hash, options);
}

pub fn userBanner(
    allocator: std.mem.Allocator,
    user_id: []const u8,
    banner_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    return banner(allocator, user_id, banner_hash, options);
}

pub fn guildBanner(
    allocator: std.mem.Allocator,
    guild_id: []const u8,
    banner_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    return banner(allocator, guild_id, banner_hash, options);
}

pub fn guildMemberBanner(
    allocator: std.mem.Allocator,
    guild_id: []const u8,
    user_id: []const u8,
    banner_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/guilds/{s}/users/{s}/banners", .{ guild_id, user_id });
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, banner_hash, options);
}

pub fn avatarDecoration(
    allocator: std.mem.Allocator,
    asset_id: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/avatar-decoration-presets/{s}", .{asset_id});
    defer allocator.free(prefix);
    return urlWithStaticExt(allocator, prefix, options);
}

pub fn guildIcon(
    allocator: std.mem.Allocator,
    guild_id: []const u8,
    icon_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/icons/{s}", .{guild_id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, icon_hash, options);
}

pub fn guildSplash(
    allocator: std.mem.Allocator,
    guild_id: []const u8,
    splash_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/splashes/{s}", .{guild_id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, splash_hash, options);
}

pub fn guildDiscoverySplash(
    allocator: std.mem.Allocator,
    guild_id: []const u8,
    splash_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/discovery-splashes/{s}", .{guild_id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, splash_hash, options);
}

pub fn roleIcon(
    allocator: std.mem.Allocator,
    role_id: []const u8,
    icon_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/role-icons/{s}", .{role_id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, icon_hash, options);
}

pub fn emoji(
    allocator: std.mem.Allocator,
    emoji_id: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/emojis/{s}", .{emoji_id});
    defer allocator.free(prefix);
    return urlWithStaticExt(allocator, prefix, options);
}

pub fn sticker(
    allocator: std.mem.Allocator,
    sticker_id: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/stickers/{s}", .{sticker_id});
    defer allocator.free(prefix);
    return urlWithStaticExt(allocator, prefix, options);
}

pub fn stickerGif(
    allocator: std.mem.Allocator,
    sticker_id: []const u8,
) ![]u8 {
    return allocator.print("https://media.discordapp.com/stickers/{s}.gif", .{sticker_id});
}

pub fn applicationIcon(
    allocator: std.mem.Allocator,
    application_id: []const u8,
    icon_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/app-icons/{s}", .{application_id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, icon_hash, options);
}

pub fn applicationCover(
    allocator: std.mem.Allocator,
    application_id: []const u8,
    cover_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/app-icons/{s}", .{application_id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, cover_hash, options);
}

pub fn applicationAsset(
    allocator: std.mem.Allocator,
    application_id: []const u8,
    asset_id: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/app-assets/{s}", .{application_id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, asset_id, options);
}

pub fn achievementIcon(
    allocator: std.mem.Allocator,
    application_id: []const u8,
    achievement_id: []const u8,
    icon_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/app-assets/{s}/achievements/{s}/icons", .{ application_id, achievement_id });
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, icon_hash, options);
}

pub fn storePageAsset(
    allocator: std.mem.Allocator,
    application_id: []const u8,
    asset_id: []const u8,
) ![]u8 {
    return allocator.print("{s}/app-assets/{s}/store/{s}", .{ base_url, application_id, asset_id });
}

pub fn stickerPackBanner(
    allocator: std.mem.Allocator,
    banner_asset_id: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/app-assets/710982414301790216/store", .{});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, banner_asset_id, options);
}

pub fn teamIcon(
    allocator: std.mem.Allocator,
    team_id: []const u8,
    icon_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/team-icons/{s}", .{team_id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, icon_hash, options);
}

pub fn scheduledEventCover(
    allocator: std.mem.Allocator,
    scheduled_event_id: []const u8,
    cover_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/guild-events/{s}", .{scheduled_event_id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, cover_hash, options);
}

pub fn guildTagBadge(
    allocator: std.mem.Allocator,
    guild_id: []const u8,
    badge_hash: []const u8,
    options: ImageOptions,
) ![]u8 {
    const prefix = try allocator.print("/guild-tag-badges/{s}", .{guild_id});
    defer allocator.free(prefix);
    return urlWithHash(allocator, prefix, badge_hash, options);
}

pub const CDN = struct {
    pub const avatar = @This().avatar;
    pub const defaultAvatar = @This().defaultAvatar;
    pub const guildMemberAvatar = @This().guildMemberAvatar;
    pub const banner = @This().banner;
    pub const userBanner = @This().userBanner;
    pub const guildBanner = @This().guildBanner;
    pub const guildMemberBanner = @This().guildMemberBanner;
    pub const avatarDecoration = @This().avatarDecoration;
    pub const guildIcon = @This().guildIcon;
    pub const guildSplash = @This().guildSplash;
    pub const guildDiscoverySplash = @This().guildDiscoverySplash;
    pub const roleIcon = @This().roleIcon;
    pub const emoji = @This().emoji;
    pub const sticker = @This().sticker;
    pub const stickerGif = @This().stickerGif;
    pub const applicationIcon = @This().applicationIcon;
    pub const applicationCover = @This().applicationCover;
    pub const applicationAsset = @This().applicationAsset;
    pub const achievementIcon = @This().achievementIcon;
    pub const storePageAsset = @This().storePageAsset;
    pub const stickerPackBanner = @This().stickerPackBanner;
    pub const teamIcon = @This().teamIcon;
    pub const scheduledEventCover = @This().scheduledEventCover;
    pub const guildTagBadge = @This().guildTagBadge;
};
