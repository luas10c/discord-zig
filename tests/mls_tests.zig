const std = @import("std");
const mls = @import("discord-zig").mls;
const welcome_vector = @import("./mls_welcome_vector.zig");
const commit_vector = @import("./mls_commit_vector.zig");
const treekem_vector = @import("./mls_treekem_vector.zig");

fn hexBytes(allocator: std.mem.Allocator, hex: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, hex.len / 2);
    _ = try std.fmt.hexToBytes(out, hex);
    return out;
}

fn hexArray(comptime T: type, hex: []const u8) T {
    var out: T = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch unreachable;
    return out;
}

fn expectEqHex(expected_hex: []const u8, actual: []const u8) !void {
    try std.testing.expectEqual(expected_hex.len / 2, actual.len);
    for (actual, 0..) |byte, i| {
        const expected = std.fmt.parseInt(u8, expected_hex[i * 2 .. i * 2 + 2], 16) catch unreachable;
        try std.testing.expectEqual(expected, byte);
    }
}

test "mls crypto basics suite2 derive secret expand label tree secret ref hash" {
    const derive_secret = try mls.deriveSecret(&hexArray([32]u8, "7165576616048aa145d20f7c1d460e2d9d8bbde882bc3bb0750d50e369809f99"), "DeriveSecret");
    try expectEqHex("1ecafd3d40cb32cae416e09bc01da56357d00cb094f74e3c69c2969216e50afc", &derive_secret);

    var expanded: [16]u8 = undefined;
    const expand_secret = hexArray([32]u8, "194d4e81c3f9fcfbc40e2cf3f5b104d0f51e71b5a7f1e4ddd70cc8d4a3620e5f");
    const expand_ctx = hexArray([32]u8, "453c420d63ecb1a8da89d3569770c42bad572864f3709d1e9dd19a0961cbf5e1");
    try mls.expandWithLabel(&expand_secret, "ExpandWithLabel", &expand_ctx, &expanded);
    try expectEqHex("5710680c556304f4aec67aab4abbc1b1", &expanded);

    var tree_out: [32]u8 = undefined;
    const tree_secret = hexArray([32]u8, "62db8a06300e98dbfd2c831e18544873cec3a2c1ba852fcee8423ff3c08e397e");
    try mls.deriveTreeSecret(&tree_secret, "DeriveTreeSecret", 2694881440, &tree_out);
    try expectEqHex("298ab27d2e621d9fc079126d9ffce5259fa0d58697267b40bfadf805b01d0d3c", &tree_out);

    const allocator = std.testing.allocator;
    const ref_value = try hexBytes(allocator, "feb64672017685dc26d0b7fc41cd96d8bef40af09002eb5aa9a52580c80f0b2e");
    defer allocator.free(ref_value);
    const ref = mls.refHash("RefHash", ref_value);
    try expectEqHex("8f508c2f89d2797b6882ee487dc2832b2b6d59b27681293c2c2c3f1f0e6cd54f", &ref);
}

test "mls crypto basics suite2 sign with label verify and sign" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const priv = hexArray([32]u8, "207c472d3efaf6737a6f5ae14a3c33a139034865364a128bca5475c85cc02fe0");
    const content = hexArray([32]u8, "a0dda617ce4685d764c762b11186b6d60ff8de85ff01eca2413bd4ecfd3b3a57");
    const signature_hex = "304402206042e397e1bb78951709790e3446b13bf17f9c641aaed92fb1768b5bc99dd98402202465153d91dd79e808286088768d8ed150381f3675498d6e150ae713be43387b";
    const signature = try hexBytes(allocator, signature_hex);
    defer allocator.free(signature);
    const pub_key = hexArray([65]u8, "04448971fc06de011d780cf68fd27e2570322d04079f529c3deb48a2015fdd828162c570264e051b5856e8111171fb0341907173aefa665682c2549af982a31483");
    try mls.verifyWithLabel(pub_key, "SignWithLabel", &content, signature, allocator);

    const our_sig = try mls.signWithLabel(io, allocator, priv, "SignWithLabel", &content);
    defer allocator.free(our_sig);
    try mls.verifyWithLabel(pub_key, "SignWithLabel", &content, our_sig, allocator);
    try std.testing.expectError(error.InvalidSignature, mls.verifyWithLabel(pub_key, "SignWithLabel", "tampered-content", signature, allocator));
}

test "mls crypto basics suite2 encrypt with label decrypt vector" {
    const allocator = std.testing.allocator;
    const priv = hexArray([32]u8, "ff21771424dadd640e05c67983aafe19b4d8df50783a0c2decc17d0c7ca4cc17");
    const kem_output = hexArray([65]u8, "041fae8a8173cad50c0cc6d55f148ff8edda63083b3673cf6dce6a0ae6ee3f0b61505470309dade87ac5ccdb581da3e9ddf6726949d5a92b65dcad6c8679c7313e");
    const context = hexArray([32]u8, "e27e3b0104990cca866751732c82787af4dcf265c893f77e31bcfd679370e24e");
    const ciphertext = try hexBytes(allocator, "98b7d4edc79f4a90f65434050f75e31a3bc6501c584d41abd6ed5fe3c2db9de22d25ef40c45cce7d0fcc881d7d27af2f");
    defer allocator.free(ciphertext);
    const plaintext = try mls.decryptWithLabel(allocator, priv, "EncryptWithLabel", &context, kem_output, ciphertext);
    defer allocator.free(plaintext);
    try expectEqHex("38a6b327573639d654b5b729336cf74d01728cf4fa9af81a0ef1814ffc1d492f", plaintext);
}

