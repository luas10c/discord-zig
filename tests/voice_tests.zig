const std = @import("std");
const discord = @import("discord-zig");

test "rtp header encode and decode" {
    const header = discord.voice.RtpHeader{
        .version = 0x80,
        .payload_type = 120,
        .sequence = 12345,
        .timestamp = 987654,
        .ssrc = 42,
    };

    var bytes: [12]u8 = undefined;
    header.encode(&bytes);

    const decoded = discord.voice.RtpHeader.decode(&bytes);
    try std.testing.expectEqual(header.version, decoded.version);
    try std.testing.expectEqual(header.payload_type, decoded.payload_type);
    try std.testing.expectEqual(header.sequence, decoded.sequence);
    try std.testing.expectEqual(header.timestamp, decoded.timestamp);
    try std.testing.expectEqual(header.ssrc, decoded.ssrc);
}

test "voice encryptor roundtrip with secretbox xsalsa20_poly1305" {
    const allocator = std.testing.allocator;
    const key: [32]u8 = @splat(0x42);

    const header = discord.voice.RtpHeader{
        .version = 0x80,
        .payload_type = 120,
        .sequence = 1,
        .timestamp = 960,
        .ssrc = 1001,
    };

    const opus_data = "raw-opus-audio-frame-data-bytes";
    const packet = try discord.voice.VoiceEncryptor.encryptPacket(allocator, header, opus_data, key);
    defer allocator.free(packet);

    try std.testing.expectEqual(12 + opus_data.len + discord.voice.VoiceEncryptor.tag_length, packet.len);

    const decrypted = try discord.voice.VoiceEncryptor.decryptPacket(allocator, packet, key);
    defer allocator.free(decrypted);

    try std.testing.expectEqualStrings(opus_data, decrypted);
}

test "audio player frame generation and sequence increments" {
    const allocator = std.testing.allocator;
    const key: [32]u8 = @splat(0x77);

    var player = discord.voice.AudioPlayer.init(555, key);
    try std.testing.expectEqual(@as(u16, 0), player.sequence);
    try std.testing.expectEqual(@as(u32, 0), player.timestamp);

    const frame1 = try player.nextPacket(allocator, "frame1");
    defer allocator.free(frame1);

    try std.testing.expectEqual(@as(u16, 1), player.sequence);
    try std.testing.expectEqual(@as(u32, 960), player.timestamp);

    const frame2 = try player.nextPacket(allocator, "frame2");
    defer allocator.free(frame2);

    try std.testing.expectEqual(@as(u16, 2), player.sequence);
    try std.testing.expectEqual(@as(u32, 1920), player.timestamp);

    const silence = try player.nextSilencePacket(allocator);
    defer allocator.free(silence);

    try std.testing.expectEqual(@as(u16, 3), player.sequence);
    try std.testing.expectEqual(@as(u32, 2880), player.timestamp);
}

test "ip discovery packet generation and parsing" {
    const ssrc: u32 = 0x12345678;
    const packet = discord.voice.createIpDiscoveryPacket(ssrc);
    try std.testing.expectEqual(@as(usize, 74), packet.len);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, packet[0..2], .big));
    try std.testing.expectEqual(@as(u16, 70), std.mem.readInt(u16, packet[2..4], .big));
    try std.testing.expectEqual(ssrc, std.mem.readInt(u32, packet[4..8], .big));

    var response: [74]u8 = @splat(0);
    @memcpy(response[0..8], packet[0..8]);
    const ip = "198.51.100.42";
    @memcpy(response[8 .. 8 + ip.len], ip);
    std.mem.writeInt(u16, response[72..74], 50005, .big);

    const parsed = try discord.voice.parseIpDiscoveryResponse(&response);
    try std.testing.expectEqualStrings(ip, parsed.ip);
    try std.testing.expectEqual(@as(u16, 50005), parsed.port);
}

