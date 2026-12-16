const std = @import("std");
const hpke = @import("./hpke.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const P256 = std.crypto.ecc.P256;

pub const cipher_suite: u16 = 2;
pub const protocol_version: u16 = 1;
pub const Nh: usize = 32;
pub const Nk: usize = 16;
pub const Nn: usize = 12;
pub const kem_id: u16 = hpke.p256_kem_id;
pub const ext_ratchet_tree: u16 = 0x0002;
pub const ext_external_senders: u16 = 0x0005;
pub const wire_mls_message: u16 = 0;
pub const wire_public_message: u16 = 1;
pub const wire_private_message: u16 = 2;
pub const wire_welcome: u16 = 3;
pub const wire_group_info: u16 = 4;
pub const wire_key_package: u16 = 5;

pub fn writeVarint(w: *std.Io.Writer, value: u64) !void {
    if (value < 64) {
        try w.writeByte(@intCast(value));
    } else if (value < 16384) {
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, @intCast(value | 0x4000), .big);
        try w.writeAll(&buf);
    } else if (value < 1073741824) {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, @intCast(value | 0x80000000), .big);
        try w.writeAll(&buf);
    } else {
        return error.VarintTooLarge;
    }
}

pub fn writeOpaque(w: *std.Io.Writer, data: []const u8) !void {
    try writeVarint(w, data.len);
    try w.writeAll(data);
}

pub fn writeU16(w: *std.Io.Writer, value: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, value, .big);
    try w.writeAll(&buf);
}

pub fn writeU32(w: *std.Io.Writer, value: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, value, .big);
    try w.writeAll(&buf);
}

pub fn writeU64(w: *std.Io.Writer, value: u64) !void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .big);
    try w.writeAll(&buf);
}

pub fn varintLen(value: u64) usize {
    if (value < 64) return 1;
    if (value < 16384) return 2;
    return 4;
}

pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn remaining(self: *const Reader) usize {
        return self.data.len - self.pos;
    }

    pub fn readByte(self: *Reader) !u8 {
        if (self.pos >= self.data.len) return error.Malformed;
        defer self.pos += 1;
        return self.data[self.pos];
    }

    pub fn readBytes(self: *Reader, len: usize) ![]const u8 {
        if (self.remaining() < len) return error.Malformed;
        defer self.pos += len;
        return self.data[self.pos .. self.pos + len];
    }

    pub fn readU16(self: *Reader) !u16 {
        const b = try self.readBytes(2);
        return std.mem.readInt(u16, b[0..2], .big);
    }

    pub fn readU32(self: *Reader) !u32 {
        const b = try self.readBytes(4);
        return std.mem.readInt(u32, b[0..4], .big);
    }

    pub fn readU64(self: *Reader) !u64 {
        const b = try self.readBytes(8);
        return std.mem.readInt(u64, b[0..8], .big);
    }

    pub fn readVarint(self: *Reader) !u64 {
        const first = try self.readByte();
        const prefix = first >> 6;
        switch (prefix) {
            0 => return first & 0x3f,
            1 => {
                const second = try self.readByte();
                const value: u64 = (@as(u64, first & 0x3f) << 8) | second;
                if (value < 64) return error.MalformedVarint;
                return value;
            },
            2 => {
                const rest = try self.readBytes(3);
                const value: u64 = (@as(u64, first & 0x3f) << 24) | (@as(u64, rest[0]) << 16) | (@as(u64, rest[1]) << 8) | rest[2];
                if (value < 16384) return error.MalformedVarint;
                return value;
            },
            else => return error.MalformedVarint,
        }
    }

    pub fn readOpaque(self: *Reader) ![]const u8 {
        const len = try self.readVarint();
        if (len > self.remaining()) return error.Malformed;
        return self.readBytes(@intCast(len));
    }

    pub fn readU16Vector(self: *Reader, allocator: std.mem.Allocator) ![]u16 {
        const len = try self.readVarint();
        if (len % 2 != 0) return error.Malformed;
        if (len > self.remaining()) return error.Malformed;
        const out = try allocator.alloc(u16, len / 2);
        errdefer allocator.free(out);
        for (out) |*item| {
            item.* = try self.readU16();
        }
        return out;
    }
};

pub fn expandWithLabel(secret: []const u8, label: []const u8, context: []const u8, out: []u8) !void {
    var buf: [512]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    const w = &stream;
    try writeU16(w, @intCast(out.len));
    try writeVarint(w, label.len + 8);
    try w.writeAll("MLS 1.0 ");
    try w.writeAll(label);
    try writeVarint(w, context.len);
    try w.writeAll(context);
    if (secret.len > 32) return error.InvalidSecretLength;
    var prk: [32]u8 = @splat(0);
    @memcpy(prk[0..secret.len], secret);
    HkdfSha256.expand(out, stream.buffered(), prk);
}

pub fn deriveSecret(secret: []const u8, label: []const u8) ![Nh]u8 {
    var out: [Nh]u8 = undefined;
    try expandWithLabel(secret, label, "", &out);
    return out;
}

pub fn deriveTreeSecret(secret: []const u8, label: []const u8, generation: u32, out: []u8) !void {
    var ctx: [4]u8 = undefined;
    std.mem.writeInt(u32, &ctx, generation, .big);
    try expandWithLabel(secret, label, &ctx, out);
}

pub fn extractSecret(salt: []const u8, ikm: []const u8) [Nh]u8 {
    return HkdfSha256.extract(salt, ikm);
}

fn encodeVarintBytes(value: u64, out: *[4]u8) usize {
    if (value < 64) {
        out[0] = @intCast(value);
        return 1;
    }
    if (value < 16384) {
        std.mem.writeInt(u16, out[0..2], @intCast(value | 0x4000), .big);
        return 2;
    }
    std.mem.writeInt(u32, out, @intCast(value | 0x80000000), .big);
    return 4;
}

pub fn refHash(label: []const u8, value: []const u8) [Nh]u8 {
    var hasher = Sha256.init(.{});
    var len_buf: [4]u8 = undefined;
    var n = encodeVarintBytes(label.len, &len_buf);
    hasher.update(len_buf[0..n]);
    hasher.update(label);
    n = encodeVarintBytes(value.len, &len_buf);
    hasher.update(len_buf[0..n]);
    hasher.update(value);
    var out: [Nh]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn keyPackageRef(key_package: []const u8) [Nh]u8 {
    return refHash("MLS 1.0 KeyPackage Reference", key_package);
}

fn signContext(allocator: std.mem.Allocator, label: []const u8, content: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    try writeVarint(w, label.len + 8);
    try w.writeAll("MLS 1.0 ");
    try w.writeAll(label);
    try writeOpaque(w, content);
    return aw.toOwnedSlice();
}

pub fn signWithLabel(io: std.Io, allocator: std.mem.Allocator, priv: [32]u8, label: []const u8, content: []const u8) ![]u8 {
    const msg = try signContext(allocator, label, content);
    defer allocator.free(msg);
    const kp = try Ecdsa.KeyPair.fromSecretKey(.{ .bytes = priv });
    var noise: [Ecdsa.noise_length]u8 = undefined;
    io.random(&noise);
    const sig = kp.sign(msg, noise) catch return error.SigningFailed;
    var buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const der = sig.toDer(&buf);
    return allocator.dupe(u8, der);
}

pub fn verifyWithLabel(public_key_bytes: [65]u8, label: []const u8, content: []const u8, signature_der: []const u8, allocator: std.mem.Allocator) !void {
    const msg = try signContext(allocator, label, content);
    defer allocator.free(msg);
    const sig = Ecdsa.Signature.fromDer(signature_der) catch return error.InvalidSignature;
    const public_key = Ecdsa.PublicKey.fromSec1(&public_key_bytes) catch return error.InvalidPublicKey;
    sig.verify(msg, public_key) catch return error.InvalidSignature;
}

fn encryptContext(allocator: std.mem.Allocator, label: []const u8, context: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    try writeVarint(w, label.len + 8);
    try w.writeAll("MLS 1.0 ");
    try w.writeAll(label);
    try writeOpaque(w, context);
    return aw.toOwnedSlice();
}

pub const HpkeCiphertext = struct {
    kem_output: [65]u8,
    ciphertext: []u8,
};

pub fn encryptWithLabel(io: std.Io, allocator: std.mem.Allocator, pub_key: [65]u8, label: []const u8, context: []const u8, plaintext: []const u8) !HpkeCiphertext {
    const info = try encryptContext(allocator, label, context);
    defer allocator.free(info);
    const setup = try hpke.setupBaseSP256(io, pub_key, info);
    var ctx = setup.context;
    const ct = try ctx.seal(allocator, plaintext, "");
    return .{ .kem_output = setup.enc, .ciphertext = ct };
}

pub fn decryptWithLabel(allocator: std.mem.Allocator, priv: [32]u8, label: []const u8, context: []const u8, kem_output: [65]u8, ciphertext: []const u8) ![]u8 {
    const info = try encryptContext(allocator, label, context);
    defer allocator.free(info);
    var ctx = try hpke.setupBaseRP256(kem_output, priv, info);
    return ctx.open(allocator, ciphertext, "");
}

pub const EpochSecrets = struct {
    joiner_secret: [Nh]u8,
    welcome_secret: [Nh]u8,
    epoch_secret: [Nh]u8,
    init_secret: [Nh]u8,
    sender_data_secret: [Nh]u8,
    encryption_secret: [Nh]u8,
    exporter_secret: [Nh]u8,
    external_secret: [Nh]u8,
    confirmation_key: [Nh]u8,
    membership_key: [Nh]u8,
    resumption_psk: [Nh]u8,
    epoch_authenticator: [Nh]u8,
};

fn fillEpochSecrets(secrets: *EpochSecrets, epoch_secret: [Nh]u8) !void {
    secrets.epoch_secret = epoch_secret;
    secrets.init_secret = try deriveSecret(&epoch_secret, "init");
    secrets.sender_data_secret = try deriveSecret(&epoch_secret, "sender data");
    secrets.encryption_secret = try deriveSecret(&epoch_secret, "encryption");
    secrets.exporter_secret = try deriveSecret(&epoch_secret, "exporter");
    secrets.external_secret = try deriveSecret(&epoch_secret, "external");
    secrets.confirmation_key = try deriveSecret(&epoch_secret, "confirm");
    secrets.membership_key = try deriveSecret(&epoch_secret, "membership");
    secrets.resumption_psk = try deriveSecret(&epoch_secret, "resumption");
    secrets.epoch_authenticator = try deriveSecret(&epoch_secret, "authentication");
}

pub fn deriveEpochSecretsFromJoiner(joiner_secret: [Nh]u8, group_context: []const u8, psk_secret: [Nh]u8) !EpochSecrets {
    const member = extractSecret(&joiner_secret, &psk_secret);
    var secrets: EpochSecrets = undefined;
    secrets.joiner_secret = joiner_secret;
    secrets.welcome_secret = try deriveSecret(&member, "welcome");
    var epoch_secret: [Nh]u8 = undefined;
    try expandWithLabel(&member, "epoch", group_context, &epoch_secret);
    try fillEpochSecrets(&secrets, epoch_secret);
    return secrets;
}

pub fn deriveEpochSecrets(init_secret_prev: [Nh]u8, commit_secret: [Nh]u8, group_context: []const u8, psk_secret: [Nh]u8) !EpochSecrets {
    const base = extractSecret(&init_secret_prev, &commit_secret);
    var joiner_secret: [Nh]u8 = undefined;
    try expandWithLabel(&base, "joiner", group_context, &joiner_secret);
    return deriveEpochSecretsFromJoiner(joiner_secret, group_context, psk_secret);
}

pub fn mlsExporter(exporter_secret: [Nh]u8, label: []const u8, context: []const u8, out: []u8) !void {
    const derived = try deriveSecret(&exporter_secret, label);
    var context_hash: [Nh]u8 = undefined;
    Sha256.hash(context, &context_hash, .{});
    try expandWithLabel(&derived, "exported", &context_hash, out);
}

pub fn log2Floor(x: u32) u32 {
    if (x == 0) return 0;
    return 31 - @clz(x);
}

pub fn nodeLevel(x: u32) u32 {
    if (x & 1 == 0) return 0;
    var k: u32 = 0;
    while (((x >> @intCast(k)) & 1) == 1) : (k += 1) {}
    return k;
}

pub fn nodeWidth(leaf_count: u32) u32 {
    if (leaf_count == 0) return 0;
    return 2 * (leaf_count - 1) + 1;
}

pub fn treeRoot(leaf_count: u32) u32 {
    const w = nodeWidth(leaf_count);
    if (w == 0) return 0;
    return (@as(u32, 1) << @intCast(log2Floor(w))) - 1;
}

pub fn treeLeft(x: u32) u32 {
    const k = nodeLevel(x);
    return x ^ (@as(u32, 1) << @intCast(k - 1));
}

pub fn treeRight(x: u32) u32 {
    const k = nodeLevel(x);
    return x ^ (@as(u32, 3) << @intCast(k - 1));
}

pub fn treeParent(x: u32, leaf_count: u32) u32 {
    if (x == treeRoot(leaf_count)) return x;
    const k = nodeLevel(x);
    const b = (x >> @intCast(k + 1)) & 1;
    return (x | (@as(u32, 1) << @intCast(k))) ^ (b << @intCast(k + 1));
}

pub fn secretTreeLeafSecret(encryption_secret: [Nh]u8, leaf_index: u32, leaf_count: u32) ![Nh]u8 {
    if (leaf_count == 0 or leaf_index >= leaf_count) return error.InvalidLeafIndex;
    var secret = encryption_secret;
    var node = leaf_index * 2;
    const root = treeRoot(leaf_count);
    var steps: [64]bool = undefined;
    var step_count: usize = 0;
    while (node != root) {
        const p = treeParent(node, leaf_count);
        steps[step_count] = node == treeRight(p);
        step_count += 1;
        node = p;
        if (step_count >= steps.len) return error.TreeTooDeep;
    }
    var i: usize = step_count;
    while (i > 0) {
        i -= 1;
        const word: []const u8 = if (steps[i]) "right" else "left";
        const next = try expandSecretWithLabel(&secret, "tree", word);
        secret = next;
    }
    return secret;
}

fn expandSecretWithLabel(secret: *const [Nh]u8, label: []const u8, context: []const u8) ![Nh]u8 {
    var out: [Nh]u8 = undefined;
    try expandWithLabel(secret, label, context, &out);
    return out;
}

pub const RatchetKeyNonce = struct {
    key: [Nk]u8,
    nonce: [Nn]u8,
};

pub fn ratchetKeyNonce(secret: *const [Nh]u8, generation: u32) !RatchetKeyNonce {
    var out: RatchetKeyNonce = undefined;
    try deriveTreeSecret(secret, "key", generation, &out.key);
    try deriveTreeSecret(secret, "nonce", generation, &out.nonce);
    return out;
}

pub fn ratchetNextSecret(secret: *const [Nh]u8, generation: u32) ![Nh]u8 {
    var out: [Nh]u8 = undefined;
    try deriveTreeSecret(secret, "secret", generation, &out);
    return out;
}

pub const SenderRatchet = struct {
    base_secret: [Nh]u8,
    secret: [Nh]u8,
    generation: u32 = 0,
    last_key_nonce: ?RatchetKeyNonce = null,
    last_generation: u32 = 0,

    pub fn init(base_secret: [Nh]u8) SenderRatchet {
        return .{ .base_secret = base_secret, .secret = base_secret };
    }

    pub fn reset(self: *SenderRatchet, base_secret: [Nh]u8) void {
        self.* = init(base_secret);
    }

    fn advanceTo(self: *SenderRatchet, generation: u32) !void {
        while (self.generation < generation) {
            self.secret = try ratchetNextSecret(&self.secret, self.generation);
            self.generation += 1;
        }
    }

    pub fn keyNonce(self: *SenderRatchet, generation: u32) !RatchetKeyNonce {
        if (generation < self.generation) return error.GenerationErased;
        if (self.last_key_nonce) |cached| {
            if (self.last_generation == generation) return cached;
        }
        try self.advanceTo(generation);
        const kn = try ratchetKeyNonce(&self.secret, generation);
        self.last_key_nonce = kn;
        self.last_generation = generation;
        return kn;
    }

    pub fn nextKeyNonce(self: *SenderRatchet) !RatchetKeyNonce {
        return self.keyNonce(self.generation);
    }

    pub fn advance(self: *SenderRatchet) !void {
        self.secret = try ratchetNextSecret(&self.secret, self.generation);
        self.generation += 1;
        self.last_key_nonce = null;
    }
};

pub fn keyNonceForGenerationPure(base_secret: []const u8, generation: u32) !RatchetKeyNonce {
    var secret_buf: [Nh]u8 = @splat(0);
    if (base_secret.len > Nh) return error.InvalidSecretLength;
    @memcpy(secret_buf[0..base_secret.len], base_secret);
    var g: u32 = 0;
    while (g < generation) : (g += 1) {
        secret_buf = try ratchetNextSecret(&secret_buf, g);
    }
    return ratchetKeyNonce(&secret_buf, generation);
}

pub const UnencryptedRange = struct {
    offset: u32,
    length: u32,
};

pub fn encodeUleb128(value: u64, out: []u8) usize {
    var v = value;
    var i: usize = 0;
    while (v >= 0x80) {
        out[i] = @intCast(0x80 | (v & 0x7f));
        v >>= 7;
        i += 1;
    }
    out[i] = @intCast(v);
    return i + 1;
}

pub fn decodeUleb128(data: []const u8, pos: usize) !struct { value: u64, len: usize } {
    var result: u64 = 0;
    var shift: u32 = 0;
    var i: usize = pos;
    while (i < data.len and i - pos < 10 and shift < 64) : (i += 1) {
        const byte = data[i];
        result |= @as(u64, byte & 0x7f) << @intCast(shift);
        if (byte & 0x80 == 0) {
            return .{ .value = result, .len = i - pos + 1 };
        }
        shift += 7;
    }
    return error.MalformedUleb128;
}

pub fn daveSenderBaseSecret(exporter_secret: [Nh]u8, user_id: u64) ![16]u8 {
    var ctx: [8]u8 = undefined;
    std.mem.writeInt(u64, &ctx, user_id, .little);
    var out: [16]u8 = undefined;
    try mlsExporter(exporter_secret, "Discord Secure Frames v0", &ctx, &out);
    return out;
}

const DaveFooter = struct {
    interleaved_len: usize,
    tag: [8]u8,
    nonce: u32,
    ranges: []UnencryptedRange,
};

fn parseDaveFooter(allocator: std.mem.Allocator, frame: []const u8) !DaveFooter {
    if (frame.len < 12) return error.InvalidDaveFrame;
    if (frame[frame.len - 2] != 0xfa or frame[frame.len - 1] != 0xfa) return error.InvalidDaveFrame;
    const suppl_size: usize = frame[frame.len - 3];
    if (suppl_size < 12 or suppl_size >= frame.len) return error.InvalidDaveFrame;
    const suppl_start = frame.len - suppl_size;
    var pos = suppl_start;
    if (pos + 8 > frame.len - 3) return error.InvalidDaveFrame;
    var tag: [8]u8 = undefined;
    @memcpy(&tag, frame[pos .. pos + 8]);
    pos += 8;
    const nonce_dec = try decodeUleb128(frame, pos);
    const nonce: u32 = @intCast(nonce_dec.value);
    pos += nonce_dec.len;
    var ranges = std.ArrayList(UnencryptedRange).empty;
    errdefer ranges.deinit(allocator);
    var prev_end: u64 = 0;
    var first = true;
    while (pos < frame.len - 3) {
        const off_dec = try decodeUleb128(frame, pos);
        pos += off_dec.len;
        if (pos >= frame.len - 2) return error.InvalidDaveFrame;
        const len_dec = try decodeUleb128(frame, pos);
        pos += len_dec.len;
        const offset = off_dec.value;
        const length = len_dec.value;
        if (length == 0) return error.InvalidDaveFrame;
        if (offset + length > suppl_start) return error.InvalidDaveFrame;
        if (!first and offset < prev_end) return error.InvalidDaveFrame;
        first = false;
        prev_end = offset + length;
        try ranges.append(allocator, .{ .offset = @intCast(offset), .length = @intCast(length) });
    }
    if (pos != frame.len - 3) return error.InvalidDaveFrame;
    return .{ .interleaved_len = suppl_start, .tag = tag, .nonce = nonce, .ranges = try ranges.toOwnedSlice(allocator) };
}

pub fn isDaveFrame(frame: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const footer = parseDaveFooter(arena.allocator(), frame) catch return false;
    _ = footer;
    return true;
}

pub fn vp8UnencryptedRange(frame: []const u8) ?UnencryptedRange {
    if (frame.len == 0) return null;
    const is_keyframe = (frame[0] & 1) == 0;
    if (is_keyframe) {
        return .{ .offset = 0, .length = @intCast(@min(frame.len, 10)) };
    }
    return .{ .offset = 0, .length = 1 };
}

fn findStartCode(data: []const u8, from: usize) ?struct { sc_start: usize, header_start: usize } {
    var i = from;
    while (i + 3 <= data.len) {
        if (data[i] == 0 and data[i + 1] == 0 and data[i + 2] == 1) {
            return .{ .sc_start = i, .header_start = i + 3 };
        }
        if (i + 4 <= data.len and data[i] == 0 and data[i + 1] == 0 and data[i + 2] == 0 and data[i + 3] == 1) {
            return .{ .sc_start = i, .header_start = i + 4 };
        }
        i += 1;
    }
    return null;
}

pub fn h264UnencryptedRanges(allocator: std.mem.Allocator, frame: []const u8) ![]UnencryptedRange {
    var ranges = std.ArrayList(UnencryptedRange).empty;
    errdefer ranges.deinit(allocator);
    var search_from: usize = 0;
    while (findStartCode(frame, search_from)) |sc| {
        const next = findStartCode(frame, sc.header_start);
        const unit_end = if (next) |n| n.sc_start else frame.len;
        if (sc.header_start >= unit_end or sc.header_start >= frame.len) {
            search_from = sc.header_start;
            continue;
        }
        const nal_type = frame[sc.header_start] & 0x1f;
        const is_vcl = nal_type == 1 or nal_type == 2 or nal_type == 3 or nal_type == 4 or nal_type == 5 or nal_type == 19;
        if (nal_type == 28) {
            const keep = @min(unit_end, sc.header_start + 2);
            try ranges.append(allocator, .{ .offset = @intCast(sc.sc_start), .length = @intCast(keep - sc.sc_start) });
        } else if (!is_vcl) {
            try ranges.append(allocator, .{ .offset = @intCast(sc.sc_start), .length = @intCast(unit_end - sc.sc_start) });
        }
        search_from = if (next) |n| n.sc_start else frame.len;
        if (next == null) break;
    }
    return ranges.toOwnedSlice(allocator);
}

pub fn av1UnencryptedRanges(allocator: std.mem.Allocator, frame: []const u8) ![]UnencryptedRange {
    var ranges = std.ArrayList(UnencryptedRange).empty;
    errdefer ranges.deinit(allocator);
    var pos: usize = 0;
    while (pos < frame.len) {
        const obu_start = pos;
        const header = frame[pos];
        pos += 1;
        const has_extension = (header >> 2) & 1 == 1;
        const has_size = (header >> 1) & 1 == 1;
        if (has_extension) pos += 1;
        var payload_len: usize = 0;
        if (has_size) {
            var shift: u6 = 0;
            var size: u64 = 0;
            var complete = false;
            while (pos < frame.len and pos - obu_start < 12) {
                const byte = frame[pos];
                pos += 1;
                size |= @as(u64, byte & 0x7f) << shift;
                shift += 7;
                if (byte & 0x80 == 0) {
                    complete = true;
                    break;
                }
            }
            if (!complete) return error.InvalidAv1Frame;
            payload_len = @intCast(size);
        } else {
            payload_len = frame.len - pos;
        }
        if (payload_len > frame.len - pos) return error.InvalidAv1Frame;
        try ranges.append(allocator, .{ .offset = @intCast(obu_start), .length = @intCast(pos - obu_start) });
        pos += payload_len;
    }
    return ranges.toOwnedSlice(allocator);
}

pub fn daveGenerationFromNonce(nonce: u32) u8 {
    return @intCast(nonce >> 24);
}

pub fn daveFrameNonce(frame: []const u8) !u32 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const footer = try parseDaveFooter(arena.allocator(), frame);
    return footer.nonce;
}

