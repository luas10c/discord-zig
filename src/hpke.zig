const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;
const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const X25519 = std.crypto.dh.X25519;

pub const kem_id: u16 = 0x0020;
pub const kdf_id: u16 = 0x0001;
pub const aead_id: u16 = 0x0001;
pub const Nh: usize = 32;
pub const Nk: usize = 16;
pub const Nn: usize = 12;
pub const Nsecret: usize = 32;
pub const Npk: usize = 32;

fn kemSuiteIdFor(id: u16) [5]u8 {
    var out: [5]u8 = undefined;
    @memcpy(out[0..3], "KEM");
    std.mem.writeInt(u16, out[3..5], id, .big);
    return out;
}

fn kemSuiteId() [5]u8 {
    return kemSuiteIdFor(kem_id);
}

fn hpkeSuiteIdFor(id: u16) [10]u8 {
    var out: [10]u8 = undefined;
    @memcpy(out[0..4], "HPKE");
    std.mem.writeInt(u16, out[4..6], id, .big);
    std.mem.writeInt(u16, out[6..8], kdf_id, .big);
    std.mem.writeInt(u16, out[8..10], aead_id, .big);
    return out;
}

fn hpkeSuiteId() [10]u8 {
    return hpkeSuiteIdFor(kem_id);
}

fn labeledExtract(salt: []const u8, label: []const u8, ikm: []const u8, suite_id: []const u8) [Nh]u8 {
    var hmac = HkdfSha256.extractInit(salt);
    hmac.update("HPKE-v1");
    hmac.update(suite_id);
    hmac.update(label);
    hmac.update(ikm);
    var out: [Nh]u8 = undefined;
    hmac.final(&out);
    return out;
}

fn labeledExpand(prk: [Nh]u8, label: []const u8, info: []const u8, out: []u8, suite_id: []const u8) void {
    var len_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_buf, @intCast(out.len), .big);
    var stack_buf: [1024]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&stack_buf);
    const w = &fixed;
    w.writeAll(&len_buf) catch {
        labeledExpandAllocating(prk, label, info, out, suite_id, &len_buf);
        return;
    };
    w.writeAll("HPKE-v1") catch unreachable;
    w.writeAll(suite_id) catch unreachable;
    w.writeAll(label) catch unreachable;
    w.writeAll(info) catch {
        labeledExpandAllocating(prk, label, info, out, suite_id, &len_buf);
        return;
    };
    HkdfSha256.expand(out, fixed.buffered(), prk);
}

fn labeledExpandAllocating(prk: [Nh]u8, label: []const u8, info: []const u8, out: []u8, suite_id: []const u8, len_buf: *const [2]u8) void {
    var labeled_info: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer labeled_info.deinit();
    labeled_info.writer.writeAll(len_buf) catch unreachable;
    labeled_info.writer.writeAll("HPKE-v1") catch unreachable;
    labeled_info.writer.writeAll(suite_id) catch unreachable;
    labeled_info.writer.writeAll(label) catch unreachable;
    labeled_info.writer.writeAll(info) catch unreachable;
    HkdfSha256.expand(out, labeled_info.writer.buffered(), prk);
}

pub fn deriveKeyPair(ikm: [32]u8) X25519.KeyPair {
    const suite = kemSuiteId();
    const dkp_prk = labeledExtract("", "dkp_prk", &ikm, &suite);
    var sk: [32]u8 = undefined;
    labeledExpand(dkp_prk, "sk", "", &sk, &suite);
    return X25519.KeyPair.generateDeterministic(sk);
}

fn extractAndExpand(dh: [32]u8, kem_context: []const u8) [Nsecret]u8 {
    const suite = kemSuiteId();
    const eae_prk = labeledExtract("", "eae_prk", &dh, &suite);
    var shared_secret: [Nsecret]u8 = undefined;
    labeledExpand(eae_prk, "shared_secret", kem_context, &shared_secret, &suite);
    return shared_secret;
}

pub fn encapDeterministic(ikm_e: [32]u8, pk_r: [Npk]u8) !struct { shared_secret: [Nsecret]u8, enc: [Npk]u8 } {
    const ephemeral = deriveKeyPair(ikm_e);
    const dh = try X25519.scalarmult(ephemeral.secret_key, pk_r);
    var kem_context_buf: [64]u8 = undefined;
    @memcpy(kem_context_buf[0..32], &ephemeral.public_key);
    @memcpy(kem_context_buf[32..64], &pk_r);
    return .{
        .shared_secret = extractAndExpand(dh, &kem_context_buf),
        .enc = ephemeral.public_key,
    };
}