test "voice gateway message encoders and parsers" {
    const allocator = std.testing.allocator;

    const id_json = try discord.voice.encodeIdentify(allocator, "guild1", "user1", "session1", "token1");
    defer allocator.free(id_json);
    try std.testing.expect(std.mem.indexOf(u8, id_json, "\"server_id\":\"guild1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, id_json, "\"op\":0") != null);

    const proto_json = try discord.voice.encodeSelectProtocol(allocator, "1.2.3.4", 50000, "xsalsa20_poly1305");
    defer allocator.free(proto_json);
    try std.testing.expect(std.mem.indexOf(u8, proto_json, "\"address\":\"1.2.3.4\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, proto_json, "\"op\":1") != null);

    const hb_json = try discord.voice.encodeHeartbeat(allocator, 9999);
    defer allocator.free(hb_json);
    try std.testing.expect(std.mem.indexOf(u8, hb_json, "\"op\":3") != null);

    const spk_json = try discord.voice.encodeSpeaking(allocator, 1234, discord.voice.SpeakingFlags.microphone, 0);
    defer allocator.free(spk_json);
    try std.testing.expect(std.mem.indexOf(u8, spk_json, "\"op\":5") != null);

    const hello_payload = "{\"op\":8,\"d\":{\"heartbeat_interval\":41250}}";
    const interval = try discord.voice.parseHello(allocator, hello_payload);
    try std.testing.expectEqual(@as(f64, 41250), interval);

    var dummy_key: [32]u8 = @splat(9);
    var session_desc: std.Io.Writer.Allocating = .init(allocator);
    defer session_desc.deinit();
    try std.json.Stringify.value(.{
        .op = 4,
        .d = .{
            .mode = "xsalsa20_poly1305",
            .secret_key = &dummy_key,
        },
    }, .{}, &session_desc.writer);

    const parsed_key = try discord.voice.parseSessionDescriptionKey(allocator, session_desc.written());
    try std.testing.expectEqualSlices(u8, &dummy_key, &parsed_key);
}

test "voice connection state tracking" {
    var conn = discord.voice.VoiceConnection.init("guild123", "chan456");
    try std.testing.expect(!conn.isReady());
    try std.testing.expect(conn.getPlayer() == null);

    conn.ssrc = 777;
    conn.secret_key = @splat(0xAA);
    try std.testing.expect(conn.isReady());
    try std.testing.expect(conn.getPlayer() != null);
}

var voice_ack_count = std.atomic.Value(u32).init(0);
var voice_binary_count = std.atomic.Value(u32).init(0);

fn countVoiceMessage(op: u8, _: []const u8) void {
    if (op == 6) _ = voice_ack_count.fetchAdd(1, .monotonic);
    if (op == 21) _ = voice_binary_count.fetchAdd(1, .monotonic);
}

test "voice binary opcode framing" {
    const allocator = std.testing.allocator;
    const encoded = try discord.voice.encodeBinaryOp(allocator, .DaveMLSKeyPackage, "\x01\x02\x03");
    defer allocator.free(encoded);
    try std.testing.expectEqualSlices(u8, "\x1a\x01\x02\x03", encoded);

    const decoded = discord.voice.decodeServerBinary("\x00\x07\x1dhello") orelse return error.TestUnexpectedNull;
    try std.testing.expectEqual(@as(u16, 7), decoded.sequence);
    try std.testing.expectEqual(@as(u8, 29), decoded.opcode);
    try std.testing.expectEqualStrings("hello", decoded.payload);

    try std.testing.expect(discord.voice.decodeServerBinary("\x00\x07") == null);
}