test "mls key schedule suite2 epoch0 and exporter" {
    const allocator = std.testing.allocator;
    const gc = try hexBytes(allocator, "0001000220a897b53575b4dd35fed4466e4e714bfa949eaa72e616a9c68a47b39cb7a60d2e0000000000000000209769e302a99c457350a8e636009b12a2fee068664004606d6318eb3a1977d818205e57c9364dc71f0f71b19ffe561ab77257c490708a47e29f8f73f2b318201d2f00");
    defer allocator.free(gc);
    const secrets = try mls.deriveEpochSecrets(
        hexArray([32]u8, "a897b53575b4dd35fed4466e4e714bfa949eaa72e616a9c68a47b39cb7a60d2e"),
        hexArray([32]u8, "a22606222e350fd7f0937168fe7548fb06626ab143cba7611d641693b1447509"),
        gc,
        hexArray([32]u8, "e871b247379522395689182736cb3d1e7b108d6ae934b802223975de8dc3f80b"),
    );
    try expectEqHex("b3e94856e4ac46ce5a92176b7a1d97e1b8c5e4d50aff1bb25c7387b756dafd52", &secrets.joiner_secret);
    try expectEqHex("159dc69117edda2a8d7f01f7b3ee9252a576e38e3524ebf8dbd59efa39ef3332", &secrets.welcome_secret);
    try expectEqHex("a19b19d68dd5b2744bdd38e9576d8b68e7592395dcd9a19f8853d831cbb783bd", &secrets.sender_data_secret);
    try expectEqHex("de53a6bb794b7652cb69589cfae9007a8f6f50347d91821a02c02c94b8d502e9", &secrets.encryption_secret);
    try expectEqHex("37b4777fbfa0bb7b83d5a4e52d1d249000564918b96436704595c36b57c1e366", &secrets.exporter_secret);
    try expectEqHex("1f0124fdbb08c0d72123838e3731ab6953a53d565496f523bb3a4e539c949aac", &secrets.external_secret);
    try expectEqHex("9d8dd78766b9391995f0cd122bff536c01e056ae3c29fbd8dca3a128f1a097ba", &secrets.confirmation_key);
    try expectEqHex("136eed7ac9f27002cbb4bc47d91676341df8c8eaa8349828dd51d22d5ffb3f43", &secrets.membership_key);
    try expectEqHex("99444cb54d7e6d7da939124f5a666bac5a878eb756405a437893914b33353504", &secrets.resumption_psk);
    try expectEqHex("6bb5c0d569550a2c7e1917b0ebeef193b703281fc5eaa3392b3125c8e394f69d", &secrets.epoch_authenticator);
    try expectEqHex("8669c65d78b3f0ffea3d0e5d2205eb799ec39b97dada7624af0ccc3fa65bcd60", &secrets.init_secret);

    var exported: [32]u8 = undefined;
    const context = hexArray([32]u8, "884f1af892ab002f5be4c5d5081ade9e0e6418c6ea7a9a92e90534f19dcef785");
    try mls.mlsExporter(secrets.exporter_secret, "9ba13d54ecdec7cbefcb47b4268d7b1990fabc6d6e67681e167959389d84e4e4", &context, &exported);
    try expectEqHex("fb21b093a965ca191ddc236dd38791d738d37818d8d3861020151dfdd8ee70b0", &exported);
}

test "mls secret tree suite2 eight leaves application ratchet generation 0 and 15" {
    const encryption_secret = hexArray([32]u8, "c8ed1099a48d51abc0d6724b033abb56e01ac1d81f5bbb73ff38a6ecc67f9292");
    const expected_keys = [_][]const u8{
        "9d7dbfa7890d918b2bc7f7caa81ca61a",
        "d8d32fae170c42153ba24c33e6329c71",
        "3164989dfa7b0678ee6b7847efe1b6a8",
        "2d432f256dbd2dc1b04ca26cf70fc434",
        "52929e4c9bfd7a05821dda393bfd3d43",
        "adb493a812361641ef7f2490aafb417f",
        "00d4169a4c87a9dde4da79d47792422e",
        "642cf313aba2f8fd331d7e16d57ed69a",
    };
    const expected_nonces = [_][]const u8{
        "78d3c7c4a51dfdc9a50e38f7",
        "c5c218c6daa4b28318adbfd0",
        "519e8dabbc5725e311ea6ae3",
        "0c91f1ee396e8411107dbdaa",
        "cdec6d7c7bfff1e45f0666bf",
        "8a0ee2abfd98d6f3cfdac2f0",
        "3571a5b6532d1544e0180fe5",
        "504d3f33389ff8bea9e3eff2",
    };
    for (0..8) |leaf| {
        const leaf_secret = try mls.secretTreeLeafSecret(encryption_secret, @intCast(leaf), 8);
        var app_base: [32]u8 = undefined;
        try mls.expandWithLabel(&leaf_secret, "application", "", &app_base);
        const kn = try mls.keyNonceForGenerationPure(&app_base, 0);
        try expectEqHex(expected_keys[leaf], &kn.key);
        try expectEqHex(expected_nonces[leaf], &kn.nonce);
    }
    const leaf3_secret = try mls.secretTreeLeafSecret(encryption_secret, 3, 8);
    var app_base3: [32]u8 = undefined;
    try mls.expandWithLabel(&leaf3_secret, "application", "", &app_base3);
    var ratchet = mls.SenderRatchet.init(app_base3);
    var last = try ratchet.keyNonce(0);
    for (1..16) |generation| {
        last = try ratchet.keyNonce(@intCast(generation));
    }
    try expectEqHex("3455cbe14cb17ad81c3603c94a3c3608", &last.key);
    try expectEqHex("95c44c5d44bfc81333c48ccd", &last.nonce);
}

