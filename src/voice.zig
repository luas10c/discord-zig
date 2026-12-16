const std = @import("std");
const schema = @import("./schema.zig");
const gateway = @import("./gateway.zig");
const websockets = @import("./websockets.zig");
const mls = @import("./mls.zig");
const Io = std.Io;

pub const VoiceOpcodes = enum(u8) {
    Identify = 0,
    SelectProtocol = 1,
    Ready = 2,
    Heartbeat = 3,
    SessionDescription = 4,
    Speaking = 5,
    HeartbeatAck = 6,
    Resume = 7,
    Hello = 8,
    Resumed = 9,
    ClientConnect = 12,
    ClientDisconnect = 13,
    MediaSinkWants = 15,
    DavePrepareTransition = 21,
    DaveExecuteTransition = 22,
    DaveTransitionReady = 23,
    DavePrepareEpoch = 24,
    DaveMLSExternalSender = 25,
    DaveMLSKeyPackage = 26,
    DaveMLSProposals = 27,
    DaveMLSCommitWelcome = 28,
    DaveMLSAnnounce = 29,
    DaveMLSWelcome = 30,
    DaveMLSInvalidCommitWelcome = 31,
    _,

    pub const DAVEPrepareTransition = VoiceOpcodes.DavePrepareTransition;
    pub const DAVEExecuteTransition = VoiceOpcodes.DaveExecuteTransition;
    pub const DAVETransitionReady = VoiceOpcodes.DaveTransitionReady;
    pub const DAVEPrepareEpoch = VoiceOpcodes.DavePrepareEpoch;
};

pub const VoiceOp = VoiceOpcodes;

pub const SpeakingFlags = struct {
    pub const microphone: u32 = 1 << 0;
    pub const soundshare: u32 = 1 << 1;
    pub const priority: u32 = 1 << 2;
};

pub const silence_frame = [_]u8{ 0xF8, 0xFF, 0xFE };

pub const RtpHeader = struct {
    version: u8 = 0x80,
    payload_type: u8 = 0x78,
    sequence: u16,
    timestamp: u32,
    ssrc: u32,

    pub const size: usize = 12;

    pub fn encode(self: RtpHeader, out: *[12]u8) void {
        out[0] = self.version;
        out[1] = self.payload_type;
        std.mem.writeInt(u16, out[2..4], self.sequence, .big);
        std.mem.writeInt(u32, out[4..8], self.timestamp, .big);
        std.mem.writeInt(u32, out[8..12], self.ssrc, .big);
    }

    pub fn decode(bytes: *const [12]u8) RtpHeader {
        return .{
            .version = bytes[0],
            .payload_type = bytes[1],
            .sequence = std.mem.readInt(u16, bytes[2..4], .big),
            .timestamp = std.mem.readInt(u32, bytes[4..8], .big),
            .ssrc = std.mem.readInt(u32, bytes[8..12], .big),
        };
    }
};

pub const VoiceEncryptor = struct {
    pub const tag_length: usize = std.crypto.nacl.SecretBox.tag_length;

    pub fn encryptPacketBuf(
        header: RtpHeader,
        opus_frame: []const u8,
        secret_key: [32]u8,
        out: []u8,
    ) []u8 {
        const packet_len = RtpHeader.size + opus_frame.len + tag_length;
        std.debug.assert(out.len >= packet_len);
        const packet = out[0..packet_len];

        header.encode(packet[0..12]);

        var nonce: [24]u8 = @splat(0);
        @memcpy(nonce[0..12], packet[0..12]);

        std.crypto.nacl.SecretBox.seal(packet[12..], opus_frame, nonce, secret_key);
        return packet;
    }

    pub fn encryptPacket(
        allocator: std.mem.Allocator,
        header: RtpHeader,
        opus_frame: []const u8,
        secret_key: [32]u8,
    ) ![]u8 {
        const packet = try allocator.alloc(u8, RtpHeader.size + opus_frame.len + tag_length);
        errdefer allocator.free(packet);
        return encryptPacketBuf(header, opus_frame, secret_key, packet);
    }

    pub fn decryptPacketBuf(
        packet: []const u8,
        secret_key: [32]u8,
        out: []u8,
    ) ![]u8 {
        if (packet.len < RtpHeader.size + tag_length) return error.PacketTooShort;
        const header = RtpHeader.decode(packet[0..12]);
        _ = header;

        var nonce: [24]u8 = @splat(0);
        @memcpy(nonce[0..12], packet[0..12]);

        const opus_len = packet.len - RtpHeader.size - tag_length;
        std.debug.assert(out.len >= opus_len);
        const opus = out[0..opus_len];

        try std.crypto.nacl.SecretBox.open(opus, packet[12..], nonce, secret_key);
        return opus;
    }

    pub fn decryptPacket(
        allocator: std.mem.Allocator,
        packet: []const u8,
        secret_key: [32]u8,
    ) ![]u8 {
        if (packet.len < RtpHeader.size + tag_length) return error.PacketTooShort;
        const opus = try allocator.alloc(u8, packet.len - RtpHeader.size - tag_length);
        errdefer allocator.free(opus);
        return decryptPacketBuf(packet, secret_key, opus);
    }
};

pub const AudioPlayer = struct {
    sequence: u16 = 0,
    timestamp: u32 = 0,
    ssrc: u32,
    secret_key: [32]u8,

    pub fn init(ssrc: u32, secret_key: [32]u8) AudioPlayer {
        return .{
            .ssrc = ssrc,
            .secret_key = secret_key,
        };
    }

    pub fn nextPacket(self: *AudioPlayer, allocator: std.mem.Allocator, opus_frame: []const u8) ![]u8 {
        const packet = try allocator.alloc(u8, RtpHeader.size + opus_frame.len + VoiceEncryptor.tag_length);
        errdefer allocator.free(packet);
        return self.nextPacketBuf(opus_frame, packet);
    }

    pub fn nextPacketBuf(self: *AudioPlayer, opus_frame: []const u8, out: []u8) []u8 {
        const header = RtpHeader{
            .sequence = self.sequence,
            .timestamp = self.timestamp,
            .ssrc = self.ssrc,
        };
        self.sequence +%= 1;
        self.timestamp +%= 960;
        return VoiceEncryptor.encryptPacketBuf(header, opus_frame, self.secret_key, out);
    }

    pub fn nextSilencePacket(self: *AudioPlayer, allocator: std.mem.Allocator) ![]u8 {
        return self.nextPacket(allocator, &silence_frame);
    }
};