pub fn encap(io: std.Io, pk_r: [Npk]u8) !struct { shared_secret: [Nsecret]u8, enc: [Npk]u8 } {
    var ikm_e: [32]u8 = undefined;
    io.random(&ikm_e);
    return encapDeterministic(ikm_e, pk_r);
}

pub fn decap(enc: [Npk]u8, sk_r: [32]u8) ![Nsecret]u8 {
    const key_pair = X25519.KeyPair.generateDeterministic(sk_r);
    const dh = try X25519.scalarmult(sk_r, enc);
    var kem_context_buf: [64]u8 = undefined;
    @memcpy(kem_context_buf[0..32], &enc);
    @memcpy(kem_context_buf[32..64], &key_pair.public_key);
    return extractAndExpand(dh, &kem_context_buf);
}

pub const Context = struct {
    key: [Nk]u8,
    base_nonce: [Nn]u8,
    exporter_secret: [Nh]u8,
    kem: u16 = kem_id,
    sequence: u64 = 0,

    fn nonceFor(self: *Context) [Nn]u8 {
        var nonce = self.base_nonce;
        var seq_be: [8]u8 = undefined;
        std.mem.writeInt(u64, &seq_be, self.sequence, .big);
        for (nonce[4..12], seq_be) |*n, b| n.* ^= b;
        self.sequence += 1;
        return nonce;
    }

    pub fn seal(self: *Context, allocator: std.mem.Allocator, plaintext: []const u8, aad: []const u8) ![]u8 {
        const nonce = self.nonceFor();
        const ct = try allocator.alloc(u8, plaintext.len + 16);
        errdefer allocator.free(ct);
        var tag: [16]u8 = undefined;
        Aes128Gcm.encrypt(ct[0..plaintext.len], &tag, plaintext, aad, nonce, self.key);
        @memcpy(ct[plaintext.len..], &tag);
        return ct;
    }

    pub fn open(self: *Context, allocator: std.mem.Allocator, ciphertext: []const u8, aad: []const u8) ![]u8 {
        if (ciphertext.len < 16) return error.AuthenticationFailed;
        const nonce = self.nonceFor();
        const pt = try allocator.alloc(u8, ciphertext.len - 16);
        errdefer allocator.free(pt);
        var tag: [16]u8 = undefined;
        @memcpy(&tag, ciphertext[ciphertext.len - 16 ..]);
        try Aes128Gcm.decrypt(pt, ciphertext[0 .. ciphertext.len - 16], tag, aad, nonce, self.key);
        return pt;
    }

    pub fn exportSecret(self: *const Context, allocator: std.mem.Allocator, exporter_context: []const u8, length: usize) ![]u8 {
        const out = try allocator.alloc(u8, length);
        const suite = hpkeSuiteIdFor(self.kem);
        labeledExpand(self.exporter_secret, "exp", exporter_context, out, &suite);
        return out;
    }
};

pub fn keyScheduleForKem(id: u16, shared_secret: [Nsecret]u8, info: []const u8) Context {
    const suite = hpkeSuiteIdFor(id);
    const psk_id_hash = labeledExtract("", "psk_id_hash", "", &suite);
    const info_hash = labeledExtract("", "info_hash", info, &suite);
    var ks_context: [1 + Nh + Nh]u8 = undefined;
    ks_context[0] = 0;
    @memcpy(ks_context[1 .. 1 + Nh], &psk_id_hash);
    @memcpy(ks_context[1 + Nh ..], &info_hash);
    const secret = labeledExtract(&shared_secret, "secret", "", &suite);
    var ctx = Context{
        .key = undefined,
        .base_nonce = undefined,
        .exporter_secret = undefined,
        .kem = id,
    };
    labeledExpand(secret, "key", &ks_context, &ctx.key, &suite);
    labeledExpand(secret, "base_nonce", &ks_context, &ctx.base_nonce, &suite);
    labeledExpand(secret, "exp", &ks_context, &ctx.exporter_secret, &suite);
    return ctx;
}

pub fn setupBaseS(io: std.Io, pk_r: [Npk]u8, info: []const u8) !struct { enc: [Npk]u8, context: Context } {
    const result = try encap(io, pk_r);
    return .{ .enc = result.enc, .context = keySchedule(result.shared_secret, info) };
}

pub fn setupBaseR(enc: [Npk]u8, sk_r: [32]u8, info: []const u8) !Context {
    const shared_secret = try decap(enc, sk_r);
    return keySchedule(shared_secret, info);
}

pub fn keySchedule(shared_secret: [Nsecret]u8, info: []const u8) Context {
    return keyScheduleForKem(kem_id, shared_secret, info);
}

pub const p256_kem_id: u16 = 0x0010;
pub const KemError = error{ DeriveKeyPairFailed, IdentityElement, InvalidSecretKey, InvalidPublicKey };
pub const EncapP256Result = struct { shared_secret: [Nsecret]u8, enc: [P256Npk]u8 };
pub const P256Npk: usize = 65;