fn validateRanges(frame_len: usize, ranges: []const UnencryptedRange) !void {
    var prev_end: usize = 0;
    for (ranges, 0..) |range, idx| {
        const end = @as(usize, range.offset) + range.length;
        if (range.length == 0 or end > frame_len) return error.InvalidRange;
        if (idx > 0 and range.offset < prev_end) return error.InvalidRange;
        prev_end = end;
    }
}

pub fn encryptDaveFrame(allocator: std.mem.Allocator, base_secret: []const u8, generation: u32, nonce: u32, frame: []const u8, ranges: []const UnencryptedRange) ![]u8 {
    try validateRanges(frame.len, ranges);
    const plain_len = frame.len - blk2: {
        var total: usize = 0;
        for (ranges) |r| total += r.length;
        break :blk2 total;
    };
    var plaintext = try allocator.alloc(u8, plain_len);
    defer allocator.free(plaintext);
    var aad = try allocator.alloc(u8, frame.len - plain_len);
    defer allocator.free(aad);
    var ppos: usize = 0;
    var apos: usize = 0;
    var cursor: usize = 0;
    for (ranges) |range| {
        const off: usize = range.offset;
        const len: usize = range.length;
        @memcpy(plaintext[ppos .. ppos + (off - cursor)], frame[cursor..off]);
        ppos += off - cursor;
        @memcpy(aad[apos .. apos + len], frame[off .. off + len]);
        apos += len;
        cursor = off + len;
    }
    @memcpy(plaintext[ppos..], frame[cursor..]);
    const kn = try keyNonceForGenerationPure(base_secret, generation);
    var full_nonce: [12]u8 = @splat(0);
    std.mem.writeInt(u32, full_nonce[8..12], nonce, .big);
    var tag: [16]u8 = undefined;
    const enc_len = plaintext.len;
    var interleaved = try allocator.dupe(u8, frame);
    defer allocator.free(interleaved);
    var ciphertext = try allocator.alloc(u8, enc_len);
    defer allocator.free(ciphertext);
    Aes128Gcm.encrypt(ciphertext, &tag, plaintext, aad, full_nonce, kn.key);
    ppos = 0;
    cursor = 0;
    for (ranges) |range| {
        const off: usize = range.offset;
        const len: usize = range.length;
        @memcpy(interleaved[cursor..off], ciphertext[ppos .. ppos + (off - cursor)]);
        ppos += off - cursor;
        cursor = off + len;
    }
    @memcpy(interleaved[cursor..], ciphertext[ppos..]);
    var nonce_buf: [10]u8 = undefined;
    const nonce_len = encodeUleb128(nonce, &nonce_buf);
    var ranges_buf: [256]u8 = undefined;
    var ranges_pos: usize = 0;
    for (ranges) |range| {
        if (ranges_pos + 20 > ranges_buf.len) return error.TooManyRanges;
        ranges_pos += encodeUleb128(range.offset, ranges_buf[ranges_pos..]);
        ranges_pos += encodeUleb128(range.length, ranges_buf[ranges_pos..]);
    }
    const suppl_size = 8 + nonce_len + ranges_pos + 1 + 2;
    if (suppl_size > 255) return error.SupplementTooLarge;
    const out = try allocator.alloc(u8, interleaved.len + suppl_size);
    errdefer allocator.free(out);
    @memcpy(out[0..interleaved.len], interleaved);
    var pos = interleaved.len;
    @memcpy(out[pos .. pos + 8], tag[0..8]);
    pos += 8;
    @memcpy(out[pos .. pos + nonce_len], nonce_buf[0..nonce_len]);
    pos += nonce_len;
    @memcpy(out[pos .. pos + ranges_pos], ranges_buf[0..ranges_pos]);
    pos += ranges_pos;
    out[pos] = @intCast(suppl_size);
    out[pos + 1] = 0xfa;
    out[pos + 2] = 0xfa;
    return out;
}

fn gcmTag(key: [16]u8, nonce: [12]u8, aad: []const u8, ciphertext: []const u8) [16]u8 {
    const Ghash = std.crypto.onetimeauth.Ghash;
    const aes = std.crypto.core.aes.Aes128.initEnc(key);
    var h: [16]u8 = undefined;
    aes.encrypt(&h, &@splat(0));
    var t: [16]u8 = undefined;
    var j: [16]u8 = undefined;
    j[0..12].* = nonce;
    std.mem.writeInt(u32, j[12..16], 1, .big);
    aes.encrypt(&t, &j);
    const block_count = @divCeil(aad.len, Ghash.block_length) + @divCeil(ciphertext.len, Ghash.block_length) + 1;
    var mac = Ghash.initForBlockCount(&h, block_count);
    mac.update(aad);
    mac.pad();
    mac.update(ciphertext);
    mac.pad();
    var final_block = h;
    std.mem.writeInt(u64, final_block[0..8], @as(u64, @intCast(aad.len)) * 8, .big);
    std.mem.writeInt(u64, final_block[8..16], @as(u64, @intCast(ciphertext.len)) * 8, .big);
    mac.update(&final_block);
    var computed: [16]u8 = undefined;
    mac.final(&computed);
    for (t, 0..) |x, i| computed[i] ^= x;
    return computed;
}

pub fn decryptDaveFrame(allocator: std.mem.Allocator, base_secret: []const u8, generation: u32, frame: []const u8) ![]u8 {
    const footer = try parseDaveFooter(allocator, frame);
    defer allocator.free(footer.ranges);
    const interleaved = frame[0..footer.interleaved_len];
    try validateRanges(interleaved.len, footer.ranges);
    var aad_len: usize = 0;
    for (footer.ranges) |r| aad_len += r.length;
    const enc_len = interleaved.len - aad_len;
    var aad = try allocator.alloc(u8, aad_len);
    defer allocator.free(aad);
    var ciphertext = try allocator.alloc(u8, enc_len);
    defer allocator.free(ciphertext);
    var apos: usize = 0;
    var cpos: usize = 0;
    var cursor: usize = 0;
    for (footer.ranges) |range| {
        const off: usize = range.offset;
        const len: usize = range.length;
        @memcpy(ciphertext[cpos .. cpos + (off - cursor)], interleaved[cursor..off]);
        cpos += off - cursor;
        @memcpy(aad[apos .. apos + len], interleaved[off .. off + len]);
        apos += len;
        cursor = off + len;
    }
    @memcpy(ciphertext[cpos..], interleaved[cursor..]);
    const kn = try keyNonceForGenerationPure(base_secret, generation);
    var full_nonce: [12]u8 = @splat(0);
    std.mem.writeInt(u32, full_nonce[8..12], footer.nonce, .big);
    var plaintext = try allocator.alloc(u8, enc_len);
    defer allocator.free(plaintext);
    const computed_tag = gcmTag(kn.key, full_nonce, aad, ciphertext);
    if (!std.mem.eql(u8, computed_tag[0..8], &footer.tag)) return error.AuthenticationFailed;
    try Aes128Gcm.decrypt(plaintext, ciphertext, computed_tag, aad, full_nonce, kn.key);
    const out = try allocator.dupe(u8, interleaved);
    errdefer allocator.free(out);
    var ppos: usize = 0;
    cursor = 0;
    for (footer.ranges) |range| {
        const off: usize = range.offset;
        const len: usize = range.length;
        @memcpy(out[cursor..off], plaintext[ppos .. ppos + (off - cursor)]);
        ppos += off - cursor;
        cursor = off + len;
    }
    @memcpy(out[cursor..], plaintext[ppos..]);
    return out;
}

pub const KeyPackageIdentity = struct {
    init_priv: [32]u8,
    encryption_priv: [32]u8,
    signature_priv: [32]u8,
    user_id: u64,
};

fn randomScalar(io: std.Io) [32]u8 {
    while (true) {
        var buf: [32]u8 = undefined;
        io.random(&buf);
        const scalar = P256.scalar.Scalar.fromBytes(buf, .big) catch continue;
        if (scalar.isZero()) continue;
        return buf;
    }
}

pub fn generateKeyPackageIdentity(io: std.Io, user_id: u64) KeyPackageIdentity {
    return .{
        .init_priv = randomScalar(io),
        .encryption_priv = randomScalar(io),
        .signature_priv = randomScalar(io),
        .user_id = user_id,
    };
}

fn writeU16Vector(w: *std.Io.Writer, values: []const u16) !void {
    var scratch: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer scratch.deinit();
    for (values) |v| try writeU16(&scratch.writer, v);
    try writeOpaque(w, scratch.writer.buffered());
}

fn writeLeafNodeBody(w: *std.Io.Writer, encryption_key: [65]u8, signature_key: [65]u8, user_id: u64) !void {
    try writeOpaque(w, &encryption_key);
    try writeOpaque(w, &signature_key);
    try writeU16(w, 1);
    var id_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &id_bytes, user_id, .big);
    try writeOpaque(w, &id_bytes);
    try writeU16Vector(w, &.{1});
    try writeU16Vector(w, &.{cipher_suite});
    try writeU16Vector(w, &.{});
    try writeU16Vector(w, &.{});
    try writeU16Vector(w, &.{1});
    try w.writeByte(1);
    try writeU64(w, 0);
    try writeU64(w, std.math.maxInt(u64));
    try writeVarint(w, 0);
}

pub fn buildLeafNode(io: std.Io, allocator: std.mem.Allocator, encryption_priv: [32]u8, signature_priv: [32]u8, user_id: u64) ![]u8 {
    const encryption_key = try hpke.p256PublicKey(encryption_priv);
    const signature_key = try hpke.p256PublicKey(signature_priv);
    var tbs_aw: std.Io.Writer.Allocating = .init(allocator);
    defer tbs_aw.deinit();
    try writeLeafNodeBody(&tbs_aw.writer, encryption_key, signature_key, user_id);
    const signature = try signWithLabel(io, allocator, signature_priv, "LeafNodeTBS", tbs_aw.writer.buffered());
    defer allocator.free(signature);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try aw.writer.writeAll(tbs_aw.writer.buffered());
    try writeOpaque(&aw.writer, signature);
    return aw.toOwnedSlice();
}

pub fn buildKeyPackage(io: std.Io, allocator: std.mem.Allocator, identity: KeyPackageIdentity) ![]u8 {
    const init_key = try hpke.p256PublicKey(identity.init_priv);
    const leaf = try buildLeafNode(io, allocator, identity.encryption_priv, identity.signature_priv, identity.user_id);
    defer allocator.free(leaf);
    var tbs_aw: std.Io.Writer.Allocating = .init(allocator);
    defer tbs_aw.deinit();
    const w = &tbs_aw.writer;
    try writeU16(w, protocol_version);
    try writeU16(w, cipher_suite);
    try writeOpaque(w, &init_key);
    try w.writeAll(leaf);
    try writeVarint(w, 0);
    const signature = try signWithLabel(io, allocator, identity.signature_priv, "KeyPackageTBS", tbs_aw.writer.buffered());
    defer allocator.free(signature);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try aw.writer.writeAll(tbs_aw.writer.buffered());
    try writeOpaque(&aw.writer, signature);
    return aw.toOwnedSlice();
}

pub fn buildKeyPackageMessage(io: std.Io, allocator: std.mem.Allocator, identity: KeyPackageIdentity) ![]u8 {
    const kp = try buildKeyPackage(io, allocator, identity);
    defer allocator.free(kp);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeU16(&aw.writer, protocol_version);
    try writeU16(&aw.writer, wire_key_package);
    try aw.writer.writeAll(kp);
    return aw.toOwnedSlice();
}

pub const ParsedLeafNode = struct {
    encryption_key: [65]u8,
    signature_key: [65]u8,
    credential_type: u16,
    credential_identity: []const u8,
    versions: []u16,
    cipher_suites: []u16,
    extensions: []u16,
    proposals: []u16,
    credentials: []u16,
    source: u8,
    not_before: u64 = 0,
    not_after: u64 = 0,
    parent_hash: []const u8 = "",
    extensions_raw: []const u8,
    signature: []const u8,
    raw_tbs: []const u8,
    raw: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ParsedLeafNode) void {
        self.allocator.free(self.versions);
        self.allocator.free(self.cipher_suites);
        self.allocator.free(self.extensions);
        self.allocator.free(self.proposals);
        self.allocator.free(self.credentials);
    }
};

fn readFixed65(r: *Reader) ![65]u8 {
    const bytes = try r.readOpaque();
    if (bytes.len != 65) return error.Malformed;
    var out: [65]u8 = undefined;
    @memcpy(&out, bytes);
    _ = P256.fromSec1(&out) catch return error.InvalidPublicKey;
    return out;
}

pub fn parseLeafNode(allocator: std.mem.Allocator, data: []const u8, start_pos: usize) !struct { leaf: ParsedLeafNode, end_pos: usize } {
    var r = Reader{ .data = data, .pos = start_pos };
    const encryption_key = try readFixed65(&r);
    const signature_key = try readFixed65(&r);
    const credential_type = try r.readU16();
    const credential_identity = try r.readOpaque();
    const versions = try r.readU16Vector(allocator);
    errdefer allocator.free(versions);
    const cipher_suites = try r.readU16Vector(allocator);
    errdefer allocator.free(cipher_suites);
    const extensions = try r.readU16Vector(allocator);
    errdefer allocator.free(extensions);
    const proposals = try r.readU16Vector(allocator);
    errdefer allocator.free(proposals);
    const credentials = try r.readU16Vector(allocator);
    errdefer allocator.free(credentials);
    const source = try r.readByte();
    var not_before: u64 = 0;
    var not_after: u64 = 0;
    var parent_hash: []const u8 = "";
    switch (source) {
        1 => {
            not_before = try r.readU64();
            not_after = try r.readU64();
        },
        2 => {},
        3 => {
            parent_hash = try r.readOpaque();
        },
        else => return error.InvalidLeafSource,
    }
    const ext_len = try r.readVarint();
    if (ext_len > r.remaining()) return error.Malformed;
    const extensions_raw = try r.readBytes(@intCast(ext_len));
    const tbs_end = r.pos;
    const signature = try r.readOpaque();
    return .{
        .leaf = .{
            .encryption_key = encryption_key,
            .signature_key = signature_key,
            .credential_type = credential_type,
            .credential_identity = credential_identity,
            .versions = versions,
            .cipher_suites = cipher_suites,
            .extensions = extensions,
            .proposals = proposals,
            .credentials = credentials,
            .source = source,
            .not_before = not_before,
            .not_after = not_after,
            .parent_hash = parent_hash,
            .extensions_raw = extensions_raw,
            .signature = signature,
            .raw_tbs = data[start_pos..tbs_end],
            .raw = data[start_pos..r.pos],
            .allocator = allocator,
        },
        .end_pos = r.pos,
    };
}

pub const ParsedKeyPackage = struct {
    version: u16,
    cipher_suite_value: u16,
    init_key: [65]u8,
    leaf: ParsedLeafNode,
    extensions_raw: []const u8,
    signature: []const u8,
    raw_tbs: []const u8,
    raw: []const u8,

    pub fn deinit(self: *ParsedKeyPackage) void {
        self.leaf.deinit();
    }
};

pub fn parseKeyPackageFromReader(allocator: std.mem.Allocator, r: *Reader) !ParsedKeyPackage {
    const start = r.pos;
    const data = r.data;
    const version = try r.readU16();
    const cipher_suite_value = try r.readU16();
    const init_key = try readFixed65(r);
    const leaf_start = r.pos;
    const parsed = try parseLeafNode(allocator, data, leaf_start);
    var leaf = parsed.leaf;
    errdefer leaf.deinit();
    r.pos = parsed.end_pos;
    const ext_len = try r.readVarint();
    if (ext_len > r.remaining()) return error.Malformed;
    const extensions_raw = try r.readBytes(@intCast(ext_len));
    const tbs_end = r.pos;
    const signature = try r.readOpaque();
    return .{
        .version = version,
        .cipher_suite_value = cipher_suite_value,
        .init_key = init_key,
        .leaf = leaf,
        .extensions_raw = extensions_raw,
        .signature = signature,
        .raw_tbs = data[start..tbs_end],
        .raw = data[start..r.pos],
    };
}