pub fn createIpDiscoveryPacket(ssrc: u32) [74]u8 {
    var packet: [74]u8 = @splat(0);
    std.mem.writeInt(u16, packet[0..2], 1, .big);
    std.mem.writeInt(u16, packet[2..4], 70, .big);
    std.mem.writeInt(u32, packet[4..8], ssrc, .big);
    return packet;
}

pub fn parseIpDiscoveryResponse(packet: *const [74]u8) !struct { ip: []const u8, port: u16 } {
    const raw_ip = packet[8..72];
    const zero_idx = std.mem.indexOfScalar(u8, raw_ip, 0) orelse raw_ip.len;
    const port = std.mem.readInt(u16, packet[72..74], .big);
    return .{
        .ip = raw_ip[0..zero_idx],
        .port = port,
    };
}

pub fn encodeIdentify(
    allocator: std.mem.Allocator,
    server_id: []const u8,
    user_id: []const u8,
    session_id: []const u8,
    token: []const u8,
) ![]u8 {
    return encodeIdentifyWithDave(allocator, server_id, user_id, session_id, token, 0);
}

pub fn encodeIdentifyWithDave(
    allocator: std.mem.Allocator,
    server_id: []const u8,
    user_id: []const u8,
    session_id: []const u8,
    token: []const u8,
    max_dave_protocol_version: u16,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .op = @backingInt(VoiceOpcodes.Identify),
        .d = .{
            .server_id = server_id,
            .user_id = user_id,
            .session_id = session_id,
            .token = token,
            .max_dave_protocol_version = max_dave_protocol_version,
        },
    }, .{});
}

pub fn encodeSelectProtocol(
    allocator: std.mem.Allocator,
    ip: []const u8,
    port: u16,
    mode: []const u8,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .op = @backingInt(VoiceOpcodes.SelectProtocol),
        .d = .{
            .protocol = "udp",
            .data = .{
                .address = ip,
                .port = port,
                .mode = mode,
            },
        },
    }, .{});
}

pub fn encodeHeartbeat(allocator: std.mem.Allocator, nonce: u64) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .op = @backingInt(VoiceOpcodes.Heartbeat),
        .d = nonce,
    }, .{});
}

pub fn encodeMediaSinkWants(allocator: std.mem.Allocator, wants: bool) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .op = @backingInt(VoiceOpcodes.MediaSinkWants),
        .d = .{ .media_sink_wants = wants },
    }, .{});
}

pub fn encodeSpeaking(allocator: std.mem.Allocator, ssrc: u32, flags: u32, delay: u32) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .op = @backingInt(VoiceOpcodes.Speaking),
        .d = .{
            .speaking = flags,
            .delay = delay,
            .ssrc = ssrc,
        },
    }, .{});
}

pub const VoiceHello = struct {
    heartbeat_interval: f64,
};

pub const VoiceReady = struct {
    ssrc: u32,
    ip: []const u8,
    port: u16,
    modes: []const []const u8,
    heartbeat_interval: ?f64 = null,
};