pub const P256KeyPair = struct {
    secret_key: [32]u8,
    public_key: [P256Npk]u8,
};

const P256 = std.crypto.ecc.P256;

fn p256PublicFromSecret(secret_key: [32]u8) KemError!P256KeyPair {
    const point = try P256.basePoint.mul(secret_key, .big);
    return .{ .secret_key = secret_key, .public_key = point.toUncompressedSec1() };
}

pub fn deriveKeyPairP256(ikm: [32]u8) KemError!P256KeyPair {
    const suite = kemSuiteIdFor(p256_kem_id);
    const dkp_prk = labeledExtract("", "dkp_prk", &ikm, &suite);
    var counter: u32 = 0;
    while (counter <= 255) : (counter += 1) {
        var candidate: [32]u8 = undefined;
        const counter_byte = [_]u8{@intCast(counter)};
        labeledExpand(dkp_prk, "candidate", &counter_byte, &candidate, &suite);
        const scalar = P256.scalar.Scalar.fromBytes(candidate, .big) catch continue;
        if (scalar.isZero()) continue;
        return p256PublicFromSecret(candidate);
    }
    return error.DeriveKeyPairFailed;
}

pub fn p256PublicKey(secret_key: [32]u8) KemError![P256Npk]u8 {
    const scalar = P256.scalar.Scalar.fromBytes(secret_key, .big) catch return error.InvalidSecretKey;
    if (scalar.isZero()) return error.InvalidSecretKey;
    const kp = try p256PublicFromSecret(secret_key);
    return kp.public_key;
}

fn p256Dh(secret_key: [32]u8, public_key: [P256Npk]u8) KemError![32]u8 {
    const scalar = P256.scalar.Scalar.fromBytes(secret_key, .big) catch return error.InvalidSecretKey;
    if (scalar.isZero()) return error.InvalidSecretKey;
    const point = P256.fromSec1(&public_key) catch return error.InvalidPublicKey;
    const shared = point.mul(secret_key, .big) catch return error.InvalidPublicKey;
    return shared.affineCoordinates().x.toBytes(.big);
}

fn p256ExtractAndExpand(dh: [32]u8, kem_context: []const u8) [Nsecret]u8 {
    const suite = kemSuiteIdFor(p256_kem_id);
    const eae_prk = labeledExtract("", "eae_prk", &dh, &suite);
    var shared_secret: [Nsecret]u8 = undefined;
    labeledExpand(eae_prk, "shared_secret", kem_context, &shared_secret, &suite);
    return shared_secret;
}

pub fn encapP256Deterministic(ikm_e: [32]u8, pk_r: [P256Npk]u8) KemError!EncapP256Result {
    const ephemeral = try deriveKeyPairP256(ikm_e);
    const dh = try p256Dh(ephemeral.secret_key, pk_r);
    var kem_context_buf: [2 * P256Npk]u8 = undefined;
    @memcpy(kem_context_buf[0..P256Npk], &ephemeral.public_key);
    @memcpy(kem_context_buf[P256Npk..], &pk_r);
    return .{
        .shared_secret = p256ExtractAndExpand(dh, &kem_context_buf),
        .enc = ephemeral.public_key,
    };
}

pub fn encapP256(io: std.Io, pk_r: [P256Npk]u8) KemError!EncapP256Result {
    var ikm_e: [32]u8 = undefined;
    io.random(&ikm_e);
    return encapP256Deterministic(ikm_e, pk_r);
}

pub fn decapP256(enc: [P256Npk]u8, sk_r: [32]u8) KemError![Nsecret]u8 {
    const key_pair = try p256PublicFromSecret(sk_r);
    const dh = try p256Dh(sk_r, enc);
    var kem_context_buf: [2 * P256Npk]u8 = undefined;
    @memcpy(kem_context_buf[0..P256Npk], &enc);
    @memcpy(kem_context_buf[P256Npk..], &key_pair.public_key);
    return p256ExtractAndExpand(dh, &kem_context_buf);
}

pub fn setupBaseSP256(io: std.Io, pk_r: [P256Npk]u8, info: []const u8) KemError!struct { enc: [P256Npk]u8, context: Context } {
    const result = try encapP256(io, pk_r);
    return .{ .enc = result.enc, .context = keyScheduleForKem(p256_kem_id, result.shared_secret, info) };
}

pub fn setupBaseRP256(enc: [P256Npk]u8, sk_r: [32]u8, info: []const u8) KemError!Context {
    const shared_secret = try decapP256(enc, sk_r);
    return keyScheduleForKem(p256_kem_id, shared_secret, info);
}