test "voice session handshake and audio roundtrip against mock" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const websockets = discord.websockets;

    const secret_key: [32]u8 = @splat(0x5A);
    const opus_frame = "fake-opus-frame-bytes";

    const MockVoice = struct {
        fn readFull(s_io: std.Io, stream: *std.Io.net.Stream, buf: []u8) !void {
            var off: usize = 0;
            while (off < buf.len) {
                var pfd = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                const ready = try std.posix.poll(&pfd, 10000);
                if (ready == 0) return error.Timeout;
                var data = [_][]u8{buf[off..]};
                const n = try stream.read(s_io, &data);
                if (n == 0) return error.ConnectionClosed;
                off += n;
            }
        }

        fn writeAll(s_io: std.Io, stream: *std.Io.net.Stream, data: []const u8) !void {
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(s_io, &wbuf);
            try w.interface.writeAll(data);
            try w.interface.flush();
        }

        fn writeFrame(s_io: std.Io, stream: *std.Io.net.Stream, payload: []const u8) !void {
            var hb: [10]u8 = undefined;
            const header = websockets.encodeHeader(0x1, payload.len, &hb);
            var framed: [1024]u8 = undefined;
            @memcpy(framed[0..header.len], header);
            @memcpy(framed[header.len..][0..payload.len], payload);
            try writeAll(s_io, stream, framed[0 .. header.len + payload.len]);
        }

        fn readFrame(s_io: std.Io, stream: *std.Io.net.Stream, payload: []u8) !usize {
            var hb: [2]u8 = undefined;
            try readFull(s_io, stream, &hb);
            const masked = hb[1] & 0x80 != 0;
            var len: usize = hb[1] & 0x7F;
            if (len == 126) {
                var eb: [2]u8 = undefined;
                try readFull(s_io, stream, &eb);
                len = std.mem.readInt(u16, &eb, .big);
            } else if (len == 127) {
                return error.FrameTooLarge;
            }
            if (len > payload.len) return error.FrameTooLarge;
            var mask: [4]u8 = undefined;
            if (masked) try readFull(s_io, stream, &mask);
            try readFull(s_io, stream, payload[0..len]);
            if (masked) websockets.applyMask(mask, payload[0..len]);
            return len;
        }

        fn run(server: *std.Io.net.Server, udp: *std.Io.net.Socket, udp_port: u16, s_io: std.Io, s_alloc: std.mem.Allocator, key: [32]u8, expected_opus: []const u8, saw_hb: *std.atomic.Value(bool), saw_speaking: *std.atomic.Value(bool), saw_transition_ready: *std.atomic.Value(bool)) !void {
            var stream = try server.accept(s_io);
            defer stream.close(s_io);

            var req_buf: [16384]u8 = undefined;
            var req_len: usize = 0;
            while (true) {
                if (req_len >= req_buf.len) return error.RequestTooLarge;
                var byte: [1]u8 = undefined;
                try readFull(s_io, &stream, &byte);
                req_buf[req_len] = byte[0];
                req_len += 1;
                if (req_len >= 4 and std.mem.eql(u8, req_buf[req_len - 4 .. req_len], "\r\n\r\n")) break;
            }
            var key_text: []const u8 = "";
            var lines = std.mem.splitSequence(u8, req_buf[0..req_len], "\r\n");
            _ = lines.first();
            while (lines.next()) |line| {
                if (line.len == 0) break;
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const name = std.mem.trim(u8, line[0..colon], " \t");
                if (std.ascii.eqlIgnoreCase(name, "sec-websocket-key")) {
                    key_text = std.mem.trim(u8, line[colon + 1 ..], " \t");
                }
            }
            var accept: [28]u8 = undefined;
            websockets.acceptKey(key_text, &accept);
            var resp_buf: [256]u8 = undefined;
            const resp = try std.fmt.bufPrint(&resp_buf, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept});
            try writeAll(s_io, &stream, resp);

            try writeFrame(s_io, &stream, "{\"op\":8,\"d\":{\"heartbeat_interval\":1000}}");

            var payload: [4096]u8 = undefined;
            const id_len = try readFrame(s_io, &stream, &payload);
            if (std.mem.indexOf(u8, payload[0..id_len], "\"op\":0") == null) return error.ScriptMismatch;

            {
                const stub = [_]u8{ 0, 7, 21, 1, 2, 3, 4 };
                var bin_frame: [32]u8 = undefined;
                bin_frame[0] = 0x82;
                bin_frame[1] = @intCast(stub.len);
                @memcpy(bin_frame[2..][0..stub.len], &stub);
                try writeAll(s_io, &stream, bin_frame[0 .. 2 + stub.len]);
            }

            try writeFrame(s_io, &stream, "{\"op\":21,\"d\":{\"protocol_version\":0,\"transition_id\":42}}");

            var ready_buf: [512]u8 = undefined;
            const ready = try std.fmt.bufPrint(&ready_buf, "{{\"op\":2,\"d\":{{\"ssrc\":111,\"ip\":\"127.0.0.1\",\"port\":{d},\"modes\":[\"xsalsa20_poly1305\"],\"heartbeat_interval\":1000}}}}", .{udp_port});
            try writeFrame(s_io, &stream, ready);

            var disc_buf: [2048]u8 = undefined;
            const disc_msg = try udp.receive(s_io, &disc_buf);
            if (disc_msg.data.len < 74) return error.InvalidPacket;
            var response = discord.voice.createIpDiscoveryPacket(111);
            const ip = "127.0.0.1";
            @memcpy(response[8..][0..ip.len], ip);
            std.mem.writeInt(u16, response[72..74], udp_port, .big);
            try udp.send(s_io, &disc_msg.from, &response);

            var sel_len: usize = 0;
            while (true) {
                sel_len = try readFrame(s_io, &stream, &payload);
                if (std.mem.indexOf(u8, payload[0..sel_len], "\"op\":23") != null) {
                    saw_transition_ready.store(true, .release);
                    continue;
                }
                break;
            }
            if (std.mem.indexOf(u8, payload[0..sel_len], "\"op\":1") == null) return error.ScriptMismatch;
            if (std.mem.indexOf(u8, payload[0..sel_len], "xsalsa20_poly1305") == null) return error.ScriptMismatch;

            var key_list: std.Io.Writer.Allocating = .init(s_alloc);
            defer key_list.deinit();
            for (key, 0..) |b, i| {
                if (i > 0) try key_list.writer.writeAll(",");
                try key_list.writer.print("{d}", .{b});
            }
            var desc_buf: [1024]u8 = undefined;
            const desc = try std.fmt.bufPrint(&desc_buf, "{{\"op\":4,\"d\":{{\"secret_key\":[{s}],\"mode\":\"xsalsa20_poly1305\"}}}}", .{key_list.writer.buffered()});
            try writeFrame(s_io, &stream, desc);

            const audio_msg = try udp.receive(s_io, &disc_buf);
            var plain: [2048]u8 = undefined;
            const decrypted = try discord.voice.VoiceEncryptor.decryptPacketBuf(audio_msg.data, key, &plain);
            if (!std.mem.eql(u8, decrypted, expected_opus)) return error.ScriptMismatch;

            while (true) {
                const frame_len = try readFrame(s_io, &stream, &payload);
                if (std.mem.indexOf(u8, payload[0..frame_len], "\"op\":23") != null and std.mem.indexOf(u8, payload[0..frame_len], "42") != null) {
                    saw_transition_ready.store(true, .release);
                }
                if (std.mem.indexOf(u8, payload[0..frame_len], "\"op\":3") != null) {
                    saw_hb.store(true, .release);
                    try writeFrame(s_io, &stream, "{\"op\":6,\"d\":12345}");
                }
                if (std.mem.indexOf(u8, payload[0..frame_len], "\"op\":5") != null) {
                    saw_speaking.store(true, .release);
                }
            }
        }
    };

    var srv: std.Io.net.Server = undefined;
    var chosen: u16 = 0;
    for ([_]u16{ 19901, 19902, 19903 }) |p| {
        var addr = std.Io.net.IpAddress{ .ip4 = .loopback(p) };
        if (std.Io.net.IpAddress.listen(&addr, io, .{ .reuse_address = true })) |s| {
            srv = s;
            chosen = p;
            break;
        } else |_| continue;
    }
    if (chosen == 0) return error.CannotBindTestServer;
    defer srv.deinit(io);

    var udp_port: u16 = 0;
    var udp_sock: ?std.Io.net.Socket = null;
    for ([_]u16{ 19911, 19912, 19913 }) |p| {
        var addr = std.Io.net.IpAddress{ .ip4 = .loopback(p) };
        if (std.Io.net.IpAddress.bind(&addr, io, .{ .mode = .dgram })) |s| {
            udp_sock = s;
            udp_port = p;
            break;
        } else |_| continue;
    }
    var udp = udp_sock orelse return error.CannotBindTestServer;
    defer udp.close(io);

    var saw_hb = std.atomic.Value(bool).init(false);
    var saw_speaking = std.atomic.Value(bool).init(false);
    var saw_transition_ready = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, MockVoice.run, .{ &srv, &udp, udp_port, io, allocator, secret_key, opus_frame, &saw_hb, &saw_speaking, &saw_transition_ready });
    var joined = false;
    errdefer {
        if (!joined) {
            _ = std.os.linux.shutdown(srv.socket.handle, std.os.linux.SHUT.RDWR);
            thread.join();
        }
    }

    var sess = discord.voice.VoiceSession.init(allocator, io);
    sess.use_tls = false;
    sess.on_message = countVoiceMessage;
    defer sess.deinit();

    const endpoint = try std.fmt.allocPrint(allocator, "127.0.0.1:{d}", .{chosen});
    defer allocator.free(endpoint);
    try sess.connect(endpoint, "G1", "voicetoken", "session1", "U1");
    try std.testing.expectEqual(@as(u32, 111), sess.ssrc);

    try sess.connectUdp();
    try sess.waitSessionDescription();
    try std.testing.expectEqualSlices(u8, &secret_key, &sess.secret_key);

    try sess.sendAudio(opus_frame);
    try std.testing.expect(sess.speaking_active);

    try io.sleep(.{ .nanoseconds = @as(i96, 1500) * std.time.ns_per_ms }, .awake);

    sess.disconnect();

    _ = std.os.linux.shutdown(srv.socket.handle, std.os.linux.SHUT.RDWR);
    thread.join();
    joined = true;
    try std.testing.expect(saw_hb.load(.acquire));
    try std.testing.expect(saw_speaking.load(.acquire));
    try std.testing.expect(voice_ack_count.load(.acquire) > 0);
    try std.testing.expect(voice_binary_count.load(.acquire) > 0);
    try std.testing.expect(saw_transition_ready.load(.acquire));
}