pub fn parseKeyPackage(allocator: std.mem.Allocator, data: []const u8) !ParsedKeyPackage {
    var r = Reader{ .data = data };
    const parsed = try parseKeyPackageFromReader(allocator, &r);
    if (r.pos != data.len) return error.Malformed;
    return parsed;
}

pub fn verifyParsedKeyPackage(parsed: *const ParsedKeyPackage, allocator: std.mem.Allocator) !void {
    try verifyWithLabel(parsed.leaf.signature_key, "LeafNodeTBS", parsed.leaf.raw_tbs, parsed.leaf.signature, allocator);
    try verifyWithLabel(parsed.leaf.signature_key, "KeyPackageTBS", parsed.raw_tbs, parsed.signature, allocator);
}

pub const ParsedParentNode = struct {
    encryption_key: [65]u8,
    parent_hash: []const u8,
    unmerged_leaves_raw: []const u8,
    raw: []const u8,
};

pub fn parseParentNode(data: []const u8, start_pos: usize) !struct { node: ParsedParentNode, end_pos: usize } {
    var r = Reader{ .data = data, .pos = start_pos };
    const encryption_key = try readFixed65(&r);
    const parent_hash = try r.readOpaque();
    const leaves_len = try r.readVarint();
    if (leaves_len % 4 != 0) return error.Malformed;
    if (leaves_len > r.remaining()) return error.Malformed;
    const unmerged = try r.readBytes(@intCast(leaves_len));
    return .{
        .node = .{
            .encryption_key = encryption_key,
            .parent_hash = parent_hash,
            .unmerged_leaves_raw = unmerged,
            .raw = data[start_pos..r.pos],
        },
        .end_pos = r.pos,
    };
}

pub const ParsedTreeNode = struct {
    present: bool,
    node_type: u8 = 0,
    encryption_key: [65]u8 = @splat(0),
    signature_key: [65]u8 = @splat(0),
    raw: []const u8 = "",
};

pub const ParsedTree = struct {
    nodes: []ParsedTreeNode,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ParsedTree) void {
        self.allocator.free(self.nodes);
    }

    pub fn leafSignatureKey(self: *ParsedTree, leaf_index: u32) ![65]u8 {
        const idx: usize = @intCast(leaf_index * 2);
        if (idx >= self.nodes.len) return error.LeafNotFound;
        const node = self.nodes[idx];
        if (!node.present or node.node_type != 1) return error.LeafNotFound;
        return node.signature_key;
    }
};

pub fn parseRatchetTree(allocator: std.mem.Allocator, data: []const u8) !ParsedTree {
    var outer = Reader{ .data = data };
    const total_len = try outer.readVarint();
    if (total_len > outer.remaining()) return error.Malformed;
    const end = outer.pos + @as(usize, @intCast(total_len));
    var nodes = std.ArrayList(ParsedTreeNode).empty;
    errdefer nodes.deinit(allocator);
    var index: u32 = 0;
    while (outer.pos < end) {
        const present_byte = try outer.readByte();
        if (present_byte == 0) {
            try nodes.append(allocator, .{ .present = false });
        } else if (present_byte == 1) {
            const node_start = outer.pos;
            const node_type = try outer.readByte();
            const content_start = outer.pos;
            if (node_type == 1) {
                const parsed = try parseLeafNode(allocator, data, content_start);
                defer {
                    var leaf_copy = parsed.leaf;
                    leaf_copy.deinit();
                }
                if (index % 2 != 0) return error.Malformed;
                try nodes.append(allocator, .{
                    .present = true,
                    .node_type = 1,
                    .encryption_key = parsed.leaf.encryption_key,
                    .signature_key = parsed.leaf.signature_key,
                    .raw = data[node_start..parsed.end_pos],
                });
                outer.pos = parsed.end_pos;
            } else if (node_type == 2) {
                const parsed = try parseParentNode(data, content_start);
                if (index % 2 == 0) return error.Malformed;
                try nodes.append(allocator, .{
                    .present = true,
                    .node_type = 2,
                    .encryption_key = parsed.node.encryption_key,
                    .raw = data[node_start..parsed.end_pos],
                });
                outer.pos = parsed.end_pos;
            } else {
                return error.Malformed;
            }
        } else {
            return error.Malformed;
        }
        index += 1;
    }
    if (outer.pos != end) return error.Malformed;
    const owned = try nodes.toOwnedSlice(allocator);
    return .{ .nodes = owned, .allocator = allocator };
}

fn leafHashInput(allocator: std.mem.Allocator, leaf_index: u32, node: ?ParsedTreeNode) ![32]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeByte(1);
    try writeU32(w, leaf_index);
    if (node) |n| {
        if (n.present) {
            try w.writeByte(1);
            const content_start = 1;
            try w.writeAll(n.raw[content_start..]);
        } else {
            try w.writeByte(0);
        }
    } else {
        try w.writeByte(0);
    }
    var out: [32]u8 = undefined;
    Sha256.hash(aw.writer.buffered(), &out, .{});
    return out;
}

fn parentHashInput(allocator: std.mem.Allocator, node: ?ParsedTreeNode, left_hash: [32]u8, right_hash: [32]u8) ![32]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeByte(2);
    if (node) |n| {
        if (n.present) {
            try w.writeByte(1);
            try w.writeAll(n.raw[1..]);
        } else {
            try w.writeByte(0);
        }
    } else {
        try w.writeByte(0);
    }
    try writeOpaque(w, &left_hash);
    try writeOpaque(w, &right_hash);
    var out: [32]u8 = undefined;
    Sha256.hash(aw.writer.buffered(), &out, .{});
    return out;
}

fn treeHashRange(allocator: std.mem.Allocator, tree: *const ParsedTree, lo: usize, hi: usize) ![32]u8 {
    const mid = (lo + hi - 1) / 2;
    const node: ?ParsedTreeNode = if (mid < tree.nodes.len) tree.nodes[mid] else null;
    if (hi - lo == 1) {
        const leaf_index: u32 = @intCast(mid / 2);
        return leafHashInput(allocator, leaf_index, node);
    }
    const left_hash = try treeHashRange(allocator, tree, lo, mid);
    const right_hash = try treeHashRange(allocator, tree, mid + 1, hi);
    return parentHashInput(allocator, node, left_hash, right_hash);
}

pub fn computeTreeHash(allocator: std.mem.Allocator, tree: *const ParsedTree) ![32]u8 {
    if (tree.nodes.len == 0) return error.EmptyTree;
    var padded_len: usize = 1;
    while (padded_len < tree.nodes.len) {
        padded_len = padded_len * 2 + 1;
    }
    return treeHashRange(allocator, tree, 0, padded_len);
}

pub const ProcessedWelcome = struct {
    cipher_suite_value: u16,
    group_id: []u8,
    epoch: u64,
    tree_hash: [32]u8,
    confirmed_transcript_hash: [32]u8,
    group_context: []u8,
    secrets: EpochSecrets,
    ratchet_tree: []u8,
    signer: u32,
    path_secret: ?[32]u8 = null,
    confirmation_tag: [32]u8 = @splat(0),
    group_context_extensions: []u8 = "",
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ProcessedWelcome) void {
        self.allocator.free(self.group_id);
        self.allocator.free(self.group_context);
        self.allocator.free(self.ratchet_tree);
        if (self.group_context_extensions.len > 0) self.allocator.free(self.group_context_extensions);
    }
};

pub const ExternalPsk = struct {
    id: []const u8,
    value: []const u8,
};

pub const PskContext = struct {
    external_psks: []const ExternalPsk = &.{},
    resumption_psk: ?[32]u8 = null,
    group_id: []const u8 = "",
    epoch: u64 = 0,
};

pub fn computePskSecret(allocator: std.mem.Allocator, psk_ids_raw: []const []const u8, external_psks: []const ExternalPsk) ![32]u8 {
    return computePskSecretCtx(allocator, psk_ids_raw, .{ .external_psks = external_psks });
}

pub fn computePskSecretCtx(allocator: std.mem.Allocator, psk_ids_raw: []const []const u8, ctx: PskContext) ![32]u8 {
    var psk_secret: [32]u8 = @splat(0);
    const zero_salt: [32]u8 = @splat(0);
    for (psk_ids_raw, 0..) |id_raw, i| {
        var r = Reader{ .data = id_raw };
        const psk_type = try r.readByte();
        var psk_value: []const u8 = "";
        var resumption_value: [32]u8 = @splat(0);
        if (psk_type == 1) {
            const psk_id = try r.readOpaque();
            var found = false;
            for (ctx.external_psks) |candidate| {
                if (std.mem.eql(u8, candidate.id, psk_id)) {
                    psk_value = candidate.value;
                    found = true;
                    break;
                }
            }
            if (!found) return error.PskNotFound;
        } else if (psk_type == 2) {
            const usage = try r.readByte();
            const gid = try r.readOpaque();
            const psk_epoch = try r.readU64();
            if (usage != 1) return error.UnsupportedPsk;
            const resumption_psk = ctx.resumption_psk orelse return error.PskNotFound;
            if (!std.mem.eql(u8, gid, ctx.group_id) or psk_epoch != ctx.epoch) return error.PskNotFound;
            resumption_value = resumption_psk;
            psk_value = &resumption_value;
        } else {
            return error.UnsupportedPsk;
        }
        _ = try r.readOpaque();
        const extracted = extractSecret(&zero_salt, psk_value);
        var label_aw: std.Io.Writer.Allocating = .init(allocator);
        defer label_aw.deinit();
        try label_aw.writer.writeAll(id_raw);
        try writeU16(&label_aw.writer, @intCast(i));
        try writeU16(&label_aw.writer, @intCast(psk_ids_raw.len));
        var psk_input: [32]u8 = undefined;
        try expandWithLabel(&extracted, "derived psk", label_aw.writer.buffered(), &psk_input);
        psk_secret = extractSecret(&psk_input, &psk_secret);
    }
    return psk_secret;
}

pub fn processWelcome(allocator: std.mem.Allocator, welcome_bytes: []const u8, expected_kp_ref: [32]u8, init_priv: [32]u8) !ProcessedWelcome {
    return processWelcomeWithPsks(allocator, welcome_bytes, expected_kp_ref, init_priv, &.{});
}

pub fn processWelcomeWithPsks(allocator: std.mem.Allocator, welcome_bytes: []const u8, expected_kp_ref: [32]u8, init_priv: [32]u8, external_psks: []const ExternalPsk) !ProcessedWelcome {
    var start: usize = 0;
    if (welcome_bytes.len >= 4 and std.mem.readInt(u16, welcome_bytes[0..2], .big) == protocol_version and std.mem.readInt(u16, welcome_bytes[2..4], .big) == wire_welcome) {
        start = 4;
    }
    var r = Reader{ .data = welcome_bytes, .pos = start };
    const cipher_suite_value = try r.readU16();
    if (cipher_suite_value != cipher_suite) return error.UnsupportedCipherSuite;
    const secrets_bytes = try r.readOpaque();
    const encrypted_group_info = try r.readOpaque();
    var sr = Reader{ .data = secrets_bytes };
    var matched_kem: [65]u8 = undefined;
    var matched_ct: []const u8 = "";
    var found = false;
    while (sr.remaining() > 0) {
        const member_ref = try sr.readOpaque();
        const kem_output = try sr.readOpaque();
        const ct = try sr.readOpaque();
        if (member_ref.len == 32 and std.mem.eql(u8, member_ref, &expected_kp_ref)) {
            if (kem_output.len != 65) return error.Malformed;
            @memcpy(&matched_kem, kem_output);
            matched_ct = ct;
            found = true;
            break;
        }
    }
    if (!found) return error.KeyPackageNotFound;
    const group_secrets_bytes = try decryptWithLabel(allocator, init_priv, "Welcome", encrypted_group_info, matched_kem, matched_ct);
    defer allocator.free(group_secrets_bytes);
    var gr = Reader{ .data = group_secrets_bytes };
    const joiner_bytes = try gr.readOpaque();
    if (joiner_bytes.len != 32) return error.Malformed;
    var joiner_secret: [32]u8 = undefined;
    @memcpy(&joiner_secret, joiner_bytes);
    var path_secret: ?[32]u8 = null;
    const path_present = try gr.readByte();
    if (path_present == 1) {
        const ps_bytes = try gr.readOpaque();
        if (ps_bytes.len != 32) return error.Malformed;
        var ps: [32]u8 = undefined;
        @memcpy(&ps, ps_bytes);
        path_secret = ps;
    } else if (path_present != 0) {
        return error.Malformed;
    }
    const psks_bytes = try gr.readOpaque();
    var psk_ids = std.ArrayList([]const u8).empty;
    defer psk_ids.deinit(allocator);
    {
        var pr = Reader{ .data = psks_bytes };
        while (pr.remaining() > 0) {
            const id_start = pr.pos;
            const psk_type = try pr.readByte();
            if (psk_type == 1) {
                _ = try pr.readOpaque();
            } else if (psk_type == 2) {
                _ = try pr.readByte();
                _ = try pr.readOpaque();
                _ = try pr.readU64();
            } else {
                return error.Malformed;
            }
            _ = try pr.readOpaque();
            try psk_ids.append(allocator, psks_bytes[id_start..pr.pos]);
        }
    }
    const psk_secret = try computePskSecret(allocator, psk_ids.items, external_psks);
    const member_secret = extractSecret(&joiner_secret, &psk_secret);
    const welcome_secret = try deriveSecret(&member_secret, "welcome");
    var welcome_key: [Nk]u8 = undefined;
    var welcome_nonce: [Nn]u8 = undefined;
    try expandWithLabel(&welcome_secret, "key", "", &welcome_key);
    try expandWithLabel(&welcome_secret, "nonce", "", &welcome_nonce);
    if (encrypted_group_info.len < 16) return error.Malformed;
    const gi_ct = encrypted_group_info[0 .. encrypted_group_info.len - 16];
    var gi_tag: [16]u8 = undefined;
    @memcpy(&gi_tag, encrypted_group_info[encrypted_group_info.len - 16 ..]);
    const group_info_bytes = try allocator.alloc(u8, gi_ct.len);
    errdefer allocator.free(group_info_bytes);
    Aes128Gcm.decrypt(group_info_bytes, gi_ct, gi_tag, "", welcome_nonce, welcome_key) catch {
        allocator.free(group_info_bytes);
        return error.WelcomeDecryptFailed;
    };
    defer allocator.free(group_info_bytes);
    var gir = Reader{ .data = group_info_bytes };
    const gc_start = gir.pos;
    const gi_version = try gir.readU16();
    if (gi_version != protocol_version) return error.UnsupportedVersion;
    const gi_cipher = try gir.readU16();
    if (gi_cipher != cipher_suite) return error.UnsupportedCipherSuite;
    const group_id_slice = try gir.readOpaque();
    const epoch = try gir.readU64();
    const tree_hash_slice = try gir.readOpaque();
    if (tree_hash_slice.len != 32) return error.Malformed;
    var tree_hash: [32]u8 = undefined;
    @memcpy(&tree_hash, tree_hash_slice);
    const confirmed_slice = try gir.readOpaque();
    if (confirmed_slice.len != 32) return error.Malformed;
    var confirmed_hash: [32]u8 = undefined;
    @memcpy(&confirmed_hash, confirmed_slice);
    const gc_extensions_slice = try gir.readOpaque();
    const gc_end = gir.pos;
    const group_context = try allocator.dupe(u8, group_info_bytes[gc_start..gc_end]);
    errdefer allocator.free(group_context);
    const group_id = try allocator.dupe(u8, group_id_slice);
    errdefer allocator.free(group_id);
    const extensions_bytes = try gir.readOpaque();
    const confirmation_tag = try gir.readOpaque();
    if (confirmation_tag.len != 32) return error.Malformed;
    var confirmation_tag_arr: [32]u8 = undefined;
    @memcpy(&confirmation_tag_arr, confirmation_tag);
    const signer = try gir.readU32();
    const tbs_end = gir.pos;
    const signature = try gir.readOpaque();
    var tree_bytes: ?[]const u8 = null;
    var er = Reader{ .data = extensions_bytes };
    while (er.remaining() > 0) {
        const ext_type = try er.readU16();
        const ext_data = try er.readOpaque();
        if (ext_type == ext_ratchet_tree) tree_bytes = ext_data;
    }
    const tree_data = tree_bytes orelse return error.MissingRatchetTree;
    var tree = try parseRatchetTree(allocator, tree_data);
    defer tree.deinit();
    const computed_tree_hash = try computeTreeHash(allocator, &tree);
    if (!std.mem.eql(u8, &computed_tree_hash, &tree_hash)) return error.TreeHashMismatch;
    {
        var leaf_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer leaf_arena.deinit();
        for (tree.nodes, 0..) |tree_node, node_idx| {
            if (!tree_node.present or tree_node.node_type != 1) continue;
            const parsed_leaf = try parseLeafNode(leaf_arena.allocator(), tree_node.raw, 1);
            if (parsed_leaf.leaf.source == 2 or parsed_leaf.leaf.source == 3) {
                var tbs_aw: std.Io.Writer.Allocating = .init(leaf_arena.allocator());
                try tbs_aw.writer.writeAll(parsed_leaf.leaf.raw_tbs);
                try writeOpaque(&tbs_aw.writer, group_id_slice);
                try writeU32(&tbs_aw.writer, @intCast(node_idx / 2));
                try verifyWithLabel(parsed_leaf.leaf.signature_key, "LeafNodeTBS", tbs_aw.writer.buffered(), parsed_leaf.leaf.signature, allocator);
            } else {
                try verifyWithLabel(parsed_leaf.leaf.signature_key, "LeafNodeTBS", parsed_leaf.leaf.raw_tbs, parsed_leaf.leaf.signature, allocator);
            }
        }
    }
    const signer_key = try tree.leafSignatureKey(signer);
    try verifyWithLabel(signer_key, "GroupInfoTBS", group_info_bytes[0..tbs_end], signature, allocator);
    const secrets = try deriveEpochSecretsFromJoiner(joiner_secret, group_context, psk_secret);
    var expected_tag: [32]u8 = undefined;
    std.crypto.auth.hmac.Hmac(Sha256).create(&expected_tag, &confirmed_hash, &secrets.confirmation_key);
    if (!std.mem.eql(u8, &expected_tag, confirmation_tag)) return error.ConfirmationTagMismatch;
    const owned_tree = try allocator.dupe(u8, tree_data);
    errdefer allocator.free(owned_tree);
    const owned_gc_extensions = try allocator.dupe(u8, gc_extensions_slice);
    errdefer allocator.free(owned_gc_extensions);
    return .{
        .cipher_suite_value = gi_cipher,
        .group_id = group_id,
        .epoch = epoch,
        .tree_hash = tree_hash,
        .confirmed_transcript_hash = confirmed_hash,
        .group_context = group_context,
        .secrets = secrets,
        .ratchet_tree = owned_tree,
        .signer = signer,
        .path_secret = path_secret,
        .confirmation_tag = confirmation_tag_arr,
        .group_context_extensions = owned_gc_extensions,
        .allocator = allocator,
    };
}