test "mls key package build parse verify and ref" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const identity = mls.KeyPackageIdentity{
        .init_priv = hexArray([32]u8, "1111111111111111111111111111111111111111111111111111111111111111"),
        .encryption_priv = hexArray([32]u8, "2222222222222222222222222222222222222222222222222222222222222222"),
        .signature_priv = hexArray([32]u8, "3333333333333333333333333333333333333333333333333333333333333333"),
        .user_id = 123456789012345678,
    };
    const kp = try mls.buildKeyPackage(io, allocator, identity);
    defer allocator.free(kp);
    var parsed = try mls.parseKeyPackage(allocator, kp);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u16, 1), parsed.version);
    try std.testing.expectEqual(@as(u16, 2), parsed.cipher_suite_value);
    try std.testing.expectEqual(@as(u16, 1), parsed.leaf.credential_type);
    var id_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &id_bytes, identity.user_id, .big);
    try std.testing.expectEqualSlices(u8, &id_bytes, parsed.leaf.credential_identity);
    try std.testing.expectEqualSlices(u16, &.{1}, parsed.leaf.versions);
    try std.testing.expectEqualSlices(u16, &.{2}, parsed.leaf.cipher_suites);
    try std.testing.expectEqualSlices(u16, &.{1}, parsed.leaf.credentials);
    try std.testing.expectEqual(@as(u8, 1), parsed.leaf.source);
    try std.testing.expectEqual(@as(u64, 0), parsed.leaf.not_before);
    try std.testing.expectEqual(std.math.maxInt(u64), parsed.leaf.not_after);
    try mls.verifyParsedKeyPackage(&parsed, allocator);

    const message = try mls.buildKeyPackageMessage(io, allocator, identity);
    defer allocator.free(message);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, message[0..2], .big));
    try std.testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, message[2..4], .big));
    var parsed_message = try mls.parseKeyPackage(allocator, message[4..]);
    defer parsed_message.deinit();
    try mls.verifyParsedKeyPackage(&parsed_message, allocator);
    const ref = mls.keyPackageRef(message[4..]);
    try std.testing.expectEqual(@as(usize, 32), ref.len);
}

test "mls dave frame roundtrip tamper and ranges" {
    const allocator = std.testing.allocator;
    const base: [32]u8 = @splat(7);
    const frame = [_]u8{ 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80, 0x90, 0xa0 };
    const encrypted = try mls.encryptDaveFrame(allocator, &base, 0, 0x01020304, &frame, &.{});
    defer allocator.free(encrypted);
    try std.testing.expect(mls.isDaveFrame(encrypted));
    const decrypted = try mls.decryptDaveFrame(allocator, &base, 0, encrypted);
    defer allocator.free(decrypted);
    try std.testing.expectEqualSlices(u8, &frame, decrypted);

    var tampered = try allocator.dupe(u8, encrypted);
    defer allocator.free(tampered);
    tampered[0] ^= 0xff;
    try std.testing.expectError(error.AuthenticationFailed, mls.decryptDaveFrame(allocator, &base, 0, tampered));

    const ranges = [_]mls.UnencryptedRange{.{ .offset = 2, .length = 3 }};
    const encrypted2 = try mls.encryptDaveFrame(allocator, &base, 1, 0x02000007, &frame, &ranges);
    defer allocator.free(encrypted2);
    try std.testing.expectEqualSlices(u8, frame[2..5], encrypted2[2..5]);
    const decrypted2 = try mls.decryptDaveFrame(allocator, &base, 1, encrypted2);
    defer allocator.free(decrypted2);
    try std.testing.expectEqualSlices(u8, &frame, decrypted2);

    var tampered2 = try allocator.dupe(u8, encrypted2);
    defer allocator.free(tampered2);
    tampered2[2] ^= 0xff;
    try std.testing.expectError(error.AuthenticationFailed, mls.decryptDaveFrame(allocator, &base, 1, tampered2));
    try std.testing.expectError(error.AuthenticationFailed, mls.decryptDaveFrame(allocator, &base, 0, encrypted2));
}

test "mls varint encoding boundaries" {
    var buf: [8]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    try mls.writeVarint(&stream, 63);
    try std.testing.expectEqualSlices(u8, &.{63}, stream.buffered());
    stream = .fixed(&buf);
    try mls.writeVarint(&stream, 64);
    try std.testing.expectEqualSlices(u8, &.{ 0x40, 0x40 }, stream.buffered());
    var reader = mls.Reader{ .data = &.{ 0x40, 0x40 } };
    try std.testing.expectEqual(@as(u64, 64), try reader.readVarint());
    var bad = mls.Reader{ .data = &.{ 0x00, 0x40 } };
    try std.testing.expectEqual(@as(u64, 0), try bad.readVarint());
    var nonminimal = mls.Reader{ .data = &.{ 0x40, 0x05 } };
    try std.testing.expectError(error.MalformedVarint, nonminimal.readVarint());
}

