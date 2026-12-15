const std = @import("std");
const schema = @import("./schema.zig");

pub const MessageCollectorOptions = struct {
    channel_id: ?[]const u8 = null,
    user_id: ?[]const u8 = null,
    content_contains: ?[]const u8 = null,
    filter: ?*const fn (schema.Message) bool = null,
    time_ms: ?u64 = null,
    max: ?u32 = null,
};

pub const CollectedMessage = struct {
    id: []const u8 = "",
    channel_id: []const u8 = "",
    guild_id: ?[]const u8 = null,
    author_id: []const u8 = "",
    author_username: []const u8 = "",
    content: []const u8 = "",
};

pub const MessageCollector = struct {
    allocator: std.mem.Allocator,
    options: MessageCollectorOptions,
    created_at_ms: i64,
    ended: bool = false,
    end_reason: []const u8 = "",
    collected: std.ArrayListUnmanaged(CollectedMessage) = .empty,
    on_collect: ?*const fn (*MessageCollector, schema.Message) void = null,
    on_end: ?*const fn (*MessageCollector, []const u8) void = null,

    pub fn init(allocator: std.mem.Allocator, options: MessageCollectorOptions, now_ms: i64) MessageCollector {
        return .{ .allocator = allocator, .options = options, .created_at_ms = now_ms };
    }

    pub fn deinit(self: *MessageCollector) void {
        for (self.collected.items) |m| {
            self.allocator.free(m.id);
            self.allocator.free(m.channel_id);
            if (m.guild_id) |g| self.allocator.free(g);
            self.allocator.free(m.author_id);
            self.allocator.free(m.author_username);
            self.allocator.free(m.content);
        }
        self.collected.deinit(self.allocator);
    }

    pub fn collectedCount(self: *const MessageCollector) usize {
        return self.collected.items.len;
    }

    pub fn stop(self: *MessageCollector, reason: []const u8) void {
        if (self.ended) return;
        self.ended = true;
        self.end_reason = reason;
        if (self.on_end) |cb| cb(self, reason);
    }

    pub fn checkExpired(self: *MessageCollector, now_ms: i64) bool {
        if (self.ended) return true;
        if (self.options.time_ms) |timeout| {
            if (now_ms - self.created_at_ms >= @as(i64, @intCast(timeout))) {
                self.stop("time");
                return true;
            }
        }
        return false;
    }

    pub fn handleMessage(self: *MessageCollector, msg: schema.Message, now_ms: i64) bool {
        if (self.checkExpired(now_ms)) return false;
        if (self.options.channel_id) |cid| {
            if (!std.mem.eql(u8, msg.channel_id, cid)) return false;
        }
        if (self.options.user_id) |uid| {
            if (!std.mem.eql(u8, msg.author.id, uid)) return false;
        }
        if (self.options.content_contains) |needle| {
            if (std.mem.indexOf(u8, msg.content, needle) == null) return false;
        }
        if (self.options.filter) |f| {
            if (!f(msg)) return false;
        }
        const owned_id = self.allocator.dupe(u8, msg.id) catch return false;
        errdefer self.allocator.free(owned_id);
        const owned_channel = self.allocator.dupe(u8, msg.channel_id) catch return false;
        errdefer self.allocator.free(owned_channel);
        const owned_guild: ?[]u8 = if (msg.guild_id) |g| self.allocator.dupe(u8, g) catch null else null;
        const owned_author = self.allocator.dupe(u8, msg.author.id) catch return false;
        errdefer self.allocator.free(owned_author);
        const owned_username = self.allocator.dupe(u8, msg.author.username) catch return false;
        errdefer self.allocator.free(owned_username);
        const owned_content = self.allocator.dupe(u8, msg.content) catch return false;
        errdefer self.allocator.free(owned_content);
        self.collected.append(self.allocator, .{
            .id = owned_id,
            .channel_id = owned_channel,
            .guild_id = owned_guild,
            .author_id = owned_author,
            .author_username = owned_username,
            .content = owned_content,
        }) catch return false;
        if (self.on_collect) |cb| cb(self, msg);
        if (self.options.max) |m| {
            if (self.collected.items.len >= m) self.stop("limit");
        }
        return true;
    }
};

pub const ReactionCollectorOptions = struct {
    channel_id: ?[]const u8 = null,
    message_id: ?[]const u8 = null,
    user_id: ?[]const u8 = null,
    emoji_name: ?[]const u8 = null,
    time_ms: ?u64 = null,
    max: ?u32 = null,
};

pub const CollectedReaction = struct {
    user_id: []const u8 = "",
    channel_id: []const u8 = "",
    message_id: []const u8 = "",
    guild_id: ?[]const u8 = null,
    emoji_id: ?[]const u8 = null,
    emoji_name: ?[]const u8 = null,
};