pub const TreeNodeState = struct {
    present: bool = false,
    node_type: u8 = 0,
    encryption_key: [65]u8 = @splat(0),
    signature_key: [65]u8 = @splat(0),
    credential_type: u16 = 0,
    credential_identity: []u8 = "",
    versions: []u16 = &.{},
    cipher_suites: []u16 = &.{},
    cap_extensions: []u16 = &.{},
    proposals_cap: []u16 = &.{},
    credentials_cap: []u16 = &.{},
    leaf_source: u8 = 0,
    not_before: u64 = 0,
    not_after: u64 = 0,
    parent_hash: []u8 = "",
    unmerged_leaves: []u32 = &.{},
    extensions_raw: []u8 = "",
    signature: []u8 = "",
    raw_content: []u8 = "",
    priv: ?[32]u8 = null,

    pub fn deinit(self: *TreeNodeState, allocator: std.mem.Allocator) void {
        if (self.credential_identity.len > 0) allocator.free(self.credential_identity);
        if (self.versions.len > 0) allocator.free(self.versions);
        if (self.cipher_suites.len > 0) allocator.free(self.cipher_suites);
        if (self.cap_extensions.len > 0) allocator.free(self.cap_extensions);
        if (self.proposals_cap.len > 0) allocator.free(self.proposals_cap);
        if (self.credentials_cap.len > 0) allocator.free(self.credentials_cap);
        if (self.parent_hash.len > 0) allocator.free(self.parent_hash);
        if (self.unmerged_leaves.len > 0) allocator.free(self.unmerged_leaves);
        if (self.extensions_raw.len > 0) allocator.free(self.extensions_raw);
        if (self.signature.len > 0) allocator.free(self.signature);
        if (self.raw_content.len > 0) allocator.free(self.raw_content);
        self.* = .{};
    }

    pub fn clone(self: *const TreeNodeState, allocator: std.mem.Allocator) !TreeNodeState {
        var out = self.*;
        out.credential_identity = if (self.credential_identity.len > 0) try allocator.dupe(u8, self.credential_identity) else "";
        out.versions = if (self.versions.len > 0) try allocator.dupe(u16, self.versions) else &[_]u16{};
        out.cipher_suites = if (self.cipher_suites.len > 0) try allocator.dupe(u16, self.cipher_suites) else &[_]u16{};
        out.cap_extensions = if (self.cap_extensions.len > 0) try allocator.dupe(u16, self.cap_extensions) else &[_]u16{};
        out.proposals_cap = if (self.proposals_cap.len > 0) try allocator.dupe(u16, self.proposals_cap) else &[_]u16{};
        out.credentials_cap = if (self.credentials_cap.len > 0) try allocator.dupe(u16, self.credentials_cap) else &[_]u16{};
        out.parent_hash = if (self.parent_hash.len > 0) try allocator.dupe(u8, self.parent_hash) else "";
        out.unmerged_leaves = if (self.unmerged_leaves.len > 0) try allocator.dupe(u32, self.unmerged_leaves) else &[_]u32{};
        out.extensions_raw = if (self.extensions_raw.len > 0) try allocator.dupe(u8, self.extensions_raw) else "";
        out.signature = if (self.signature.len > 0) try allocator.dupe(u8, self.signature) else "";
        out.raw_content = if (self.raw_content.len > 0) try allocator.dupe(u8, self.raw_content) else "";
        return out;
    }
};

fn setOwnedSlice(allocator: std.mem.Allocator, dest: *[]u8, value: []const u8) !void {
    const duped = try allocator.dupe(u8, value);
    if (dest.len > 0) allocator.free(dest.*);
    dest.* = duped;
}

pub fn encodeParentNode(allocator: std.mem.Allocator, node: *const TreeNodeState) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeOpaque(&aw.writer, &node.encryption_key);
    try writeOpaque(&aw.writer, node.parent_hash);
    var scratch: std.Io.Writer.Allocating = .init(allocator);
    defer scratch.deinit();
    for (node.unmerged_leaves) |leaf| try writeU32(&scratch.writer, leaf);
    try writeOpaque(&aw.writer, scratch.writer.buffered());
    return aw.toOwnedSlice();
}

pub fn encodeLeafNodeTbs(allocator: std.mem.Allocator, node: *const TreeNodeState) ![]u8 {
    var copy = node.*;
    copy.signature = "";
    const encoded = try encodeLeafNode(allocator, &copy);
    const trimmed = encoded[0 .. encoded.len - 1];
    const out = try allocator.dupe(u8, trimmed);
    allocator.free(encoded);
    return out;
}

pub fn encodeLeafNode(allocator: std.mem.Allocator, node: *const TreeNodeState) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    try writeOpaque(w, &node.encryption_key);
    try writeOpaque(w, &node.signature_key);
    try writeU16(w, node.credential_type);
    try writeOpaque(w, node.credential_identity);
    try writeU16Vector(w, node.versions);
    try writeU16Vector(w, node.cipher_suites);
    try writeU16Vector(w, node.cap_extensions);
    try writeU16Vector(w, node.proposals_cap);
    try writeU16Vector(w, node.credentials_cap);
    try w.writeByte(node.leaf_source);
    switch (node.leaf_source) {
        1 => {
            try writeU64(w, node.not_before);
            try writeU64(w, node.not_after);
        },
        2 => {},
        3 => try writeOpaque(w, node.parent_hash),
        else => return error.InvalidLeafSource,
    }
    try writeOpaque(w, node.extensions_raw);
    try writeOpaque(w, node.signature);
    return aw.toOwnedSlice();
}

fn refreshRaw(allocator: std.mem.Allocator, node: *TreeNodeState) !void {
    if (!node.present) {
        if (node.raw_content.len > 0) {
            allocator.free(node.raw_content);
            node.raw_content = "";
        }
        return;
    }
    const encoded = if (node.node_type == 1) try encodeLeafNode(allocator, node) else try encodeParentNode(allocator, node);
    if (node.raw_content.len > 0) allocator.free(node.raw_content);
    node.raw_content = encoded;
}

pub fn paddedTreeLen(node_count: usize) usize {
    var len: usize = 1;
    while (len < node_count) len = len * 2 + 1;
    return len;
}

pub fn directPathNodes(allocator: std.mem.Allocator, node_index: u32, leaf_count_pow2: u32) ![]u32 {
    var list = std.ArrayList(u32).empty;
    errdefer list.deinit(allocator);
    const root = treeRoot(leaf_count_pow2);
    var current = node_index;
    while (current != root) {
        current = treeParent(current, leaf_count_pow2);
        try list.append(allocator, current);
    }
    return list.toOwnedSlice(allocator);
}

pub fn commonAncestorNode(a: u32, b: u32, leaf_count_pow2: u32, allocator: std.mem.Allocator) !u32 {
    if (a == b) return a;
    const path_a = try directPathNodes(allocator, a, leaf_count_pow2);
    defer allocator.free(path_a);
    const path_b = try directPathNodes(allocator, b, leaf_count_pow2);
    defer allocator.free(path_b);
    var best: ?u32 = null;
    var best_level: u32 = std.math.maxInt(u32);
    for (path_a) |p| {
        for (path_b) |q| {
            if (p == q and nodeLevel(p) < best_level) {
                best = p;
                best_level = nodeLevel(p);
            }
        }
    }
    return best orelse return error.NoCommonAncestor;
}

fn isAncestorNode(ancestor: u32, node: u32, leaf_count_pow2: u32) bool {
    var current = node;
    const root = treeRoot(leaf_count_pow2);
    while (true) {
        if (current == ancestor) return true;
        if (current == root) return false;
        current = treeParent(current, leaf_count_pow2);
    }
}

fn resolutionList(allocator: std.mem.Allocator, nodes: []const TreeNodeState, node_index: u32, excluded: ?*const std.AutoHashMap(u32, void)) ![]u32 {
    var out = std.ArrayList(u32).empty;
    errdefer out.deinit(allocator);
    const node = nodes[node_index];
    if (node.present) {
        if (excluded == null or !excluded.?.contains(node_index)) {
            try out.append(allocator, node_index);
            for (node.unmerged_leaves) |leaf| {
                const leaf_node = leaf * 2;
                if (excluded != null and excluded.?.contains(leaf_node)) continue;
                try out.append(allocator, leaf_node);
            }
        }
        return out.toOwnedSlice(allocator);
    }
    if (node_index % 2 == 0) {
        return out.toOwnedSlice(allocator);
    }
    const level = nodeLevel(node_index);
    const left = node_index ^ (@as(u32, 1) << @intCast(level - 1));
    const right = node_index ^ (@as(u32, 3) << @intCast(level - 1));
    const left_res = try resolutionList(allocator, nodes, left, excluded);
    defer allocator.free(left_res);
    try out.appendSlice(allocator, left_res);
    const right_res = try resolutionList(allocator, nodes, right, excluded);
    defer allocator.free(right_res);
    try out.appendSlice(allocator, right_res);
    return out.toOwnedSlice(allocator);
}

pub fn filteredDirectPath(allocator: std.mem.Allocator, nodes: []const TreeNodeState, leaf_index: u32, excluded: ?*const std.AutoHashMap(u32, void)) ![]u32 {
    const leaf_count: u32 = @intCast((nodes.len + 1) / 2);
    const leaf_node = leaf_index * 2;
    const path = try directPathNodes(allocator, leaf_node, leaf_count);
    defer allocator.free(path);
    var out = std.ArrayList(u32).empty;
    errdefer out.deinit(allocator);
    for (path) |parent| {
        const level = nodeLevel(parent);
        const left = parent ^ (@as(u32, 1) << @intCast(level - 1));
        const right = parent ^ (@as(u32, 3) << @intCast(level - 1));
        const copath_child: u32 = if (isAncestorNode(left, leaf_node, leaf_count)) right else left;
        const res = try resolutionList(allocator, nodes, copath_child, excluded);
        defer allocator.free(res);
        const filtered_count = res.len;
        if (filtered_count > 0) try out.append(allocator, parent);
    }
    return out.toOwnedSlice(allocator);
}

fn stateLeafHash(allocator: std.mem.Allocator, leaf_index: u32, node: ?*const TreeNodeState) ![32]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try aw.writer.writeByte(1);
    try writeU32(&aw.writer, leaf_index);
    if (node) |n| {
        if (n.present) {
            try aw.writer.writeByte(1);
            try aw.writer.writeAll(n.raw_content);
        } else {
            try aw.writer.writeByte(0);
        }
    } else {
        try aw.writer.writeByte(0);
    }
    var out: [32]u8 = undefined;
    Sha256.hash(aw.writer.buffered(), &out, .{});
    return out;
}

fn stateParentHash(allocator: std.mem.Allocator, node: ?*const TreeNodeState, left_hash: [32]u8, right_hash: [32]u8) ![32]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try aw.writer.writeByte(2);
    if (node) |n| {
        if (n.present) {
            try aw.writer.writeByte(1);
            try aw.writer.writeAll(n.raw_content);
        } else {
            try aw.writer.writeByte(0);
        }
    } else {
        try aw.writer.writeByte(0);
    }
    try writeOpaque(&aw.writer, &left_hash);
    try writeOpaque(&aw.writer, &right_hash);
    var out: [32]u8 = undefined;
    Sha256.hash(aw.writer.buffered(), &out, .{});
    return out;
}

fn stateTreeHashRange(allocator: std.mem.Allocator, nodes: []const TreeNodeState, lo: usize, hi: usize) ![32]u8 {
    const mid = (lo + hi - 1) / 2;
    const node: ?*const TreeNodeState = if (mid < nodes.len) &nodes[mid] else null;
    if (hi - lo == 1) {
        return stateLeafHash(allocator, @intCast(mid / 2), node);
    }
    const left_hash = try stateTreeHashRange(allocator, nodes, lo, mid);
    const right_hash = try stateTreeHashRange(allocator, nodes, mid + 1, hi);
    return stateParentHash(allocator, node, left_hash, right_hash);
}

pub fn computeStateTreeHash(allocator: std.mem.Allocator, nodes: []const TreeNodeState) ![32]u8 {
    if (nodes.len == 0) return error.EmptyTree;
    return stateTreeHashRange(allocator, nodes, 0, paddedTreeLen(nodes.len));
}

pub fn subtreeHash(allocator: std.mem.Allocator, nodes: []const TreeNodeState, subtree_root: u32) ![32]u8 {
    const total = paddedTreeLen(nodes.len);
    const root_pos: usize = (total - 1) / 2;
    if (subtree_root == root_pos) return computeStateTreeHash(allocator, nodes);
    const level = nodeLevel(subtree_root);
    const size: usize = (@as(usize, 1) << @intCast(level + 1)) - 1;
    const lo: usize = subtree_root - size / 2;
    if (lo + size > total) return error.InvalidSubtree;
    return stateTreeHashRange(allocator, nodes, lo, lo + size);
}

pub fn encodeGroupContext(allocator: std.mem.Allocator, group_id: []const u8, epoch: u64, tree_hash: [32]u8, confirmed: [32]u8, extensions_content: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeU16(&aw.writer, protocol_version);
    try writeU16(&aw.writer, cipher_suite);
    try writeOpaque(&aw.writer, group_id);
    try writeU64(&aw.writer, epoch);
    try writeOpaque(&aw.writer, &tree_hash);
    try writeOpaque(&aw.writer, &confirmed);
    try writeOpaque(&aw.writer, extensions_content);
    return aw.toOwnedSlice();
}

pub fn encodeRatchetTreeExtension(allocator: std.mem.Allocator, nodes: []const TreeNodeState) ![]u8 {
    var count = nodes.len;
    while (count > 1 and !nodes[count - 1].present) count -= 1;
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    for (nodes[0..count]) |node| {
        if (!node.present) {
            try body.writer.writeByte(0);
        } else {
            try body.writer.writeByte(1);
            try body.writer.writeByte(node.node_type);
            try body.writer.writeAll(node.raw_content);
        }
    }
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeVarint(&aw.writer, body.writer.buffered().len);
    try aw.writer.writeAll(body.writer.buffered());
    return aw.toOwnedSlice();
}

pub const GroupState = struct {
    allocator: std.mem.Allocator,
    group_id: []u8,
    epoch: u64,
    confirmed_transcript_hash: [32]u8,
    interim_transcript_hash: [32]u8,
    tree_hash: [32]u8,
    group_context_extensions: []u8,
    nodes: []TreeNodeState,
    secrets: EpochSecrets,
    my_leaf: ?u32 = null,
    my_signature_priv: [32]u8 = @splat(0),
    reinit_pending: bool = false,
    proposal_cache: std.AutoHashMap([32]u8, []u8),

    pub fn deinit(self: *GroupState) void {
        const allocator = self.allocator;
        if (self.group_id.len > 0) allocator.free(self.group_id);
        if (self.group_context_extensions.len > 0) allocator.free(self.group_context_extensions);
        for (self.nodes) |*node| node.deinit(allocator);
        if (self.nodes.len > 0) allocator.free(self.nodes);
        var it = self.proposal_cache.iterator();
        while (it.next()) |entry| allocator.free(entry.value_ptr.*);
        self.proposal_cache.deinit();
    }

    pub fn clone(self: *const GroupState) !GroupState {
        const allocator = self.allocator;
        var nodes = try allocator.alloc(TreeNodeState, self.nodes.len);
        errdefer allocator.free(nodes);
        for (self.nodes, 0..) |node, i| {
            nodes[i] = try node.clone(allocator);
        }
        var cache = std.AutoHashMap([32]u8, []u8).init(allocator);
        errdefer cache.deinit();
        var it = self.proposal_cache.iterator();
        while (it.next()) |entry| {
            try cache.put(entry.key_ptr.*, try allocator.dupe(u8, entry.value_ptr.*));
        }
        return .{
            .allocator = allocator,
            .group_id = try allocator.dupe(u8, self.group_id),
            .epoch = self.epoch,
            .confirmed_transcript_hash = self.confirmed_transcript_hash,
            .interim_transcript_hash = self.interim_transcript_hash,
            .tree_hash = self.tree_hash,
            .group_context_extensions = try allocator.dupe(u8, self.group_context_extensions),
            .nodes = nodes,
            .secrets = self.secrets,
            .my_leaf = self.my_leaf,
            .my_signature_priv = self.my_signature_priv,
            .reinit_pending = self.reinit_pending,
            .proposal_cache = cache,
        };
    }

    pub fn groupContextBytes(self: *const GroupState) ![]u8 {
        return encodeGroupContext(self.allocator, self.group_id, self.epoch, self.tree_hash, self.confirmed_transcript_hash, self.group_context_extensions);
    }

    pub fn leafCountPow2(self: *const GroupState) u32 {
        return @intCast((paddedTreeLen(self.nodes.len) + 1) / 2);
    }
};

pub fn nodeKeyPairFromPathSecret(path_secret: [32]u8) !hpke.P256KeyPair {
    const node_secret = try deriveSecret(&path_secret, "node");
    return hpke.deriveKeyPairP256(node_secret);
}

pub fn groupStateFromWelcome(allocator: std.mem.Allocator, welcome_bytes: []const u8, expected_kp_ref: [32]u8, identity: KeyPackageIdentity) !GroupState {
    return groupStateFromWelcomeWithPsks(allocator, welcome_bytes, expected_kp_ref, identity, &.{});
}