test "mls passive welcome suite2 process welcome" {
    const allocator = std.testing.allocator;
    const welcome = try hexBytes(allocator, welcome_vector.welcome_hex);
    defer allocator.free(welcome);
    const kp = try hexBytes(allocator, welcome_vector.key_package_hex);
    defer allocator.free(kp);
    const raw_kp = kp[4..];
    const ref = mls.keyPackageRef(raw_kp);
    const init_priv = hexArray([32]u8, welcome_vector.init_priv_hex);
    var processed = try mls.processWelcome(allocator, welcome, ref, init_priv);
    defer processed.deinit();
    try expectEqHex(welcome_vector.expected_epoch_authenticator_hex, &processed.secrets.epoch_authenticator);
    try std.testing.expectEqual(@as(u64, 2), processed.epoch);
    try std.testing.expect(processed.group_id.len > 0);
    try std.testing.expect(processed.ratchet_tree.len > 0);
}

test "voice dave external sender and audio frame roundtrip with replay rejection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var sender = @import("discord-zig").VoiceSession.init(allocator, io);
    defer sender.deinit();
    var receiver = @import("discord-zig").VoiceSession.init(allocator, io);
    defer receiver.deinit();
    try sender.initDave(111111);
    try receiver.initDave(222222);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const ext_key = hexArray([65]u8, "04448971fc06de011d780cf68fd27e2570322d04079f529c3deb48a2015fdd828162c570264e051b5856e8111171fb0341907173aefa665682c2549af982a31483");
    try mls.writeOpaque(&aw.writer, &ext_key);
    try mls.writeU16(&aw.writer, 1);
    try mls.writeOpaque(&aw.writer, "gateway-ext");
    receiver.handleDaveBinary(25, aw.writer.buffered());
    try std.testing.expect(receiver.dave.?.has_external_sender);
    try std.testing.expectEqualSlices(u8, "gateway-ext", receiver.dave.?.external_sender_identity);
    try std.testing.expectEqualSlices(u8, &ext_key, &receiver.dave.?.external_sender_key);

    const exporter_secret = hexArray([32]u8, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    for ([_]*@import("discord-zig").VoiceSession{ &sender, &receiver }) |session| {
        var secrets: mls.EpochSecrets = undefined;
        secrets.joiner_secret = @splat(0);
        secrets.welcome_secret = @splat(0);
        secrets.epoch_secret = @splat(0);
        secrets.init_secret = @splat(0);
        secrets.sender_data_secret = @splat(0);
        secrets.encryption_secret = @splat(0);
        secrets.exporter_secret = exporter_secret;
        secrets.external_secret = @splat(0);
        secrets.confirmation_key = @splat(0);
        secrets.membership_key = @splat(0);
        secrets.resumption_psk = @splat(0);
        secrets.epoch_authenticator = @splat(0);
        session.dave.?.welcome = .{
            .cipher_suite_value = 2,
            .group_id = try allocator.dupe(u8, "group"),
            .epoch = 1,
            .tree_hash = @splat(0),
            .confirmed_transcript_hash = @splat(0),
            .group_context = try allocator.dupe(u8, "ctx"),
            .secrets = secrets,
            .ratchet_tree = try allocator.dupe(u8, "tree"),
            .signer = 0,
            .allocator = allocator,
        };
        try session.dave.?.sender_bases.put(111111, try mls.daveSenderBaseSecret(exporter_secret, 111111));
        try session.dave.?.sender_bases.put(222222, try mls.daveSenderBaseSecret(exporter_secret, 222222));
    }

    const opus = [_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55 };
    const frame = try sender.encryptDaveAudioFrame(allocator, &opus);
    defer allocator.free(frame);
    try std.testing.expect(mls.isDaveFrame(frame));
    var out: [64]u8 = undefined;
    const decrypted = (try receiver.decryptDaveAudioFrame(allocator, frame, &out)).?;
    try std.testing.expectEqualSlices(u8, &opus, decrypted);
    const replay = try receiver.decryptDaveAudioFrame(allocator, frame, &out);
    try std.testing.expect(replay == null);

    var bases_it = receiver.dave.?.sender_bases.iterator();
    while (bases_it.next()) |entry| {
        try receiver.dave.?.prev_sender_bases.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    receiver.dave.?.prev_bases_expires_ms = std.math.maxInt(u64);
    receiver.dave.?.sender_bases.clearRetainingCapacity();
    const frame2 = try sender.encryptDaveAudioFrame(allocator, &opus);
    defer allocator.free(frame2);
    const decrypted2 = (try receiver.decryptDaveAudioFrame(allocator, frame2, &out)).?;
    try std.testing.expectEqualSlices(u8, &opus, decrypted2);

    const vp8_frame = [_]u8{ 0x02, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb };
    const vp8_encrypted = try sender.encryptDaveVp8Frame(allocator, &vp8_frame);
    defer allocator.free(vp8_encrypted);
    try std.testing.expectEqualSlices(u8, vp8_frame[0..10], vp8_encrypted[0..10]);
    var vp8_out: [64]u8 = undefined;
    const vp8_decrypted = (try receiver.decryptDaveAudioFrame(allocator, vp8_encrypted, &vp8_out)).?;
    try std.testing.expectEqualSlices(u8, &vp8_frame, vp8_decrypted);
}

test "mls group state from passive handling commit welcome" {
    const allocator = std.testing.allocator;
    const welcome = try hexBytes(allocator, commit_vector.welcome_hex);
    defer allocator.free(welcome);
    const kp = try hexBytes(allocator, commit_vector.key_package_hex);
    defer allocator.free(kp);
    const identity = mls.KeyPackageIdentity{
        .init_priv = hexArray([32]u8, commit_vector.init_priv_hex),
        .encryption_priv = hexArray([32]u8, commit_vector.encryption_priv_hex),
        .signature_priv = hexArray([32]u8, commit_vector.signature_priv_hex),
        .user_id = 0,
    };
    const ref = mls.keyPackageRef(kp[4..]);
    const psk_id = try hexBytes(allocator, "65787465726e616c2070736b");
    defer allocator.free(psk_id);
    const psk_value = try hexBytes(allocator, "7365637265742070736b206b6579");
    defer allocator.free(psk_value);
    var state = try mls.groupStateFromWelcomeWithPsks(allocator, welcome, ref, identity, &.{.{ .id = psk_id, .value = psk_value }});
    defer state.deinit();
    try expectEqHex(commit_vector.initial_epoch_authenticator_hex, &state.secrets.epoch_authenticator);
    try std.testing.expect(state.my_leaf != null);
    try std.testing.expect(state.nodes.len > 0);
    const computed_hash = try mls.computeStateTreeHash(allocator, state.nodes);
    try std.testing.expectEqualSlices(u8, &state.tree_hash, &computed_hash);
}

test "mls passive handling commit epochs suite2" {
    const allocator = std.testing.allocator;
    const welcome = try hexBytes(allocator, commit_vector.welcome_hex);
    defer allocator.free(welcome);
    const kp = try hexBytes(allocator, commit_vector.key_package_hex);
    defer allocator.free(kp);
    const identity = mls.KeyPackageIdentity{
        .init_priv = hexArray([32]u8, commit_vector.init_priv_hex),
        .encryption_priv = hexArray([32]u8, commit_vector.encryption_priv_hex),
        .signature_priv = hexArray([32]u8, commit_vector.signature_priv_hex),
        .user_id = 0,
    };
    const ref = mls.keyPackageRef(kp[4..]);
    const psk_id = try hexBytes(allocator, "65787465726e616c2070736b");
    defer allocator.free(psk_id);
    const psk_value = try hexBytes(allocator, "7365637265742070736b206b6579");
    defer allocator.free(psk_value);
    var state = try mls.groupStateFromWelcomeWithPsks(allocator, welcome, ref, identity, &.{.{ .id = psk_id, .value = psk_value }});
    defer state.deinit();

    const commit0 = try hexBytes(allocator, commit_vector.commit0_hex);
    defer allocator.free(commit0);
    try mls.processCommit(&state, commit0);
    try expectEqHex(commit_vector.epoch0_authenticator_hex, &state.secrets.epoch_authenticator);

    const commit1 = try hexBytes(allocator, commit_vector.commit1_hex);
    defer allocator.free(commit1);
    try mls.processCommit(&state, commit1);
    try expectEqHex(commit_vector.epoch1_authenticator_hex, &state.secrets.epoch_authenticator);
}

test "mls create commit roundtrip through passive processing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const welcome = try hexBytes(allocator, commit_vector.welcome_hex);
    defer allocator.free(welcome);
    const kp = try hexBytes(allocator, commit_vector.key_package_hex);
    defer allocator.free(kp);
    const identity = mls.KeyPackageIdentity{
        .init_priv = hexArray([32]u8, commit_vector.init_priv_hex),
        .encryption_priv = hexArray([32]u8, commit_vector.encryption_priv_hex),
        .signature_priv = hexArray([32]u8, commit_vector.signature_priv_hex),
        .user_id = 0,
    };
    const ref = mls.keyPackageRef(kp[4..]);
    const psk_id = try hexBytes(allocator, "65787465726e616c2070736b");
    defer allocator.free(psk_id);
    const psk_value = try hexBytes(allocator, "7365637265742070736b206b6579");
    defer allocator.free(psk_value);
    const psks = [_]mls.ExternalPsk{.{ .id = psk_id, .value = psk_value }};
    var committer_state = try mls.groupStateFromWelcomeWithPsks(allocator, welcome, ref, identity, &psks);
    defer committer_state.deinit();
    var passive_state = try mls.groupStateFromWelcomeWithPsks(allocator, welcome, ref, identity, &psks);
    defer passive_state.deinit();

    const created = try mls.createCommit(io, allocator, &passive_state, &.{}, true);
    defer allocator.free(created.commit_message);
    if (created.welcome_message) |welcome_msg| allocator.free(welcome_msg);
    var next_state = created.next_state;
    defer next_state.deinit();
    try std.testing.expectEqual(passive_state.epoch + 1, next_state.epoch);

    const pre_epoch = passive_state.epoch;
    try std.testing.expectEqual(pre_epoch + 1, next_state.epoch);
    const recomputed_hash = try mls.computeStateTreeHash(allocator, next_state.nodes);
    try std.testing.expectEqualSlices(u8, &next_state.tree_hash, &recomputed_hash);
    const parsed_commit = try mls.parsePublicMessage(created.commit_message, 0);
    defer std.heap.page_allocator.free(parsed_commit.authenticated_content);
    try std.testing.expectEqual(@as(u8, 3), parsed_commit.content_type);
    try std.testing.expectEqual(pre_epoch, parsed_commit.epoch);
    _ = &committer_state;
}