pub fn parseHello(allocator: std.mem.Allocator, json_text: []const u8) !f64 {
    const Raw = struct {
        op: u8 = 0,
        d: struct {
            heartbeat_interval: f64 = 0,
        },
    };
    var parsed = try std.json.parseFromSlice(Raw, allocator, json_text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    return parsed.value.d.heartbeat_interval;
}

pub fn parseSessionDescriptionKey(allocator: std.mem.Allocator, json_text: []const u8) ![32]u8 {
    const Raw = struct {
        op: u8 = 0,
        d: struct {
            mode: []const u8 = "",
            secret_key: []const u8 = &.{},
        },
    };
    var parsed = try std.json.parseFromSlice(Raw, allocator, json_text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    if (parsed.value.d.secret_key.len != 32) return error.InvalidSecretKeyLength;
    var key: [32]u8 = undefined;
    @memcpy(&key, parsed.value.d.secret_key[0..32]);
    return key;
}

pub const VoiceConnection = struct {
    guild_id: []const u8,
    channel_id: []const u8,
    self_mute: bool = false,
    self_deaf: bool = false,
    endpoint: ?[]const u8 = null,
    token: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    ssrc: ?u32 = null,
    secret_key: ?[32]u8 = null,
    player: ?AudioPlayer = null,

    pub fn init(guild_id: []const u8, channel_id: []const u8) VoiceConnection {
        return .{
            .guild_id = guild_id,
            .channel_id = channel_id,
        };
    }

    pub fn isReady(self: VoiceConnection) bool {
        return self.secret_key != null and self.ssrc != null;
    }

    pub fn getPlayer(self: *VoiceConnection) ?*AudioPlayer {
        if (self.player) |*p| return p;
        if (self.ssrc) |ssrc| {
            if (self.secret_key) |key| {
                self.player = AudioPlayer.init(ssrc, key);
                return &self.player.?;
            }
        }
        return null;
    }

    pub fn createWorker(self: *VoiceConnection) ?AudioStreamWorker {
        if (self.getPlayer()) |p| {
            return AudioStreamWorker.init(p);
        }
        return null;
    }
};

pub const ServerBinaryMessage = struct {
    sequence: u16,
    opcode: u8,
    payload: []const u8,
};

pub fn decodeServerBinary(data: []const u8) ?ServerBinaryMessage {
    if (data.len < 3) return null;
    return .{
        .sequence = std.mem.readInt(u16, data[0..2], .big),
        .opcode = data[2],
        .payload = data[3..],
    };
}

pub fn encodeBinaryOp(allocator: std.mem.Allocator, opcode: VoiceOpcodes, payload: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, 1 + payload.len);
    out[0] = @backingInt(opcode);
    @memcpy(out[1..], payload);
    return out;
}

pub const DaveState = struct {
    identity: mls.KeyPackageIdentity,
    key_package_message: []u8,
    kp_ref: [32]u8,
    external_sender_key: [65]u8 = @splat(0),
    external_sender_identity: []u8 = "",
    has_external_sender: bool = false,
    welcome: ?mls.ProcessedWelcome = null,
    group: ?mls.GroupState = null,
    pending_group: ?mls.GroupState = null,
    pending_commit: ?[]u8 = null,
    sender_bases: std.AutoHashMap(u64, [16]u8),
    prev_sender_bases: std.AutoHashMap(u64, [16]u8),
    prev_bases_expires_ms: u64 = 0,
    pending_proposals: bool = false,
    expected_users: std.AutoHashMap(u64, void),

    pub fn deinit(self: *DaveState, allocator: std.mem.Allocator) void {
        allocator.free(self.key_package_message);
        if (self.external_sender_identity.len > 0) allocator.free(self.external_sender_identity);
        if (self.welcome) |*w| w.deinit();
        if (self.group) |*g| g.deinit();
        if (self.pending_group) |*g| g.deinit();
        if (self.pending_commit) |commit| allocator.free(commit);
        self.sender_bases.deinit();
        self.prev_sender_bases.deinit();
        self.expected_users.deinit();
        allocator.destroy(self);
    }
};

pub const VoiceSession = struct {
    allocator: std.mem.Allocator,
    io: Io,
    ws: ?websockets.Socket = null,
    udp: ?Io.net.Socket = null,
    ws_mutex: Io.Mutex = .init,
    read_mutex: Io.Mutex = .init,
    server_id: []const u8 = "",
    user_id: []const u8 = "",
    session_id: []const u8 = "",
    token: []const u8 = "",
    endpoint: []const u8 = "",
    ssrc: u32 = 0,
    secret_key: [32]u8 = @splat(0),
    heartbeat_interval_ms: u64 = 45000,
    udp_addr: ?Io.net.IpAddress = null,
    discovered_ip_buf: [64]u8 = undefined,
    discovered_ip_len: usize = 0,
    discovered_port: u16 = 0,
    sequence: u16 = 0,
    timestamp: u32 = 0,
    connected: bool = false,
    udp_ready: bool = false,
    legacy_modes_ok: bool = false,
    speaking_active: bool = false,
    dropped_packets: u64 = 0,
    dave_upgrade_required: std.atomic.Value(bool) = .init(false),
    hb_group: Io.Group = .init,
    hb_stop: std.atomic.Value(bool) = .init(false),
    hb_started: bool = false,
    on_message: ?*const fn (op: u8, payload_json: []const u8) void = null,
    ws_closed: std.atomic.Value(bool) = .init(false),
    send_buf: []u8 = &.{},
    recv_buf: []u8 = &.{},
    dave_tmp: []u8 = &.{},
    use_tls: bool = true,
    dave_enabled: bool = false,
    dave_protocol_version: u32 = 0,
    modes_include_dave: bool = false,
    dave: ?*DaveState = null,
    dave_frame_counter: u64 = 0,
    dave_seen: ?std.AutoHashMap(u64, u32) = null,

    pub fn init(allocator: std.mem.Allocator, io: Io) VoiceSession {
        return .{ .allocator = allocator, .io = io };
    }

    fn freeOwned(self: *VoiceSession, field: *[]const u8) void {
        if (field.len > 0) self.allocator.free(field.*);
        field.* = "";
    }

    fn freeDaveState(self: *VoiceSession) void {
        if (self.dave) |state| {
            state.deinit(self.allocator);
            self.dave = null;
        }
        if (self.dave_seen) |*map| map.deinit();
        self.dave_seen = null;
    }

    pub fn deinit(self: *VoiceSession) void {
        self.disconnect();
        self.freeDaveState();
        self.freeOwned(&self.server_id);
        self.freeOwned(&self.user_id);
        self.freeOwned(&self.session_id);
        self.freeOwned(&self.token);
        self.freeOwned(&self.endpoint);
        self.* = undefined;
    }

    fn setOwned(self: *VoiceSession, field: *[]const u8, value: []const u8) !void {
        const duped = try self.allocator.dupe(u8, value);
        self.freeOwned(field);
        field.* = duped;
    }

    pub fn isConnected(self: *const VoiceSession) bool {
        return self.connected and !self.ws_closed.load(.acquire);
    }

    fn sendWs(self: *VoiceSession, text: []const u8) !void {
        if (self.ws_closed.load(.acquire)) return error.ConnectionClosed;
        var ws = &(self.ws orelse return error.NotConnected);
        self.ws_mutex.lockUncancelable(self.io);
        defer self.ws_mutex.unlock(self.io);
        try ws.sendText(text);
    }

    fn sendWsBinary(self: *VoiceSession, payload: []const u8) !void {
        if (self.ws_closed.load(.acquire)) return error.ConnectionClosed;
        var ws = &(self.ws orelse return error.NotConnected);
        self.ws_mutex.lockUncancelable(self.io);
        defer self.ws_mutex.unlock(self.io);
        try ws.sendBinary(payload);
    }

    pub fn daveActive(self: *VoiceSession) bool {
        if (self.dave) |state| {
            if (state.group) |group| {
                if (group.reinit_pending) return false;
            }
            return state.welcome != null or state.group != null;
        }
        return false;
    }

    fn nowMs(self: *VoiceSession) u64 {
        return @intCast(@divTrunc(Io.Timestamp.now(self.io, .awake).nanoseconds, std.time.ns_per_ms));
    }

    fn retainCurrentBases(self: *VoiceSession, state: *DaveState) void {
        state.prev_sender_bases.clearRetainingCapacity();
        var it = state.sender_bases.iterator();
        while (it.next()) |entry| {
            state.prev_sender_bases.put(entry.key_ptr.*, entry.value_ptr.*) catch {};
        }
        state.prev_bases_expires_ms = self.nowMs() + 10_000;
    }

    fn buildSenderBasesFromGroup(self: *VoiceSession, state: *DaveState) !void {
        const group = state.group orelse return self.buildSenderBases(state);
        self.retainCurrentBases(state);
        state.sender_bases.clearRetainingCapacity();
        for (group.nodes) |node| {
            if (!node.present or node.node_type != 1) continue;
            if (node.credential_type != 1 or node.credential_identity.len != 8) continue;
            const uid = std.mem.readInt(u64, node.credential_identity[0..8], .big);
            const base = try mls.daveSenderBaseSecret(group.secrets.exporter_secret, uid);
            try state.sender_bases.put(uid, base);
        }
    }

    fn clearPendingCommit(self: *VoiceSession, state: *DaveState) void {
        if (state.pending_group) |*g| g.deinit();
        state.pending_group = null;
        if (state.pending_commit) |commit| self.allocator.free(commit);
        state.pending_commit = null;
    }

    pub fn initDave(self: *VoiceSession, user_id: u64) !void {
        self.freeDaveState();
        const identity = mls.generateKeyPackageIdentity(self.io, user_id);
        const kp_message = try mls.buildKeyPackageMessage(self.io, self.allocator, identity);
        errdefer self.allocator.free(kp_message);
        const state = try self.allocator.create(DaveState);
        errdefer self.allocator.destroy(state);
        state.* = .{
            .identity = identity,
            .key_package_message = kp_message,
            .kp_ref = mls.keyPackageRef(kp_message[4..]),
            .sender_bases = std.AutoHashMap(u64, [16]u8).init(self.allocator),
            .prev_sender_bases = std.AutoHashMap(u64, [16]u8).init(self.allocator),
            .expected_users = std.AutoHashMap(u64, void).init(self.allocator),
        };
        self.dave = state;
        self.dave_enabled = true;
        self.dave_frame_counter = 0;
    }

    fn buildSenderBases(self: *VoiceSession, state: *DaveState) !void {
        const welcome = state.welcome orelse return error.DaveNotEstablished;
        var tree = try mls.parseRatchetTree(self.allocator, welcome.ratchet_tree);
        defer tree.deinit();
        self.retainCurrentBases(state);
        state.sender_bases.clearRetainingCapacity();
        for (tree.nodes, 0..) |node, idx| {
            if (!node.present or node.node_type != 1 or idx % 2 != 0) continue;
            var leaf = try mls.parseLeafNode(self.allocator, node.raw, 1);
            defer leaf.leaf.deinit();
            if (leaf.leaf.credential_type != 1 or leaf.leaf.credential_identity.len != 8) continue;
            const uid = std.mem.readInt(u64, leaf.leaf.credential_identity[0..8], .big);
            const base = try mls.daveSenderBaseSecret(welcome.secrets.exporter_secret, uid);
            try state.sender_bases.put(uid, base);
        }
    }

    fn resetDaveGroup(self: *VoiceSession) !void {
        const state = self.dave orelse return error.DaveNotInitialized;
        if (state.welcome) |*w| {
            w.deinit();
            state.welcome = null;
        }
        if (state.group) |*g| {
            g.deinit();
            state.group = null;
        }
        self.clearPendingCommit(state);
        state.sender_bases.clearRetainingCapacity();
        state.pending_proposals = false;
        self.dave_frame_counter = 0;
        const identity = mls.generateKeyPackageIdentity(self.io, state.identity.user_id);
        const kp_message = try mls.buildKeyPackageMessage(self.io, self.allocator, identity);
        self.allocator.free(state.key_package_message);
        state.identity = identity;
        state.key_package_message = kp_message;
        state.kp_ref = mls.keyPackageRef(kp_message[4..]);
    }

    fn sendDaveKeyPackage(self: *VoiceSession) !void {
        const state = self.dave orelse return error.DaveNotInitialized;
        const payload = try encodeBinaryOp(self.allocator, VoiceOpcodes.DaveMLSKeyPackage, state.key_package_message);
        defer self.allocator.free(payload);
        try self.sendWsBinary(payload);
    }

    fn sendReadyForTransition(self: *VoiceSession, transition_id: u16) void {
        const reply = std.json.Stringify.valueAlloc(self.allocator, .{
            .op = @backingInt(VoiceOpcodes.DaveTransitionReady),
            .d = .{ .transition_id = transition_id },
        }, .{}) catch return;
        defer self.allocator.free(reply);
        self.sendWs(reply) catch {};
    }

    fn sendInvalidCommitWelcome(self: *VoiceSession, transition_id: u16) void {
        const reply = std.json.Stringify.valueAlloc(self.allocator, .{
            .op = @backingInt(VoiceOpcodes.DaveMLSInvalidCommitWelcome),
            .d = .{ .transition_id = transition_id },
        }, .{}) catch return;
        defer self.allocator.free(reply);
        self.sendWs(reply) catch {};
    }

    pub fn handleDaveBinary(self: *VoiceSession, opcode: u8, payload: []const u8) void {
        if (!self.dave_enabled) {
            if (opcode >= 25) self.dave_upgrade_required.store(true, .release);
            return;
        }
        const state = self.dave orelse return;
        switch (opcode) {
            25 => {
                var r = mls.Reader{ .data = payload };
                const sig_key = r.readOpaque() catch return;
                if (sig_key.len != 65) return;
                var key_arr: [65]u8 = undefined;
                @memcpy(&key_arr, sig_key);
                _ = std.crypto.ecc.P256.fromSec1(&key_arr) catch return;
                const cred_type = r.readU16() catch return;
                if (cred_type != 1) return;
                const identity = r.readOpaque() catch return;
                const duped = self.allocator.dupe(u8, identity) catch return;
                if (state.external_sender_identity.len > 0) self.allocator.free(state.external_sender_identity);
                state.external_sender_identity = duped;
                state.external_sender_key = key_arr;
                state.has_external_sender = true;
            },
            27 => {
                if (payload.len < 1) return;
                const op_type = payload[0];
                if (op_type == 1) {
                    var rr = mls.Reader{ .data = payload[1..] };
                    const refs_bytes = rr.readOpaque() catch return;
                    var fr = mls.Reader{ .data = refs_bytes };
                    if (state.group) |*group| {
                        while (fr.remaining() > 0) {
                            const reference = fr.readOpaque() catch break;
                            if (reference.len != 32) continue;
                            var ref_arr: [32]u8 = undefined;
                            @memcpy(&ref_arr, reference);
                            if (group.proposal_cache.get(ref_arr)) |cached| {
                                self.allocator.free(cached);
                                _ = group.proposal_cache.remove(ref_arr);
                            }
                        }
                    }
                    return;
                }
                if (op_type != 0) return;
                {
                    var rr = mls.Reader{ .data = payload[1..] };
                    const msgs = rr.readOpaque() catch return;
                    var inputs = std.ArrayList(mls.ProposalInput).empty;
                    defer inputs.deinit(self.allocator);
                    var pos: usize = 0;
                    while (pos < msgs.len) {
                        const parsed_prop = mls.parsePublicMessage(msgs, pos) catch break;
                        const msg_slice = msgs[pos..parsed_prop.end_pos];
                        var include = true;
                        if (state.expected_users.count() > 0) {
                            var resolved_prop = mls.resolveProposal(self.allocator, parsed_prop.authenticated_content) catch null;
                            if (resolved_prop) |*resolved_item| {
                                defer if (resolved_item.leaf_state) |*leaf| leaf.deinit(self.allocator);
                                if (resolved_item.prop_type == 1 and resolved_item.leaf_state != null) {
                                    const leaf_state = &resolved_item.leaf_state.?;
                                    if (leaf_state.credential_type == 1 and leaf_state.credential_identity.len == 8) {
                                        const add_uid = std.mem.readInt(u64, leaf_state.credential_identity[0..8], .big);
                                        if (!state.expected_users.contains(add_uid)) include = false;
                                    }
                                }
                            }
                        }
                        if (state.group) |*group| {
                            _ = mls.cacheProposal(group, msg_slice) catch {};
                        }
                        std.heap.page_allocator.free(parsed_prop.authenticated_content);
                        if (include) {
                            inputs.append(self.allocator, .{ .message = msg_slice, .by_ref = true }) catch return;
                        }
                        pos = parsed_prop.end_pos;
                    }
                    state.pending_proposals = inputs.items.len > 0;
                    if (state.group != null and inputs.items.len > 0 and state.pending_commit == null) {
                        const group_ptr = &state.group.?;
                        const created = mls.createCommit(self.io, self.allocator, group_ptr, inputs.items, true) catch return;
                        var created_owned = created;
                        state.pending_commit = created_owned.commit_message;
                        state.pending_group = created_owned.next_state;
                        var payload_aw: std.Io.Writer.Allocating = .init(self.allocator);
                        defer payload_aw.deinit();
                        payload_aw.writer.writeAll(created_owned.commit_message) catch return;
                        if (created_owned.welcome_message) |welcome_bytes| {
                            payload_aw.writer.writeByte(1) catch return;
                            payload_aw.writer.writeAll(welcome_bytes) catch return;
                            self.allocator.free(welcome_bytes);
                            created_owned.welcome_message = null;
                        } else {
                            payload_aw.writer.writeByte(0) catch return;
                        }
                        const binary_payload = encodeBinaryOp(self.allocator, VoiceOpcodes.DaveMLSCommitWelcome, payload_aw.writer.buffered()) catch return;
                        defer self.allocator.free(binary_payload);
                        self.sendWsBinary(binary_payload) catch {};
                    }
                }
            },
            29 => {
                if (payload.len < 2) return;
                const transition_id = std.mem.readInt(u16, payload[0..2], .big);
                const commit_bytes = payload[2..];
                if (state.pending_commit) |pending| {
                    if (std.mem.eql(u8, commit_bytes, pending)) {
                        if (state.group) |*old_group| old_group.deinit();
                        state.group = state.pending_group;
                        state.pending_group = null;
                        self.allocator.free(pending);
                        state.pending_commit = null;
                        self.buildSenderBasesFromGroup(state) catch {};
                        self.dave_frame_counter = 0;
                        self.sendReadyForTransition(transition_id);
                        return;
                    }
                }
                self.clearPendingCommit(state);
                if (state.group == null) {
                    self.sendInvalidCommitWelcome(transition_id);
                    self.resetDaveGroup() catch {};
                    self.sendDaveKeyPackage() catch {};
                    return;
                }
                const group_ptr = &state.group.?;
                mls.processCommit(group_ptr, commit_bytes) catch {
                    self.sendInvalidCommitWelcome(transition_id);
                    self.resetDaveGroup() catch {};
                    self.sendDaveKeyPackage() catch {};
                    return;
                };
                self.buildSenderBasesFromGroup(state) catch {};
                self.dave_frame_counter = 0;
                self.sendReadyForTransition(transition_id);
            },
            30 => {
                if (payload.len < 2) return;
                const transition_id = std.mem.readInt(u16, payload[0..2], .big);
                const processed = mls.processWelcome(self.allocator, payload[2..], state.kp_ref, state.identity.init_priv) catch {
                    self.sendInvalidCommitWelcome(transition_id);
                    self.resetDaveGroup() catch {};
                    self.sendDaveKeyPackage() catch {};
                    return;
                };
                if (state.welcome) |*old| old.deinit();
                state.welcome = processed;
                var new_group = mls.groupStateFromWelcomeWithPsks(self.allocator, payload[2..], state.kp_ref, state.identity, &.{}) catch {
                    self.sendInvalidCommitWelcome(transition_id);
                    self.resetDaveGroup() catch {};
                    self.sendDaveKeyPackage() catch {};
                    return;
                };
                if (state.has_external_sender) {
                    const senders = mls.parseExternalSenders(self.allocator, new_group.group_context_extensions) catch {
                        new_group.deinit();
                        self.sendInvalidCommitWelcome(transition_id);
                        self.resetDaveGroup() catch {};
                        self.sendDaveKeyPackage() catch {};
                        return;
                    };
                    defer self.allocator.free(senders);
                    if (senders.len != 1 or !std.mem.eql(u8, &senders[0].signature_key, &state.external_sender_key) or !std.mem.eql(u8, senders[0].identity, state.external_sender_identity)) {
                        new_group.deinit();
                        self.sendInvalidCommitWelcome(transition_id);
                        self.resetDaveGroup() catch {};
                        self.sendDaveKeyPackage() catch {};
                        return;
                    }
                }
                if (state.group) |*old_group| old_group.deinit();
                state.group = new_group;
                self.buildSenderBasesFromGroup(state) catch {};
                self.dave_frame_counter = 0;
                self.sendReadyForTransition(transition_id);
            },
            else => {},
        }
    }

    pub fn encryptDaveAudioFrame(self: *VoiceSession, allocator: std.mem.Allocator, opus_frame: []const u8) ![]u8 {
        const state = self.dave orelse return error.DaveNotEstablished;
        if (state.welcome == null and state.group == null) return error.DaveNotEstablished;
        const base = state.sender_bases.get(state.identity.user_id) orelse return error.DaveNotEstablished;
        const counter = self.dave_frame_counter;
        self.dave_frame_counter += 1;
        const nonce: u32 = @truncate(counter);
        const generation: u32 = @intCast(counter >> 24);
        return mls.encryptDaveFrame(allocator, &base, generation, nonce, opus_frame, &.{});
    }

    fn tryDecryptWithBases(self: *VoiceSession, allocator: std.mem.Allocator, bases: *std.AutoHashMap(u64, [16]u8), frame: []const u8, out: []u8, nonce: u32, gen_byte: u8) !?[]u8 {
        var seen = &(self.dave_seen.?);
        var k: u32 = 0;
        while (k < 4) : (k += 1) {
            const generation: u32 = @as(u32, gen_byte) + k * 256;
            var it = bases.iterator();
            while (it.next()) |entry| {
                const uid = entry.key_ptr.*;
                const base = entry.value_ptr.*;
                var hasher = std.hash.Wyhash.init(0);
                hasher.update(&base);
                const seen_key = hasher.final() ^ uid;
                if (seen.get(seen_key)) |last| {
                    if (last == nonce) continue;
                }
                const decrypted = mls.decryptDaveFrame(allocator, &base, generation, frame) catch continue;
                if (decrypted.len > out.len) {
                    allocator.free(decrypted);
                    return error.FrameTooLarge;
                }
                @memcpy(out[0..decrypted.len], decrypted);
                allocator.free(decrypted);
                seen.put(seen_key, nonce) catch {};
                return out[0..decrypted.len];
            }
        }
        return null;
    }

    pub fn decryptDaveAudioFrame(self: *VoiceSession, allocator: std.mem.Allocator, frame: []const u8, out: []u8) !?[]u8 {
        const state = self.dave orelse return null;
        if (state.welcome == null and state.group == null) return null;
        if (!mls.isDaveFrame(frame)) return null;
        const nonce = mls.daveFrameNonce(frame) catch return null;
        const gen_byte = mls.daveGenerationFromNonce(nonce);
        if (self.dave_seen == null) {
            self.dave_seen = std.AutoHashMap(u64, u32).init(self.allocator);
        }
        if (try self.tryDecryptWithBases(allocator, &state.sender_bases, frame, out, nonce, gen_byte)) |result| return result;
        if (state.prev_sender_bases.count() > 0) {
            if (self.nowMs() <= state.prev_bases_expires_ms) {
                if (try self.tryDecryptWithBases(allocator, &state.prev_sender_bases, frame, out, nonce, gen_byte)) |result| return result;
            } else {
                state.prev_sender_bases.clearRetainingCapacity();
            }
        }
        return null;
    }

    pub fn encryptDaveVp8Frame(self: *VoiceSession, allocator: std.mem.Allocator, vp8_frame: []const u8) ![]u8 {
        const state = self.dave orelse return error.DaveNotEstablished;
        if (state.welcome == null and state.group == null) return error.DaveNotEstablished;
        const base = state.sender_bases.get(state.identity.user_id) orelse return error.DaveNotEstablished;
        const counter = self.dave_frame_counter;
        self.dave_frame_counter += 1;
        const nonce: u32 = @truncate(counter);
        const generation: u32 = @intCast(counter >> 24);
        var ranges: [1]mls.UnencryptedRange = undefined;
        var range_slice: []const mls.UnencryptedRange = &.{};
        if (mls.vp8UnencryptedRange(vp8_frame)) |range| {
            ranges[0] = range;
            range_slice = &ranges;
        }
        return mls.encryptDaveFrame(allocator, &base, generation, nonce, vp8_frame, range_slice);
    }

    fn readOp(self: *VoiceSession, want: u8) ![]u8 {
        var ws = &(self.ws orelse return error.NotConnected);
        var attempts: usize = 0;
        while (attempts < 32) : (attempts += 1) {
            self.read_mutex.lockUncancelable(self.io);
            const maybe_msg = ws.read() catch |err| {
                self.read_mutex.unlock(self.io);
                self.ws_closed.store(true, .release);
                return err;
            };
            self.read_mutex.unlock(self.io);
            const msg = maybe_msg orelse continue;
            defer ws.done(msg);
            const text = websockets.messageData(msg) orelse continue;
            if (text.len == 0 or text[0] != '{') {
                const bop = binaryOpOf(text);
                if (self.dave_enabled) {
                    self.handleDaveBinary(bop, text[@min(3, text.len)..]);
                } else if (bop >= 25) {
                    self.dave_upgrade_required.store(true, .release);
                }
                if (self.on_message) |cb| cb(bop, text);
                continue;
            }
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const head = std.json.parseFromSliceLeaky(struct { op: u8 = 255 }, arena.allocator(), text, .{ .ignore_unknown_fields = true }) catch {
                if (self.on_message) |cb| cb(255, text);
                continue;
            };
            if (head.op != want) {
                self.handleDaveTextOp(head.op, text);
                if (self.on_message) |cb| cb(head.op, text);
                continue;
            }
            return try self.allocator.dupe(u8, text);
        }
        return error.Timeout;
    }

    fn handleDaveTextOp(self: *VoiceSession, op: u8, text: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        switch (op) {
            21 => {
                const parsed = std.json.parseFromSliceLeaky(struct {
                    d: struct {
                        protocol_version: u32 = 0,
                        transition_id: u32 = 0,
                    } = .{},
                }, arena.allocator(), text, .{ .ignore_unknown_fields = true }) catch return;
                if (parsed.d.protocol_version == 0 or self.dave_enabled) {
                    const reply = std.json.Stringify.valueAlloc(self.allocator, .{
                        .op = @backingInt(VoiceOpcodes.DaveTransitionReady),
                        .d = .{ .transition_id = parsed.d.transition_id },
                    }, .{}) catch return;
                    defer self.allocator.free(reply);
                    self.sendWs(reply) catch {};
                } else {
                    self.dave_upgrade_required.store(true, .release);
                }
            },
            22 => {
                if (self.dave_enabled and self.daveActive()) {
                    self.dave_frame_counter = 0;
                }
            },
            24 => {
                const parsed = std.json.parseFromSliceLeaky(struct {
                    d: struct {
                        protocol_version: u32 = 0,
                        epoch: u32 = 0,
                        epoch_id: u32 = 0,
                    } = .{},
                }, arena.allocator(), text, .{ .ignore_unknown_fields = true }) catch return;
                const epoch_id = @max(parsed.d.epoch, parsed.d.epoch_id);
                if (self.dave_enabled and epoch_id == 1) {
                    self.resetDaveGroup() catch {};
                    self.sendDaveKeyPackage() catch {};
                } else if (parsed.d.protocol_version > 0 and !self.dave_enabled) {
                    self.dave_upgrade_required.store(true, .release);
                }
            },
            11, 12 => {
                const state = self.dave orelse return;
                const parsed = std.json.parseFromSliceLeaky(struct {
                    d: struct {
                        user_ids: []const []const u8 = &.{},
                        user_id: []const u8 = "",
                    } = .{},
                }, arena.allocator(), text, .{ .ignore_unknown_fields = true }) catch return;
                for (parsed.d.user_ids) |uid_text| {
                    const uid = std.fmt.parseInt(u64, uid_text, 10) catch continue;
                    state.expected_users.put(uid, {}) catch {};
                }
                if (parsed.d.user_id.len > 0) {
                    const uid = std.fmt.parseInt(u64, parsed.d.user_id, 10) catch return;
                    state.expected_users.put(uid, {}) catch {};
                }
            },
            13 => {
                const state = self.dave orelse return;
                const parsed = std.json.parseFromSliceLeaky(struct {
                    d: struct {
                        user_id: []const u8 = "",
                    } = .{},
                }, arena.allocator(), text, .{ .ignore_unknown_fields = true }) catch return;
                if (parsed.d.user_id.len > 0) {
                    const uid = std.fmt.parseInt(u64, parsed.d.user_id, 10) catch return;
                    _ = state.expected_users.remove(uid);
                }
            },
            else => {},
        }
    }

    fn binaryOpOf(payload: []const u8) u8 {
        if (decodeServerBinary(payload)) |m| return m.opcode;
        return 255;
    }

    fn drainWs(self: *VoiceSession) void {
        var ws = &(self.ws orelse return);
        while (ws.pollReadableTimeout(250) catch false) {
            self.read_mutex.lockUncancelable(self.io);
            const maybe_msg = ws.read() catch {
                self.read_mutex.unlock(self.io);
                self.ws_closed.store(true, .release);
                return;
            };
            self.read_mutex.unlock(self.io);
            const msg = maybe_msg orelse return;
            defer ws.done(msg);
            const text = websockets.messageData(msg) orelse return;
            if (text.len == 0 or text[0] != '{') {
                const bop = binaryOpOf(text);
                if (self.dave_enabled) {
                    self.handleDaveBinary(bop, text[@min(3, text.len)..]);
                } else if (bop >= 25) {
                    self.dave_upgrade_required.store(true, .release);
                }
                if (self.on_message) |cb| cb(bop, text);
            } else {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const head = std.json.parseFromSliceLeaky(struct { op: u8 = 255 }, arena.allocator(), text, .{ .ignore_unknown_fields = true }) catch continue;
                self.handleDaveTextOp(head.op, text);
                if (self.on_message) |cb| cb(head.op, text);
            }
        }
    }

    fn heartbeatLoop(self: *VoiceSession) void {
        while (!self.hb_stop.load(.acquire)) {
            const interval = self.heartbeat_interval_ms;
            var slept: u64 = 0;
            while (slept < interval and !self.hb_stop.load(.acquire)) {
                self.io.sleep(.{ .nanoseconds = @as(i96, 100) * std.time.ns_per_ms }, .awake) catch return;
                slept += 100;
            }
            if (self.hb_stop.load(.acquire)) return;
            const payload = encodeHeartbeat(self.allocator, @intCast(@divTrunc(Io.Timestamp.now(self.io, .awake).nanoseconds, std.time.ns_per_ms))) catch return;
            defer self.allocator.free(payload);
            self.sendWs(payload) catch return;
            self.drainWs();
        }
    }

    pub fn connect(self: *VoiceSession, endpoint: []const u8, server_id: []const u8, token: []const u8, session_id: []const u8, user_id: []const u8) !void {
        if (self.connected) return error.AlreadyConnected;
        var host: []const u8 = endpoint;
        var port: u16 = 443;
        if (std.mem.lastIndexOfScalar(u8, endpoint, ':')) |ci| {
            if (std.fmt.parseInt(u16, endpoint[ci + 1 ..], 10)) |p| {
                host = endpoint[0..ci];
                port = p;
            } else |_| {}
        }
        self.ws = try websockets.connectOptions(self.io, self.allocator, .{
            .host = host,
            .port = port,
            .path = "/?v=8",
            .tls = self.use_tls,
            .ca = null,
            .compress = false,
        });
        errdefer {
            if (self.ws) |*s| s.deinit();
            self.ws = null;
        }
        self.ws_closed.store(false, .release);
        if (self.send_buf.len == 0) self.send_buf = try self.allocator.alloc(u8, 2048);
        if (self.recv_buf.len == 0) self.recv_buf = try self.allocator.alloc(u8, 2048);
        if (self.dave_tmp.len == 0) self.dave_tmp = try self.allocator.alloc(u8, 4096);
        try self.setOwned(&self.endpoint, endpoint);
        try self.setOwned(&self.server_id, server_id);
        try self.setOwned(&self.token, token);
        try self.setOwned(&self.session_id, session_id);
        try self.setOwned(&self.user_id, user_id);

        if (self.dave_enabled) {
            const uid = std.fmt.parseInt(u64, user_id, 10) catch return error.InvalidUserId;
            try self.initDave(uid);
        }

        const hello_text = try self.readOp(8);
        defer self.allocator.free(hello_text);
        const hello_interval = try parseHello(self.allocator, hello_text);
        if (std.math.isFinite(hello_interval) and hello_interval >= 1000 and hello_interval <= 3_600_000) {
            self.heartbeat_interval_ms = @intFromFloat(hello_interval);
        }

        const identify = try encodeIdentifyWithDave(self.allocator, self.server_id, self.user_id, self.session_id, self.token, if (self.dave_enabled) 1 else 0);
        defer self.allocator.free(identify);
        try self.sendWs(identify);

        const ready_text = try self.readOp(2);
        defer self.allocator.free(ready_text);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const ready = try std.json.parseFromSliceLeaky(struct {
            d: struct {
                ssrc: u32 = 0,
                ip: []const u8 = "",
                port: u16 = 0,
                heartbeat_interval: ?f64 = null,
                modes: []const []const u8 = &.{},
            } = .{},
        }, arena.allocator(), ready_text, .{ .ignore_unknown_fields = true });
        self.ssrc = ready.d.ssrc;
        self.legacy_modes_ok = false;
        self.modes_include_dave = false;
        for (ready.d.modes) |mode| {
            if (std.mem.eql(u8, mode, "xsalsa20_poly1305") or std.mem.eql(u8, mode, "aead_xchacha20_poly1305")) {
                self.legacy_modes_ok = true;
            }
            if (std.mem.eql(u8, mode, "dave")) {
                self.modes_include_dave = true;
            }
        }
        self.udp_addr = try Io.net.IpAddress.parse(ready.d.ip, ready.d.port);
        if (ready.d.heartbeat_interval) |iv| {
            if (iv > 0 and iv <= 3_600_000) self.heartbeat_interval_ms = @intFromFloat(iv);
        }
        self.connected = true;
        self.hb_stop.store(false, .release);
        self.hb_group.async(self.io, heartbeatLoop, .{self});
        self.hb_started = true;
    }

    pub fn connectUdp(self: *VoiceSession) !void {
        if (!self.connected) return error.NotConnected;
        if (!self.dave_enabled and (!self.legacy_modes_ok or self.dave_upgrade_required.load(.acquire))) return error.DaveRequired;
        if (self.dave_protocol_version == 0 and self.dave_upgrade_required.load(.acquire) and !self.modes_include_dave and !self.legacy_modes_ok) return error.DaveRequired;
        if (self.udp_ready) return;
        var udp = if (self.udp) |u| u else blk: {
            const any_addr = Io.net.IpAddress.parseLiteral("0.0.0.0:0") catch return error.AddressFamilyUnsupported;
            break :blk try Io.net.IpAddress.bind(&any_addr, self.io, .{ .mode = .dgram });
        };
        const dest = self.udp_addr orelse return error.NotConnected;
        const packet = createIpDiscoveryPacket(self.ssrc);
        try udp.send(self.io, &dest, &packet);
        const msg = udp.receiveTimeout(self.io, self.recv_buf, .{
            .duration = .{
                .raw = .{ .nanoseconds = @as(i96, 5) * std.time.ns_per_s },
                .clock = .awake,
            },
        }) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            else => return err,
        };
        if (msg.data.len < 74) return error.InvalidPacket;
        var packet74: [74]u8 = @splat(0);
        @memcpy(packet74[0..msg.data.len], msg.data[0..@min(msg.data.len, 74)]);
        const parsed = try parseIpDiscoveryResponse(&packet74);
        if (parsed.ip.len > self.discovered_ip_buf.len) return error.InvalidPacket;
        @memcpy(self.discovered_ip_buf[0..parsed.ip.len], parsed.ip);
        self.discovered_ip_len = parsed.ip.len;
        self.discovered_port = parsed.port;
        self.udp = udp;

        const select_payload = try encodeSelectProtocol(self.allocator, self.discovered_ip_buf[0..self.discovered_ip_len], self.discovered_port, "xsalsa20_poly1305");
        defer self.allocator.free(select_payload);
        try self.sendWs(select_payload);
    }

    pub fn waitSessionDescription(self: *VoiceSession) !void {
        const text = try self.readOp(4);
        defer self.allocator.free(text);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const parsed = try std.json.parseFromSliceLeaky(struct {
            d: struct {
                secret_key: []const u8 = &.{},
                mode: []const u8 = "",
                dave_protocol_version: u32 = 0,
            } = .{},
        }, arena.allocator(), text, .{ .ignore_unknown_fields = true });
        if (parsed.d.dave_protocol_version > 0) {
            if (!self.dave_enabled) return error.DaveRequired;
            self.dave_protocol_version = parsed.d.dave_protocol_version;
            self.dave_upgrade_required.store(false, .release);
            if (parsed.d.secret_key.len == 32) {
                @memcpy(&self.secret_key, parsed.d.secret_key);
            } else if (parsed.d.secret_key.len != 0) {
                return error.InvalidSecretKeyLength;
            }
            self.udp_ready = true;
            try self.sendDaveKeyPackage();
            return;
        }
        if (self.dave_upgrade_required.load(.acquire) and !self.dave_enabled) {
            return error.DaveRequired;
        }
        if (parsed.d.secret_key.len != 32) return error.InvalidSecretKeyLength;
        @memcpy(&self.secret_key, parsed.d.secret_key);
        self.udp_ready = true;
    }

    pub fn sendAudio(self: *VoiceSession, opus_frame: []const u8) !void {
        if (!self.udp_ready) return error.NotConnected;
        if (!self.speaking_active) {
            try self.sendSpeaking(1);
        }
        var dave_frame: ?[]u8 = null;
        defer if (dave_frame) |frame| self.allocator.free(frame);
        var payload: []const u8 = opus_frame;
        if (self.daveActive()) {
            dave_frame = try self.encryptDaveAudioFrame(self.allocator, opus_frame);
            payload = dave_frame.?;
        }
        const packet_len = RtpHeader.size + payload.len + VoiceEncryptor.tag_length;
        if (packet_len > self.send_buf.len) return error.FrameTooLarge;
        const header = RtpHeader{
            .sequence = self.sequence,
            .timestamp = self.timestamp,
            .ssrc = self.ssrc,
        };
        self.sequence +%= 1;
        self.timestamp +%= 960;
        const packet = VoiceEncryptor.encryptPacketBuf(header, payload, self.secret_key, self.send_buf[0..packet_len]);
        var udp = self.udp orelse return error.NotConnected;
        const dest = self.udp_addr orelse return error.NotConnected;
        try udp.send(self.io, &dest, packet);
    }

    pub fn receiveAudio(self: *VoiceSession, out: []u8) !?[]u8 {
        if (!self.udp_ready) return error.NotConnected;
        var udp = self.udp orelse return error.NotConnected;
        const msg = udp.receiveTimeout(self.io, self.recv_buf, .{
            .duration = .{
                .raw = .{ .nanoseconds = @as(i96, 1) * std.time.ns_per_ms },
                .clock = .awake,
            },
        }) catch |err| switch (err) {
            error.Timeout => return null,
            else => return err,
        };
        if (self.daveActive()) {
            const transport_pt = VoiceEncryptor.decryptPacketBuf(msg.data, self.secret_key, self.dave_tmp) catch {
                self.dropped_packets += 1;
                return null;
            };
            if (mls.isDaveFrame(transport_pt)) {
                const decrypted = self.decryptDaveAudioFrame(self.allocator, transport_pt, out) catch blk: {
                    self.dropped_packets += 1;
                    break :blk null;
                };
                if (decrypted == null) self.dropped_packets += 1;
                return decrypted;
            }
            if (transport_pt.len > out.len) {
                self.dropped_packets += 1;
                return null;
            }
            @memcpy(out[0..transport_pt.len], transport_pt);
            return out[0..transport_pt.len];
        }
        return VoiceEncryptor.decryptPacketBuf(msg.data, self.secret_key, out) catch blk: {
            self.dropped_packets += 1;
            break :blk null;
        };
    }

    pub fn sendMediaSinkWants(self: *VoiceSession, wants: bool) !void {
        const payload = try encodeMediaSinkWants(self.allocator, wants);
        defer self.allocator.free(payload);
        try self.sendWs(payload);
    }

    pub fn sendSpeaking(self: *VoiceSession, flags: u32) !void {
        const payload = try encodeSpeaking(self.allocator, self.ssrc, flags, 0);
        defer self.allocator.free(payload);
        try self.sendWs(payload);
        self.speaking_active = flags != 0;
    }

    pub fn disconnect(self: *VoiceSession) void {
        self.hb_stop.store(true, .release);
        if (self.hb_started) {
            self.hb_group.cancel(self.io);
            self.hb_started = false;
        }
        if (self.send_buf.len > 0) {
            self.allocator.free(self.send_buf);
            self.send_buf = &.{};
        }
        if (self.recv_buf.len > 0) {
            self.allocator.free(self.recv_buf);
            self.recv_buf = &.{};
        }
        if (self.dave_tmp.len > 0) {
            self.allocator.free(self.dave_tmp);
            self.dave_tmp = &.{};
        }
        if (self.udp) |udp| {
            udp.close(self.io);
            self.udp = null;
        }
        if (self.ws) |*ws| {
            ws.deinit();
            self.ws = null;
        }
        self.connected = false;
        self.udp_ready = false;
        self.speaking_active = false;
    }
};

pub const AudioStreamWorker = struct {
    player: *AudioPlayer,
    is_playing: bool = false,
    paused: bool = false,

    pub fn init(player: *AudioPlayer) AudioStreamWorker {
        return .{ .player = player };
    }

    pub fn prepareFrame(self: *AudioStreamWorker, allocator: std.mem.Allocator, opus_frame: []const u8) ![]u8 {
        return self.player.nextPacket(allocator, opus_frame);
    }

    pub fn prepareSilence(self: *AudioStreamWorker, allocator: std.mem.Allocator) ![]u8 {
        return self.player.nextSilencePacket(allocator);
    }
};