pub fn groupStateFromWelcomeWithPsks(allocator: std.mem.Allocator, welcome_bytes: []const u8, expected_kp_ref: [32]u8, identity: KeyPackageIdentity, external_psks: []const ExternalPsk) !GroupState {
    var processed = try processWelcomeWithPsks(allocator, welcome_bytes, expected_kp_ref, identity.init_priv, external_psks);
    defer processed.deinit();
    var tree = try parseRatchetTree(allocator, processed.ratchet_tree);
    defer tree.deinit();
    const padded_len = paddedTreeLen(tree.nodes.len);
    var nodes = try allocator.alloc(TreeNodeState, padded_len);
    errdefer allocator.free(nodes);
    for (nodes) |*node| node.* = .{};
    for (tree.nodes, 0..) |parsed_node, idx| {
        if (!parsed_node.present) continue;
        var node = &nodes[idx];
        node.present = true;
        node.node_type = parsed_node.node_type;
        node.encryption_key = parsed_node.encryption_key;
        node.signature_key = parsed_node.signature_key;
        if (parsed_node.node_type == 1) {
            var leaf = try parseLeafNode(allocator, parsed_node.raw, 1);
            node.credential_type = leaf.leaf.credential_type;
            node.credential_identity = try allocator.dupe(u8, leaf.leaf.credential_identity);
            node.versions = leaf.leaf.versions;
            node.cipher_suites = leaf.leaf.cipher_suites;
            node.cap_extensions = leaf.leaf.extensions;
            node.proposals_cap = leaf.leaf.proposals;
            node.credentials_cap = leaf.leaf.credentials;
            leaf.leaf.versions = &.{};
            leaf.leaf.cipher_suites = &.{};
            leaf.leaf.extensions = &.{};
            leaf.leaf.proposals = &.{};
            leaf.leaf.credentials = &.{};
            node.leaf_source = leaf.leaf.source;
            node.not_before = leaf.leaf.not_before;
            node.not_after = leaf.leaf.not_after;
            node.parent_hash = try allocator.dupe(u8, leaf.leaf.parent_hash);
            node.extensions_raw = try allocator.dupe(u8, leaf.leaf.extensions_raw);
            node.signature = try allocator.dupe(u8, leaf.leaf.signature);
            leaf.leaf.deinit();
            node.raw_content = try allocator.dupe(u8, parsed_node.raw[1..]);
        } else {
            const parent = try parseParentNode(parsed_node.raw, 1);
            node.parent_hash = try allocator.dupe(u8, parent.node.parent_hash);
            const raw_leaves = parent.node.unmerged_leaves_raw;
            node.unmerged_leaves = try allocator.alloc(u32, raw_leaves.len / 4);
            for (node.unmerged_leaves, 0..) |*leaf, li| {
                const b = raw_leaves[li * 4 .. li * 4 + 4];
                leaf.* = (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | b[3];
            }
            node.raw_content = try allocator.dupe(u8, parsed_node.raw[1..]);
        }
    }
    const leaf_count_pow2: u32 = @intCast((padded_len + 1) / 2);
    const my_sig_pub = try hpke.p256PublicKey(identity.signature_priv);
    const my_enc_pub = try hpke.p256PublicKey(identity.encryption_priv);
    var my_leaf: ?u32 = null;
    for (nodes, 0..) |node, idx| {
        if (node.present and node.node_type == 1 and idx % 2 == 0 and std.mem.eql(u8, &node.signature_key, &my_sig_pub) and std.mem.eql(u8, &node.encryption_key, &my_enc_pub)) {
            my_leaf = @intCast(idx / 2);
            break;
        }
    }
    const my_leaf_index = my_leaf orelse return error.LeafNotFound;
    nodes[@intCast(my_leaf_index * 2)].priv = identity.encryption_priv;
    if (processed.path_secret) |ps| {
        const my_node: u32 = my_leaf_index * 2;
        const signer_node: u32 = processed.signer * 2;
        const ancestor = try commonAncestorNode(my_node, signer_node, leaf_count_pow2, allocator);
        var current_ps = ps;
        const kp0 = try nodeKeyPairFromPathSecret(current_ps);
        if (!std.mem.eql(u8, &kp0.public_key, &nodes[ancestor].encryption_key)) return error.PathSecretMismatch;
        nodes[ancestor].priv = kp0.secret_key;
        const ancestors = try directPathNodes(allocator, ancestor, leaf_count_pow2);
        defer allocator.free(ancestors);
        for (ancestors) |parent_index| {
            current_ps = try deriveSecret(&current_ps, "path");
            const kp = try nodeKeyPairFromPathSecret(current_ps);
            if (!nodes[parent_index].present or !std.mem.eql(u8, &kp.public_key, &nodes[parent_index].encryption_key)) return error.PathSecretMismatch;
            nodes[parent_index].priv = kp.secret_key;
        }
    }
    var interim_input: [1 + 32]u8 = undefined;
    interim_input[0] = 32;
    @memcpy(interim_input[1..], &processed.confirmation_tag);
    var hash_input = try allocator.alloc(u8, 32 + interim_input.len);
    defer allocator.free(hash_input);
    @memcpy(hash_input[0..32], &processed.confirmed_transcript_hash);
    @memcpy(hash_input[32..], &interim_input);
    var interim: [32]u8 = undefined;
    Sha256.hash(hash_input, &interim, .{});
    const state = GroupState{
        .allocator = allocator,
        .group_id = try allocator.dupe(u8, processed.group_id),
        .epoch = processed.epoch,
        .confirmed_transcript_hash = processed.confirmed_transcript_hash,
        .interim_transcript_hash = interim,
        .tree_hash = processed.tree_hash,
        .group_context_extensions = try allocator.dupe(u8, processed.group_context_extensions),
        .nodes = nodes,
        .secrets = processed.secrets,
        .my_leaf = my_leaf_index,
        .my_signature_priv = identity.signature_priv,
        .proposal_cache = std.AutoHashMap([32]u8, []u8).init(allocator),
    };
    try validateTreeParentHashes(allocator, state.nodes);
    return state;
}

pub const ParsedPublicMessage = struct {
    framed_raw: []const u8,
    authenticated_content: []const u8,
    group_id: []const u8,
    epoch: u64,
    sender_type: u8,
    sender_index: u32,
    content_type: u8,
    content_raw: []const u8,
    signature: []const u8,
    confirmation_tag: []const u8,
    membership_tag: []const u8,
    end_pos: usize,
};

fn parseProposalRaw(r: *Reader) !struct { prop_type: u16, body_start: usize, body_end: usize } {
    const prop_type = try r.readU16();
    const body_start = r.pos;
    switch (prop_type) {
        1 => {
            var dummy_allocator: std.heap.ArenaAllocator = undefined;
            _ = &dummy_allocator;
            const kp = try parseKeyPackageWithArena(r);
            _ = kp;
        },
        2 => {
            const parsed = try parseLeafNode(std.heap.page_allocator, r.data, r.pos);
            defer {
                var leaf_copy = parsed.leaf;
                leaf_copy.deinit();
            }
            r.pos = parsed.end_pos;
        },
        3 => {
            _ = try r.readU32();
        },
        4 => {
            const t = try r.readByte();
            if (t == 1) {
                _ = try r.readOpaque();
            } else if (t == 2) {
                _ = try r.readByte();
                _ = try r.readOpaque();
                _ = try r.readU64();
            } else {
                return error.Malformed;
            }
            _ = try r.readOpaque();
        },
        5 => {
            _ = try r.readOpaque();
            _ = try r.readU16();
            _ = try r.readU16();
            _ = try r.readOpaque();
        },
        6 => {
            _ = try r.readOpaque();
        },
        7 => {
            _ = try r.readOpaque();
        },
        else => return error.UnsupportedProposalType,
    }
    return .{ .prop_type = prop_type, .body_start = body_start, .body_end = r.pos };
}

fn parseKeyPackageWithArena(r: *Reader) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var parsed = try parseKeyPackageFromReader(arena.allocator(), r);
    parsed.deinit();
}

fn parseCommitRaw(r: *Reader) !struct { proposals_start: usize, proposals_end: usize, path_present: bool, path_start: usize, path_end: usize } {
    const proposals = try r.readOpaque();
    const proposals_start = @intFromPtr(proposals.ptr) - @intFromPtr(r.data.ptr);
    const proposals_end = proposals_start + proposals.len;
    const present = try r.readByte();
    if (present == 0) {
        return .{ .proposals_start = proposals_start, .proposals_end = proposals_end, .path_present = false, .path_start = r.pos, .path_end = r.pos };
    }
    if (present != 1) return error.Malformed;
    const path_start = r.pos;
    const leaf_parsed = try parseLeafNode(std.heap.page_allocator, r.data, path_start);
    defer {
        var leaf_copy = leaf_parsed.leaf;
        leaf_copy.deinit();
    }
    r.pos = leaf_parsed.end_pos;
    _ = try r.readOpaque();
    return .{ .proposals_start = proposals_start, .proposals_end = proposals_end, .path_present = true, .path_start = path_start, .path_end = r.pos };
}

pub fn parsePublicMessage(data: []const u8, start: usize) !ParsedPublicMessage {
    return parsePublicMessageWithAllocator(std.heap.page_allocator, data, start);
}

pub fn parsePublicMessageWithAllocator(allocator: std.mem.Allocator, data: []const u8, start: usize) !ParsedPublicMessage {
    var r = Reader{ .data = data, .pos = start };
    const version = try r.readU16();
    if (version != protocol_version) return error.UnsupportedVersion;
    const wire = try r.readU16();
    if (wire != wire_public_message) return error.UnsupportedWireFormat;
    const framed_start = r.pos;
    const group_id = try r.readOpaque();
    const epoch = try r.readU64();
    const sender_type = try r.readByte();
    var sender_index: u32 = 0;
    switch (sender_type) {
        1, 2 => sender_index = try r.readU32(),
        3, 4 => {},
        else => return error.InvalidSenderType,
    }
    _ = try r.readOpaque();
    const content_type = try r.readByte();
    const content_start = r.pos;
    switch (content_type) {
        1 => {
            _ = try r.readOpaque();
        },
        2 => {
            _ = try parseProposalRaw(&r);
        },
        3 => {
            _ = try parseCommitRaw(&r);
        },
        else => return error.InvalidContentType,
    }
    const content_end = r.pos;
    const framed_raw = data[framed_start..content_end];
    const signature = try r.readOpaque();
    var confirmation_tag: []const u8 = "";
    if (content_type == 3) confirmation_tag = try r.readOpaque();
    const auth_end = r.pos;
    var membership_tag: []const u8 = "";
    if (sender_type == 1) membership_tag = try r.readOpaque();
    const ac_owned = try allocator.alloc(u8, 2 + (auth_end - framed_start));
    ac_owned[0] = 0;
    ac_owned[1] = 1;
    @memcpy(ac_owned[2..], data[framed_start..auth_end]);
    return .{
        .framed_raw = framed_raw,
        .authenticated_content = ac_owned,
        .group_id = group_id,
        .epoch = epoch,
        .sender_type = sender_type,
        .sender_index = sender_index,
        .content_type = content_type,
        .content_raw = data[content_start..content_end],
        .signature = signature,
        .confirmation_tag = confirmation_tag,
        .membership_tag = membership_tag,
        .end_pos = r.pos,
    };
}

pub fn proposalRefForMessage(message: []const u8) ![32]u8 {
    const parsed = try parsePublicMessage(message, 0);
    defer std.heap.page_allocator.free(parsed.authenticated_content);
    return refHash("MLS 1.0 Proposal Reference", parsed.authenticated_content);
}

pub fn cacheProposal(state: *GroupState, message: []const u8) ![32]u8 {
    try verifyProposalMessage(state, message);
    const parsed = try parsePublicMessageWithAllocator(state.allocator, message, 0);
    const reference = refHash("MLS 1.0 Proposal Reference", parsed.authenticated_content);
    if (state.proposal_cache.get(reference)) |old| {
        state.allocator.free(old);
        try state.proposal_cache.put(reference, @constCast(parsed.authenticated_content));
    } else {
        try state.proposal_cache.put(reference, @constCast(parsed.authenticated_content));
    }
    return reference;
}

pub const ResolvedProposal = struct {
    prop_type: u16,
    sender_leaf: u32 = 0,
    leaf_state: ?TreeNodeState = null,
    kp_raw: []const u8 = "",
    kp_init_key: [65]u8 = @splat(0),
    kp_ref: [32]u8 = @splat(0),
    remove_index: u32 = 0,
    id_raw: []const u8 = "",
    gce_extensions: []const u8 = "",
    reinit_group_id: []const u8 = "",
    reinit_version: u16 = 0,
    reinit_cipher: u16 = 0,
    reinit_extensions: []const u8 = "",
};

fn leafStateFromParsed(allocator: std.mem.Allocator, leaf: *ParsedLeafNode) !TreeNodeState {
    var node = TreeNodeState{
        .present = true,
        .node_type = 1,
        .encryption_key = leaf.encryption_key,
        .signature_key = leaf.signature_key,
        .credential_type = leaf.credential_type,
        .leaf_source = leaf.source,
        .not_before = leaf.not_before,
        .not_after = leaf.not_after,
    };
    node.credential_identity = try allocator.dupe(u8, leaf.credential_identity);
    node.versions = leaf.versions;
    leaf.versions = &.{};
    node.cipher_suites = leaf.cipher_suites;
    leaf.cipher_suites = &.{};
    node.cap_extensions = leaf.extensions;
    leaf.extensions = &.{};
    node.proposals_cap = leaf.proposals;
    leaf.proposals = &.{};
    node.credentials_cap = leaf.credentials;
    leaf.credentials = &.{};
    node.parent_hash = try allocator.dupe(u8, leaf.parent_hash);
    node.extensions_raw = try allocator.dupe(u8, leaf.extensions_raw);
    node.signature = try allocator.dupe(u8, leaf.signature);
    node.raw_content = try allocator.dupe(u8, leaf.raw);
    return node;
}

pub fn resolveProposalBody(allocator: std.mem.Allocator, body: []const u8, sender_leaf: u32) !ResolvedProposal {
    var r = Reader{ .data = body };
    const prop_type = try r.readU16();
    var resolved = ResolvedProposal{ .prop_type = prop_type, .sender_leaf = sender_leaf };
    switch (prop_type) {
        1 => {
            const kp_start = r.pos;
            var kp = try parseKeyPackageFromReader(allocator, &r);
            defer kp.deinit();
            resolved.kp_raw = body[kp_start..r.pos];
            resolved.kp_init_key = kp.init_key;
            resolved.kp_ref = keyPackageRef(resolved.kp_raw);
            var leaf_copy = kp.leaf;
            resolved.leaf_state = try leafStateFromParsed(allocator, &leaf_copy);
            kp.leaf = leaf_copy;
        },
        2 => {
            const parsed = try parseLeafNode(allocator, body, r.pos);
            var leaf_copy = parsed.leaf;
            resolved.leaf_state = try leafStateFromParsed(allocator, &leaf_copy);
            kp_leaf_salvage(&leaf_copy);
            r.pos = parsed.end_pos;
        },
        3 => {
            resolved.remove_index = try r.readU32();
        },
        4 => {
            const id_start = r.pos;
            const t = try r.readByte();
            if (t == 1) {
                _ = try r.readOpaque();
            } else if (t == 2) {
                _ = try r.readByte();
                _ = try r.readOpaque();
                _ = try r.readU64();
            } else {
                return error.Malformed;
            }
            _ = try r.readOpaque();
            resolved.id_raw = body[id_start..r.pos];
        },
        5 => {
            resolved.reinit_group_id = try r.readOpaque();
            resolved.reinit_version = try r.readU16();
            resolved.reinit_cipher = try r.readU16();
            resolved.reinit_extensions = try r.readOpaque();
        },
        7 => {
            resolved.gce_extensions = try r.readOpaque();
        },
        else => return error.UnsupportedProposalType,
    }
    return resolved;
}

pub fn resolveProposal(allocator: std.mem.Allocator, authenticated_content: []const u8) !ResolvedProposal {
    var r = Reader{ .data = authenticated_content };
    _ = try r.readU16();
    _ = try r.readOpaque();
    _ = try r.readU64();
    const sender_type = try r.readByte();
    var sender_index: u32 = 0;
    switch (sender_type) {
        1, 2 => sender_index = try r.readU32(),
        3, 4 => {},
        else => return error.InvalidSenderType,
    }
    _ = try r.readOpaque();
    const content_type = try r.readByte();
    if (content_type != 2) return error.InvalidContentType;
    const body_start = r.pos;
    const raw = try parseProposalRaw(&r);
    _ = raw;
    return resolveProposalBody(allocator, authenticated_content[body_start..r.pos], sender_index);
}

fn kp_leaf_salvage(leaf: *ParsedLeafNode) void {
    leaf.deinit();
}

fn extendTreeNodes(allocator: std.mem.Allocator, nodes: *[]TreeNodeState) !void {
    const old_len = nodes.len;
    const new_len = paddedTreeLen(old_len * 2 + 1);
    const grown = try allocator.alloc(TreeNodeState, new_len);
    for (grown) |*node| node.* = .{};
    @memcpy(grown[0..old_len], nodes.*);
    allocator.free(nodes.*);
    nodes.* = grown;
}

fn findBlankLeaf(nodes: []const TreeNodeState) ?u32 {
    for (nodes, 0..) |node, idx| {
        if (idx % 2 == 0 and !node.present) return @intCast(idx / 2);
    }
    return null;
}

fn blankStateNode(allocator: std.mem.Allocator, node: *TreeNodeState) void {
    node.deinit(allocator);
    node.* = .{};
}

fn truncateTreeNodes(allocator: std.mem.Allocator, nodes: *[]TreeNodeState) !void {
    var rightmost: ?usize = null;
    for (nodes.*, 0..) |node, idx| {
        if (idx % 2 == 0 and node.present) rightmost = idx;
    }
    const target_node = rightmost orelse 0;
    const needed = target_node + 1;
    const new_len = paddedTreeLen(needed);
    if (new_len >= nodes.len) return;
    for (nodes.*[new_len..]) |*node| node.deinit(allocator);
    const shrunk = try allocator.alloc(TreeNodeState, new_len);
    @memcpy(shrunk, nodes.*[0..new_len]);
    allocator.free(nodes.*);
    nodes.* = shrunk;
}

fn addUnmergedLeaf(allocator: std.mem.Allocator, node: *TreeNodeState, leaf_index: u32) !void {
    for (node.unmerged_leaves) |existing| {
        if (existing == leaf_index) return;
    }
    var merged = try allocator.alloc(u32, node.unmerged_leaves.len + 1);
    errdefer allocator.free(merged);
    var inserted = false;
    var out_idx: usize = 0;
    for (node.unmerged_leaves) |existing| {
        if (!inserted and leaf_index < existing) {
            merged[out_idx] = leaf_index;
            out_idx += 1;
            inserted = true;
        }
        merged[out_idx] = existing;
        out_idx += 1;
    }
    if (!inserted) merged[out_idx] = leaf_index;
    if (node.unmerged_leaves.len > 0) allocator.free(node.unmerged_leaves);
    node.unmerged_leaves = merged;
    try refreshRaw(allocator, node);
}

pub fn applyProposals(allocator: std.mem.Allocator, nodes: *[]TreeNodeState, proposals: []ResolvedProposal, added_leaves: *std.AutoHashMap(u32, void)) !void {
    for (proposals) |*proposal| {
        switch (proposal.prop_type) {
            1 => {
                const leaf_index = findBlankLeaf(nodes.*) orelse blk: {
                    try extendTreeNodes(allocator, nodes);
                    break :blk findBlankLeaf(nodes.*).?;
                };
                const leaf_node_idx: usize = @intCast(leaf_index * 2);
                if (nodes.*[leaf_node_idx].present) blankStateNode(allocator, &nodes.*[leaf_node_idx]);
                nodes.*[leaf_node_idx] = proposal.leaf_state.?;
                proposal.leaf_state = null;
                const leaf_count: u32 = @intCast((paddedTreeLen(nodes.len) + 1) / 2);
                const path = try directPathNodes(allocator, leaf_index * 2, leaf_count);
                defer allocator.free(path);
                for (path) |parent_idx| {
                    if (nodes.*[parent_idx].present) {
                        try addUnmergedLeaf(allocator, &nodes.*[parent_idx], leaf_index);
                    }
                }
                try added_leaves.put(leaf_index, {});
            },
            2 => {
                const leaf_node_idx: usize = @intCast(proposal.sender_leaf * 2);
                if (leaf_node_idx >= nodes.len) return error.InvalidLeafIndex;
                blankStateNode(allocator, &nodes.*[leaf_node_idx]);
                nodes.*[leaf_node_idx] = proposal.leaf_state.?;
                proposal.leaf_state = null;
                const leaf_count: u32 = @intCast((paddedTreeLen(nodes.len) + 1) / 2);
                const path = try directPathNodes(allocator, proposal.sender_leaf * 2, leaf_count);
                defer allocator.free(path);
                for (path) |parent_idx| {
                    blankStateNode(allocator, &nodes.*[parent_idx]);
                }
            },
            3 => {
                const target = proposal.remove_index;
                const leaf_node_idx: usize = @intCast(target * 2);
                if (leaf_node_idx >= nodes.len or !nodes.*[leaf_node_idx].present) return error.InvalidRemove;
                blankStateNode(allocator, &nodes.*[leaf_node_idx]);
                if (added_leaves.contains(target)) _ = added_leaves.remove(target);
                const leaf_count: u32 = @intCast((paddedTreeLen(nodes.len) + 1) / 2);
                const path = try directPathNodes(allocator, @intCast(target * 2), leaf_count);
                defer allocator.free(path);
                for (path) |parent_idx| {
                    blankStateNode(allocator, &nodes.*[parent_idx]);
                }
                try truncateTreeNodes(allocator, nodes);
            },
            4, 5, 7 => {},
            else => return error.UnsupportedProposalType,
        }
    }
}

pub const ParsedUpdatePathNode = struct {
    encryption_key: [65]u8,
    kem_outputs: []const []const u8,
    ciphertexts: []const []const u8,
};

pub const ParsedUpdatePath = struct {
    leaf: ParsedLeafNode,
    nodes: []ParsedUpdatePathNode,
    nodes_allocator: std.mem.Allocator,

    pub fn deinit(self: *ParsedUpdatePath) void {
        self.leaf.deinit();
        for (self.nodes) |node| {
            self.nodes_allocator.free(node.kem_outputs);
            self.nodes_allocator.free(node.ciphertexts);
        }
        self.nodes_allocator.free(self.nodes);
    }
};