fn buildTreekemState(allocator: std.mem.Allocator, my_leaf: u32, include_leaf0: bool, include_leaf1: bool) !mls.GroupState {
    const tree_bytes = try hexBytes(allocator, treekem_vector.ratchet_tree_hex);
    defer allocator.free(tree_bytes);
    var parsed_tree = try mls.parseRatchetTree(allocator, tree_bytes);
    defer parsed_tree.deinit();
    const padded_len = mls.paddedTreeLen(parsed_tree.nodes.len);
    var nodes = try allocator.alloc(mls.TreeNodeState, padded_len);
    errdefer allocator.free(nodes);
    for (nodes) |*node| node.* = .{};
    for (parsed_tree.nodes, 0..) |parsed_node, idx| {
        if (!parsed_node.present) continue;
        var node = &nodes[idx];
        node.present = true;
        node.node_type = parsed_node.node_type;
        node.encryption_key = parsed_node.encryption_key;
        node.signature_key = parsed_node.signature_key;
        if (parsed_node.node_type == 1) {
            var leaf = try mls.parseLeafNode(allocator, parsed_node.raw, 1);
            node.credential_type = leaf.leaf.credential_type;
            node.credential_identity = try allocator.dupe(u8, leaf.leaf.credential_identity);
            node.versions = leaf.leaf.versions;
            leaf.leaf.versions = &.{};
            node.cipher_suites = leaf.leaf.cipher_suites;
            leaf.leaf.cipher_suites = &.{};
            node.cap_extensions = leaf.leaf.extensions;
            leaf.leaf.extensions = &.{};
            node.proposals_cap = leaf.leaf.proposals;
            leaf.leaf.proposals = &.{};
            node.credentials_cap = leaf.leaf.credentials;
            leaf.leaf.credentials = &.{};
            node.leaf_source = leaf.leaf.source;
            node.not_before = leaf.leaf.not_before;
            node.not_after = leaf.leaf.not_after;
            node.parent_hash = try allocator.dupe(u8, leaf.leaf.parent_hash);
            node.extensions_raw = try allocator.dupe(u8, leaf.leaf.extensions_raw);
            node.signature = try allocator.dupe(u8, leaf.leaf.signature);
            leaf.leaf.deinit();
        } else {
            const parent = try mls.parseParentNode(parsed_node.raw, 1);
            node.parent_hash = try allocator.dupe(u8, parent.node.parent_hash);
            const raw_leaves = parent.node.unmerged_leaves_raw;
            node.unmerged_leaves = try allocator.alloc(u32, raw_leaves.len / 4);
            for (node.unmerged_leaves, 0..) |*leaf, li| {
                const b = raw_leaves[li * 4 .. li * 4 + 4];
                leaf.* = (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | b[3];
            }
        }
        node.raw_content = try allocator.dupe(u8, parsed_node.raw[1..]);
    }
    if (include_leaf0) nodes[0].priv = hexArray([32]u8, treekem_vector.leaf0_encryption_priv_hex);
    if (include_leaf1) nodes[2].priv = hexArray([32]u8, treekem_vector.leaf1_encryption_priv_hex);
    const ps = hexArray([32]u8, treekem_vector.leaf0_path_secret0_hex);
    const parent_kp = try mls.nodeKeyPairFromPathSecret(ps);
    nodes[treekem_vector.leaf0_path_secret0_node].priv = parent_kp.secret_key;
    const tree_hash = try mls.computeStateTreeHash(allocator, nodes);
    const group_id = try hexBytes(allocator, treekem_vector.group_id_hex);
    defer allocator.free(group_id);
    const confirmed = hexArray([32]u8, treekem_vector.confirmed_transcript_hash_hex);
    const gc = try mls.encodeGroupContext(allocator, group_id, treekem_vector.epoch_value, tree_hash, confirmed, "");
    defer allocator.free(gc);
    const init_seed: [32]u8 = @splat(1);
    const commit_seed: [32]u8 = @splat(2);
    const zero_psk: [32]u8 = @splat(0);
    const secrets = try mls.deriveEpochSecrets(init_seed, commit_seed, gc, zero_psk);
    const my_sig_priv = if (my_leaf == 0) hexArray([32]u8, treekem_vector.leaf0_signature_priv_hex) else hexArray([32]u8, treekem_vector.leaf1_signature_priv_hex);
    return .{
        .allocator = allocator,
        .group_id = try allocator.dupe(u8, group_id),
        .epoch = treekem_vector.epoch_value,
        .confirmed_transcript_hash = confirmed,
        .interim_transcript_hash = @splat(3),
        .tree_hash = tree_hash,
        .group_context_extensions = try allocator.dupe(u8, ""),
        .nodes = nodes,
        .secrets = secrets,
        .my_leaf = my_leaf,
        .my_signature_priv = my_sig_priv,
        .proposal_cache = std.AutoHashMap([32]u8, []u8).init(allocator),
    };
}

test "mls treekem generated commit processed by other member" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var committer = try buildTreekemState(allocator, 0, true, false);
    defer committer.deinit();
    var passive = try buildTreekemState(allocator, 1, false, true);
    defer passive.deinit();
    const created = try mls.createCommit(io, allocator, &committer, &.{}, true);
    defer allocator.free(created.commit_message);
    if (created.welcome_message) |welcome_msg| allocator.free(welcome_msg);
    var next_state = created.next_state;
    defer next_state.deinit();
    try mls.processCommit(&passive, created.commit_message);
    try std.testing.expectEqualSlices(u8, &next_state.secrets.epoch_authenticator, &passive.secrets.epoch_authenticator);
    try std.testing.expectEqualSlices(u8, &next_state.tree_hash, &passive.tree_hash);
    try std.testing.expectEqualSlices(u8, &next_state.confirmed_transcript_hash, &passive.confirmed_transcript_hash);
    try std.testing.expectEqual(next_state.epoch, passive.epoch);
}

