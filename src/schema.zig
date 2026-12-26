const std = @import("std");

fn asOwnedString(allocator: std.mem.Allocator, v: std.json.Value, options: std.json.ParseOptions) ![]const u8 {
    return switch (v) {
        .string => |s| if (options.allocate == .alloc_if_needed) s else try allocator.dupe(u8, s),
        .integer => |n| try allocator.print("{d}", .{n}),
        else => error.UnexpectedToken,
    };
}

fn asOwnedOptString(allocator: std.mem.Allocator, v: std.json.Value, options: std.json.ParseOptions) !?[]const u8 {
    return switch (v) {
        .null => null,
        .string => |s| if (options.allocate == .alloc_if_needed) s else try allocator.dupe(u8, s),
        .integer => |n| try allocator.print("{d}", .{n}),
        else => error.UnexpectedToken,
    };
}

fn asOwnedStringOrEmpty(allocator: std.mem.Allocator, v: std.json.Value, options: std.json.ParseOptions) ![]const u8 {
    return switch (v) {
        .null => "",
        .string => |s| if (options.allocate == .alloc_if_needed) s else try allocator.dupe(u8, s),
        .integer => |n| try allocator.print("{d}", .{n}),
        else => error.UnexpectedToken,
    };
}

fn asOwnedStringOrZero(allocator: std.mem.Allocator, v: std.json.Value, options: std.json.ParseOptions) ![]const u8 {
    return switch (v) {
        .null => "0",
        .string => |s| if (options.allocate == .alloc_if_needed) s else try allocator.dupe(u8, s),
        .integer => |n| try allocator.print("{d}", .{n}),
        else => error.UnexpectedToken,
    };
}

fn cloneOwnedValue(allocator: std.mem.Allocator, v: std.json.Value, options: std.json.ParseOptions) !std.json.Value {
    if (options.allocate != .alloc_always) return v;
    return switch (v) {
        .null, .bool, .integer, .float => v,
        .string, .number_string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |a| blk: {
            var arr = std.json.Array.init(allocator);
            try arr.ensureTotalCapacity(a.items.len);
            for (a.items) |item| {
                arr.appendAssumeCapacity(try cloneOwnedValue(allocator, item, options));
            }
            break :blk .{ .array = arr };
        },
        .object => |o| blk: {
            var obj: std.json.ObjectMap = .empty;
            try obj.ensureTotalCapacity(allocator, o.count());
            var it = o.iterator();
            while (it.next()) |kv| {
                obj.putAssumeCapacity(try allocator.dupe(u8, kv.key_ptr.*), try cloneOwnedValue(allocator, kv.value_ptr.*, options));
            }
            break :blk .{ .object = obj };
        },
    };
}

