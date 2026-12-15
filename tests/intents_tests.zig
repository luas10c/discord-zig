const std = @import("std");
const intents = @import("discord-zig").intents;

test "defaults include guilds and messages" {
    const v = intents.defaults();
    try std.testing.expect(intents.has(v, intents.guilds));
    try std.testing.expect(intents.has(v, intents.guild_messages));
    try std.testing.expect(!intents.has(v, intents.message_content));
}

test "privileged detection" {
    try std.testing.expect(intents.requiresApproval(intents.message_content));
    try std.testing.expect(!intents.requiresApproval(intents.guilds));
}

test "of combines flags like discord.js array" {
    const GIB = intents.GatewayIntentBits;
    const v = intents.of(.{ GIB.Guilds, GIB.GuildMessages, GIB.MessageContent });
    try std.testing.expectEqual(intents.guilds | intents.guild_messages | intents.message_content, v);
}

test "of accepts single flag and mixed values" {
    const GIB = intents.GatewayIntentBits;
    try std.testing.expectEqual(intents.guilds, intents.of(GIB.Guilds));
    try std.testing.expectEqual(
        intents.guilds | intents.guild_invites,
        intents.of(.{ GIB.Guilds, GIB.GuildInvites }),
    );
}

test "of empty is zero and falls back to defaults" {
    try std.testing.expectEqual(@as(u32, 0), intents.of(.{}));
}

test "GatewayIntentBits enum has exact parity with intents constants" {
    const GIB = intents.GatewayIntentBits;
    try std.testing.expectEqual(intents.guilds, @backingInt(GIB.Guilds));
    try std.testing.expectEqual(intents.guild_members, @backingInt(GIB.GuildMembers));
    try std.testing.expectEqual(intents.guild_moderation, @backingInt(GIB.GuildModeration));
    try std.testing.expectEqual(intents.guild_expressions, @backingInt(GIB.GuildExpressions));
    try std.testing.expectEqual(intents.guild_integrations, @backingInt(GIB.GuildIntegrations));
    try std.testing.expectEqual(intents.guild_webhooks, @backingInt(GIB.GuildWebhooks));
    try std.testing.expectEqual(intents.guild_invites, @backingInt(GIB.GuildInvites));
    try std.testing.expectEqual(intents.guild_voice_states, @backingInt(GIB.GuildVoiceStates));
    try std.testing.expectEqual(intents.guild_presences, @backingInt(GIB.GuildPresences));
    try std.testing.expectEqual(intents.guild_messages, @backingInt(GIB.GuildMessages));
    try std.testing.expectEqual(intents.guild_message_reactions, @backingInt(GIB.GuildMessageReactions));
    try std.testing.expectEqual(intents.guild_message_typing, @backingInt(GIB.GuildMessageTyping));
    try std.testing.expectEqual(intents.direct_messages, @backingInt(GIB.DirectMessages));
    try std.testing.expectEqual(intents.direct_message_reactions, @backingInt(GIB.DirectMessageReactions));
    try std.testing.expectEqual(intents.direct_message_typing, @backingInt(GIB.DirectMessageTyping));
    try std.testing.expectEqual(intents.message_content, @backingInt(GIB.MessageContent));
    try std.testing.expectEqual(intents.guild_scheduled_events, @backingInt(GIB.GuildScheduledEvents));
    try std.testing.expectEqual(intents.auto_moderation_configuration, @backingInt(GIB.AutoModerationConfiguration));
    try std.testing.expectEqual(intents.auto_moderation_execution, @backingInt(GIB.AutoModerationExecution));
    try std.testing.expectEqual(intents.guild_message_polls, @backingInt(GIB.GuildMessagePolls));
    try std.testing.expectEqual(intents.direct_message_polls, @backingInt(GIB.DirectMessagePolls));
}

test "GatewayIntentBits discord.js PascalCase and alias parity" {
    const GIB = intents.GatewayIntentBits;
    try std.testing.expectEqual(GIB.GuildModeration, GIB.GuildBans);
    try std.testing.expectEqual(GIB.GuildExpressions, GIB.GuildEmojisAndStickers);
}

test "of accepts GatewayIntentBits tuple discord.js style" {
    const GIB = intents.GatewayIntentBits;
    const v = intents.of(.{
        GIB.Guilds,
        GIB.GuildMessages,
        GIB.MessageContent,
    });
    try std.testing.expectEqual(intents.guilds | intents.guild_messages | intents.message_content, v);
}

test "discord root exports GatewayIntentBits" {
    const discord = @import("discord-zig");
    try std.testing.expectEqual(intents.GatewayIntentBits, discord.GatewayIntentBits);
}