pub fn parseUpdatePath(allocator: std.mem.Allocator, data: []const u8, start: usize) !struct { path: ParsedUpdatePath, end_pos: usize } {
    var r = Reader{ .data = data, .pos = start };
    const leaf_parsed = try parseLeafNode(allocator, data, r.pos);
    r.pos = leaf_parsed.end_pos;
    const nodes_bytes = try r.readOpaque();
    var nr = ReaderReader{ .data = nodes_bytes };
    var nodes = std.ArrayList(ParsedUpdatePathNode).empty;
    errdefer nodes.deinit(allocator);
    while (nr.remaining() > 0) {
        const key_bytes = try nr.readOpaque();
        if (key_bytes.len != 65) return error.Malformed;
        var key_arr: [65]u8 = undefined;
        @memcpy(&key_arr, key_bytes);
        const cts_bytes = try nr.readOpaque();
        var cr = ReaderReader{ .data = cts_bytes };
        var kems = std.ArrayList([]const u8).empty;
        var cts = std.ArrayList([]const u8).empty;
        while (cr.remaining() > 0) {
            const kem = try cr.readOpaque();
            const ct = try cr.readOpaque();
            try kems.append(allocator, kem);
            try cts.append(allocator, ct);
        }
        try nodes.append(allocator, .{
            .encryption_key = key_arr,
            .kem_outputs = try kems.toOwnedSlice(allocator),
            .ciphertexts = try cts.toOwnedSlice(allocator),
        });
    }
    const owned = try nodes.toOwnedSlice(allocator);
    return .{
        .path = .{ .leaf = leaf_parsed.leaf, .nodes = owned, .nodes_allocator = allocator },
        .end_pos = r.pos,
    };
}

const ReaderReader = Reader;

fn parentHashValue(allocator: std.mem.Allocator, encryption_key: [65]u8, parent_hash_field: []const u8, orig_sibling_hash: [32]u8) ![32]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try writeOpaque(&aw.writer, &encryption_key);
    try writeOpaque(&aw.writer, parent_hash_field);
    try writeOpaque(&aw.writer, &orig_sibling_hash);
    var out: [32]u8 = undefined;
    Sha256.hash(aw.writer.buffered(), &out, .{});
    return out;
}

fn cloneNodes(allocator: std.mem.Allocator, nodes: []const TreeNodeState) ![]TreeNodeState {
    const out = try allocator.alloc(TreeNodeState, nodes.len);
    errdefer allocator.free(out);
    for (nodes, 0..) |node, i| {
        out[i] = try node.clone(allocator);
    }
    return out;
}

fn freeNodes(allocator: std.mem.Allocator, nodes: []TreeNodeState) void {
    for (nodes) |*node| node.deinit(allocator);
    allocator.free(nodes);
}

fn removeUnmergedLeaf(allocator: std.mem.Allocator, node: *TreeNodeState, leaf_index: u32) !void {
    var kept = std.ArrayList(u32).empty;
    errdefer kept.deinit(allocator);
    for (node.unmerged_leaves) |existing| {
        if (existing != leaf_index) try kept.append(allocator, existing);
    }
    if (kept.items.len == node.unmerged_leaves.len) {
        kept.deinit(allocator);
        return;
    }
    const owned = try kept.toOwnedSlice(allocator);
    if (node.unmerged_leaves.len > 0) allocator.free(node.unmerged_leaves);
    node.unmerged_leaves = owned;
    if (node.present) try refreshRaw(allocator, node);
}

fn originalSiblingHash(allocator: std.mem.Allocator, pre_nodes: []const TreeNodeState, filtered_node: u32, committer_leaf_node: u32) ![32]u8 {
    const leaf_count: u32 = @intCast((paddedTreeLen(pre_nodes.len) + 1) / 2);
    const level = nodeLevel(filtered_node);
    const left = filtered_node ^ (@as(u32, 1) << @intCast(level - 1));
    const right = filtered_node ^ (@as(u32, 3) << @intCast(level - 1));
    const sibling: u32 = if (isAncestorNode(left, committer_leaf_node, leaf_count)) right else left;
    const cloned = try cloneNodes(allocator, pre_nodes);
    defer freeNodes(allocator, cloned);
    const old_unmerged = pre_nodes[filtered_node].unmerged_leaves;
    for (old_unmerged) |leaf_index| {
        const leaf_node_idx: usize = @intCast(leaf_index * 2);
        if (leaf_node_idx < cloned.len) blankStateNode(allocator, &cloned[leaf_node_idx]);
        const path = try directPathNodes(allocator, leaf_index * 2, leaf_count);
        defer allocator.free(path);
        for (path) |parent_idx| {
            if (parent_idx < cloned.len and cloned[parent_idx].present) {
                try removeUnmergedLeaf(allocator, &cloned[parent_idx], leaf_index);
            }
        }
    }
    return subtreeHash(allocator, cloned, sibling);
}

const ParentHashChain = struct {
    phs: [][32]u8,
    fields: [][]u8,
    leaf_ph: [32]u8,
    leaf_ph_owned: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ParentHashChain) void {
        for (self.fields) |field| {
            if (field.len > 0) self.allocator.free(field);
        }
        self.allocator.free(self.fields);
        self.allocator.free(self.phs);
        if (self.leaf_ph_owned.len > 0) self.allocator.free(self.leaf_ph_owned);
    }
};

fn computeParentHashChain(allocator: std.mem.Allocator, pre_nodes: []const TreeNodeState, filtered: []const u32, committer_leaf_node: u32, new_pubs: []const [65]u8) !ParentHashChain {
    if (filtered.len != new_pubs.len) return error.Malformed;
    const leaf_count: u32 = @intCast((paddedTreeLen(pre_nodes.len) + 1) / 2);
    const root = treeRoot(leaf_count);
    if (filtered.len > 0 and filtered[filtered.len - 1] != root) return error.UnsupportedParentHashChain;
    const phs = try allocator.alloc([32]u8, filtered.len);
    errdefer allocator.free(phs);
    const fields = try allocator.alloc([]u8, filtered.len);
    errdefer allocator.free(fields);
    for (fields) |*field| field.* = "";
    var next_field: []const u8 = "";
    var i: usize = filtered.len;
    while (i > 0) {
        i -= 1;
        const orig = try originalSiblingHash(allocator, pre_nodes, filtered[i], committer_leaf_node);
        phs[i] = try parentHashValue(allocator, new_pubs[i], next_field, orig);
        next_field = &phs[i];
    }
    for (fields, 0..) |*field, idx| {
        if (idx + 1 < filtered.len) {
            field.* = try allocator.dupe(u8, &phs[idx + 1]);
        }
    }
    var leaf_ph: [32]u8 = @splat(0);
    var leaf_ph_owned: []u8 = "";
    if (filtered.len > 0) {
        leaf_ph = phs[0];
        leaf_ph_owned = try allocator.dupe(u8, &leaf_ph);
    }
    return .{
        .phs = phs,
        .fields = fields,
        .leaf_ph = leaf_ph,
        .leaf_ph_owned = leaf_ph_owned,
        .allocator = allocator,
    };
}

fn hmacSha256(key: []const u8, message: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.auth.hmac.Hmac(Sha256).create(&out, message, key);
    return out;
}

fn encodeFramedContent(allocator: std.mem.Allocator, group_id: []const u8, epoch: u64, sender_type: u8, sender_index: u32, content_type: u8, content: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeOpaque(&aw.writer, group_id);
    try writeU64(&aw.writer, epoch);
    try aw.writer.writeByte(sender_type);
    if (sender_type == 1 or sender_type == 2) try writeU32(&aw.writer, sender_index);
    try writeVarint(&aw.writer, 0);
    try aw.writer.writeByte(content_type);
    try aw.writer.writeAll(content);
    return aw.toOwnedSlice();
}

fn framedContentTbs(allocator: std.mem.Allocator, framed: []const u8, group_context: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeU16(&aw.writer, protocol_version);
    try writeU16(&aw.writer, wire_public_message);
    try aw.writer.writeAll(framed);
    try aw.writer.writeAll(group_context);
    return aw.toOwnedSlice();
}

fn authenticatedContentAuth(allocator: std.mem.Allocator, signature: []const u8, confirmation_tag: ?[]const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try writeOpaque(&aw.writer, signature);
    if (confirmation_tag) |tag| try writeOpaque(&aw.writer, tag);
    return aw.toOwnedSlice();
}

fn snapshotPrivs(allocator: std.mem.Allocator, nodes: []const TreeNodeState) !std.AutoHashMap(u32, [32]u8) {
    var map = std.AutoHashMap(u32, [32]u8).init(allocator);
    errdefer map.deinit();
    for (nodes, 0..) |node, idx| {
        if (node.priv) |priv| try map.put(@intCast(idx), priv);
    }
    return map;
}

pub fn processCommit(state: *GroupState, commit_message: []const u8) !void {
    return processCommitWithPsks(state, commit_message, &.{});
}

pub fn processCommitWithPsks(state: *GroupState, commit_message: []const u8, external_psks: []const ExternalPsk) !void {
    const allocator = state.allocator;
    const parsed_msg = try parsePublicMessageWithAllocator(allocator, commit_message, 0);
    defer allocator.free(parsed_msg.authenticated_content);
    if (parsed_msg.content_type != 3) return error.InvalidContentType;
    if (parsed_msg.epoch != state.epoch) return error.EpochMismatch;
    if (!std.mem.eql(u8, parsed_msg.group_id, state.group_id)) return error.GroupMismatch;
    if (parsed_msg.sender_type != 1) return error.InvalidSenderType;
    const committer = parsed_msg.sender_index;
    const committer_node_idx: usize = @intCast(committer * 2);
    if (committer_node_idx >= state.nodes.len or !state.nodes[committer_node_idx].present) return error.InvalidCommitter;
    const committer_pub_key = state.nodes[committer_node_idx].signature_key;
    const old_group_context = try state.groupContextBytes();
    defer allocator.free(old_group_context);
    const tbs = try framedContentTbs(allocator, parsed_msg.framed_raw, old_group_context);
    defer allocator.free(tbs);
    try verifyWithLabel(committer_pub_key, "FramedContentTBS", tbs, parsed_msg.signature, allocator);
    const auth_enc = try authenticatedContentAuth(allocator, parsed_msg.signature, parsed_msg.confirmation_tag);
    defer allocator.free(auth_enc);
    var tbm_aw: std.Io.Writer.Allocating = .init(allocator);
    defer tbm_aw.deinit();
    try tbm_aw.writer.writeAll(tbs);
    try tbm_aw.writer.writeAll(auth_enc);
    const expected_membership = hmacSha256(&state.secrets.membership_key, tbm_aw.writer.buffered());
    if (parsed_msg.membership_tag.len != 32 or !std.mem.eql(u8, &expected_membership, parsed_msg.membership_tag)) return error.MembershipTagMismatch;

    var cr = Reader{ .data = parsed_msg.content_raw };
    const proposals_bytes = try cr.readOpaque();
    const path_present_byte = try cr.readByte();
    if (path_present_byte > 1) return error.Malformed;
    const path_present = path_present_byte == 1;
    const path_start = cr.pos;

    var resolved_list = std.ArrayList(ResolvedProposal).empty;
    defer {
        for (resolved_list.items) |*resolved| {
            if (resolved.leaf_state) |*leaf| leaf.deinit(allocator);
        }
        resolved_list.deinit(allocator);
    }
    var pr = Reader{ .data = proposals_bytes };
    while (pr.remaining() > 0) {
        const entry_type = try pr.readByte();
        if (entry_type == 1) {
            const entry_start = pr.pos;
            const raw = try parseProposalRaw(&pr);
            _ = raw;
            const resolved = try resolveProposalBody(allocator, proposals_bytes[entry_start..pr.pos], committer);
            try resolved_list.append(allocator, resolved);
        } else if (entry_type == 2) {
            const reference = try pr.readOpaque();
            if (reference.len != 32) return error.Malformed;
            var ref_arr: [32]u8 = undefined;
            @memcpy(&ref_arr, reference);
            const cached = state.proposal_cache.get(ref_arr) orelse return error.ProposalNotFound;
            const resolved = try resolveProposal(allocator, cached);
            try resolved_list.append(allocator, resolved);
        } else {
            return error.Malformed;
        }
    }

    var psk_id_list = std.ArrayList([]const u8).empty;
    defer psk_id_list.deinit(allocator);
    var gce_extensions: ?[]const u8 = null;
    var has_reinit = false;
    for (resolved_list.items) |*resolved_item| {
        if (resolved_item.prop_type == 2 and resolved_item.leaf_state != null) {
            try verifyLeafSignature(allocator, &resolved_item.leaf_state.?, state.group_id, resolved_item.sender_leaf);
        }
        if (resolved_item.prop_type == 4) {
            try psk_id_list.append(allocator, resolved_item.id_raw);
        }
        if (resolved_item.prop_type == 7) {
            if (gce_extensions != null) return error.InvalidProposalList;
            gce_extensions = resolved_item.gce_extensions;
        }
        if (resolved_item.prop_type == 5) has_reinit = true;
    }
    try validateProposalList(state.nodes, resolved_list.items, committer);
    const psk_secret = try computePskSecretCtx(allocator, psk_id_list.items, .{
        .external_psks = external_psks,
        .resumption_psk = state.secrets.resumption_psk,
        .group_id = state.group_id,
        .epoch = state.epoch,
    });
    const effective_extensions: []const u8 = gce_extensions orelse state.group_context_extensions;
    var work = try state.clone();
    errdefer work.deinit();
    var added = std.AutoHashMap(u32, void).init(allocator);
    defer added.deinit();
    try applyProposals(allocator, &work.nodes, resolved_list.items, &added);
    const pre_merge = try cloneNodes(allocator, work.nodes);
    defer freeNodes(allocator, pre_merge);

    var commit_secret: [32]u8 = @splat(0);
    var tree_hash_new: [32]u8 = undefined;
    if (path_present) {
        var update_path = (try parseUpdatePath(allocator, parsed_msg.content_raw, path_start)).path;
        defer update_path.deinit();
        if (update_path.leaf.source != 3) return error.InvalidLeafSource;
        {
            var tbs_aw: std.Io.Writer.Allocating = .init(allocator);
            defer tbs_aw.deinit();
            try tbs_aw.writer.writeAll(update_path.leaf.raw_tbs);
            try writeOpaque(&tbs_aw.writer, state.group_id);
            try writeU32(&tbs_aw.writer, committer);
            try verifyWithLabel(update_path.leaf.signature_key, "LeafNodeTBS", tbs_aw.writer.buffered(), update_path.leaf.signature, allocator);
        }
        if (std.mem.eql(u8, &update_path.leaf.encryption_key, &state.nodes[committer_node_idx].encryption_key)) return error.LeafKeyUnchanged;
        var excluded = std.AutoHashMap(u32, void).init(allocator);
        defer excluded.deinit();
        var added_it = added.iterator();
        while (added_it.next()) |entry| try excluded.put(entry.key_ptr.* * 2, {});
        const filtered = try filteredDirectPath(allocator, pre_merge, committer, &excluded);
        defer allocator.free(filtered);
        if (filtered.len != update_path.nodes.len) return error.FilteredPathMismatch;
        var new_pubs = try allocator.alloc([65]u8, update_path.nodes.len);
        defer allocator.free(new_pubs);
        for (update_path.nodes, 0..) |up_node, i| new_pubs[i] = up_node.encryption_key;
        var chain = try computeParentHashChain(allocator, pre_merge, filtered, committer * 2, new_pubs);
        defer chain.deinit();
        if (update_path.leaf.parent_hash.len != 32 or !std.mem.eql(u8, update_path.leaf.parent_hash, &chain.leaf_ph)) return error.ParentHashMismatch;
        if (filtered.len == 0 and update_path.leaf.parent_hash.len != 0) return error.ParentHashMismatch;

        const leaf_count_pre: u32 = @intCast((paddedTreeLen(pre_merge.len) + 1) / 2);
        const direct = try directPathNodes(allocator, committer * 2, leaf_count_pre);
        defer allocator.free(direct);
        blankStateNode(allocator, &work.nodes[committer_node_idx]);
        for (direct) |parent_idx| blankStateNode(allocator, &work.nodes[parent_idx]);
        const leaf_state = try leafStateFromParsed(allocator, &update_path.leaf);
        work.nodes[committer_node_idx] = leaf_state;
        _ = &leaf_state;
        for (filtered, 0..) |node_idx, i| {
            var parent_node = &work.nodes[node_idx];
            blankStateNode(allocator, parent_node);
            parent_node.present = true;
            parent_node.node_type = 2;
            parent_node.encryption_key = update_path.nodes[i].encryption_key;
            if (chain.fields[i].len > 0) {
                parent_node.parent_hash = try allocator.dupe(u8, chain.fields[i]);
            }
        }
        for (filtered) |node_idx| try refreshRaw(allocator, &work.nodes[node_idx]);
        try refreshRaw(allocator, &work.nodes[committer_node_idx]);
        tree_hash_new = try computeStateTreeHash(allocator, work.nodes);
        const provisional_gc = try encodeGroupContext(allocator, state.group_id, state.epoch + 1, tree_hash_new, state.confirmed_transcript_hash, effective_extensions);
        defer allocator.free(provisional_gc);

        var privs = try snapshotPrivs(allocator, state.nodes);
        defer privs.deinit();
        const copath_leaf_count: u32 = @intCast((paddedTreeLen(pre_merge.len) + 1) / 2);
        var found_ps: ?[32]u8 = null;
        var found_index: usize = 0;
        outer: for (filtered, 0..) |parent_idx, i| {
            const level = nodeLevel(parent_idx);
            const left = parent_idx ^ (@as(u32, 1) << @intCast(level - 1));
            const right = parent_idx ^ (@as(u32, 3) << @intCast(level - 1));
            const copath_child: u32 = if (isAncestorNode(left, committer * 2, copath_leaf_count)) right else left;
            const resolution = try resolutionList(allocator, pre_merge, copath_child, &excluded);
            defer allocator.free(resolution);
            for (resolution, 0..) |res_node, j| {
                const priv = privs.get(res_node) orelse continue;
                if (j >= update_path.nodes[i].ciphertexts.len) continue;
                const kem_bytes = update_path.nodes[i].kem_outputs[j];
                if (kem_bytes.len != 65) continue;
                var kem_arr: [65]u8 = undefined;
                @memcpy(&kem_arr, kem_bytes);
                const decrypted = decryptWithLabel(allocator, priv, "UpdatePathNode", provisional_gc, kem_arr, update_path.nodes[i].ciphertexts[j]) catch continue;
                defer allocator.free(decrypted);
                if (decrypted.len != 32) continue;
                var ps: [32]u8 = undefined;
                @memcpy(&ps, decrypted);
                found_ps = ps;
                found_index = i;
                break :outer;
            }
        }
        const start_ps = found_ps orelse return error.NoDecryptionPath;
        var current_ps = start_ps;
        {
            const kp = try nodeKeyPairFromPathSecret(current_ps);
            if (!std.mem.eql(u8, &kp.public_key, &work.nodes[filtered[found_index]].encryption_key)) return error.PathSecretMismatch;
            work.nodes[filtered[found_index]].priv = kp.secret_key;
        }
        var k = found_index + 1;
        while (k < filtered.len) : (k += 1) {
            current_ps = try deriveSecret(&current_ps, "path");
            const kp = try nodeKeyPairFromPathSecret(current_ps);
            if (!std.mem.eql(u8, &kp.public_key, &work.nodes[filtered[k]].encryption_key)) return error.PathSecretMismatch;
            work.nodes[filtered[k]].priv = kp.secret_key;
        }
        commit_secret = try deriveSecret(&current_ps, "path");
    } else {
        if (resolved_list.items.len == 0) return error.MissingUpdatePath;
        tree_hash_new = try computeStateTreeHash(allocator, work.nodes);
    }

    var confirmed_aw: std.Io.Writer.Allocating = .init(allocator);
    defer confirmed_aw.deinit();
    try writeU16(&confirmed_aw.writer, wire_public_message);
    try confirmed_aw.writer.writeAll(parsed_msg.framed_raw);
    try writeOpaque(&confirmed_aw.writer, parsed_msg.signature);
    var hash_input = try allocator.alloc(u8, 32 + confirmed_aw.writer.buffered().len);
    defer allocator.free(hash_input);
    @memcpy(hash_input[0..32], &state.interim_transcript_hash);
    @memcpy(hash_input[32..], confirmed_aw.writer.buffered());
    var confirmed_new: [32]u8 = undefined;
    Sha256.hash(hash_input, &confirmed_new, .{});
    const new_gc = try encodeGroupContext(allocator, state.group_id, state.epoch + 1, tree_hash_new, confirmed_new, effective_extensions);
    defer allocator.free(new_gc);
    const secrets_new = try deriveEpochSecrets(state.secrets.init_secret, commit_secret, new_gc, psk_secret);
    const expected_tag = hmacSha256(&secrets_new.confirmation_key, &confirmed_new);
    if (parsed_msg.confirmation_tag.len != 32 or !std.mem.eql(u8, &expected_tag, parsed_msg.confirmation_tag)) return error.ConfirmationTagMismatch;
    var interim_input: [1 + 32]u8 = undefined;
    interim_input[0] = 32;
    @memcpy(interim_input[1..], &expected_tag);
    var interim_hash_input = try allocator.alloc(u8, 32 + interim_input.len);
    defer allocator.free(interim_hash_input);
    @memcpy(interim_hash_input[0..32], &confirmed_new);
    @memcpy(interim_hash_input[32..], &interim_input);
    var interim_new: [32]u8 = undefined;
    Sha256.hash(interim_hash_input, &interim_new, .{});
    work.epoch = state.epoch + 1;
    work.confirmed_transcript_hash = confirmed_new;
    work.interim_transcript_hash = interim_new;
    work.tree_hash = tree_hash_new;
    work.secrets = secrets_new;
    if (gce_extensions) |new_ext| {
        if (work.group_context_extensions.len > 0) allocator.free(work.group_context_extensions);
        work.group_context_extensions = try allocator.dupe(u8, new_ext);
    }
    if (has_reinit) {
        work.reinit_pending = true;
        work.my_leaf = null;
    }
    if (work.my_leaf) |my_leaf| {
        const my_node_idx: usize = @intCast(my_leaf * 2);
        if (my_node_idx >= work.nodes.len or !work.nodes[my_node_idx].present) work.my_leaf = null;
    }
    state.deinit();
    state.* = work;
}