fn domParse(comptime T: type, allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !T {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const v = try std.json.Value.jsonParse(scratch.allocator(), source, .{
        .duplicate_field_behavior = options.duplicate_field_behavior,
        .ignore_unknown_fields = options.ignore_unknown_fields,
        .max_value_len = options.max_value_len,
        .allocate = .alloc_if_needed,
    });
    return T.jsonParseFromValue(allocator, v, .{
        .duplicate_field_behavior = options.duplicate_field_behavior,
        .ignore_unknown_fields = options.ignore_unknown_fields,
        .max_value_len = options.max_value_len,
        .allocate = .alloc_always,
    });
}

fn asOptInt(comptime T: type, v: std.json.Value) !?T {
    return switch (v) {
        .null => null,
        .integer => |n| blk: {
            if (n < 0 or n > std.math.maxInt(T)) return error.Overflow;
            break :blk @as(T, @intCast(n));
        },
        .string => |s| std.fmt.parseInt(T, s, 10) catch error.UnexpectedToken,
        else => error.UnexpectedToken,
    };
}

fn asIntOrDefault(comptime T: type, v: std.json.Value, default_val: T) !T {
    return switch (v) {
        .null => default_val,
        .integer => |n| blk: {
            if (n < 0 or n > std.math.maxInt(T)) return error.Overflow;
            break :blk @as(T, @intCast(n));
        },
        .string => |s| std.fmt.parseInt(T, s, 10) catch default_val,
        else => error.UnexpectedToken,
    };
}

fn asBoolOrDefault(v: std.json.Value, default_val: bool) !bool {
    return switch (v) {
        .null => default_val,
        .bool => |b| b,
        else => error.UnexpectedToken,
    };
}

pub const AvatarDecorationData = struct {
    asset: []const u8 = "",
    sku_id: []const u8 = "",

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !AvatarDecorationData {
        return domParse(AvatarDecorationData, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !AvatarDecorationData {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = AvatarDecorationData{};
        if (obj.get("asset")) |v| out.asset = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("sku_id")) |v| out.sku_id = try asOwnedStringOrEmpty(allocator, v, options);
        return out;
    }
};

pub const PrimaryGuild = struct {
    identity_guild_id: []const u8 = "",
    identity_enabled: ?bool = null,
    tag: ?[]const u8 = null,
    badge: ?[]const u8 = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !PrimaryGuild {
        return domParse(PrimaryGuild, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !PrimaryGuild {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = PrimaryGuild{};
        if (obj.get("identity_guild_id")) |v| out.identity_guild_id = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("identity_enabled")) |v| out.identity_enabled = switch (v) {
            .null => null,
            .bool => |b| b,
            else => return error.UnexpectedToken,
        };
        if (obj.get("tag")) |v| out.tag = try asOwnedOptString(allocator, v, options);
        if (obj.get("badge")) |v| out.badge = try asOwnedOptString(allocator, v, options);
        return out;
    }
};

pub const User = struct {
    id: []const u8 = "",
    username: []const u8 = "",
    discriminator: []const u8 = "0",
    global_name: ?[]const u8 = null,
    avatar: ?[]const u8 = null,
    bot: bool = false,
    system: bool = false,
    mfa_enabled: ?bool = null,
    banner: ?[]const u8 = null,
    accent_color: ?u32 = null,
    locale: ?[]const u8 = null,
    verified: ?bool = null,
    email: ?[]const u8 = null,
    flags: u64 = 0,
    premium_type: ?u8 = null,
    public_flags: u64 = 0,
    avatar_decoration_data: ?AvatarDecorationData = null,
    collectibles: ?std.json.Value = null,
    primary_guild: ?PrimaryGuild = null,

    pub fn tag(self: User, allocator: std.mem.Allocator) ![]u8 {
        return allocator.print("{s}#{s}", .{ self.username, self.discriminator });
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !User {
        return domParse(User, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !User {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = User{};
        if (obj.get("id")) |v| out.id = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("username")) |v| out.username = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("discriminator")) |v| out.discriminator = try asOwnedStringOrZero(allocator, v, options);
        if (obj.get("global_name")) |v| out.global_name = try asOwnedOptString(allocator, v, options);
        if (obj.get("avatar")) |v| out.avatar = try asOwnedOptString(allocator, v, options);
        if (obj.get("bot")) |v| out.bot = try asBoolOrDefault(v, false);
        if (obj.get("system")) |v| out.system = try asBoolOrDefault(v, false);
        if (obj.get("mfa_enabled")) |v| out.mfa_enabled = switch (v) {
            .null => null,
            .bool => |b| b,
            else => return error.UnexpectedToken,
        };
        if (obj.get("banner")) |v| out.banner = try asOwnedOptString(allocator, v, options);
        if (obj.get("accent_color")) |v| out.accent_color = try asOptInt(u32, v);
        if (obj.get("locale")) |v| out.locale = try asOwnedOptString(allocator, v, options);
        if (obj.get("verified")) |v| out.verified = switch (v) {
            .null => null,
            .bool => |b| b,
            else => return error.UnexpectedToken,
        };
        if (obj.get("email")) |v| out.email = try asOwnedOptString(allocator, v, options);
        if (obj.get("flags")) |v| out.flags = try asIntOrDefault(u64, v, 0);
        if (obj.get("premium_type")) |v| out.premium_type = try asOptInt(u8, v);
        if (obj.get("public_flags")) |v| out.public_flags = try asIntOrDefault(u64, v, 0);
        if (obj.get("avatar_decoration_data")) |v| {
            out.avatar_decoration_data = switch (v) {
                .null => null,
                .object => try AvatarDecorationData.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("collectibles")) |v| {
            out.collectibles = switch (v) {
                .null => null,
                else => try cloneOwnedValue(allocator, v, options),
            };
        }
        if (obj.get("primary_guild")) |v| {
            out.primary_guild = switch (v) {
                .null => null,
                .object => try PrimaryGuild.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        return out;
    }
};

pub const GuildMember = struct {
    user: ?User = null,
    nick: ?[]const u8 = null,
    roles: []const []const u8 = &.{},
    joined_at: []const u8 = "",
    guild_id: []const u8 = "",
    avatar: ?[]const u8 = null,
    premium_since: ?[]const u8 = null,
    deaf: bool = false,
    mute: bool = false,
    flags: u32 = 0,
    pending: bool = false,
    permissions: ?[]const u8 = null,
    communication_disabled_until: ?[]const u8 = null,
    avatar_decoration_data: ?AvatarDecorationData = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !GuildMember {
        return domParse(GuildMember, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !GuildMember {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = GuildMember{};
        if (obj.get("user")) |v| {
            out.user = switch (v) {
                .null => null,
                .object => try User.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("nick")) |v| out.nick = try asOwnedOptString(allocator, v, options);
        if (obj.get("roles")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const roles_arr = try allocator.alloc([]const u8, a.items.len);
                    for (a.items, 0..) |item, i| {
                        roles_arr[i] = try asOwnedStringOrEmpty(allocator, item, options);
                    }
                    out.roles = roles_arr;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("joined_at")) |v| out.joined_at = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("guild_id")) |v| out.guild_id = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("avatar")) |v| out.avatar = try asOwnedOptString(allocator, v, options);
        if (obj.get("premium_since")) |v| out.premium_since = try asOwnedOptString(allocator, v, options);
        if (obj.get("deaf")) |v| out.deaf = try asBoolOrDefault(v, false);
        if (obj.get("mute")) |v| out.mute = try asBoolOrDefault(v, false);
        if (obj.get("flags")) |v| out.flags = try asIntOrDefault(u32, v, 0);
        if (obj.get("pending")) |v| out.pending = try asBoolOrDefault(v, false);
        if (obj.get("permissions")) |v| out.permissions = try asOwnedOptString(allocator, v, options);
        if (obj.get("communication_disabled_until")) |v| out.communication_disabled_until = try asOwnedOptString(allocator, v, options);
        if (obj.get("avatar_decoration_data")) |v| {
            out.avatar_decoration_data = switch (v) {
                .null => null,
                .object => try AvatarDecorationData.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        return out;
    }
};

pub const Guild = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    description: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    owner_id: []const u8 = "",
    member_count: u64 = 0,
    splash: ?[]const u8 = null,
    discovery_splash: ?[]const u8 = null,
    owner: bool = false,
    permissions: ?[]const u8 = null,
    region: ?[]const u8 = null,
    afk_channel_id: ?[]const u8 = null,
    afk_timeout: u32 = 0,
    widget_enabled: ?bool = null,
    widget_channel_id: ?[]const u8 = null,
    verification_level: u8 = 0,
    default_message_notifications: u8 = 0,
    explicit_content_filter: u8 = 0,
    roles: []const Role = &.{},
    emojis: []const GuildEmoji = &.{},
    features: []const []const u8 = &.{},
    mfa_level: u8 = 0,
    application_id: ?[]const u8 = null,
    system_channel_id: ?[]const u8 = null,
    system_channel_flags: u32 = 0,
    rules_channel_id: ?[]const u8 = null,
    max_presences: ?u32 = null,
    max_members: u32 = 0,
    vanity_url_code: ?[]const u8 = null,
    banner: ?[]const u8 = null,
    premium_tier: u8 = 0,
    premium_subscription_count: u32 = 0,
    premium_progress_bar_enabled: bool = false,
    preferred_locale: ?[]const u8 = null,
    public_updates_channel_id: ?[]const u8 = null,
    safety_alerts_channel_id: ?[]const u8 = null,
    approximate_member_count: u32 = 0,
    approximate_presence_count: u32 = 0,
    welcome_screen: ?WelcomeScreen = null,
    nsfw: bool = false,
    nsfw_level: u8 = 0,
    stickers: []const GuildSticker = &.{},
    incidents_data: ?IncidentsData = null,
    channels: []const Channel = &.{},
    threads: []const Channel = &.{},
    presences: []const Presence = &.{},
    members: []const GuildMember = &.{},
    voice_states: []const VoiceState = &.{},
    stage_instances: []const StageInstance = &.{},
    guild_scheduled_events: []const GuildScheduledEvent = &.{},
    application_commands: []const ApplicationCommand = &.{},
};

pub const ChannelType = enum(u8) {
    GuildText = 0,
    DM = 1,
    GuildVoice = 2,
    GroupDM = 3,
    GuildCategory = 4,
    GuildAnnouncement = 5,
    AnnouncementThread = 10,
    PublicThread = 11,
    PrivateThread = 12,
    GuildStageVoice = 13,
    GuildDirectory = 14,
    GuildForum = 15,
    GuildMedia = 16,
    _,

    pub const GuildNews: ChannelType = .GuildAnnouncement;
    pub const GuildNewsThread: ChannelType = .AnnouncementThread;
    pub const GuildPublicThread: ChannelType = .PublicThread;
    pub const GuildPrivateThread: ChannelType = .PrivateThread;

    pub const guild_text: ChannelType = .GuildText;
    pub const dm: ChannelType = .DM;
    pub const guild_voice: ChannelType = .GuildVoice;
    pub const group_dm: ChannelType = .GroupDM;
    pub const guild_category: ChannelType = .GuildCategory;
    pub const guild_announcement: ChannelType = .GuildAnnouncement;
    pub const announcement_thread: ChannelType = .AnnouncementThread;
    pub const public_thread: ChannelType = .PublicThread;
    pub const private_thread: ChannelType = .PrivateThread;
    pub const guild_stage_voice: ChannelType = .GuildStageVoice;
    pub const guild_directory: ChannelType = .GuildDirectory;
    pub const guild_forum: ChannelType = .GuildForum;
    pub const guild_media: ChannelType = .GuildMedia;
};

pub const OverwriteType = enum(u8) {
    role = 0,
    member = 1,
    _,
};

pub const PermissionOverwrite = struct {
    id: []const u8 = "",
    type: u8 = 0,
    allow: []const u8 = "0",
    deny: []const u8 = "0",
};

pub const ThreadMetadata = struct {
    archived: bool = false,
    auto_archive_duration: u32 = 0,
    archive_timestamp: []const u8 = "",
    locked: bool = false,
    inviter: ?User = null,
    create_timestamp: ?[]const u8 = null,
};

pub const ForumTag = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    emoji_id: ?[]const u8 = null,
    emoji_name: ?[]const u8 = null,
    moderated: bool = false,
};

pub const DefaultReactionEmoji = struct {
    emoji_id: ?[]const u8 = null,
    emoji_name: ?[]const u8 = null,
};

pub const Channel = struct {
    id: []const u8,
    channel_type: ChannelType = .GuildText,
    guild_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    topic: ?[]const u8 = null,
    permission_overwrites: []const PermissionOverwrite = &.{},
    last_message_id: ?[]const u8 = null,
    position: u32 = 0,
    parent_id: ?[]const u8 = null,
    nsfw: bool = false,
    last_pin_timestamp: ?[]const u8 = null,
    rtc_region: ?[]const u8 = null,
    video_quality_mode: u8 = 1,
    message_count: u32 = 0,
    member_count: u32 = 0,
    thread_metadata: ?ThreadMetadata = null,
    member: ?ThreadMember = null,
    default_auto_archive_duration: ?u32 = null,
    permissions: ?[]const u8 = null,
    flags: u32 = 0,
    total_message_sent: u32 = 0,
    available_tags: []const ForumTag = &.{},
    default_reaction_emoji: ?DefaultReactionEmoji = null,
    default_sort_order: ?u32 = null,
    default_forum_layout: u8 = 0,
    rate_limit_per_user: u32 = 0,
    recipients: []const User = &.{},
    icon: ?[]const u8 = null,
    owner_id: ?[]const u8 = null,
    application_id: ?[]const u8 = null,
    managed: bool = false,

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !Channel {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = Channel{ .id = "" };
        if (obj.get("id")) |v| out.id = try asOwnedString(allocator, v, options);
        const type_val = obj.get("type") orelse obj.get("channel_type");
        if (type_val) |v| {
            const n = switch (v) {
                .integer => |i| i,
                else => return error.UnexpectedToken,
            };
            if (n < 0 or n > std.math.maxInt(u8)) return error.Overflow;
            out.channel_type = @fromBackingInt(@intCast(@as(u8, @intCast(n))));
        }
        if (obj.get("guild_id")) |v| out.guild_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("name")) |v| out.name = try asOwnedOptString(allocator, v, options);
        if (obj.get("topic")) |v| out.topic = try asOwnedOptString(allocator, v, options);
        if (obj.get("permission_overwrites")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const overwrites = try allocator.alloc(PermissionOverwrite, a.items.len);
                    for (a.items, 0..) |item, i| {
                        const o = switch (item) {
                            .object => |o| o,
                            else => return error.UnexpectedToken,
                        };
                        const type_num = switch (o.get("type") orelse return error.UnexpectedToken) {
                            .integer => |n| n,
                            else => return error.UnexpectedToken,
                        };
                        if (type_num < 0 or type_num > std.math.maxInt(u8)) return error.Overflow;
                        overwrites[i] = .{
                            .id = try asOwnedString(allocator, o.get("id") orelse return error.UnexpectedToken, options),
                            .type = @as(u8, @intCast(type_num)),
                            .allow = try asOwnedString(allocator, o.get("allow") orelse .{ .string = "0" }, options),
                            .deny = try asOwnedString(allocator, o.get("deny") orelse .{ .string = "0" }, options),
                        };
                    }
                    out.permission_overwrites = overwrites;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("last_message_id")) |v| out.last_message_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("position")) |v| out.position = try asIntOrDefault(u32, v, 0);
        if (obj.get("parent_id")) |v| out.parent_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("nsfw")) |v| out.nsfw = try asBoolOrDefault(v, false);
        if (obj.get("last_pin_timestamp")) |v| out.last_pin_timestamp = try asOwnedOptString(allocator, v, options);
        if (obj.get("rtc_region")) |v| out.rtc_region = try asOwnedOptString(allocator, v, options);
        if (obj.get("video_quality_mode")) |v| out.video_quality_mode = try asIntOrDefault(u8, v, 1);
        if (obj.get("message_count")) |v| out.message_count = try asIntOrDefault(u32, v, 0);
        if (obj.get("member_count")) |v| out.member_count = try asIntOrDefault(u32, v, 0);
        if (obj.get("thread_metadata")) |v| {
            out.thread_metadata = switch (v) {
                .null => null,
                .object => try std.json.parseFromValueLeaky(ThreadMetadata, allocator, v, .{ .ignore_unknown_fields = true, .allocate = options.allocate }),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("member")) |v| {
            out.member = switch (v) {
                .null => null,
                .object => try std.json.parseFromValueLeaky(ThreadMember, allocator, v, .{ .ignore_unknown_fields = true, .allocate = options.allocate }),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("default_auto_archive_duration")) |v| out.default_auto_archive_duration = try asOptInt(u32, v);
        if (obj.get("permissions")) |v| out.permissions = try asOwnedOptString(allocator, v, options);
        if (obj.get("flags")) |v| out.flags = try asIntOrDefault(u32, v, 0);
        if (obj.get("total_message_sent")) |v| out.total_message_sent = try asIntOrDefault(u32, v, 0);
        if (obj.get("available_tags")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const tags = try allocator.alloc(ForumTag, a.items.len);
                    for (a.items, 0..) |item, i| {
                        tags[i] = try std.json.parseFromValueLeaky(ForumTag, allocator, item, .{ .ignore_unknown_fields = true, .allocate = options.allocate });
                    }
                    out.available_tags = tags;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("default_reaction_emoji")) |v| {
            out.default_reaction_emoji = switch (v) {
                .null => null,
                .object => try std.json.parseFromValueLeaky(DefaultReactionEmoji, allocator, v, .{ .ignore_unknown_fields = true, .allocate = options.allocate }),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("default_sort_order")) |v| out.default_sort_order = try asOptInt(u32, v);
        if (obj.get("default_forum_layout")) |v| out.default_forum_layout = try asIntOrDefault(u8, v, 0);
        if (obj.get("rate_limit_per_user")) |v| out.rate_limit_per_user = try asIntOrDefault(u32, v, 0);
        if (obj.get("recipients")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const recips = try allocator.alloc(User, a.items.len);
                    for (a.items, 0..) |item, i| {
                        recips[i] = try User.jsonParseFromValue(allocator, item, options);
                    }
                    out.recipients = recips;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("icon")) |v| out.icon = try asOwnedOptString(allocator, v, options);
        if (obj.get("owner_id")) |v| out.owner_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("application_id")) |v| out.application_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("managed")) |v| out.managed = try asBoolOrDefault(v, false);
        return out;
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Channel {
        return domParse(Channel, allocator, source, options);
    }
};

pub const Attachment = struct {
    id: []const u8 = "",
    filename: []const u8 = "",
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    size: u64 = 0,
    url: []const u8 = "",
    proxy_url: ?[]const u8 = null,
    height: ?u32 = null,
    width: ?u32 = null,
    ephemeral: bool = false,
    duration_secs: ?f64 = null,
    waveform: ?[]const u8 = null,
    flags: u32 = 0,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Attachment {
        return domParse(Attachment, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !Attachment {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = Attachment{};
        if (obj.get("id")) |v| out.id = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("filename")) |v| out.filename = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("title")) |v| out.title = try asOwnedOptString(allocator, v, options);
        if (obj.get("description")) |v| out.description = try asOwnedOptString(allocator, v, options);
        if (obj.get("content_type")) |v| out.content_type = try asOwnedOptString(allocator, v, options);
        if (obj.get("size")) |v| out.size = try asIntOrDefault(u64, v, 0);
        if (obj.get("url")) |v| out.url = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("proxy_url")) |v| out.proxy_url = try asOwnedOptString(allocator, v, options);
        if (obj.get("height")) |v| out.height = try asOptInt(u32, v);
        if (obj.get("width")) |v| out.width = try asOptInt(u32, v);
        if (obj.get("ephemeral")) |v| out.ephemeral = try asBoolOrDefault(v, false);
        if (obj.get("duration_secs")) |v| out.duration_secs = switch (v) {
            .null => null,
            .float => |f| f,
            .integer => |n| @floatFromInt(n),
            else => return error.UnexpectedToken,
        };
        if (obj.get("waveform")) |v| out.waveform = try asOwnedOptString(allocator, v, options);
        if (obj.get("flags")) |v| out.flags = try asIntOrDefault(u32, v, 0);
        return out;
    }
};

pub const EmbedProvider = struct {
    name: ?[]const u8 = null,
    url: ?[]const u8 = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !EmbedProvider {
        return domParse(EmbedProvider, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !EmbedProvider {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = EmbedProvider{};
        if (obj.get("name")) |v| out.name = try asOwnedOptString(allocator, v, options);
        if (obj.get("url")) |v| out.url = try asOwnedOptString(allocator, v, options);
        return out;
    }
};

pub const EmbedVideo = struct {
    url: ?[]const u8 = null,
    proxy_url: ?[]const u8 = null,
    height: ?u32 = null,
    width: ?u32 = null,
    content_type: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    placeholder_version: ?u32 = null,
    description: ?[]const u8 = null,
    flags: ?u32 = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !EmbedVideo {
        return domParse(EmbedVideo, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !EmbedVideo {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = EmbedVideo{};
        if (obj.get("url")) |v| out.url = try asOwnedOptString(allocator, v, options);
        if (obj.get("proxy_url")) |v| out.proxy_url = try asOwnedOptString(allocator, v, options);
        if (obj.get("height")) |v| out.height = try asOptInt(u32, v);
        if (obj.get("width")) |v| out.width = try asOptInt(u32, v);
        if (obj.get("content_type")) |v| out.content_type = try asOwnedOptString(allocator, v, options);
        if (obj.get("placeholder")) |v| out.placeholder = try asOwnedOptString(allocator, v, options);
        if (obj.get("placeholder_version")) |v| out.placeholder_version = try asOptInt(u32, v);
        if (obj.get("description")) |v| out.description = try asOwnedOptString(allocator, v, options);
        if (obj.get("flags")) |v| out.flags = try asOptInt(u32, v);
        return out;
    }
};

pub const Embed = struct {
    type: []const u8 = "rich",
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    url: ?[]const u8 = null,
    color: ?u32 = null,
    author: ?EmbedAuthor = null,
    footer: ?EmbedFooter = null,
    image: ?EmbedImage = null,
    thumbnail: ?EmbedImage = null,
    fields: []const EmbedField = &.{},
    timestamp: ?[]const u8 = null,
    provider: ?EmbedProvider = null,
    video: ?EmbedVideo = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Embed {
        return domParse(Embed, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !Embed {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = Embed{};
        if (obj.get("title")) |v| out.title = try asOwnedOptString(allocator, v, options);
        if (obj.get("description")) |v| out.description = try asOwnedOptString(allocator, v, options);
        if (obj.get("url")) |v| out.url = try asOwnedOptString(allocator, v, options);
        if (obj.get("color")) |v| out.color = try asOptInt(u32, v);
        if (obj.get("timestamp")) |v| out.timestamp = try asOwnedOptString(allocator, v, options);
        if (obj.get("type")) |v| out.type = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("provider")) |v| {
            out.provider = switch (v) {
                .null => null,
                .object => try EmbedProvider.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("video")) |v| {
            out.video = switch (v) {
                .null => null,
                .object => try EmbedVideo.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("author")) |v| {
            out.author = switch (v) {
                .null => null,
                .object => try EmbedAuthor.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("footer")) |v| {
            out.footer = switch (v) {
                .null => null,
                .object => try EmbedFooter.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("image")) |v| {
            out.image = switch (v) {
                .null => null,
                .object => try EmbedImage.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("thumbnail")) |v| {
            out.thumbnail = switch (v) {
                .null => null,
                .object => try EmbedImage.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("fields")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const fields_arr = try allocator.alloc(EmbedField, a.items.len);
                    for (a.items, 0..) |item, i| {
                        fields_arr[i] = try EmbedField.jsonParseFromValue(allocator, item, options);
                    }
                    out.fields = fields_arr;
                },
                else => return error.UnexpectedToken,
            }
        }
        return out;
    }

    pub fn jsonStringify(self: Embed, jw: anytype) !void {
        try jw.beginObject();
        if (self.title) |t| {
            try jw.objectField("title");
            try jw.write(t);
        }
        if (self.description) |d| {
            try jw.objectField("description");
            try jw.write(d);
        }
        if (self.url) |u| {
            try jw.objectField("url");
            try jw.write(u);
        }
        if (self.timestamp) |ts| {
            try jw.objectField("timestamp");
            try jw.write(ts);
        }
        if (self.color) |c| {
            try jw.objectField("color");
            try jw.write(c);
        }
        if (self.footer) |f| {
            try jw.objectField("footer");
            try jw.write(f);
        }
        if (self.image) |img| {
            try jw.objectField("image");
            try jw.write(img);
        }
        if (self.thumbnail) |th| {
            try jw.objectField("thumbnail");
            try jw.write(th);
        }
        if (self.author) |a| {
            try jw.objectField("author");
            try jw.write(a);
        }
        if (self.fields.len > 0) {
            try jw.objectField("fields");
            try jw.write(self.fields);
        }
        if (!std.mem.eql(u8, self.type, "rich")) {
            try jw.objectField("type");
            try jw.write(self.type);
        }
        if (self.provider) |pr| {
            try jw.objectField("provider");
            try jw.write(pr);
        }
        if (self.video) |vd| {
            try jw.objectField("video");
            try jw.write(vd);
        }
        try jw.endObject();
    }
};

pub const EmbedAuthor = struct {
    name: []const u8 = "",
    url: ?[]const u8 = null,
    icon_url: ?[]const u8 = null,
    proxy_icon_url: ?[]const u8 = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !EmbedAuthor {
        return domParse(EmbedAuthor, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !EmbedAuthor {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = EmbedAuthor{};
        if (obj.get("name")) |v| out.name = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("url")) |v| out.url = try asOwnedOptString(allocator, v, options);
        if (obj.get("icon_url")) |v| out.icon_url = try asOwnedOptString(allocator, v, options);
        if (obj.get("proxy_icon_url")) |v| out.proxy_icon_url = try asOwnedOptString(allocator, v, options);
        return out;
    }

    pub fn jsonStringify(self: EmbedAuthor, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(self.name);
        if (self.url) |u| {
            try jw.objectField("url");
            try jw.write(u);
        }
        if (self.icon_url) |i| {
            try jw.objectField("icon_url");
            try jw.write(i);
        }
        if (self.proxy_icon_url) |i| {
            try jw.objectField("proxy_icon_url");
            try jw.write(i);
        }
        try jw.endObject();
    }
};

pub const EmbedFooter = struct {
    text: []const u8 = "",
    icon_url: ?[]const u8 = null,
    proxy_icon_url: ?[]const u8 = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !EmbedFooter {
        return domParse(EmbedFooter, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !EmbedFooter {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = EmbedFooter{};
        if (obj.get("text")) |v| out.text = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("icon_url")) |v| out.icon_url = try asOwnedOptString(allocator, v, options);
        if (obj.get("proxy_icon_url")) |v| out.proxy_icon_url = try asOwnedOptString(allocator, v, options);
        return out;
    }

    pub fn jsonStringify(self: EmbedFooter, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("text");
        try jw.write(self.text);
        if (self.icon_url) |i| {
            try jw.objectField("icon_url");
            try jw.write(i);
        }
        if (self.proxy_icon_url) |i| {
            try jw.objectField("proxy_icon_url");
            try jw.write(i);
        }
        try jw.endObject();
    }
};

pub const EmbedImage = struct {
    url: []const u8 = "",
    proxy_url: ?[]const u8 = null,
    height: ?u32 = null,
    width: ?u32 = null,
    content_type: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    placeholder_version: ?u32 = null,
    description: ?[]const u8 = null,
    flags: ?u32 = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !EmbedImage {
        return domParse(EmbedImage, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !EmbedImage {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = EmbedImage{};
        if (obj.get("url")) |v| out.url = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("proxy_url")) |v| out.proxy_url = try asOwnedOptString(allocator, v, options);
        if (obj.get("height")) |v| out.height = try asOptInt(u32, v);
        if (obj.get("width")) |v| out.width = try asOptInt(u32, v);
        if (obj.get("content_type")) |v| out.content_type = try asOwnedOptString(allocator, v, options);
        if (obj.get("placeholder")) |v| out.placeholder = try asOwnedOptString(allocator, v, options);
        if (obj.get("placeholder_version")) |v| out.placeholder_version = try asOptInt(u32, v);
        if (obj.get("description")) |v| out.description = try asOwnedOptString(allocator, v, options);
        if (obj.get("flags")) |v| out.flags = try asOptInt(u32, v);
        return out;
    }

    pub fn jsonStringify(self: EmbedImage, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("url");
        try jw.write(self.url);
        if (self.proxy_url) |v| {
            try jw.objectField("proxy_url");
            try jw.write(v);
        }
        if (self.height) |v| {
            try jw.objectField("height");
            try jw.write(v);
        }
        if (self.width) |v| {
            try jw.objectField("width");
            try jw.write(v);
        }
        if (self.content_type) |v| {
            try jw.objectField("content_type");
            try jw.write(v);
        }
        if (self.placeholder) |v| {
            try jw.objectField("placeholder");
            try jw.write(v);
        }
        if (self.placeholder_version) |v| {
            try jw.objectField("placeholder_version");
            try jw.write(v);
        }
        if (self.description) |v| {
            try jw.objectField("description");
            try jw.write(v);
        }
        if (self.flags) |v| {
            try jw.objectField("flags");
            try jw.write(v);
        }
        try jw.endObject();
    }
};

pub const EmbedField = struct {
    name: []const u8 = "",
    value: []const u8 = "",
    @"inline": bool = false,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !EmbedField {
        return domParse(EmbedField, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !EmbedField {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = EmbedField{};
        if (obj.get("name")) |v| out.name = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("value")) |v| out.value = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("inline")) |v| out.@"inline" = try asBoolOrDefault(v, false);
        return out;
    }

    pub fn jsonStringify(self: EmbedField, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(self.name);
        try jw.objectField("value");
        try jw.write(self.value);
        if (self.@"inline") {
            try jw.objectField("inline");
            try jw.write(true);
        }
        try jw.endObject();
    }
};

pub const ReactionCountDetails = struct {
    burst: u32 = 0,
    normal: u32 = 0,
};

pub const MessageReactionCount = struct {
    count: u32 = 0,
    count_details: ?ReactionCountDetails = null,
    me: bool = false,
    me_burst: bool = false,
    emoji: Emoji = .{},
};

pub const ChannelMention = struct {
    id: []const u8 = "",
    guild_id: []const u8 = "",
    type: u8 = 0,
    name: []const u8 = "",
};

pub const InteractionMetadata = struct {
    id: []const u8 = "",
    type: u8 = 0,
    name: []const u8 = "",
    user: User = .{},
    guild_id: ?[]const u8 = null,
};

pub const MessageCall = struct {
    participants: []const User = &.{},
};

pub const MessageSnapshot = struct {
    flags: u32 = 0,
    message: ?*const Message = null,
};

pub const Message = struct {
    id: []const u8 = "",
    channel_id: []const u8 = "",
    guild_id: ?[]const u8 = null,
    author: User = .{},
    content: []const u8 = "",
    timestamp: []const u8 = "",
    tts: bool = false,
    mention_everyone: bool = false,
    embeds: []const Embed = &.{},
    attachments: []const Attachment = &.{},
    flags: u32 = 0,
    poll: ?Poll = null,
    edited_timestamp: ?[]const u8 = null,
    member: ?GuildMember = null,
    mentions: []const User = &.{},
    mention_roles: []const []const u8 = &.{},
    mention_channels: []const ChannelMention = &.{},
    reactions: []const MessageReactionCount = &.{},
    activity: ?std.json.Value = null,
    application: ?Application = null,
    application_id: ?[]const u8 = null,
    type: u8 = 0,
    webhook_id: ?[]const u8 = null,
    pinned: bool = false,
    interaction: ?InteractionMetadata = null,
    nonce: ?[]const u8 = null,
    components: []const Component = &.{},
    sticker_items: []const GuildSticker = &.{},
    position: u32 = 0,
    role_subscription_data: ?std.json.Value = null,
    shared_client_theme: ?std.json.Value = null,
    call: ?MessageCall = null,
    snapshot: ?MessageSnapshot = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Message {
        return domParse(Message, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !Message {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = Message{};
        if (obj.get("id")) |v| out.id = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("channel_id")) |v| out.channel_id = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("guild_id")) |v| out.guild_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("author")) |v| {
            out.author = switch (v) {
                .null => .{},
                .object => try User.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("content")) |v| out.content = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("timestamp")) |v| out.timestamp = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("tts")) |v| out.tts = try asBoolOrDefault(v, false);
        if (obj.get("mention_everyone")) |v| out.mention_everyone = try asBoolOrDefault(v, false);
        if (obj.get("embeds")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const embeds_arr = try allocator.alloc(Embed, a.items.len);
                    for (a.items, 0..) |item, i| {
                        embeds_arr[i] = try Embed.jsonParseFromValue(allocator, item, options);
                    }
                    out.embeds = embeds_arr;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("attachments")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const atts_arr = try allocator.alloc(Attachment, a.items.len);
                    for (a.items, 0..) |item, i| {
                        atts_arr[i] = try Attachment.jsonParseFromValue(allocator, item, options);
                    }
                    out.attachments = atts_arr;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("flags")) |v| out.flags = try asIntOrDefault(u32, v, 0);
        if (obj.get("poll")) |v| {
            out.poll = switch (v) {
                .null => null,

                .object => try std.json.parseFromValueLeaky(Poll, allocator, v, .{
                    .ignore_unknown_fields = true,
                    .allocate = options.allocate,
                }),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("edited_timestamp")) |v| out.edited_timestamp = try asOwnedOptString(allocator, v, options);
        if (obj.get("member")) |v| {
            out.member = switch (v) {
                .null => null,
                .object => try GuildMember.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("mentions")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const ms = try allocator.alloc(User, a.items.len);
                    for (a.items, 0..) |item, i| {
                        ms[i] = try User.jsonParseFromValue(allocator, item, options);
                    }
                    out.mentions = ms;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("mention_roles")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const rs = try allocator.alloc([]const u8, a.items.len);
                    for (a.items, 0..) |item, i| {
                        rs[i] = try asOwnedStringOrEmpty(allocator, item, options);
                    }
                    out.mention_roles = rs;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("mention_channels")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const cs = try allocator.alloc(ChannelMention, a.items.len);
                    for (a.items, 0..) |item, i| {
                        cs[i] = try std.json.parseFromValueLeaky(ChannelMention, allocator, item, .{ .ignore_unknown_fields = true, .allocate = options.allocate });
                    }
                    out.mention_channels = cs;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("reactions")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const rs = try allocator.alloc(MessageReactionCount, a.items.len);
                    for (a.items, 0..) |item, i| {
                        rs[i] = try std.json.parseFromValueLeaky(MessageReactionCount, allocator, item, .{ .ignore_unknown_fields = true, .allocate = options.allocate });
                    }
                    out.reactions = rs;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("activity")) |v| {
            out.activity = switch (v) {
                .null => null,
                else => try cloneOwnedValue(allocator, v, options),
            };
        }
        if (obj.get("application")) |v| {
            out.application = switch (v) {
                .null => null,
                .object => try std.json.parseFromValueLeaky(Application, allocator, v, .{ .ignore_unknown_fields = true, .allocate = options.allocate }),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("application_id")) |v| out.application_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("type")) |v| out.type = try asIntOrDefault(u8, v, 0);
        if (obj.get("webhook_id")) |v| out.webhook_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("pinned")) |v| out.pinned = try asBoolOrDefault(v, false);
        if (obj.get("interaction") orelse obj.get("interaction_metadata")) |v| {
            out.interaction = switch (v) {
                .null => null,
                .object => try std.json.parseFromValueLeaky(InteractionMetadata, allocator, v, .{ .ignore_unknown_fields = true, .allocate = options.allocate }),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("nonce")) |v| out.nonce = try asOwnedOptString(allocator, v, options);
        if (obj.get("components")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const cs = try allocator.alloc(Component, a.items.len);
                    for (a.items, 0..) |item, i| {
                        cs[i] = try std.json.parseFromValueLeaky(Component, allocator, item, .{ .ignore_unknown_fields = true, .allocate = options.allocate });
                    }
                    out.components = cs;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("sticker_items")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const ss = try allocator.alloc(GuildSticker, a.items.len);
                    for (a.items, 0..) |item, i| {
                        ss[i] = try std.json.parseFromValueLeaky(GuildSticker, allocator, item, .{ .ignore_unknown_fields = true, .allocate = options.allocate });
                    }
                    out.sticker_items = ss;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("position")) |v| out.position = try asIntOrDefault(u32, v, 0);
        if (obj.get("role_subscription_data")) |v| {
            out.role_subscription_data = switch (v) {
                .null => null,
                else => try cloneOwnedValue(allocator, v, options),
            };
        }
        if (obj.get("shared_client_theme")) |v| {
            out.shared_client_theme = switch (v) {
                .null => null,
                else => try cloneOwnedValue(allocator, v, options),
            };
        }
        if (obj.get("call")) |v| {
            out.call = switch (v) {
                .null => null,
                .object => try std.json.parseFromValueLeaky(MessageCall, allocator, v, .{ .ignore_unknown_fields = true, .allocate = options.allocate }),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("snapshot")) |v| {
            out.snapshot = switch (v) {
                .null => null,
                .object => blk: {
                    const snap_obj = v.object;
                    var snap = MessageSnapshot{};
                    if (snap_obj.get("flags")) |fv| snap.flags = try asIntOrDefault(u32, fv, 0);
                    if (snap_obj.get("message")) |mv| {
                        const inner = try allocator.create(Message);
                        inner.* = switch (mv) {
                            .null => .{},
                            .object => try Message.jsonParseFromValue(allocator, mv, options),
                            else => return error.UnexpectedToken,
                        };
                        snap.message = inner;
                    }
                    break :blk snap;
                },
                else => return error.UnexpectedToken,
            };
        }
        return out;
    }
};

pub const GatewayBot = struct {
    url: []const u8,
    shards: u32,
    total: u32,
    remaining: u32,
    reset_after: u64,
    max_concurrency: u32,
};

pub const UnavailableGuild = struct {
    id: []const u8 = "",
    unavailable: bool = false,
};

pub const Ready = struct {
    v: u32 = 0,
    session_id: []const u8 = "",
    resume_gateway_url: []const u8 = "",
    user: User = .{},
    guilds: []const UnavailableGuild = &.{},
    shard: ?[2]i64 = null,
    application: ?Application = null,
};

pub const InteractionType = enum(u8) {
    ping = 1,
    application_command = 2,
    message_component = 3,
    application_command_autocomplete = 4,
    modal_submit = 5,
    _,
};

pub const Interaction = struct {
    id: []const u8,
    application_id: []const u8,
    type: u8 = 0,
    token: []const u8 = "",
    version: u8 = 1,
    channel_id: ?[]const u8 = null,
    guild_id: ?[]const u8 = null,
    data: ?InteractionData = null,
    message: ?Message = null,
    user: ?User = null,
    member: ?GuildMember = null,
    locale: ?[]const u8 = null,
    guild_locale: ?[]const u8 = null,
    entry_point_command_id: ?[]const u8 = null,
    entitlements: []const Entitlement = &.{},
    authorizing_integration_owners: ?std.json.Value = null,
    attachment_size_limit: u32 = 0,
    app_permissions: ?[]const u8 = null,
    channel: ?Channel = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Interaction {
        return domParse(Interaction, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !Interaction {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = Interaction{
            .id = "",
            .application_id = "",
        };
        if (obj.get("id")) |v| out.id = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("application_id")) |v| out.application_id = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("type")) |v| out.type = try asIntOrDefault(u8, v, 0);
        if (obj.get("token")) |v| out.token = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("version")) |v| out.version = try asIntOrDefault(u8, v, 1);
        if (obj.get("channel_id")) |v| out.channel_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("guild_id")) |v| out.guild_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("data")) |v| {
            out.data = switch (v) {
                .null => null,
                .object => try InteractionData.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("message")) |v| {
            out.message = switch (v) {
                .null => null,
                .object => try Message.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("user")) |v| {
            out.user = switch (v) {
                .null => null,
                .object => try User.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("member")) |v| {
            out.member = switch (v) {
                .null => null,
                .object => try GuildMember.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("locale")) |v| out.locale = try asOwnedOptString(allocator, v, options);
        if (obj.get("guild_locale")) |v| out.guild_locale = try asOwnedOptString(allocator, v, options);
        if (obj.get("entry_point_command_id")) |v| out.entry_point_command_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("entitlements")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const ents = try allocator.alloc(Entitlement, a.items.len);
                    for (a.items, 0..) |item, i| {
                        ents[i] = try std.json.parseFromValueLeaky(Entitlement, allocator, item, .{ .ignore_unknown_fields = true, .allocate = options.allocate });
                    }
                    out.entitlements = ents;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("authorizing_integration_owners")) |v| {
            out.authorizing_integration_owners = switch (v) {
                .null => null,
                else => try cloneOwnedValue(allocator, v, options),
            };
        }
        if (obj.get("attachment_size_limit")) |v| out.attachment_size_limit = try asIntOrDefault(u32, v, 0);
        if (obj.get("app_permissions")) |v| out.app_permissions = try asOwnedOptString(allocator, v, options);
        if (obj.get("channel")) |v| {
            out.channel = switch (v) {
                .null => null,
                .object => try Channel.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        return out;
    }

    pub fn kind(self: Interaction) InteractionType {
        return @fromBackingInt(@intCast(self.type));
    }

    pub fn isPing(self: Interaction) bool {
        return self.type == @backingInt(InteractionType.ping);
    }

    pub fn isChatInput(self: Interaction) bool {
        if (self.type != @backingInt(InteractionType.application_command)) return false;
        const data = self.data orelse return true;
        return data.type == 1;
    }

    pub fn isAutocomplete(self: Interaction) bool {
        return self.type == @backingInt(InteractionType.application_command_autocomplete);
    }

    pub fn isComponent(self: Interaction) bool {
        return self.type == @backingInt(InteractionType.message_component);
    }

    pub fn isModalSubmit(self: Interaction) bool {
        return self.type == @backingInt(InteractionType.modal_submit);
    }
};

pub const InteractionData = struct {
    id: ?[]const u8 = null,
    name: []const u8 = "",
    type: u8 = 0,
    custom_id: ?[]const u8 = null,
    component_type: ?u8 = null,
    values: []const []const u8 = &.{},
    resolved: ?std.json.Value = null,
    options: []const InteractionOption = &.{},
    components: []const ModalRow = &.{},
    target_id: ?[]const u8 = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !InteractionData {
        return domParse(InteractionData, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !InteractionData {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = InteractionData{};
        if (obj.get("id")) |v| out.id = try asOwnedOptString(allocator, v, options);
        if (obj.get("name")) |v| out.name = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("type")) |v| out.type = try asIntOrDefault(u8, v, 0);
        if (obj.get("custom_id")) |v| out.custom_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("component_type")) |v| out.component_type = try asOptInt(u8, v);
        if (obj.get("values")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const out_values = try allocator.alloc([]const u8, a.items.len);
                    for (a.items, 0..) |item, i| {
                        out_values[i] = try asOwnedStringOrEmpty(allocator, item, options);
                    }
                    out.values = out_values;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("resolved")) |v| {
            out.resolved = switch (v) {
                .null => null,
                else => try cloneOwnedValue(allocator, v, options),
            };
        }
        if (obj.get("options")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const opts = try allocator.alloc(InteractionOption, a.items.len);
                    for (a.items, 0..) |item, i| {
                        opts[i] = try InteractionOption.jsonParseFromValue(allocator, item, options);
                    }
                    out.options = opts;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("components")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const rows = try allocator.alloc(ModalRow, a.items.len);
                    for (a.items, 0..) |item, i| {
                        rows[i] = try ModalRow.jsonParseFromValue(allocator, item, options);
                    }
                    out.components = rows;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("target_id")) |v| out.target_id = try asOwnedOptString(allocator, v, options);
        return out;
    }

    pub fn get(self: InteractionData, name: []const u8) ?InteractionOption {
        for (self.options) |o| {
            if (std.mem.eql(u8, o.name, name)) return o;
        }
        return null;
    }

    fn resolvedSection(self: *const InteractionData, section: []const u8, key: []const u8) ?*const std.json.Value {
        const resolved = self.resolved orelse return null;
        if (resolved != .object) return null;
        const section_val = resolved.object.get(section) orelse return null;
        if (section_val != .object) return null;
        return section_val.object.getPtr(key);
    }

    pub fn resolvedUser(self: *const InteractionData, id: []const u8) ?*const std.json.Value {
        return self.resolvedSection("users", id);
    }

    pub fn resolvedMember(self: *const InteractionData, id: []const u8) ?*const std.json.Value {
        return self.resolvedSection("members", id);
    }

    pub fn resolvedRole(self: *const InteractionData, id: []const u8) ?*const std.json.Value {
        return self.resolvedSection("roles", id);
    }

    pub fn resolvedChannel(self: *const InteractionData, id: []const u8) ?*const std.json.Value {
        return self.resolvedSection("channels", id);
    }

    pub fn resolvedEmoji(self: *const InteractionData, key: []const u8) ?*const std.json.Value {
        return self.resolvedSection("emojis", key);
    }

    pub fn resolvedMessage(self: *const InteractionData, id: []const u8) ?*const std.json.Value {
        return self.resolvedSection("messages", id);
    }

    pub fn getFocused(self: InteractionData) ?InteractionOption {
        for (self.options) |o| {
            if (o.focused) return o;
            for (o.options) |sub| {
                if (sub.focused) return sub;
            }
        }
        return null;
    }

    pub fn getTextInput(self: InteractionData, custom_id: []const u8) ?[]const u8 {
        for (self.components) |row| {
            if (row.label_child) |input| {
                if (std.mem.eql(u8, input.custom_id, custom_id)) return input.value;
            }
            for (row.components) |input| {
                if (std.mem.eql(u8, input.custom_id, custom_id)) return input.value;
            }
        }
        return null;
    }

    pub fn getSelectedValues(self: InteractionData, custom_id: []const u8) ?[]const []const u8 {
        for (self.components) |row| {
            if (row.label_child) |input| {
                if (std.mem.eql(u8, input.custom_id, custom_id)) return input.values;
            }
            for (row.components) |input| {
                if (std.mem.eql(u8, input.custom_id, custom_id)) return input.values;
            }
        }
        return null;
    }
};

pub const ModalRow = struct {
    type: u8 = 1,
    components: []const ModalInput = &.{},
    label_child: ?ModalInput = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ModalRow {
        return domParse(ModalRow, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !ModalRow {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = ModalRow{};
        if (obj.get("type")) |v| {
            out.type = switch (v) {
                .integer => |n| blk: {
                    if (n < 0 or n > std.math.maxInt(u8)) return error.Overflow;
                    break :blk @as(u8, @intCast(n));
                },
                .null => 1,
                else => return error.UnexpectedToken,
            };
        }
        if (obj.get("components")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const inputs = try allocator.alloc(ModalInput, a.items.len);
                    for (a.items, 0..) |item, i| {
                        inputs[i] = try innerModalInput(allocator, item, options);
                    }
                    out.components = inputs;
                },
                else => return error.UnexpectedToken,
            }
        }
        if (obj.get("component")) |v| {
            switch (v) {
                .null => {},
                .object => {
                    out.label_child = try innerModalInput(allocator, v, options);
                },
                else => return error.UnexpectedToken,
            }
        }
        return out;
    }
};

fn innerModalInput(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !ModalInput {
    const obj = switch (source) {
        .object => |o| o,
        else => return error.UnexpectedToken,
    };
    var out = ModalInput{};
    if (obj.get("type")) |v| {
        out.type = switch (v) {
            .integer => |n| blk: {
                if (n < 0 or n > std.math.maxInt(u8)) return error.Overflow;
                break :blk @as(u8, @intCast(n));
            },
            .null => 4,
            else => return error.UnexpectedToken,
        };
    }
    if (obj.get("custom_id")) |v| {
        out.custom_id = try asOwnedStringOrEmpty(allocator, v, options);
    }
    if (obj.get("value")) |v| {
        switch (v) {
            .bool => |b| out.bool_value = b,
            else => out.value = try asOwnedStringOrEmpty(allocator, v, options),
        }
    }
    if (obj.get("values")) |v| {
        switch (v) {
            .null => {},
            .array => |a| {
                const out_values = try allocator.alloc([]const u8, a.items.len);
                for (a.items, 0..) |item, i| {
                    out_values[i] = try asOwnedStringOrEmpty(allocator, item, options);
                }
                out.values = out_values;
            },
            else => return error.UnexpectedToken,
        }
    }
    return out;
}

pub const ModalInput = struct {
    type: u8 = 4,
    custom_id: []const u8 = "",
    value: []const u8 = "",
    values: []const []const u8 = &.{},
    bool_value: ?bool = null,
};

pub const ComponentType = enum(u8) {
    action_row = 1,
    button = 2,
    string_select = 3,
    text_input = 4,
    user_select = 5,
    role_select = 6,
    mentionable_select = 7,
    channel_select = 8,
    section = 9,
    text_display = 10,
    thumbnail = 11,
    media_gallery = 12,
    file = 13,
    separator = 14,
    container = 17,
    label = 18,
    file_upload = 19,
    radio_group = 21,
    checkbox_group = 22,
    checkbox = 23,
    _,
};

pub const ButtonStyle = enum(u8) {
    primary = 1,
    secondary = 2,
    success = 3,
    danger = 4,
    link = 5,
    premium = 6,
    _,
};

pub const TextInputStyle = enum(u8) {
    short = 1,
    paragraph = 2,
    _,
};

pub const SelectOption = struct {
    label: []const u8 = "",
    value: []const u8 = "",
    description: ?[]const u8 = null,
    emoji: ?Emoji = null,
    default: bool = false,
};

pub const SelectDefaultValue = struct {
    id: []const u8 = "",
    type: []const u8 = "",
};

pub const UnfurledMedia = struct {
    url: []const u8 = "",
    proxy_url: ?[]const u8 = null,
    height: ?u32 = null,
    width: ?u32 = null,
    content_type: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    placeholder_version: ?u32 = null,
    description: ?[]const u8 = null,
    flags: ?u32 = null,
};

pub const MediaGalleryItem = struct {
    media: UnfurledMedia = .{},
    description: ?[]const u8 = null,
    spoiler: ?bool = null,
};

pub const Component = struct {
    type: u8 = 1,
    id: ?u32 = null,
    custom_id: ?[]const u8 = null,
    disabled: bool = false,
    style: ?u8 = null,
    label: ?[]const u8 = null,
    url: ?[]const u8 = null,
    sku_id: ?[]const u8 = null,
    emoji: ?Emoji = null,
    options: []const SelectOption = &.{},
    channel_types: []const i64 = &.{},
    min_values: ?u32 = null,
    max_values: ?u32 = null,
    min_length: ?u32 = null,
    max_length: ?u32 = null,
    placeholder: ?[]const u8 = null,
    value: ?[]const u8 = null,
    required: ?bool = null,
    default_values: []const SelectDefaultValue = &.{},
    content: ?[]const u8 = null,
    description: ?[]const u8 = null,
    divider: ?bool = null,
    spacing: ?u8 = null,
    accent_color: ?u32 = null,
    spoiler: ?bool = null,
    media_url: ?[]const u8 = null,
    file_url: ?[]const u8 = null,
    file_name: ?[]const u8 = null,
    accessory: ?*const Component = null,
    component: ?*const Component = null,
    items: []const MediaGalleryItem = &.{},
    components: []const Component = &.{},
    file_types: []const []const u8 = &.{},
    values: []const []const u8 = &.{},
    default: ?bool = null,

    pub fn jsonStringify(self: Component, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write(self.type);
        switch (@as(ComponentType, @fromBackingInt(@intCast(self.type)))) {
            .action_row => {
                try jw.objectField("components");
                try jw.beginArray();
                for (self.components) |c| try jw.write(c);
                try jw.endArray();
            },
            .button => {
                if (self.style) |s| {
                    try jw.objectField("style");
                    try jw.write(s);
                }
                if (self.label) |l| {
                    try jw.objectField("label");
                    try jw.write(l);
                }
                if (self.custom_id) |id| {
                    try jw.objectField("custom_id");
                    try jw.write(id);
                }
                if (self.url) |u| {
                    try jw.objectField("url");
                    try jw.write(u);
                }
                if (self.sku_id) |sku| {
                    try jw.objectField("sku_id");
                    try jw.write(sku);
                }
                try jw.objectField("disabled");
                try jw.write(self.disabled);
                if (self.emoji) |e| {
                    try jw.objectField("emoji");
                    try writeEmoji(jw, e);
                }
            },
            .string_select, .user_select, .role_select, .mentionable_select, .channel_select => {
                if (self.custom_id) |id| {
                    try jw.objectField("custom_id");
                    try jw.write(id);
                }
                if (self.options.len > 0) {
                    try jw.objectField("options");
                    try jw.beginArray();
                    for (self.options) |o| try writeSelectOption(jw, o);
                    try jw.endArray();
                }
                if (self.channel_types.len > 0) {
                    try jw.objectField("channel_types");
                    try jw.beginArray();
                    for (self.channel_types) |ct| try jw.write(ct);
                    try jw.endArray();
                }
                if (self.placeholder) |p| {
                    try jw.objectField("placeholder");
                    try jw.write(p);
                }
                if (self.min_values) |n| {
                    try jw.objectField("min_values");
                    try jw.write(n);
                }
                if (self.max_values) |n| {
                    try jw.objectField("max_values");
                    try jw.write(n);
                }
                if (self.required) |req| {
                    try jw.objectField("required");
                    try jw.write(req);
                }
                if (self.default_values.len > 0) {
                    try jw.objectField("default_values");
                    try jw.beginArray();
                    for (self.default_values) |dv| {
                        try jw.beginObject();
                        try jw.objectField("id");
                        try jw.write(dv.id);
                        try jw.objectField("type");
                        try jw.write(dv.type);
                        try jw.endObject();
                    }
                    try jw.endArray();
                }
                try jw.objectField("disabled");
                try jw.write(self.disabled);
            },
            .text_input => {
                if (self.custom_id) |id| {
                    try jw.objectField("custom_id");
                    try jw.write(id);
                }
                if (self.style) |s| {
                    try jw.objectField("style");
                    try jw.write(s);
                }
                if (self.label) |l| {
                    try jw.objectField("label");
                    try jw.write(l);
                }
                if (self.min_length) |n| {
                    try jw.objectField("min_length");
                    try jw.write(n);
                }
                if (self.max_length) |n| {
                    try jw.objectField("max_length");
                    try jw.write(n);
                }
                if (self.required) |req| {
                    try jw.objectField("required");
                    try jw.write(req);
                }
                if (self.value) |v| {
                    try jw.objectField("value");
                    try jw.write(v);
                }
                if (self.placeholder) |p| {
                    try jw.objectField("placeholder");
                    try jw.write(p);
                }
            },
            .section => {
                try jw.objectField("components");
                try jw.beginArray();
                for (self.components) |c| try jw.write(c);
                try jw.endArray();
                if (self.accessory) |a| {
                    try jw.objectField("accessory");
                    try jw.write(a.*);
                }
            },
            .text_display => {
                if (self.content) |c| {
                    try jw.objectField("content");
                    try jw.write(c);
                }
            },
            .thumbnail => {
                if (self.media_url) |u| {
                    try jw.objectField("media");
                    try writeUnfurledMedia(jw, u);
                }
                if (self.description) |d| {
                    try jw.objectField("description");
                    try jw.write(d);
                }
                if (self.spoiler) |s| {
                    try jw.objectField("spoiler");
                    try jw.write(s);
                }
            },
            .media_gallery => {
                try jw.objectField("items");
                try jw.beginArray();
                for (self.items) |item| {
                    try jw.beginObject();
                    try jw.objectField("media");
                    try writeUnfurledMedia(jw, item.media.url);
                    if (item.description) |d| {
                        try jw.objectField("description");
                        try jw.write(d);
                    }
                    if (item.spoiler) |s| {
                        try jw.objectField("spoiler");
                        try jw.write(s);
                    }
                    try jw.endObject();
                }
                try jw.endArray();
            },
            .file => {
                if (self.spoiler) |s| {
                    try jw.objectField("spoiler");
                    try jw.write(s);
                }
                if (self.file_name) |n| {
                    try jw.objectField("name");
                    try jw.write(n);
                }
                if (self.file_url) |u| {
                    try jw.objectField("file");
                    try writeUnfurledMedia(jw, u);
                }
            },
            .separator => {
                if (self.divider) |d| {
                    try jw.objectField("divider");
                    try jw.write(d);
                }
                if (self.spacing) |s| {
                    try jw.objectField("spacing");
                    try jw.write(s);
                }
            },
            .container => {
                if (self.accent_color) |c| {
                    try jw.objectField("accent_color");
                    try jw.write(c);
                }
                if (self.spoiler) |s| {
                    try jw.objectField("spoiler");
                    try jw.write(s);
                }
                try jw.objectField("components");
                try jw.beginArray();
                for (self.components) |c| try jw.write(c);
                try jw.endArray();
            },
            .label => {
                if (self.label) |l| {
                    try jw.objectField("label");
                    try jw.write(l);
                }
                if (self.description) |d| {
                    try jw.objectField("description");
                    try jw.write(d);
                }
                if (self.component) |c| {
                    try jw.objectField("component");
                    try jw.write(c.*);
                }
            },
            .file_upload => {
                if (self.id) |i| {
                    try jw.objectField("id");
                    try jw.write(i);
                }
                if (self.custom_id) |id| {
                    try jw.objectField("custom_id");
                    try jw.write(id);
                }
                if (self.min_values) |n| {
                    try jw.objectField("min_values");
                    try jw.write(n);
                }
                if (self.max_values) |n| {
                    try jw.objectField("max_values");
                    try jw.write(n);
                }
                if (self.required) |req| {
                    try jw.objectField("required");
                    try jw.write(req);
                }
                if (self.file_types.len > 0) {
                    try jw.objectField("file_types");
                    try jw.beginArray();
                    for (self.file_types) |ft| try jw.write(ft);
                    try jw.endArray();
                }
            },
            .radio_group, .checkbox_group => {
                if (self.id) |i| {
                    try jw.objectField("id");
                    try jw.write(i);
                }
                if (self.custom_id) |id| {
                    try jw.objectField("custom_id");
                    try jw.write(id);
                }
                try jw.objectField("options");
                try jw.beginArray();
                for (self.options) |o| try writeSelectOption(jw, o);
                try jw.endArray();
                if (self.type == @backingInt(ComponentType.checkbox_group)) {
                    if (self.min_values) |n| {
                        try jw.objectField("min_values");
                        try jw.write(n);
                    }
                    if (self.max_values) |n| {
                        try jw.objectField("max_values");
                        try jw.write(n);
                    }
                }
                if (self.required) |req| {
                    try jw.objectField("required");
                    try jw.write(req);
                }
            },
            .checkbox => {
                if (self.id) |i| {
                    try jw.objectField("id");
                    try jw.write(i);
                }
                if (self.custom_id) |id| {
                    try jw.objectField("custom_id");
                    try jw.write(id);
                }
                if (self.default) |d| {
                    try jw.objectField("default");
                    try jw.write(d);
                }
            },
            _ => {},
        }
        try jw.endObject();
    }
};

fn writeUnfurledMedia(jw: anytype, url: []const u8) !void {
    try jw.beginObject();
    try jw.objectField("url");
    try jw.write(url);
    try jw.endObject();
}

fn writeEmoji(jw: anytype, e: Emoji) !void {
    try jw.beginObject();
    if (e.id) |id| {
        try jw.objectField("id");
        try jw.write(id);
    }
    if (e.name) |name| {
        try jw.objectField("name");
        try jw.write(name);
    }
    try jw.endObject();
}

fn writeSelectOption(jw: anytype, o: SelectOption) !void {
    try jw.beginObject();
    try jw.objectField("label");
    try jw.write(o.label);
    try jw.objectField("value");
    try jw.write(o.value);
    if (o.description) |d| {
        try jw.objectField("description");
        try jw.write(d);
    }
    if (o.emoji) |e| {
        try jw.objectField("emoji");
        try writeEmoji(jw, e);
    }
    try jw.objectField("default");
    try jw.write(o.default);
    try jw.endObject();
}

pub const Modal = struct {
    title: []const u8 = "",
    custom_id: []const u8 = "",
    components: []const Component = &.{},
};

pub const InteractionCallbackResource = struct {
    type: u8 = 0,
    message: ?Message = null,
};

pub const InteractionCallbackResponse = struct {
    resource: ?InteractionCallbackResource = null,
};

pub const InteractionOption = struct {
    name: []const u8 = "",
    type: u8 = 0,
    value: ?std.json.Value = null,
    focused: bool = false,
    options: []const InteractionOption = &.{},

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !InteractionOption {
        return domParse(InteractionOption, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !InteractionOption {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = InteractionOption{};
        if (obj.get("name")) |v| out.name = try asOwnedStringOrEmpty(allocator, v, options);
        if (obj.get("type")) |v| out.type = try asIntOrDefault(u8, v, 0);
        if (obj.get("value")) |v| {
            out.value = switch (v) {
                .null => null,
                else => try cloneOwnedValue(allocator, v, options),
            };
        }
        if (obj.get("focused")) |v| out.focused = try asBoolOrDefault(v, false);
        if (obj.get("options")) |v| {
            switch (v) {
                .null => {},
                .array => |a| {
                    const sub_opts = try allocator.alloc(InteractionOption, a.items.len);
                    for (a.items, 0..) |item, i| {
                        sub_opts[i] = try jsonParseFromValue(allocator, item, options);
                    }
                    out.options = sub_opts;
                },
                else => return error.UnexpectedToken,
            }
        }
        return out;
    }

    pub fn asString(self: InteractionOption) ?[]const u8 {
        const v = self.value orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn asInteger(self: InteractionOption) ?i64 {
        const v = self.value orelse return null;
        return switch (v) {
            .integer => |i| i,
            else => null,
        };
    }

    pub fn asBool(self: InteractionOption) ?bool {
        const v = self.value orelse return null;
        return switch (v) {
            .bool => |b| b,
            else => null,
        };
    }

    pub fn asFloat(self: InteractionOption) ?f64 {
        const v = self.value orelse return null;
        return switch (v) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => null,
        };
    }
};

pub const ApplicationCommand = struct {
    id: ?[]const u8 = null,
    application_id: ?[]const u8 = null,
    guild_id: ?[]const u8 = null,
    version: ?[]const u8 = null,
    name: []const u8 = "",
    name_localizations: ?std.json.Value = null,
    description: []const u8 = "",
    description_localizations: ?std.json.Value = null,
    type: u8 = 1,
    options: []const CommandOption = &.{},
    default_member_permissions: ?[]const u8 = null,
    dm_permission: ?bool = null,
    nsfw: bool = false,
    contexts: ?[]const i64 = null,
    integration_types: ?[]const i64 = null,
    handler: ?u8 = null,
    entry_point_command_handler_type: ?u8 = null,
};

pub const ApplicationCommandCreate = struct {
    name: []const u8 = "",
    description: []const u8 = "",
    type: u8 = 1,
    options: []const CommandOption = &.{},
    default_member_permissions: ?[]const u8 = null,
    nsfw: ?bool = null,
    contexts: ?[]const i64 = null,
    integration_types: ?[]const i64 = null,
    name_localizations: ?std.json.Value = null,
    description_localizations: ?std.json.Value = null,
    handler: ?u8 = null,
    entry_point_command_handler_type: ?u8 = null,
};

pub const CommandOption = struct {
    name: []const u8 = "",
    name_localizations: ?std.json.Value = null,
    description: []const u8 = "",
    description_localizations: ?std.json.Value = null,
    type: u8 = 3,
    required: bool = false,
    choices: []const CommandChoice = &.{},
    options: []const CommandOption = &.{},
    channel_types: []const i64 = &.{},
    autocomplete: bool = false,
    min_value: ?f64 = null,
    max_value: ?f64 = null,
    min_length: ?u32 = null,
    max_length: ?u32 = null,
};

pub const CommandChoice = struct {
    name: []const u8 = "",
    value: std.json.Value = .null,
};

pub const Emoji = struct {
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    roles: []const []const u8 = &.{},
    user: ?User = null,
    require_colons: bool = false,
    managed: bool = false,
    animated: bool = false,
    available: bool = true,

    pub fn jsonStringify(self: Emoji, jw: anytype) !void {
        try jw.beginObject();
        if (self.id) |id| {
            try jw.objectField("id");
            try jw.write(id);
        }
        if (self.name) |name| {
            try jw.objectField("name");
            try jw.write(name);
        }
        if (self.roles.len > 0) {
            try jw.objectField("roles");
            try jw.beginArray();
            for (self.roles) |r| try jw.write(r);
            try jw.endArray();
        }
        if (self.user) |u| {
            try jw.objectField("user");
            try jw.write(u);
        }
        if (self.require_colons) {
            try jw.objectField("require_colons");
            try jw.write(self.require_colons);
        }
        if (self.managed) {
            try jw.objectField("managed");
            try jw.write(self.managed);
        }
        if (self.animated) {
            try jw.objectField("animated");
            try jw.write(self.animated);
        }
        if (!self.available) {
            try jw.objectField("available");
            try jw.write(self.available);
        }
        try jw.endObject();
    }
};

pub const MessageReaction = struct {
    user_id: []const u8 = "",
    channel_id: []const u8 = "",
    message_id: []const u8 = "",
    guild_id: ?[]const u8 = null,
    emoji: Emoji = .{},
    burst: bool = false,
};

pub const Role = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    permissions: []const u8 = "",
    color: u32 = 0,
    hoist: bool = false,
    managed: bool = false,
    position: i32 = 0,
    icon: ?[]const u8 = null,
    unicode_emoji: ?[]const u8 = null,
    mentionable: bool = false,
    tags: ?std.json.Value = null,
    available: bool = true,
};

pub const GuildBan = struct {
    guild_id: []const u8 = "",
    user: User = .{},
};

pub const BanEntry = struct {
    reason: ?[]const u8 = null,
    user: User = .{},
};

pub const Invite = struct {
    code: []const u8 = "",
    max_age: u64 = 0,
    max_uses: u64 = 0,
    temporary: bool = false,
    uses: u64 = 0,
    channel_id: ?[]const u8 = null,
    guild_id: ?[]const u8 = null,
    channel: ?Channel = null,
    guild: ?Guild = null,
    inviter: ?User = null,
    target_user: ?User = null,
    target_user_type: u32 = 0,
    approximate_member_count: ?u32 = null,
    approximate_presence_count: ?u32 = null,
    expires_at: ?[]const u8 = null,
    stage_instance: ?StageInstance = null,
    guild_scheduled_event: ?GuildScheduledEvent = null,
    flags: u32 = 0,
};

pub const PresenceUser = User;

pub const Activity = struct {
    name: []const u8 = "",
    type: u8 = 0,
    state: ?[]const u8 = null,
    details: ?[]const u8 = null,
    timestamps: ?std.json.Value = null,
    emoji: ?Emoji = null,
    party: ?std.json.Value = null,
    assets: ?std.json.Value = null,
    secrets: ?std.json.Value = null,
    instance: bool = false,
    flags: u32 = 0,
    buttons: []const []const u8 = &.{},
    application_id: ?[]const u8 = null,
    status_display_type: ?u8 = null,
};

pub const ClientStatus = struct {
    desktop: ?[]const u8 = null,
    mobile: ?[]const u8 = null,
    web: ?[]const u8 = null,
};

pub const Presence = struct {
    user: PresenceUser = .{},
    guild_id: ?[]const u8 = null,
    status: []const u8 = "",
    roles: []const []const u8 = &.{},
    activities: []const Activity = &.{},
    client_status: ?ClientStatus = null,
};

pub const ThreadListActive = struct {
    threads: []const Channel = &.{},
    members: []const ThreadMember = &.{},
    has_more: bool = false,
};

pub const ThreadMember = struct {
    id: ?[]const u8 = null,
    user_id: ?[]const u8 = null,
    join_timestamp: []const u8 = "",
    flags: u64 = 0,
};

pub const GuildScheduledEventUser = struct {
    guild_scheduled_event_id: []const u8 = "",
    user: User = .{},
    member: ?GuildMember = null,
};

pub const AuditLogChange = struct {
    key: []const u8 = "",
    old_value: ?std.json.Value = null,
    new_value: ?std.json.Value = null,
};

pub const AuditLogEntry = struct {
    target_id: ?[]const u8 = null,
    changes: []const AuditLogChange = &.{},
    user_id: ?[]const u8 = null,
    id: []const u8 = "",
    action_type: u64 = 0,
    options: ?std.json.Value = null,
    reason: ?[]const u8 = null,
};

pub const AuditLog = struct {
    application_id: ?[]const u8 = null,
    webhooks: []const Webhook = &.{},
    users: []const User = &.{},
    entries: []const AuditLogEntry = &.{},
    integrations: []const std.json.Value = &.{},
};

pub const OnboardingPromptOption = struct {
    id: []const u8 = "",
    channel_ids: []const []const u8 = &.{},
    role_ids: []const []const u8 = &.{},
    emoji: ?Emoji = null,
    emoji_id: ?[]const u8 = null,
    emoji_name: ?[]const u8 = null,
    emoji_animated: bool = false,
    title: []const u8 = "",
    description: ?[]const u8 = null,
};

pub const OnboardingPrompt = struct {
    id: []const u8 = "",
    type: u32 = 0,
    options: []const OnboardingPromptOption = &.{},
    title: []const u8 = "",
    single_select: bool = false,
    required: bool = false,
    in_onboarding: bool = true,
};

pub const Onboarding = struct {
    guild_id: []const u8 = "",
    prompts: []const OnboardingPrompt = &.{},
    default_channel_ids: []const []const u8 = &.{},
    enabled: bool = false,
    mode: u64 = 0,
};

pub const Template = struct {
    code: []const u8 = "",
    name: []const u8 = "",
    description: ?[]const u8 = null,
    usage_count: u32 = 0,
    creator: ?User = null,
    created_at: ?[]const u8 = null,
    updated_at: ?[]const u8 = null,
    source_guild_id: ?[]const u8 = null,
    serialized_source_guild: ?std.json.Value = null,
    is_dirty: ?bool = null,
};

pub const Webhook = struct {
    id: []const u8 = "",
    type: u8 = 0,
    guild_id: ?[]const u8 = null,
    channel_id: ?[]const u8 = null,
    user: ?User = null,
    name: ?[]const u8 = null,
    avatar: ?[]const u8 = null,
    token: ?[]const u8 = null,
    application_id: ?[]const u8 = null,
    url: ?[]const u8 = null,
    source_guild: ?Guild = null,
    source_channel: ?Channel = null,
    thread_id: ?[]const u8 = null,
};

pub const CommandPermissions = struct {
    id: []const u8 = "",
    application_id: []const u8 = "",
    guild_id: []const u8 = "",
    permissions: []const CommandPermissionEntry = &.{},
};

pub const CommandPermissionEntry = struct {
    id: []const u8 = "",
    kind: u8 = 1,
    permission: bool = false,
};

pub const PollMedia = struct {
    text: ?[]const u8 = null,
    emoji: ?Emoji = null,

    pub fn jsonStringify(self: PollMedia, jw: anytype) !void {
        try jw.beginObject();
        if (self.text) |t| {
            try jw.objectField("text");
            try jw.write(t);
        }
        if (self.emoji) |e| {
            try jw.objectField("emoji");
            try jw.write(e);
        }
        try jw.endObject();
    }
};

pub const PollAnswerCreate = struct {
    poll_media: PollMedia = .{},
};

pub const PollCreate = struct {
    question: PollMedia = .{},
    answers: []const PollAnswerCreate = &.{},
    duration: ?u32 = null,
    allow_multiselect: bool = false,
    layout_type: u32 = 1,

    pub fn jsonStringify(self: PollCreate, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("question");
        try jw.write(self.question);
        try jw.objectField("answers");
        try jw.write(self.answers);
        if (self.duration) |d| {
            try jw.objectField("duration");
            try jw.write(d);
        }
        try jw.objectField("allow_multiselect");
        try jw.write(self.allow_multiselect);
        try jw.objectField("layout_type");
        try jw.write(self.layout_type);
        try jw.endObject();
    }
};

pub const PollAnswer = struct {
    answer_id: u64 = 0,
    poll_media: PollMedia = .{},
};

pub const PollAnswerCount = struct {
    id: u64 = 0,
    count: u64 = 0,
    me_voted: bool = false,
};

pub const PollResults = struct {
    is_finalized: bool = false,
    answer_counts: []const PollAnswerCount = &.{},
};

pub const Poll = struct {
    question: PollMedia = .{},
    answers: []const PollAnswer = &.{},
    expiry: ?[]const u8 = null,
    allow_multiselect: bool = false,
    layout_type: u32 = 1,
    results: ?PollResults = null,

    pub fn totalVotes(self: Poll) u64 {
        var total: u64 = 0;
        if (self.results) |res| {
            for (res.answer_counts) |ac| {
                total += ac.count;
            }
        }
        return total;
    }

    pub fn getAnswer(self: Poll, answer_id: u64) ?PollAnswer {
        for (self.answers) |a| {
            if (a.answer_id == answer_id) return a;
        }
        return null;
    }
};

pub const PollAnswerVoters = struct {
    users: []const User = &.{},
};

pub const MessagePollVote = struct {
    user_id: []const u8 = "",
    channel_id: []const u8 = "",
    message_id: []const u8 = "",
    guild_id: ?[]const u8 = null,
    answer_id: u32 = 0,
};

pub const GuildMembersChunk = struct {
    guild_id: []const u8 = "",
    members: []const GuildMember = &.{},
    chunk_index: u32 = 0,
    chunk_count: u32 = 0,
    nonce: ?[]const u8 = null,
    not_found: []const std.json.Value = &.{},
};

pub const TypingStart = struct {
    channel_id: []const u8 = "",
    user_id: []const u8 = "",
    guild_id: ?[]const u8 = null,
    timestamp: []const u8 = "",
    member: ?GuildMember = null,
};

pub const VoiceState = struct {
    guild_id: ?[]const u8 = null,
    channel_id: ?[]const u8 = null,
    user_id: []const u8 = "",
    member: ?GuildMember = null,
    session_id: []const u8 = "",
    deaf: bool = false,
    mute: bool = false,
    self_deaf: bool = false,
    self_mute: bool = false,
    suppress: bool = false,
    request_to_speak_timestamp: ?[]const u8 = null,
};

pub const VoiceServerUpdate = struct {
    token: []const u8 = "",
    guild_id: []const u8 = "",
    endpoint: ?[]const u8 = null,
};

pub const WebhooksUpdate = struct {
    guild_id: []const u8 = "",
    channel_id: []const u8 = "",
    channel: ?Channel = null,
};

pub const ReactionRemoveAll = struct {
    channel_id: []const u8 = "",
    message_id: []const u8 = "",
    guild_id: ?[]const u8 = null,
};

pub const ReactionRemoveEmoji = struct {
    channel_id: []const u8 = "",
    message_id: []const u8 = "",
    guild_id: ?[]const u8 = null,
    emoji: Emoji = .{},
};

pub const GuildEmoji = struct {
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    roles: []const []const u8 = &.{},
    user: ?User = null,
    require_colons: bool = false,
    managed: bool = false,
    animated: bool = false,
    available: bool = true,
};

pub const GuildSticker = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    description: ?[]const u8 = null,
    tags: []const u8 = "",
    type: u32 = 1,
    format_type: u32 = 1,
    available: bool = true,
    guild_id: ?[]const u8 = null,
    user: ?User = null,
};

pub const GuildScheduledEvent = struct {
    id: []const u8 = "",
    guild_id: []const u8 = "",
    channel_id: ?[]const u8 = null,
    creator_id: ?[]const u8 = null,
    name: []const u8 = "",
    description: ?[]const u8 = null,
    scheduled_start_time: []const u8 = "",
    scheduled_end_time: ?[]const u8 = null,
    privacy_level: u32 = 2,
    status: u32 = 1,
    entity_type: u32 = 1,
    entity_id: ?[]const u8 = null,
    entity_metadata: ?ScheduledEventEntityMetadata = null,
    creator: ?User = null,
    user_count: ?u32 = null,
    image: ?[]const u8 = null,
};

pub const ScheduledEventEntityMetadata = struct {
    location: ?[]const u8 = null,
};

pub const AutoModerationActionMetadata = struct {
    channel_id: ?[]const u8 = null,
    duration_seconds: ?u32 = null,
    custom_message: ?[]const u8 = null,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !AutoModerationActionMetadata {
        return domParse(AutoModerationActionMetadata, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !AutoModerationActionMetadata {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = AutoModerationActionMetadata{};
        if (obj.get("channel_id")) |v| out.channel_id = try asOwnedOptString(allocator, v, options);
        if (obj.get("duration_seconds")) |v| out.duration_seconds = try asOptInt(u32, v);
        if (obj.get("custom_message")) |v| out.custom_message = try asOwnedOptString(allocator, v, options);
        return out;
    }
};

pub const AutoModerationAction = struct {
    type: u32 = 1,
    metadata: ?AutoModerationActionMetadata = null,

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !AutoModerationAction {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        var out = AutoModerationAction{};
        if (obj.get("type")) |v| out.type = try asIntOrDefault(u32, v, 1);
        if (obj.get("metadata")) |v| {
            out.metadata = switch (v) {
                .null => null,
                .object => try AutoModerationActionMetadata.jsonParseFromValue(allocator, v, options),
                else => return error.UnexpectedToken,
            };
        }
        return out;
    }
};

pub const AutoModerationTriggerMetadata = struct {
    keyword_filter: []const []const u8 = &.{},
    regex_patterns: []const []const u8 = &.{},
    presets: []const u32 = &.{},
    allow_list: []const []const u8 = &.{},
    mention_total_limit: ?u32 = null,
    mention_raid_protection_enabled: bool = false,
};

pub const AutoModerationRule = struct {
    id: []const u8 = "",
    guild_id: []const u8 = "",
    name: []const u8 = "",
    creator_id: []const u8 = "",
    event_type: u32 = 1,
    trigger_type: u32 = 1,
    trigger_metadata: ?AutoModerationTriggerMetadata = null,
    actions: []const AutoModerationAction = &.{},
    enabled: bool = true,
    exempt_roles: []const []const u8 = &.{},
    exempt_channels: []const []const u8 = &.{},
};

pub const StageInstance = struct {
    id: []const u8 = "",
    guild_id: []const u8 = "",
    channel_id: []const u8 = "",
    topic: []const u8 = "",
    privacy_level: u32 = 1,
    discoverable_disabled: bool = false,
    guild_scheduled_event_id: ?[]const u8 = null,
};

pub const SoundboardSound = struct {
    name: []const u8 = "",
    sound_id: []const u8 = "",
    volume: f64 = 1.0,
    emoji_id: ?[]const u8 = null,
    emoji_name: ?[]const u8 = null,
    available: bool = true,
    guild_id: ?[]const u8 = null,
    user: ?User = null,
};

pub const SoundboardList = struct {
    items: []const SoundboardSound = &.{},
};

pub const WelcomeChannel = struct {
    channel_id: []const u8 = "",
    description: []const u8 = "",
    emoji_id: ?[]const u8 = null,
    emoji_name: ?[]const u8 = null,
};

pub const WelcomeScreen = struct {
    enabled: bool = false,
    channel_id: ?[]const u8 = null,
    description: ?[]const u8 = null,
    welcome_channels: []const WelcomeChannel = &.{},
};

pub const WidgetSettings = struct {
    enabled: bool = false,
    channel_id: ?[]const u8 = null,
};

pub const Widget = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    instant_invite: ?[]const u8 = null,
    channels: []const Channel = &.{},
    members: []const User = &.{},
    presence_count: u64 = 0,
};

pub const VanityUrl = struct {
    code: ?[]const u8 = null,
    uses: u64 = 0,
};

pub const BulkBanResult = struct {
    banned_users: []const []const u8 = &.{},
    failed_users: []const []const u8 = &.{},
};

pub const PruneResult = struct {
    pruned: ?u64 = null,
};

pub const TeamMember = struct {
    membership_state: u32 = 0,
    team_id: []const u8 = "",
    user: User = .{},
    role: []const u8 = "",
};

pub const Team = struct {
    icon: ?[]const u8 = null,
    id: []const u8 = "",
    members: []const TeamMember = &.{},
    name: []const u8 = "",
    owner_user_id: []const u8 = "",
};

pub const InstallParams = struct {
    scopes: []const []const u8 = &.{},
    permissions: []const u8 = "",
};

pub const Application = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    icon: ?[]const u8 = null,
    description: []const u8 = "",
    rpc_origins: []const []const u8 = &.{},
    bot_public: bool = true,
    bot_require_code_grant: bool = false,
    bot: ?User = null,
    terms_of_service_url: ?[]const u8 = null,
    privacy_policy_url: ?[]const u8 = null,
    owner: ?User = null,
    verify_key: []const u8 = "",
    team: ?Team = null,
    guild_id: ?[]const u8 = null,
    guild: ?Guild = null,
    primary_sku_id: ?[]const u8 = null,
    slug: ?[]const u8 = null,
    cover_image: ?[]const u8 = null,
    flags: ?u64 = null,
    flags_new: ?[]const u8 = null,
    approximate_guild_count: ?u32 = null,
    approximate_user_install_count: ?u32 = null,
    approximate_user_authorization_count: ?u32 = null,
    redirect_uris: []const []const u8 = &.{},
    interactions_endpoint_url: ?[]const u8 = null,
    role_connections_verification_url: ?[]const u8 = null,
    event_webhooks_url: ?[]const u8 = null,
    event_webhooks_status: ?u8 = null,
    event_webhooks_types: []const []const u8 = &.{},
    tags: []const []const u8 = &.{},
    install_params: ?InstallParams = null,
    integration_types_config: ?std.json.Value = null,
};

pub const VoiceStatus = struct {
    status: ?[]const u8 = null,
};

pub const EntitlementType = enum(u8) {
    Purchase = 1,
    PremiumSubscription = 2,
    DeveloperGift = 3,
    TestModePurchase = 4,
    FreePurchase = 5,
    UserGift = 6,
    PremiumPurchase = 7,
    ApplicationSubscription = 8,
    _,
};

pub const Entitlement = struct {
    id: []const u8,
    sku_id: []const u8,
    application_id: []const u8,
    user_id: ?[]const u8 = null,
    type: u8 = 8,
    deleted: bool = false,
    starts_at: ?[]const u8 = null,
    ends_at: ?[]const u8 = null,
    guild_id: ?[]const u8 = null,
    consumed: ?bool = null,
};

pub const SessionStartLimit = struct {
    total: u32 = 0,
    remaining: u32 = 0,
    reset_after: u64 = 0,
    max_concurrency: u32 = 0,
};

pub const GatewayBotInfo = struct {
    url: []const u8 = "",
    shards: u32 = 0,
    session_start_limit: SessionStartLimit = .{},
};

pub const MessagePin = struct {
    message: Message = .{ .id = "" },
    pinned_at: []const u8 = "",
};

pub const PinsList = struct {
    items: []const MessagePin = &.{},
    has_more: bool = false,
};

pub const FollowedChannel = struct {
    channel_id: []const u8 = "",
    webhook_id: []const u8 = "",
};

pub const PermissionsResponse = struct {
    permissions: []const u8 = "",
};

pub const GuildPreview = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    icon: ?[]const u8 = null,
    splash: ?[]const u8 = null,
    discovery_splash: ?[]const u8 = null,
    emojis: []const GuildEmoji = &.{},
    features: []const []const u8 = &.{},
    approximate_member_count: u32 = 0,
    approximate_presence_count: u32 = 0,
    description: ?[]const u8 = null,
    stickers: []const GuildSticker = &.{},
};

pub const IntegrationAccount = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    type: []const u8 = "",
    avatar: ?[]const u8 = null,
};

pub const Integration = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    type: []const u8 = "",
    enabled: bool = false,
    syncing: ?bool = null,
    role_id: ?[]const u8 = null,
    enable_emoticons: ?bool = null,
    expire_behavior: ?u32 = null,
    expire_grace_period: ?u32 = null,
    user: ?User = null,
    account: IntegrationAccount = .{},
    synced_at: ?[]const u8 = null,
    subscriber_count: ?u32 = null,
    revoked: ?bool = null,
    application: ?Application = null,
    scopes: []const []const u8 = &.{},
};

pub const VoiceRegion = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    optimal: bool = false,
    deprecated: bool = false,
    custom: bool = false,
};

pub const IncidentsData = struct {
    invites_disabled_until: ?[]const u8 = null,
    dms_disabled_until: ?[]const u8 = null,
    dm_spam_detected_at: ?[]const u8 = null,
    raid_detected_at: ?[]const u8 = null,
};

pub const MessageSearchResult = struct {
    doing_deep_historical_index: bool = false,
    documents_indexed: ?u32 = null,
    total_results: u32 = 0,
    messages: [][]const Message = &.{},
    threads: []const Channel = &.{},
    members: []const ThreadMember = &.{},
};

pub const Connection = struct {
    type: []const u8 = "",
    id: []const u8 = "",
    name: []const u8 = "",
    verified: bool = false,
    visibility: u8 = 0,
};

pub const ApplicationRoleConnection = struct {
    platform_name: ?[]const u8 = null,
    platform_username: ?[]const u8 = null,
    metadata: ?std.json.Value = null,
};

pub const ApplicationRoleConnectionMetadata = struct {
    type: u8 = 0,
    key: []const u8 = "",
    name: []const u8 = "",
    name_localizations: ?std.json.Value = null,
    description: []const u8 = "",
    description_localizations: ?std.json.Value = null,
};

pub const ApplicationIdentity = struct {
    user_id: []const u8 = "",
    provider_type: []const u8 = "",
    provider_id: ?[]const u8 = null,
    provider_issued_user_id: []const u8 = "",
};

pub const MediaRef = struct {
    url: []const u8 = "",
};

pub const PrimaryProfileData = struct {
    season: ?[]const u8 = null,
    rank_name: ?[]const u8 = null,
    rank_image: ?MediaRef = null,
    highest_rank: ?[]const u8 = null,
    highest_rank_image: ?MediaRef = null,
    featured_played_character: ?[]const u8 = null,
    featured_played_character_image: ?MediaRef = null,
    playtime_hours: ?f64 = null,
    total_wins: ?i64 = null,
    current_period_wins: ?i64 = null,
    total_games: ?i64 = null,
    current_period_games: ?i64 = null,
    total_kills: ?i64 = null,
    current_period_kills: ?i64 = null,
    total_assists: ?i64 = null,
    current_period_assists: ?i64 = null,
    total_deaths: ?i64 = null,
    current_period_deaths: ?i64 = null,
};

pub const DynamicField = struct {
    type: u8 = 0,
    name: []const u8 = "",
    value: std.json.Value = .null,
};

pub const ProfileData = struct {
    primary: ?PrimaryProfileData = null,
    dynamic: []const DynamicField = &.{},
};

pub const ApplicationIdentityProfile = struct {
    username: ?[]const u8 = null,
    metadata: ?std.json.Value = null,
    data: ?ProfileData = null,
};

pub const SKU = struct {
    id: []const u8 = "",
    type: u8 = 0,
    application_id: []const u8 = "",
    name: []const u8 = "",
    slug: []const u8 = "",
    flags: u32 = 0,
};

pub const Subscription = struct {
    id: []const u8 = "",
    user_id: []const u8 = "",
    sku_ids: []const []const u8 = &.{},
    entitlement_ids: []const []const u8 = &.{},
    renewal_sku_ids: ?[]const []const u8 = null,
    current_period_start: []const u8 = "",
    current_period_end: []const u8 = "",
    status: u8 = 0,
    canceled_at: ?[]const u8 = null,
    country: ?[]const u8 = null,
};

pub const Sticker = GuildSticker;

pub const StickerPack = struct {
    id: []const u8 = "",
    stickers: []const GuildSticker = &.{},
    name: []const u8 = "",
    sku_id: []const u8 = "",
    cover_sticker_id: ?[]const u8 = null,
    description: []const u8 = "",
    banner_asset_id: ?[]const u8 = null,
};

pub const StickerPacksResponse = struct {
    sticker_packs: []const StickerPack = &.{},
};

pub const InviteTargetUsersJob = struct {
    status: u8 = 0,
    total_users: u32 = 0,
    processed_users: u32 = 0,
    created_at: []const u8 = "",
    completed_at: ?[]const u8 = null,
    error_message: ?[]const u8 = null,
};

pub const ActivityLocation = struct {
    id: []const u8 = "",
    kind: []const u8 = "",
    channel_id: []const u8 = "",
    guild_id: ?[]const u8 = null,
};

pub const ActivityInstance = struct {
    application_id: []const u8 = "",
    instance_id: []const u8 = "",
    launch_id: []const u8 = "",
    location: ActivityLocation = .{},
    users: []const []const u8 = &.{},
};

pub const OAuth2Authorization = struct {
    application: Application = .{},
    scopes: []const []const u8 = &.{},
    expires_at: []const u8 = "",
    user: ?User = null,
};

pub const OAuth2Token = struct {
    access_token: []const u8 = "",
    token_type: []const u8 = "",
    expires_in: u32 = 0,
    refresh_token: ?[]const u8 = null,
    scope: []const u8 = "",
    webhook: ?Webhook = null,
};

pub const LobbyMember = struct {
    id: []const u8 = "",
    metadata: ?std.json.Value = null,
    flags: ?u32 = null,
    additional_name: ?[]const u8 = null,
};

pub const Lobby = struct {
    id: []const u8 = "",
    application_id: []const u8 = "",
    metadata: ?std.json.Value = null,
    members: []const LobbyMember = &.{},
    linked_channel: ?Channel = null,
};

pub const LobbyMemberRef = struct {
    additional_name: ?[]const u8 = null,
};

pub const LobbyMessage = struct {
    id: []const u8 = "",
    type: u8 = 0,
    content: []const u8 = "",
    lobby_id: []const u8 = "",
    channel_id: []const u8 = "",
    author: User = .{},
    lobby_member: ?LobbyMemberRef = null,
    metadata: ?std.json.Value = null,
    moderation_metadata: ?std.json.Value = null,
    flags: u32 = 0,
    application_id: ?[]const u8 = null,
};

pub const WebhookEventBody = struct {
    type: []const u8 = "",
    timestamp: []const u8 = "",
    data: ?std.json.Value = null,
};

pub const WebhookEventPayload = struct {
    version: u8 = 0,
    application_id: []const u8 = "",
    type: u8 = 0,
    event: ?WebhookEventBody = null,
};

pub const IntegrationEvent = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    type: []const u8 = "",
    enabled: bool = false,
    syncing: ?bool = null,
    role_id: ?[]const u8 = null,
    enable_emoticons: ?bool = null,
    expire_behavior: ?u32 = null,
    expire_grace_period: ?u32 = null,
    user: ?User = null,
    account: IntegrationAccount = .{},
    synced_at: ?[]const u8 = null,
    subscriber_count: ?u32 = null,
    revoked: ?bool = null,
    application: ?Application = null,
    scopes: []const []const u8 = &.{},
    guild_id: []const u8 = "",
};

pub const VoiceChannelStatusUpdate = struct {
    id: []const u8 = "",
    guild_id: []const u8 = "",
    status: ?[]const u8 = null,
};

pub const VoiceChannelStartTimeUpdate = struct {
    id: []const u8 = "",
    guild_id: []const u8 = "",
    voice_start_time: ?i64 = null,
};

pub const RateLimitMeta = struct {
    guild_id: ?[]const u8 = null,
    nonce: ?[]const u8 = null,
};

pub const RateLimitedEvent = struct {
    opcode: u8 = 0,
    retry_after: f64 = 0,
    meta: ?RateLimitMeta = null,
};

pub const SoundboardSoundsEvent = struct {
    soundboard_sounds: []const SoundboardSound = &.{},
    guild_id: []const u8 = "",
};

pub const ChannelInfoChannel = struct {
    id: []const u8 = "",
    status: ?[]const u8 = null,
    voice_start_time: ?i64 = null,
};

pub const ChannelInfoEvent = struct {
    guild_id: []const u8 = "",
    channels: []const ChannelInfoChannel = &.{},
};

pub const ApplicationIdentitiesResponse = struct {
    identities: []const ApplicationIdentity = &.{},
};

pub const LobbyInvite = struct {
    code: []const u8 = "",
};

pub const MessageDeleteBulk = struct {
    ids: []const []const u8 = &.{},
    channel_id: []const u8 = "",
    guild_id: ?[]const u8 = null,
};

pub const ChannelPinsUpdate = struct {
    guild_id: ?[]const u8 = null,
    channel_id: []const u8 = "",
    last_pin_timestamp: ?[]const u8 = null,
};

pub const InviteDelete = struct {
    channel_id: []const u8 = "",
    guild_id: ?[]const u8 = null,
    code: []const u8 = "",
};

pub const GuildEmojisUpdate = struct {
    guild_id: []const u8 = "",
    emojis: []const GuildEmoji = &.{},
};

pub const GuildStickersUpdate = struct {
    guild_id: []const u8 = "",
    stickers: []const GuildSticker = &.{},
};

pub const GuildIntegrationsUpdate = struct {
    guild_id: []const u8 = "",
    integrations: []const Integration = &.{},
};

pub const AutoModerationRuleDelete = struct {
    guild_id: []const u8 = "",
    id: []const u8 = "",
};

pub const AutoModerationActionExecution = struct {
    guild_id: []const u8 = "",
    channel_id: []const u8 = "",
    message_id: []const u8 = "",
    user_id: []const u8 = "",
    target_user_id: ?[]const u8 = null,
    member: ?GuildMember = null,
    rule_id: []const u8 = "",
    rule_trigger_type: u32 = 0,
    action_type: u32 = 0,
};

pub const ApplicationCommandPermissionsUpdate = struct {
    guild_id: []const u8 = "",
    application_id: []const u8 = "",
    command_id: []const u8 = "",
    permissions: []const CommandPermissionEntry = &.{},
};

pub const GuildScheduledEventDelete = struct {
    guild_id: []const u8 = "",
    id: []const u8 = "",
};

pub const GuildScheduledEventUserRemove = struct {
    guild_scheduled_event_id: []const u8 = "",
    user_id: []const u8 = "",
    guild_id: []const u8 = "",
};

pub const SoundboardSoundDelete = struct {
    sound_id: []const u8 = "",
    guild_id: []const u8 = "",
};

pub const GuildSoundboardSoundsUpdate = struct {
    guild_id: []const u8 = "",
    soundboard_sounds: []const SoundboardSound = &.{},
};

pub const ThreadMembersUpdate = struct {
    id: []const u8 = "",
    guild_id: []const u8 = "",
    member_count: u32 = 0,
    added_members: []const ThreadMember = &.{},
    removed_member_ids: []const []const u8 = &.{},
};

pub const ThreadMemberUpdate = struct {
    id: []const u8 = "",
    guild_id: []const u8 = "",
    member: ThreadMember = .{},
};

pub const ThreadListSync = struct {
    guild_id: []const u8 = "",
    channel_ids: []const []const u8 = &.{},
    threads: []const Channel = &.{},
    members: []const ThreadMember = &.{},
};

pub const VoiceChannelEffectSend = struct {
    guild_id: ?[]const u8 = null,
    channel_id: []const u8 = "",
    user_id: []const u8 = "",
    emoji: ?Emoji = null,
    animation_type: u32 = 0,
    animation_id: ?[]const u8 = null,
    sound_id: ?[]const u8 = null,
};

pub const RoleMemberCount = struct {
    role_id: []const u8 = "",
    count: u32 = 0,
};

pub const RoleMemberCounts = struct {
    counts: []const RoleMemberCount = &.{},

    pub fn get(self: RoleMemberCounts, role_id: []const u8) ?u32 {
        for (self.counts) |c| {
            if (std.mem.eql(u8, c.role_id, role_id)) return c.count;
        }
        return null;
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !RoleMemberCounts {
        return domParse(RoleMemberCounts, allocator, source, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !RoleMemberCounts {
        const obj = switch (source) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        const out_counts = try allocator.alloc(RoleMemberCount, obj.count());
        var it = obj.iterator();
        var i: usize = 0;
        while (it.next()) |kv| {
            const n = switch (kv.value_ptr.*) {
                .integer => |n| n,
                else => return error.UnexpectedToken,
            };
            if (n < 0 or n > std.math.maxInt(u32)) return error.Overflow;
            out_counts[i] = .{
                .role_id = try asOwnedString(allocator, .{ .string = kv.key_ptr.* }, options),
                .count = @intCast(n),
            };
            i += 1;
        }
        return .{ .counts = out_counts };
    }
};

pub fn parse(comptime T: type, allocator: std.mem.Allocator, body: []const u8) !std.json.Parsed(T) {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const dom = try std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_if_needed,
    });

    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const value = try std.json.parseFromValueLeaky(T, arena.allocator(), dom, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    return .{ .arena = arena, .value = value };
}

pub fn stringify(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
}