pub const ReactionCollector = struct {
    allocator: std.mem.Allocator,
    options: ReactionCollectorOptions,
    created_at_ms: i64,
    ended: bool = false,
    end_reason: []const u8 = "",
    collected: std.ArrayListUnmanaged(CollectedReaction) = .empty,
    on_collect: ?*const fn (*ReactionCollector, schema.MessageReaction) void = null,
    on_end: ?*const fn (*ReactionCollector, []const u8) void = null,

    pub fn init(allocator: std.mem.Allocator, options: ReactionCollectorOptions, now_ms: i64) ReactionCollector {
        return .{ .allocator = allocator, .options = options, .created_at_ms = now_ms };
    }

    pub fn deinit(self: *ReactionCollector) void {
        for (self.collected.items) |r| {
            self.allocator.free(r.user_id);
            self.allocator.free(r.channel_id);
            self.allocator.free(r.message_id);
            if (r.guild_id) |g| self.allocator.free(g);
            if (r.emoji_id) |e| self.allocator.free(e);
            if (r.emoji_name) |e| self.allocator.free(e);
        }
        self.collected.deinit(self.allocator);
    }

    pub fn collectedCount(self: *const ReactionCollector) usize {
        return self.collected.items.len;
    }

    pub fn stop(self: *ReactionCollector, reason: []const u8) void {
        if (self.ended) return;
        self.ended = true;
        self.end_reason = reason;
        if (self.on_end) |cb| cb(self, reason);
    }

    pub fn checkExpired(self: *ReactionCollector, now_ms: i64) bool {
        if (self.ended) return true;
        if (self.options.time_ms) |timeout| {
            if (now_ms - self.created_at_ms >= @as(i64, @intCast(timeout))) {
                self.stop("time");
                return true;
            }
        }
        return false;
    }

    pub fn handleReaction(self: *ReactionCollector, reaction: schema.MessageReaction, now_ms: i64) bool {
        if (self.checkExpired(now_ms)) return false;
        if (self.options.channel_id) |cid| {
            if (!std.mem.eql(u8, reaction.channel_id, cid)) return false;
        }
        if (self.options.message_id) |mid| {
            if (!std.mem.eql(u8, reaction.message_id, mid)) return false;
        }
        if (self.options.user_id) |uid| {
            if (!std.mem.eql(u8, reaction.user_id, uid)) return false;
        }
        if (self.options.emoji_name) |en| {
            const name = reaction.emoji.name orelse return false;
            if (!std.mem.eql(u8, name, en)) return false;
        }
        const owned_user = self.allocator.dupe(u8, reaction.user_id) catch return false;
        errdefer self.allocator.free(owned_user);
        const owned_channel = self.allocator.dupe(u8, reaction.channel_id) catch return false;
        errdefer self.allocator.free(owned_channel);
        const owned_message = self.allocator.dupe(u8, reaction.message_id) catch return false;
        errdefer self.allocator.free(owned_message);
        const owned_guild: ?[]u8 = if (reaction.guild_id) |g| self.allocator.dupe(u8, g) catch null else null;
        const owned_emoji_id: ?[]u8 = if (reaction.emoji.id) |e| self.allocator.dupe(u8, e) catch null else null;
        const owned_emoji_name: ?[]u8 = if (reaction.emoji.name) |e| self.allocator.dupe(u8, e) catch null else null;
        self.collected.append(self.allocator, .{
            .user_id = owned_user,
            .channel_id = owned_channel,
            .message_id = owned_message,
            .guild_id = owned_guild,
            .emoji_id = owned_emoji_id,
            .emoji_name = owned_emoji_name,
        }) catch return false;
        if (self.on_collect) |cb| cb(self, reaction);
        if (self.options.max) |m| {
            if (self.collected.items.len >= m) self.stop("limit");
        }
        return true;
    }
};

pub const InteractionCollectorOptions = struct {
    filter: ?*const fn (schema.Interaction) bool = null,
    message_id: ?[]const u8 = null,
    custom_id: ?[]const u8 = null,
    user_id: ?[]const u8 = null,
    component_type: ?u8 = null,
    time_ms: ?u64 = null,
    max: ?u32 = null,
};

pub const InteractionCollector = struct {
    allocator: std.mem.Allocator,
    options: InteractionCollectorOptions,
    collected_count: u32 = 0,
    created_at_ms: i64,
    ended: bool = false,
    end_reason: []const u8 = "",

    on_collect: ?*const fn (*InteractionCollector, schema.Interaction) void = null,
    on_end: ?*const fn (*InteractionCollector, []const u8) void = null,

    pub fn init(allocator: std.mem.Allocator, options: InteractionCollectorOptions, now_ms: i64) InteractionCollector {
        return .{
            .allocator = allocator,
            .options = options,
            .created_at_ms = now_ms,
        };
    }

    pub fn stop(self: *InteractionCollector, reason: []const u8) void {
        if (self.ended) return;
        self.ended = true;
        self.end_reason = reason;
        if (self.on_end) |cb| cb(self, reason);
    }

    pub fn checkExpired(self: *InteractionCollector, now_ms: i64) bool {
        if (self.ended) return true;
        if (self.options.time_ms) |timeout| {
            if (now_ms - self.created_at_ms >= timeout) {
                self.stop("time");
                return true;
            }
        }
        return false;
    }

    pub fn handleInteraction(self: *InteractionCollector, interaction: schema.Interaction, now_ms: i64) bool {
        if (self.checkExpired(now_ms)) return false;

        if (self.options.filter) |f| {
            if (!f(interaction)) return false;
        }

        if (self.options.user_id) |uid| {
            const inter_uid = if (interaction.user) |u|
                u.id
            else if (interaction.member) |m|
                if (m.user) |mu| mu.id else null
            else
                null;
            if (inter_uid == null or !std.mem.eql(u8, inter_uid.?, uid)) return false;
        }

        if (self.options.message_id) |mid| {
            if (interaction.message) |msg| {
                if (!std.mem.eql(u8, msg.id, mid)) return false;
            } else {
                return false;
            }
        }

        if (self.options.custom_id) |cid| {
            if (interaction.data) |d| {
                if (d.custom_id) |c| {
                    if (!std.mem.eql(u8, c, cid)) return false;
                } else return false;
            } else return false;
        }

        if (self.options.component_type) |ct| {
            if (interaction.data) |d| {
                if (d.component_type) |t| {
                    if (t != ct) return false;
                } else return false;
            } else return false;
        }

        self.collected_count += 1;
        if (self.on_collect) |cb| cb(self, interaction);

        if (self.options.max) |m| {
            if (self.collected_count >= m) {
                self.stop("limit");
            }
        }

        return true;
    }
};