pub const ProposalInput = struct {
    message: []const u8,
    by_ref: bool = true,
};

pub const CreateCommitResult = struct {
    commit_message: []u8,
    welcome_message: ?[]u8,
    next_state: GroupState,
};

fn encodeUpdatePath(allocator: std.mem.Allocator, leaf_bytes: []const u8, filtered_pubs: []const [65]u8, ciphertexts_per_node: []const []HpkeCiphertext) ![]u8 {
    var nodes_aw: std.Io.Writer.Allocating = .init(allocator);
    defer nodes_aw.deinit();
    for (filtered_pubs, 0..) |pub_key, i| {
        try writeOpaque(&nodes_aw.writer, &pub_key);
        var cts_aw: std.Io.Writer.Allocating = .init(allocator);
        defer cts_aw.deinit();
        for (ciphertexts_per_node[i]) |ct| {
            try writeOpaque(&cts_aw.writer, &ct.kem_output);
            try writeOpaque(&cts_aw.writer, ct.ciphertext);
        }
        try writeOpaque(&nodes_aw.writer, cts_aw.writer.buffered());
    }
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try aw.writer.writeAll(leaf_bytes);
    try writeOpaque(&aw.writer, nodes_aw.writer.buffered());
    return aw.toOwnedSlice();
}

pub fn createCommit(io: std.Io, allocator: std.mem.Allocator, state: *const GroupState, inputs: []const ProposalInput, include_path: bool) !CreateCommitResult {
    return createCommitWithPsks(io, allocator, state, inputs, include_path, &.{});
}

pub fn createCommitWithPsks(io: std.Io, allocator: std.mem.Allocator, state: *const GroupState, inputs: []const ProposalInput, include_path: bool, external_psks: []const ExternalPsk) !CreateCommitResult {
    const my_leaf = state.my_leaf orelse return error.NotAMember;
    var work = try state.clone();
    errdefer work.deinit();
    var resolved_list = std.ArrayList(ResolvedProposal).empty;
    defer {
        for (resolved_list.items) |*resolved| {
            if (resolved.leaf_state) |*leaf| leaf.deinit(allocator);
        }
        resolved_list.deinit(allocator);
    }
    var added_kps = std.ArrayList(ResolvedProposal).empty;
    defer added_kps.deinit(allocator);
    var proposals_ref_bytes_list = std.ArrayList([]u8).empty;
    defer {
        for (proposals_ref_bytes_list.items) |item| allocator.free(item);
        proposals_ref_bytes_list.deinit(allocator);
    }
    var path_required = inputs.len == 0;
    var ac_copies = std.ArrayList([]const u8).empty;
    defer {
        for (ac_copies.items) |ac| allocator.free(@constCast(ac));
        ac_copies.deinit(allocator);
    }
    for (inputs) |input| {
        try verifyProposalMessage(state, input.message);
        const parsed_msg = try parsePublicMessageWithAllocator(allocator, input.message, 0);
        try ac_copies.append(allocator, parsed_msg.authenticated_content);
        if (parsed_msg.content_type != 2) return error.InvalidContentType;
        const resolved = try resolveProposal(allocator, parsed_msg.authenticated_content);
        if (resolved.prop_type == 2 or resolved.prop_type == 3) path_required = true;
        try resolved_list.append(allocator, resolved);
        if (input.by_ref) {
            const reference_is = refHash("MLS 1.0 Proposal Reference", parsed_msg.authenticated_content);
            var ref_aw: std.Io.Writer.Allocating = .init(allocator);
            errdefer ref_aw.deinit();
            try ref_aw.writer.writeByte(2);
            try writeOpaque(&ref_aw.writer, &reference_is);
            try proposals_ref_bytes_list.append(allocator, try ref_aw.toOwnedSlice());
        } else {
            var val_aw: std.Io.Writer.Allocating = .init(allocator);
            errdefer val_aw.deinit();
            try val_aw.writer.writeByte(1);
            try val_aw.writer.writeAll(parsed_msg.content_raw);
            try proposals_ref_bytes_list.append(allocator, try val_aw.toOwnedSlice());
        }
    }
    var psk_id_list = std.ArrayList([]const u8).empty;
    defer psk_id_list.deinit(allocator);
    var gce_extensions: ?[]const u8 = null;
    for (resolved_list.items) |*resolved_item| {
        if (resolved_item.prop_type == 2 and resolved_item.leaf_state != null) {
            try verifyLeafSignature(allocator, &resolved_item.leaf_state.?, state.group_id, resolved_item.sender_leaf);
        }
        if (resolved_item.prop_type == 4) try psk_id_list.append(allocator, resolved_item.id_raw);
        if (resolved_item.prop_type == 5) return error.UnsupportedReInitProposal;
        if (resolved_item.prop_type == 7) {
            if (gce_extensions != null) return error.InvalidProposalList;
            gce_extensions = resolved_item.gce_extensions;
        }
    }
    if (gce_extensions) |ext_content| {
        var er = Reader{ .data = ext_content };
        while (er.remaining() > 0) {
            const ext_type = try er.readU16();
            _ = try er.readOpaque();
            if (ext_type == 0x0003) return error.UnsupportedExtension;
        }
    }
    try validateProposalList(state.nodes, resolved_list.items, my_leaf);
    const psk_secret = try computePskSecretCtx(allocator, psk_id_list.items, .{
        .external_psks = external_psks,
        .resumption_psk = state.secrets.resumption_psk,
        .group_id = state.group_id,
        .epoch = state.epoch,
    });
    const effective_extensions: []const u8 = gce_extensions orelse state.group_context_extensions;
    var added = std.AutoHashMap(u32, void).init(allocator);
    defer added.deinit();
    for (resolved_list.items) |*resolved| {
        if (resolved.prop_type == 1) {
            try added_kps.append(allocator, resolved.*);
        }
    }
    try applyProposals(allocator, &work.nodes, resolved_list.items, &added);
    const pre_merge = try cloneNodes(allocator, work.nodes);
    defer freeNodes(allocator, pre_merge);

    var commit_secret: [32]u8 = @splat(0);
    var update_path_bytes: ?[]u8 = null;
    defer if (update_path_bytes) |bytes| allocator.free(bytes);
    var tree_hash_new: [32]u8 = undefined;
    var direct_path_secrets = std.ArrayList([32]u8).empty;
    defer direct_path_secrets.deinit(allocator);
    var direct_nodes_list: []u32 = &.{};
    if (include_path or path_required) {
        const leaf_count_pre: u32 = @intCast((paddedTreeLen(pre_merge.len) + 1) / 2);
        const direct = try directPathNodes(allocator, my_leaf * 2, leaf_count_pre);
        defer allocator.free(direct);
        direct_nodes_list = try allocator.dupe(u32, direct);
        var leaf_secret: [32]u8 = undefined;
        io.random(&leaf_secret);
        const leaf_node_secret = try deriveSecret(&leaf_secret, "node");
        const leaf_kp = try hpke.deriveKeyPairP256(leaf_node_secret);
        var current_ps = try deriveSecret(&leaf_secret, "path");
        var direct_kps = try allocator.alloc(hpke.P256KeyPair, direct.len);
        defer allocator.free(direct_kps);
        for (direct, 0..) |_, i| {
            if (i > 0) current_ps = try deriveSecret(&current_ps, "path");
            try direct_path_secrets.append(allocator, current_ps);
            direct_kps[i] = try nodeKeyPairFromPathSecret(current_ps);
        }
        if (direct.len == 0) {
            commit_secret = try deriveSecret(&current_ps, "path");
        } else {
            commit_secret = try deriveSecret(&direct_path_secrets.items[direct_path_secrets.items.len - 1], "path");
        }
        var excluded = std.AutoHashMap(u32, void).init(allocator);
        defer excluded.deinit();
        var added_it = added.iterator();
        while (added_it.next()) |entry| try excluded.put(entry.key_ptr.* * 2, {});
        const filtered = try filteredDirectPath(allocator, pre_merge, my_leaf, &excluded);
        defer allocator.free(filtered);
        var filtered_pubs = try allocator.alloc([65]u8, filtered.len);
        defer allocator.free(filtered_pubs);
        var filtered_direct_idx = try allocator.alloc(usize, filtered.len);
        defer allocator.free(filtered_direct_idx);
        for (filtered, 0..) |node_idx, i| {
            var found_idx: usize = 0;
            var found = false;
            for (direct, 0..) |direct_node, di| {
                if (direct_node == node_idx) {
                    found_idx = di;
                    found = true;
                    break;
                }
            }
            if (!found) return error.FilteredPathMismatch;
            filtered_direct_idx[i] = found_idx;
            filtered_pubs[i] = direct_kps[found_idx].public_key;
        }
        var chain = try computeParentHashChain(allocator, pre_merge, filtered, my_leaf * 2, filtered_pubs);
        defer chain.deinit();
        const leaf_count_work: u32 = @intCast((paddedTreeLen(work.nodes.len) + 1) / 2);
        const direct_work = try directPathNodes(allocator, my_leaf * 2, leaf_count_work);
        defer allocator.free(direct_work);
        blankStateNode(allocator, &work.nodes[@intCast(my_leaf * 2)]);
        for (direct_work) |parent_idx| blankStateNode(allocator, &work.nodes[parent_idx]);
        var new_leaf = pre_merge[@intCast(my_leaf * 2)].clone(allocator) catch return error.OutOfMemory;
        new_leaf.leaf_source = 3;
        new_leaf.encryption_key = leaf_kp.public_key;
        if (new_leaf.parent_hash.len > 0) {
            allocator.free(new_leaf.parent_hash);
            new_leaf.parent_hash = "";
        }
        if (new_leaf.signature.len > 0) {
            allocator.free(new_leaf.signature);
            new_leaf.signature = "";
        }
        new_leaf.priv = leaf_kp.secret_key;
        work.nodes[@intCast(my_leaf * 2)] = new_leaf;
        for (filtered, 0..) |node_idx, i| {
            var parent_node = &work.nodes[node_idx];
            blankStateNode(allocator, parent_node);
            parent_node.present = true;
            parent_node.node_type = 2;
            parent_node.encryption_key = filtered_pubs[i];
            if (chain.fields[i].len > 0) parent_node.parent_hash = try allocator.dupe(u8, chain.fields[i]);
            parent_node.priv = direct_kps[filtered_direct_idx[i]].secret_key;
        }
        if (chain.leaf_ph_owned.len > 0) {
            if (work.nodes[@intCast(my_leaf * 2)].parent_hash.len > 0) allocator.free(work.nodes[@intCast(my_leaf * 2)].parent_hash);
            work.nodes[@intCast(my_leaf * 2)].parent_hash = try allocator.dupe(u8, chain.leaf_ph_owned);
        }
        for (filtered) |node_idx| try refreshRaw(allocator, &work.nodes[node_idx]);
        {
            const leaf_tbs_plain = try encodeLeafNodeTbs(allocator, &work.nodes[@intCast(my_leaf * 2)]);
            defer allocator.free(leaf_tbs_plain);
            var leaf_tbs_aw: std.Io.Writer.Allocating = .init(allocator);
            defer leaf_tbs_aw.deinit();
            try leaf_tbs_aw.writer.writeAll(leaf_tbs_plain);
            try writeOpaque(&leaf_tbs_aw.writer, state.group_id);
            try writeU32(&leaf_tbs_aw.writer, my_leaf);
            const signature = try signWithLabel(io, allocator, state.my_signature_priv, "LeafNodeTBS", leaf_tbs_aw.writer.buffered());
            if (work.nodes[@intCast(my_leaf * 2)].signature.len > 0) allocator.free(work.nodes[@intCast(my_leaf * 2)].signature);
            work.nodes[@intCast(my_leaf * 2)].signature = signature;
        }
        try refreshRaw(allocator, &work.nodes[@intCast(my_leaf * 2)]);
        tree_hash_new = try computeStateTreeHash(allocator, work.nodes);
        const provisional_gc = try encodeGroupContext(allocator, state.group_id, state.epoch + 1, tree_hash_new, state.confirmed_transcript_hash, effective_extensions);
        defer allocator.free(provisional_gc);
        var ciphertexts_per_node = try allocator.alloc([]HpkeCiphertext, filtered.len);
        defer {
            for (ciphertexts_per_node) |cts| {
                for (cts) |ct| allocator.free(ct.ciphertext);
                allocator.free(cts);
            }
            allocator.free(ciphertexts_per_node);
        }
        for (filtered, 0..) |parent_idx, i| {
            const level = nodeLevel(parent_idx);
            const left = parent_idx ^ (@as(u32, 1) << @intCast(level - 1));
            const right = parent_idx ^ (@as(u32, 3) << @intCast(level - 1));
            const copath_child: u32 = if (isAncestorNode(left, my_leaf * 2, leaf_count_pre)) right else left;
            const resolution = try resolutionList(allocator, pre_merge, copath_child, &excluded);
            defer allocator.free(resolution);
            var cts = try allocator.alloc(HpkeCiphertext, resolution.len);
            for (resolution, 0..) |res_node, j| {
                const enc = try encryptWithLabel(io, allocator, pre_merge[res_node].encryption_key, "UpdatePathNode", provisional_gc, &direct_path_secrets.items[filtered_direct_idx[i]]);
                cts[j] = enc;
            }
            ciphertexts_per_node[i] = cts;
        }
        const leaf_bytes = try allocator.dupe(u8, work.nodes[@intCast(my_leaf * 2)].raw_content);
        defer allocator.free(leaf_bytes);
        update_path_bytes = try encodeUpdatePath(allocator, leaf_bytes, filtered_pubs, ciphertexts_per_node);
    } else {
        tree_hash_new = try computeStateTreeHash(allocator, work.nodes);
    }

    var proposals_aw: std.Io.Writer.Allocating = .init(allocator);
    defer proposals_aw.deinit();
    for (proposals_ref_bytes_list.items) |entry| try proposals_aw.writer.writeAll(entry);
    var commit_aw: std.Io.Writer.Allocating = .init(allocator);
    defer commit_aw.deinit();
    try writeOpaque(&commit_aw.writer, proposals_aw.writer.buffered());
    if (update_path_bytes) |up_bytes| {
        try commit_aw.writer.writeByte(1);
        try commit_aw.writer.writeAll(up_bytes);
    } else {
        try commit_aw.writer.writeByte(0);
    }
    const framed = try encodeFramedContent(allocator, state.group_id, state.epoch, 1, my_leaf, 3, commit_aw.writer.buffered());
    defer allocator.free(framed);
    const old_gc_bytes = try state.groupContextBytes();
    defer allocator.free(old_gc_bytes);
    const tbs = try framedContentTbs(allocator, framed, old_gc_bytes);
    defer allocator.free(tbs);
    const signature = try signWithLabel(io, allocator, state.my_signature_priv, "FramedContentTBS", tbs);
    defer allocator.free(signature);
    var confirmed_aw: std.Io.Writer.Allocating = .init(allocator);
    defer confirmed_aw.deinit();
    try writeU16(&confirmed_aw.writer, wire_public_message);
    try confirmed_aw.writer.writeAll(framed);
    try writeOpaque(&confirmed_aw.writer, signature);
    var confirmed_input = try allocator.alloc(u8, 32 + confirmed_aw.writer.buffered().len);
    defer allocator.free(confirmed_input);
    @memcpy(confirmed_input[0..32], &state.interim_transcript_hash);
    @memcpy(confirmed_input[32..], confirmed_aw.writer.buffered());
    var confirmed_new: [32]u8 = undefined;
    Sha256.hash(confirmed_input, &confirmed_new, .{});
    const new_gc = try encodeGroupContext(allocator, state.group_id, state.epoch + 1, tree_hash_new, confirmed_new, effective_extensions);
    defer allocator.free(new_gc);
    const secrets_new = try deriveEpochSecrets(state.secrets.init_secret, commit_secret, new_gc, psk_secret);
    const confirmation_tag = hmacSha256(&secrets_new.confirmation_key, &confirmed_new);
    const auth_enc = try authenticatedContentAuth(allocator, signature, &confirmation_tag);
    defer allocator.free(auth_enc);
    var tbm_aw: std.Io.Writer.Allocating = .init(allocator);
    defer tbm_aw.deinit();
    try tbm_aw.writer.writeAll(tbs);
    try tbm_aw.writer.writeAll(auth_enc);
    const membership_tag = hmacSha256(&state.secrets.membership_key, tbm_aw.writer.buffered());
    var public_aw: std.Io.Writer.Allocating = .init(allocator);
    defer public_aw.deinit();
    try public_aw.writer.writeAll(framed);
    try public_aw.writer.writeAll(auth_enc);
    try writeOpaque(&public_aw.writer, &membership_tag);
    var message_aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer message_aw.deinit();
    try writeU16(&message_aw.writer, protocol_version);
    try writeU16(&message_aw.writer, wire_public_message);
    try message_aw.writer.writeAll(public_aw.writer.buffered());
    const commit_message = try message_aw.toOwnedSlice();

    var welcome_message: ?[]u8 = null;
    if (added_kps.items.len > 0) {
        var ext_aw: std.Io.Writer.Allocating = .init(allocator);
        defer ext_aw.deinit();
        const tree_ext = try encodeRatchetTreeExtension(allocator, work.nodes);
        defer allocator.free(tree_ext);
        try writeU16(&ext_aw.writer, ext_ratchet_tree);
        try writeOpaque(&ext_aw.writer, tree_ext);
        var gi_aw: std.Io.Writer.Allocating = .init(allocator);
        defer gi_aw.deinit();
        try gi_aw.writer.writeAll(new_gc);
        try writeOpaque(&gi_aw.writer, ext_aw.writer.buffered());
        try writeOpaque(&gi_aw.writer, &confirmation_tag);
        try writeU32(&gi_aw.writer, my_leaf);
        const gi_tbs_len = gi_aw.writer.buffered().len;
        const gi_signature = try signWithLabel(io, allocator, state.my_signature_priv, "GroupInfoTBS", gi_aw.writer.buffered()[0..gi_tbs_len]);
        defer allocator.free(gi_signature);
        try writeOpaque(&gi_aw.writer, gi_signature);
        const member_secret = extractSecret(&secrets_new.joiner_secret, &psk_secret);
        const welcome_secret = try deriveSecret(&member_secret, "welcome");
        var welcome_key: [Nk]u8 = undefined;
        var welcome_nonce: [Nn]u8 = undefined;
        try expandWithLabel(&welcome_secret, "key", "", &welcome_key);
        try expandWithLabel(&welcome_secret, "nonce", "", &welcome_nonce);
        var group_info_ct = try allocator.alloc(u8, gi_aw.writer.buffered().len + 16);
        defer allocator.free(group_info_ct);
        var gi_tag: [16]u8 = undefined;
        Aes128Gcm.encrypt(group_info_ct[0..gi_aw.writer.buffered().len], &gi_tag, gi_aw.writer.buffered(), "", welcome_nonce, welcome_key);
        @memcpy(group_info_ct[gi_aw.writer.buffered().len..], &gi_tag);
        var secrets_aw: std.Io.Writer.Allocating = .init(allocator);
        defer secrets_aw.deinit();
        const leaf_count_new: u32 = @intCast((paddedTreeLen(work.nodes.len) + 1) / 2);
        for (added_kps.items) |added_kp| {
            var added_leaf_idx: u32 = 0;
            var found_added = false;
            {
                for (work.nodes, 0..) |node, idx| {
                    if (idx % 2 == 0 and node.present and added_kp.leaf_state != null and std.mem.eql(u8, &node.signature_key, &added_kp.leaf_state.?.signature_key)) {
                        added_leaf_idx = @intCast(idx / 2);
                        found_added = true;
                        break;
                    }
                }
            }
            if (!found_added) return error.AddedLeafNotFound;
            const ancestor = try commonAncestorNode(my_leaf * 2, added_leaf_idx * 2, leaf_count_new, allocator);
            var path_secret_for_member: [32]u8 = @splat(0);
            var ps_found = false;
            for (direct_nodes_list, 0..) |direct_node, di| {
                if (direct_node == ancestor) {
                    path_secret_for_member = direct_path_secrets.items[di];
                    ps_found = true;
                    break;
                }
            }
            if (!ps_found) return error.NoCommonAncestor;
            var gs_aw: std.Io.Writer.Allocating = .init(allocator);
            defer gs_aw.deinit();
            try writeOpaque(&gs_aw.writer, &secrets_new.joiner_secret);
            try gs_aw.writer.writeByte(1);
            try writeOpaque(&gs_aw.writer, &path_secret_for_member);
            try writeVarint(&gs_aw.writer, 0);
            const enc = try encryptWithLabel(io, allocator, added_kp.kp_init_key, "Welcome", group_info_ct, gs_aw.writer.buffered());
            defer allocator.free(enc.ciphertext);
            try writeOpaque(&secrets_aw.writer, &added_kp.kp_ref);
            try writeOpaque(&secrets_aw.writer, &enc.kem_output);
            try writeOpaque(&secrets_aw.writer, enc.ciphertext);
        }
        var welcome_aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer welcome_aw.deinit();
        try writeU16(&welcome_aw.writer, cipher_suite);
        try writeOpaque(&welcome_aw.writer, secrets_aw.writer.buffered());
        try writeOpaque(&welcome_aw.writer, group_info_ct);
        welcome_message = try welcome_aw.toOwnedSlice();
    }
    var interim_input: [1 + 32]u8 = undefined;
    interim_input[0] = 32;
    @memcpy(interim_input[1..], &confirmation_tag);
    var interim_hash_input = try allocator.alloc(u8, 32 + interim_input.len);
    defer allocator.free(interim_hash_input);
    @memcpy(interim_hash_input[0..32], &confirmed_new);
    @memcpy(interim_hash_input[32..], &interim_input);
    var interim_new: [32]u8 = undefined;
    Sha256.hash(interim_hash_input, &interim_new, .{});
    work.epoch = state.epoch + 1;
    work.confirmed_transcript_hash = confirmed_new;
    work.interim_transcript_hash = interim_new;
    work.tree_hash = tree_hash_new;
    work.secrets = secrets_new;
    if (gce_extensions) |new_ext| {
        if (work.group_context_extensions.len > 0) allocator.free(work.group_context_extensions);
        work.group_context_extensions = try allocator.dupe(u8, new_ext);
    }
    if (direct_nodes_list.len > 0) allocator.free(direct_nodes_list);
    return .{ .commit_message = commit_message, .welcome_message = welcome_message, .next_state = work };
}