test "voice dave pending commit adoption via op29" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var session = @import("discord-zig").VoiceSession.init(allocator, io);
    defer session.deinit();
    try session.initDave(111111);
    const initial_group = try buildTreekemState(allocator, 0, true, false);
    const created = try mls.createCommit(io, allocator, &initial_group, &.{}, true);
    var created_owned = created;
    session.dave.?.group = initial_group;
    session.dave.?.pending_commit = created_owned.commit_message;
    created_owned.commit_message = "";
    session.dave.?.pending_group = created_owned.next_state;
    if (created_owned.welcome_message) |welcome_msg| allocator.free(welcome_msg);
    const epoch_before = session.dave.?.group.?.epoch;
    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(allocator);
    try payload.appendSlice(allocator, &.{ 0, 7 });
    try payload.appendSlice(allocator, session.dave.?.pending_commit.?);
    session.handleDaveBinary(29, payload.items);
    try std.testing.expectEqual(epoch_before + 1, session.dave.?.group.?.epoch);
    try std.testing.expect(session.dave.?.pending_commit == null);
    try std.testing.expect(session.dave.?.pending_group == null);
}

test "mls treekem psk proposal commit roundtrip" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var committer = try buildTreekemState(allocator, 0, true, false);
    defer committer.deinit();
    var passive = try buildTreekemState(allocator, 1, false, true);
    defer passive.deinit();
    var passive_no_psk = try buildTreekemState(allocator, 1, false, true);
    defer passive_no_psk.deinit();

    const id_raw = try mls.encodeExternalPskId(allocator, "test-psk", @splat(9));
    defer allocator.free(id_raw);
    const body = try mls.encodePskProposalBody(allocator, id_raw);
    defer allocator.free(body);
    const proposal_msg = try mls.createProposal(io, allocator, &committer, body);
    defer allocator.free(proposal_msg);
    _ = try mls.cacheProposal(&committer, proposal_msg);
    _ = try mls.cacheProposal(&passive, proposal_msg);
    _ = try mls.cacheProposal(&passive_no_psk, proposal_msg);

    const external = [_]mls.ExternalPsk{.{ .id = "test-psk", .value = "secret-psk-value" }};
    const created = try mls.createCommitWithPsks(io, allocator, &committer, &.{.{ .message = proposal_msg, .by_ref = true }}, true, &external);
    defer allocator.free(created.commit_message);
    if (created.welcome_message) |welcome_msg| allocator.free(welcome_msg);
    var next_state = created.next_state;
    defer next_state.deinit();

    try std.testing.expectError(error.PskNotFound, mls.processCommit(&passive_no_psk, created.commit_message));
    try mls.processCommitWithPsks(&passive, created.commit_message, &external);
    try std.testing.expectEqualSlices(u8, &next_state.secrets.epoch_authenticator, &passive.secrets.epoch_authenticator);
    try std.testing.expectEqualSlices(u8, &next_state.tree_hash, &passive.tree_hash);
}