test "voice opcodes matching discord.js" {
    const VoiceOpcodes = discord.VoiceOpcodes;

    try std.testing.expectEqual(@as(u8, 0), @backingInt(VoiceOpcodes.Identify));
    try std.testing.expectEqual(@as(u8, 1), @backingInt(VoiceOpcodes.SelectProtocol));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(VoiceOpcodes.Ready));
    try std.testing.expectEqual(@as(u8, 3), @backingInt(VoiceOpcodes.Heartbeat));
    try std.testing.expectEqual(@as(u8, 4), @backingInt(VoiceOpcodes.SessionDescription));
    try std.testing.expectEqual(@as(u8, 5), @backingInt(VoiceOpcodes.Speaking));
    try std.testing.expectEqual(@as(u8, 6), @backingInt(VoiceOpcodes.HeartbeatAck));
    try std.testing.expectEqual(@as(u8, 7), @backingInt(VoiceOpcodes.Resume));
    try std.testing.expectEqual(@as(u8, 8), @backingInt(VoiceOpcodes.Hello));
    try std.testing.expectEqual(@as(u8, 9), @backingInt(VoiceOpcodes.Resumed));
    try std.testing.expectEqual(@as(u8, 12), @backingInt(VoiceOpcodes.ClientConnect));
    try std.testing.expectEqual(@as(u8, 13), @backingInt(VoiceOpcodes.ClientDisconnect));
    try std.testing.expectEqual(@as(u8, 21), @backingInt(VoiceOpcodes.DavePrepareTransition));
    try std.testing.expectEqual(VoiceOpcodes.DavePrepareTransition, VoiceOpcodes.DAVEPrepareTransition);

    const op = VoiceOpcodes.Resume;
    const name = switch (op) {
        VoiceOpcodes.Identify => "identify",
        VoiceOpcodes.Ready => "ready",
        VoiceOpcodes.Resume => "resume",
        else => "other",
    };
    try std.testing.expectEqualStrings("resume", name);
}

test "voice session struct stays compact with heap buffers" {
    try std.testing.expect(@sizeOf(discord.VoiceSession) < 1024);
}