pub const ExternalSenderInfo = struct {
    signature_key: [65]u8,
    credential_type: u16,
    identity: []const u8,
};

pub fn parseExternalSenders(allocator: std.mem.Allocator, extensions_content: []const u8) ![]ExternalSenderInfo {
    var result = std.ArrayList(ExternalSenderInfo).empty;
    errdefer result.deinit(allocator);
    var r = Reader{ .data = extensions_content };
    while (r.remaining() > 0) {
        const ext_type = try r.readU16();
        const ext_data = try r.readOpaque();
        if (ext_type != ext_external_senders) continue;
        var dr = Reader{ .data = ext_data };
        const total = try dr.readVarint();
        if (total > dr.remaining()) return error.Malformed;
        const end = dr.pos + @as(usize, @intCast(total));
        while (dr.pos < end) {
            const key_bytes = try dr.readOpaque();
            if (key_bytes.len != 65) return error.Malformed;
            var key_arr: [65]u8 = undefined;
            @memcpy(&key_arr, key_bytes);
            const cred_type = try dr.readU16();
            const identity = try dr.readOpaque();
            try result.append(allocator, .{ .signature_key = key_arr, .credential_type = cred_type, .identity = identity });
        }
        if (dr.pos != end) return error.Malformed;
    }
    return result.toOwnedSlice(allocator);
}

pub fn verifyLeafSignature(allocator: std.mem.Allocator, node: *const TreeNodeState, group_id: []const u8, leaf_index: u32) !void {
    const tbs_plain = try encodeLeafNodeTbs(allocator, node);
    defer allocator.free(tbs_plain);
    if (node.leaf_source == 2 or node.leaf_source == 3) {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        try aw.writer.writeAll(tbs_plain);
        try writeOpaque(&aw.writer, group_id);
        try writeU32(&aw.writer, leaf_index);
        try verifyWithLabel(node.signature_key, "LeafNodeTBS", aw.writer.buffered(), node.signature, allocator);
    } else {
        try verifyWithLabel(node.signature_key, "LeafNodeTBS", tbs_plain, node.signature, allocator);
    }
}

pub fn encodeExternalPskId(allocator: std.mem.Allocator, psk_id: []const u8, nonce: [32]u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try aw.writer.writeByte(1);
    try writeOpaque(&aw.writer, psk_id);
    try writeOpaque(&aw.writer, &nonce);
    return aw.toOwnedSlice();
}

pub fn encodePskProposalBody(allocator: std.mem.Allocator, psk_id_raw: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeU16(&aw.writer, 4);
    try aw.writer.writeAll(psk_id_raw);
    return aw.toOwnedSlice();
}

pub fn createProposal(io: std.Io, allocator: std.mem.Allocator, state: *const GroupState, proposal_body: []const u8) ![]u8 {
    const my_leaf = state.my_leaf orelse return error.NotAMember;
    const framed = try encodeFramedContent(allocator, state.group_id, state.epoch, 1, my_leaf, 2, proposal_body);
    defer allocator.free(framed);
    const gc_bytes = try state.groupContextBytes();
    defer allocator.free(gc_bytes);
    const tbs = try framedContentTbs(allocator, framed, gc_bytes);
    defer allocator.free(tbs);
    const signature = try signWithLabel(io, allocator, state.my_signature_priv, "FramedContentTBS", tbs);
    defer allocator.free(signature);
    const auth_enc = try authenticatedContentAuth(allocator, signature, null);
    defer allocator.free(auth_enc);
    var tbm_aw: std.Io.Writer.Allocating = .init(allocator);
    defer tbm_aw.deinit();
    try tbm_aw.writer.writeAll(tbs);
    try tbm_aw.writer.writeAll(auth_enc);
    const membership_tag = hmacSha256(&state.secrets.membership_key, tbm_aw.writer.buffered());
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeU16(&aw.writer, protocol_version);
    try writeU16(&aw.writer, wire_public_message);
    try aw.writer.writeAll(framed);
    try aw.writer.writeAll(auth_enc);
    try writeOpaque(&aw.writer, &membership_tag);
    return aw.toOwnedSlice();
}

pub fn verifyProposalMessage(state: *const GroupState, message: []const u8) !void {
    const allocator = state.allocator;
    const parsed = try parsePublicMessageWithAllocator(allocator, message, 0);
    defer allocator.free(parsed.authenticated_content);
    if (parsed.content_type != 2) return error.InvalidContentType;
    if (!std.mem.eql(u8, parsed.group_id, state.group_id)) return error.GroupMismatch;
    if (parsed.epoch != state.epoch) return error.EpochMismatch;
    const gc_bytes = if (parsed.sender_type == 1 or parsed.sender_type == 4) blk: {
        const bytes = try state.groupContextBytes();
        break :blk bytes;
    } else try allocator.alloc(u8, 0);
    defer allocator.free(gc_bytes);
    const tbs = try framedContentTbs(allocator, parsed.framed_raw, gc_bytes);
    defer allocator.free(tbs);
    var pub_key: [65]u8 = @splat(0);
    switch (parsed.sender_type) {
        1 => {
            const leaf_node_idx: usize = @intCast(parsed.sender_index * 2);
            if (leaf_node_idx >= state.nodes.len or !state.nodes[leaf_node_idx].present) return error.InvalidSender;
            pub_key = state.nodes[leaf_node_idx].signature_key;
        },
        2 => {
            const senders = try parseExternalSenders(allocator, state.group_context_extensions);
            defer allocator.free(senders);
            if (parsed.sender_index >= senders.len) return error.InvalidSender;
            pub_key = senders[parsed.sender_index].signature_key;
        },
        3 => {
            var resolved = try resolveProposal(allocator, parsed.authenticated_content);
            defer {
                if (resolved.leaf_state) |*leaf| leaf.deinit(allocator);
            }
            const leaf_state = resolved.leaf_state orelse return error.InvalidSender;
            pub_key = leaf_state.signature_key;
        },
        else => return error.InvalidSenderType,
    }
    try verifyWithLabel(pub_key, "FramedContentTBS", tbs, parsed.signature, allocator);
    if (parsed.sender_type == 1) {
        const auth_enc = try authenticatedContentAuth(allocator, parsed.signature, null);
        defer allocator.free(auth_enc);
        var tbm_aw: std.Io.Writer.Allocating = .init(allocator);
        defer tbm_aw.deinit();
        try tbm_aw.writer.writeAll(tbs);
        try tbm_aw.writer.writeAll(auth_enc);
        const expected_tag = hmacSha256(&state.secrets.membership_key, tbm_aw.writer.buffered());
        if (parsed.membership_tag.len != 32 or !std.mem.eql(u8, &expected_tag, parsed.membership_tag)) return error.MembershipTagMismatch;
    }
}

fn validateProposalList(nodes: []const TreeNodeState, proposals: []const ResolvedProposal, committer_leaf: ?u32) !void {
    for (proposals, 0..) |proposal, i| {
        if (proposal.prop_type == 3) {
            if (committer_leaf) |committer| {
                if (proposal.remove_index == committer) return error.InvalidProposalList;
            }
            for (proposals[0..i]) |earlier| {
                if (earlier.prop_type == 3 and earlier.remove_index == proposal.remove_index) return error.InvalidProposalList;
                if (earlier.prop_type == 2 and earlier.sender_leaf == proposal.remove_index) return error.InvalidProposalList;
            }
        }
        if (proposal.prop_type == 2) {
            for (proposals[0..i]) |earlier| {
                if (earlier.prop_type == 2 and earlier.sender_leaf == proposal.sender_leaf) return error.InvalidProposalList;
                if (earlier.prop_type == 3 and earlier.remove_index == proposal.sender_leaf) return error.InvalidProposalList;
            }
        }
        if (proposal.prop_type == 1 and proposal.leaf_state != null) {
            const sig_key = proposal.leaf_state.?.signature_key;
            for (proposals[0..i]) |earlier| {
                if (earlier.prop_type == 1 and earlier.leaf_state != null and std.mem.eql(u8, &earlier.leaf_state.?.signature_key, &sig_key)) return error.InvalidProposalList;
            }
            for (nodes, 0..) |node, idx| {
                if (idx % 2 != 0 or !node.present or node.node_type != 1) continue;
                if (!std.mem.eql(u8, &node.signature_key, &sig_key)) continue;
                var removed = false;
                for (proposals) |candidate| {
                    if (candidate.prop_type == 3 and candidate.remove_index == idx / 2) removed = true;
                }
                if (!removed) return error.InvalidProposalList;
            }
        }
    }
}

fn nextNonBlankParentAbove(nodes: []const TreeNodeState, node_index: u32) ?u32 {
    const leaf_count: u32 = @intCast((paddedTreeLen(nodes.len) + 1) / 2);
    const root = treeRoot(leaf_count);
    var current = node_index;
    while (current != root) {
        current = treeParent(current, leaf_count);
        if (current < nodes.len and nodes[current].present and nodes[current].node_type == 2) return current;
    }
    return null;
}

fn parentHashChainVerifies(allocator: std.mem.Allocator, nodes: []const TreeNodeState, leaf_node: u32, target_parent: u32) !bool {
    const leaf_count: u32 = @intCast((paddedTreeLen(nodes.len) + 1) / 2);
    var current = leaf_node;
    while (current != target_parent) {
        const next = nextNonBlankParentAbove(nodes, current) orelse return false;
        const orig = try originalSiblingHash(allocator, nodes, next, current);
        const computed = try parentHashValue(allocator, nodes[next].encryption_key, nodes[next].parent_hash, orig);
        if (!std.mem.eql(u8, &computed, nodes[current].parent_hash)) return false;
        const level = nodeLevel(next);
        const left = next ^ (@as(u32, 1) << @intCast(level - 1));
        const right = next ^ (@as(u32, 3) << @intCast(level - 1));
        const child_on_path: u32 = if (isAncestorNode(left, current, leaf_count)) left else right;
        const resolution = try resolutionList(allocator, nodes, child_on_path, null);
        defer allocator.free(resolution);
        var in_resolution = false;
        for (resolution) |entry| {
            if (entry == current) in_resolution = true;
        }
        if (!in_resolution) return false;
        var expected = std.ArrayList(u32).empty;
        defer expected.deinit(allocator);
        for (resolution) |entry| {
            if (entry % 2 == 0 and entry != current) try expected.append(allocator, entry / 2);
        }
        var actual_count: usize = 0;
        for (nodes[next].unmerged_leaves) |leaf_idx| {
            if (isAncestorNode(child_on_path, leaf_idx * 2, leaf_count)) actual_count += 1;
        }
        if (actual_count != expected.items.len) return false;
        var match_count: usize = 0;
        for (expected.items) |expected_leaf| {
            for (nodes[next].unmerged_leaves) |leaf_idx| {
                if (leaf_idx == expected_leaf and isAncestorNode(child_on_path, leaf_idx * 2, leaf_count)) match_count += 1;
            }
        }
        if (match_count != expected.items.len) return false;
        current = next;
    }
    return true;
}

pub fn validateTreeParentHashes(allocator: std.mem.Allocator, nodes: []const TreeNodeState) !void {
    const leaf_count: u32 = @intCast((paddedTreeLen(nodes.len) + 1) / 2);
    const root = treeRoot(leaf_count);
    if (root < nodes.len and nodes[root].present and nodes[root].parent_hash.len != 0) return error.ParentHashInvalid;
    for (nodes, 0..) |node, idx| {
        if (!node.present or node.node_type != 2) continue;
        const parent_idx: u32 = @intCast(idx);
        var found = false;
        for (nodes, 0..) |candidate, candidate_idx| {
            if (candidate_idx % 2 != 0 or !candidate.present or candidate.node_type != 1 or candidate.leaf_source != 3) continue;
            const leaf_node: u32 = @intCast(candidate_idx);
            if (!isAncestorNode(parent_idx, leaf_node, leaf_count)) continue;
            if (try parentHashChainVerifies(allocator, nodes, leaf_node, parent_idx)) {
                found = true;
                break;
            }
        }
        if (!found) return error.ParentHashInvalid;
    }
}

pub fn displayableCode(allocator: std.mem.Allocator, input: []const u8, total_digits: usize, group_digits: usize) ![]u8 {
    if (group_digits == 0 or group_digits >= 8 or total_digits == 0 or total_digits % group_digits != 0) return error.InvalidDisplayableCode;
    var chunk_bytes: usize = 1;
    var modulus: u64 = 10;
    var pow10: u64 = 10;
    while (pow10 < std.math.pow(u64, 10, @intCast(group_digits))) : (pow10 *= 10) {}
    modulus = pow10;
    while (std.math.pow(u64, 256, @intCast(chunk_bytes)) < modulus) chunk_bytes += 1;
    const groups = total_digits / group_digits;
    if (input.len < groups * chunk_bytes) return error.InvalidDisplayableCode;
    const out = try allocator.alloc(u8, total_digits + (groups - 1));
    errdefer allocator.free(out);
    var pos: usize = 0;
    for (0..groups) |g| {
        if (g > 0) {
            out[pos] = ' ';
            pos += 1;
        }
        var value: u64 = 0;
        for (input[g * chunk_bytes .. (g + 1) * chunk_bytes]) |byte| {
            value = (value << 8) | byte;
        }
        value %= modulus;
        var remaining = value;
        var digit_pos = pos + group_digits;
        while (digit_pos > pos) {
            digit_pos -= 1;
            out[digit_pos] = @intCast('0' + (remaining % 10));
            remaining /= 10;
        }
        pos += group_digits;
    }
    return out;
}

pub fn epochAuthenticatorCode(allocator: std.mem.Allocator, secrets: *const EpochSecrets) ![]u8 {
    return displayableCode(allocator, &secrets.epoch_authenticator, 30, 5);
}

pub const fingerprint_salt = [_]u8{ 0x24, 0xca, 0xb1, 0x7a, 0x7a, 0xf8, 0xec, 0x2b, 0x82, 0xb4, 0x12, 0xb9, 0x2d, 0xab, 0x19, 0x2e };

pub fn pairwiseFingerprint(allocator: std.mem.Allocator, user_a: u64, pub_a: [65]u8, user_b: u64, pub_b: [65]u8) ![64]u8 {
    var buf_a: [75]u8 = undefined;
    var buf_b: [75]u8 = undefined;
    buf_a[0] = 0;
    buf_a[1] = 0;
    @memcpy(buf_a[2..67], &pub_a);
    std.mem.writeInt(u64, buf_a[67..75], user_a, .big);
    buf_b[0] = 0;
    buf_b[1] = 0;
    @memcpy(buf_b[2..67], &pub_b);
    std.mem.writeInt(u64, buf_b[67..75], user_b, .big);
    const first = if (std.mem.order(u8, &buf_a, &buf_b) == .lt) buf_a else buf_b;
    const second = if (std.mem.order(u8, &buf_a, &buf_b) == .lt) buf_b else buf_a;
    var password: [150]u8 = undefined;
    @memcpy(password[0..75], &first);
    @memcpy(password[75..150], &second);
    var out: [64]u8 = undefined;
    try std.crypto.pwhash.scrypt.kdf(allocator, &out, &password, &fingerprint_salt, .{ .ln = 14, .r = 8, .p = 2 });
    return out;
}

pub fn pairwiseVerificationCode(allocator: std.mem.Allocator, user_a: u64, pub_a: [65]u8, user_b: u64, pub_b: [65]u8) ![]u8 {
    const fingerprint = try pairwiseFingerprint(allocator, user_a, pub_a, user_b, pub_b);
    return displayableCode(allocator, &fingerprint, 45, 5);
}

pub fn welcomeSecretForJoiner(joiner_secret: [Nh]u8) ![Nh]u8 {
    const zero_psk: [Nh]u8 = @splat(0);
    const member = extractSecret(&joiner_secret, &zero_psk);
    return deriveSecret(&member, "welcome");
}