test "mls treekem group context extensions proposal roundtrip" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var committer = try buildTreekemState(allocator, 0, true, false);
    defer committer.deinit();
    var passive = try buildTreekemState(allocator, 1, false, true);
    defer passive.deinit();

    var ext_aw: std.Io.Writer.Allocating = .init(allocator);
    defer ext_aw.deinit();
    try mls.writeU16(&ext_aw.writer, 0x1234);
    try mls.writeOpaque(&ext_aw.writer, "hello");
    const ext_content = try allocator.dupe(u8, ext_aw.writer.buffered());
    defer allocator.free(ext_content);
    var body_aw: std.Io.Writer.Allocating = .init(allocator);
    defer body_aw.deinit();
    try mls.writeU16(&body_aw.writer, 7);
    try mls.writeOpaque(&body_aw.writer, ext_content);
    const proposal_msg = try mls.createProposal(io, allocator, &committer, body_aw.writer.buffered());
    defer allocator.free(proposal_msg);
    _ = try mls.cacheProposal(&committer, proposal_msg);
    _ = try mls.cacheProposal(&passive, proposal_msg);
    const created = try mls.createCommit(io, allocator, &committer, &.{.{ .message = proposal_msg, .by_ref = true }}, true);
    defer allocator.free(created.commit_message);
    if (created.welcome_message) |welcome_msg| allocator.free(welcome_msg);
    var next_state = created.next_state;
    defer next_state.deinit();
    try mls.processCommit(&passive, created.commit_message);
    try std.testing.expectEqualSlices(u8, &next_state.secrets.epoch_authenticator, &passive.secrets.epoch_authenticator);
    try std.testing.expectEqualSlices(u8, ext_content, next_state.group_context_extensions);
    try std.testing.expectEqualSlices(u8, ext_content, passive.group_context_extensions);
}

test "mls h264 and av1 unencrypted ranges roundtrip" {
    const allocator = std.testing.allocator;
    const base: [32]u8 = @splat(3);
    const sei_unit = [_]u8{ 0, 0, 0, 1, 0x06, 0xaa, 0xbb };
    const idr_unit = [_]u8{ 0, 0, 0, 1, 0x65, 0x11, 0x22, 0x33, 0x44 };
    var h264_frame = std.ArrayList(u8).empty;
    defer h264_frame.deinit(allocator);
    try h264_frame.appendSlice(allocator, &sei_unit);
    try h264_frame.appendSlice(allocator, &idr_unit);
    const h264_ranges = try mls.h264UnencryptedRanges(allocator, h264_frame.items);
    defer allocator.free(h264_ranges);
    try std.testing.expectEqual(@as(usize, 1), h264_ranges.len);
    try std.testing.expectEqual(@as(u32, 0), h264_ranges[0].offset);
    try std.testing.expectEqual(@as(u32, sei_unit.len), h264_ranges[0].length);
    const h264_enc = try mls.encryptDaveFrame(allocator, &base, 0, 0x01000001, h264_frame.items, h264_ranges);
    defer allocator.free(h264_enc);
    try std.testing.expectEqualSlices(u8, &sei_unit, h264_enc[0..sei_unit.len]);
    const h264_dec = try mls.decryptDaveFrame(allocator, &base, 0, h264_enc);
    defer allocator.free(h264_dec);
    try std.testing.expectEqualSlices(u8, h264_frame.items, h264_dec);

    var av1_frame = std.ArrayList(u8).empty;
    defer av1_frame.deinit(allocator);
    try av1_frame.appendSlice(allocator, &.{ 0x0a, 0x02, 0xaa, 0xbb });
    try av1_frame.appendSlice(allocator, &.{ 0x1a, 0x03, 0x11, 0x22, 0x33 });
    const av1_ranges = try mls.av1UnencryptedRanges(allocator, av1_frame.items);
    defer allocator.free(av1_ranges);
    try std.testing.expectEqual(@as(usize, 2), av1_ranges.len);
    try std.testing.expectEqual(@as(u32, 4), av1_ranges[1].offset);
    try std.testing.expectEqual(@as(u32, 2), av1_ranges[1].length);
    const av1_enc = try mls.encryptDaveFrame(allocator, &base, 0, 0x01000002, av1_frame.items, av1_ranges);
    defer allocator.free(av1_enc);
    try std.testing.expectEqualSlices(u8, av1_frame.items[0..2], av1_enc[0..2]);
    const av1_dec = try mls.decryptDaveFrame(allocator, &base, 0, av1_enc);
    defer allocator.free(av1_dec);
    try std.testing.expectEqualSlices(u8, av1_frame.items, av1_dec);
}

test "mls displayable code and pairwise fingerprint" {
    const allocator = std.testing.allocator;
    const authenticator = hexArray([32]u8, "6bb5c0d569550a2c7e1917b0ebeef193b703281fc5eaa3392b3125c8e394f69d");
    const code = try mls.displayableCode(allocator, &authenticator, 30, 5);
    defer allocator.free(code);
    try std.testing.expectEqualStrings("58880 86133 66750 44464 62129 80643", code);

    const pub_a = hexArray([65]u8, "04448971fc06de011d780cf68fd27e2570322d04079f529c3deb48a2015fdd828162c570264e051b5856e8111171fb0341907173aefa665682c2549af982a31483");
    const pub_b = hexArray([65]u8, "04fe8c19ce0905191ebc298a9245792531f26f0cece2460639e8bc39cb7f706a826a779b4cf969b8a0e539c7f62fb3d30ad6aa8f80e30f1d128aafd68a2ce72ea0");
    const fingerprint = try mls.pairwiseFingerprint(allocator, 123456789012345678, pub_a, 987654321098765432, pub_b);
    try expectEqHex("fabaae138b2d8cfc810ba7b5a47acd2ca6c333b79efc367ca2d11ef24818ada5be1d7b0b042157464ac0c1e1891f37dc90b9f4c66eb0b661bcfe8c18396a007f", &fingerprint);
    const pair_code = try mls.pairwiseVerificationCode(allocator, 987654321098765432, pub_b, 123456789012345678, pub_a);
    defer allocator.free(pair_code);
    try std.testing.expectEqualStrings("31790 80813 39681 63829 79341 26275 89342 29020 70366", pair_code);
}

test "mls sender ratchet sequential generations match pure" {
    const base: [32]u8 = @splat(9);
    var ratchet = mls.SenderRatchet.init(base);
    for (0..20) |generation| {
        const stateful = try ratchet.keyNonce(@intCast(generation));
        const pure = try mls.keyNonceForGenerationPure(&base, @intCast(generation));
        try std.testing.expectEqualSlices(u8, &pure.key, &stateful.key);
        try std.testing.expectEqualSlices(u8, &pure.nonce, &stateful.nonce);
    }
    try std.testing.expectError(error.GenerationErased, ratchet.keyNonce(3));
}
