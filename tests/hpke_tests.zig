const std = @import("std");
const hpke = @import("discord-zig").hpke;

fn hex32(hex: []const u8) [32]u8 {
    std.debug.assert(hex.len == 64);
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        out[i] = std.fmt.parseInt(u8, hex[i * 2 .. i * 2 + 2], 16) catch unreachable;
    }
    return out;
}

fn hex16(hex: []const u8) [16]u8 {
    std.debug.assert(hex.len == 32);
    var out: [16]u8 = undefined;
    for (0..16) |i| {
        out[i] = std.fmt.parseInt(u8, hex[i * 2 .. i * 2 + 2], 16) catch unreachable;
    }
    return out;
}

test "hpke rfc9180 vector DHKEM-X25519-HKDF-SHA256-AES128GCM mode base" {
    const allocator = std.testing.allocator;

    const ikm_r = hex32("6db9df30aa07dd42ee5e8181afdb977e538f5e1fec8a06223f33f7013e525037");
    const ikm_e = hex32("7268600d403fce431561aef583ee1613527cff655c1343f29812e66706df3234");
    const sk_rm = hex32("4612c550263fc8ad58375df3f557aac531d26850903e55a9f23f21d8534e8ac8");
    const pk_rm = hex32("3948cfe0ad1ddb695d780e59077195da6c56506b027329794ab02bca80815c4d");
    const sk_em = hex32("52c4a758a802cd8b936eceea314432798d5baf2d7e9235dc084ab1b9cfa2f736");
    const pk_em = hex32("37fda3567bdbd628e88668c3c8d7e97d1d1253b6d4ea6d44c150f741f1bf4431");
    const shared_secret = hex32("fe0e18c9f024ce43799ae393c7e8fe8fce9d218875e8227b0187c04e7d2ea1fc");
    const expected_key = hex16("4531685d41d65f03dc48f6b8302c05b0");
    const expected_nonce: [12]u8 = .{ 0x56, 0xd8, 0x90, 0xe5, 0xac, 0xca, 0xaf, 0x01, 0x1c, 0xff, 0x4b, 0x7d };
    const expected_exporter = hex32("45ff1c2e220db587171952c0592d5f5ebe103f1561a2614e38f2ffd47e99e3f8");

    const kp_r = hpke.deriveKeyPair(ikm_r);
    try std.testing.expectEqualSlices(u8, &sk_rm, &kp_r.secret_key);
    try std.testing.expectEqualSlices(u8, &pk_rm, &kp_r.public_key);

    const kp_e = hpke.deriveKeyPair(ikm_e);
    try std.testing.expectEqualSlices(u8, &sk_em, &kp_e.secret_key);
    try std.testing.expectEqualSlices(u8, &pk_em, &kp_e.public_key);

    const encap_result = try hpke.encapDeterministic(ikm_e, pk_rm);
    try std.testing.expectEqualSlices(u8, &pk_em, &encap_result.enc);
    try std.testing.expectEqualSlices(u8, &shared_secret, &encap_result.shared_secret);

    const decapped = try hpke.decap(pk_em, sk_rm);
    try std.testing.expectEqualSlices(u8, &shared_secret, &decapped);

    const info = "Ode on a Grecian Urn";
    var ctx = hpke.keySchedule(shared_secret, info);
    try std.testing.expectEqualSlices(u8, &expected_key, &ctx.key);
    try std.testing.expectEqualSlices(u8, &expected_nonce, &ctx.base_nonce);
    try std.testing.expectEqualSlices(u8, &expected_exporter, &ctx.exporter_secret);

    const pt = "Beauty is truth, truth beauty";
    const aad = "Count-0";
    const sealed = try ctx.seal(allocator, pt, aad);
    defer allocator.free(sealed);
    var expected_ct_buf: [64]u8 = undefined;
    const expected_ct_hex = "f938558b5d72f1a23810b4be2ab4f84331acc02fc97babc53a52ae8218a355a96d8770ac83d07bea87e13c512a";
    for (0..expected_ct_hex.len / 2) |i| {
        expected_ct_buf[i] = std.fmt.parseInt(u8, expected_ct_hex[i * 2 .. i * 2 + 2], 16) catch unreachable;
    }
    try std.testing.expectEqualSlices(u8, expected_ct_buf[0 .. expected_ct_hex.len / 2], sealed);
}

test "hpke rfc9180 vector DHKEM-P256-HKDF-SHA256-AES128GCM mode base" {
    const allocator = std.testing.allocator;

    const ikm_r = hex32("668b37171f1072f3cf12ea8a236a45df23fc13b82af3609ad1e354f6ef817550");
    const ikm_e = hex32("4270e54ffd08d79d5928020af4686d8f6b7d35dbe470265f1f5aa22816ce860e");
    const sk_rm = hex32("f3ce7fdae57e1a310d87f1ebbde6f328be0a99cdbcadf4d6589cf29de4b8ffd2");
    const pk_rm_hex = "04fe8c19ce0905191ebc298a9245792531f26f0cece2460639e8bc39cb7f706a826a779b4cf969b8a0e539c7f62fb3d30ad6aa8f80e30f1d128aafd68a2ce72ea0";
    const sk_em = hex32("4995788ef4b9d6132b249ce59a77281493eb39af373d236a1fe415cb0c2d7beb");
    const pk_em_hex = "04a92719c6195d5085104f469a8b9814d5838ff72b60501e2c4466e5e67b325ac98536d7b61a1af4b78e5b7f951c0900be863c403ce65c9bfcb9382657222d18c4";
    const shared_secret = hex32("c0d26aeab536609a572b07695d933b589dcf363ff9d93c93adea537aeabb8cb8");
    const expected_key = hex16("868c066ef58aae6dc589b6cfdd18f97e");
    const expected_nonce: [12]u8 = .{ 0x4e, 0x0b, 0xc5, 0x01, 0x8b, 0xeb, 0xa4, 0xbf, 0x00, 0x4c, 0xca, 0x59 };
    const expected_exporter = hex32("14ad94af484a7ad3ef40e9f3be99ecc6fa9036df9d4920548424df127ee0d99f");
    const expected_ct_hex = "5ad590bb8baa577f8619db35a36311226a896e7342a6d836d8b7bcd2f20b6c7f9076ac232e3ab2523f39513434";

    var pk_rm: [65]u8 = undefined;
    var pk_em: [65]u8 = undefined;
    for (0..65) |i| {
        pk_rm[i] = std.fmt.parseInt(u8, pk_rm_hex[i * 2 .. i * 2 + 2], 16) catch unreachable;
        pk_em[i] = std.fmt.parseInt(u8, pk_em_hex[i * 2 .. i * 2 + 2], 16) catch unreachable;
    }

    const kp_r = try hpke.deriveKeyPairP256(ikm_r);
    try std.testing.expectEqualSlices(u8, &sk_rm, &kp_r.secret_key);
    try std.testing.expectEqualSlices(u8, &pk_rm, &kp_r.public_key);

    const kp_e = try hpke.deriveKeyPairP256(ikm_e);
    try std.testing.expectEqualSlices(u8, &sk_em, &kp_e.secret_key);
    try std.testing.expectEqualSlices(u8, &pk_em, &kp_e.public_key);

    const encap_result = try hpke.encapP256Deterministic(ikm_e, pk_rm);
    try std.testing.expectEqualSlices(u8, &pk_em, &encap_result.enc);
    try std.testing.expectEqualSlices(u8, &shared_secret, &encap_result.shared_secret);

    const decapped = try hpke.decapP256(pk_em, sk_rm);
    try std.testing.expectEqualSlices(u8, &shared_secret, &decapped);

    var ctx = hpke.keyScheduleForKem(0x0010, shared_secret, "Ode on a Grecian Urn");
    try std.testing.expectEqualSlices(u8, &expected_key, &ctx.key);
    try std.testing.expectEqualSlices(u8, &expected_nonce, &ctx.base_nonce);
    try std.testing.expectEqualSlices(u8, &expected_exporter, &ctx.exporter_secret);

    const sealed = try ctx.seal(allocator, "Beauty is truth, truth beauty", "Count-0");
    defer allocator.free(sealed);
    var expected_ct_buf: [64]u8 = undefined;
    for (0..expected_ct_hex.len / 2) |i| {
        expected_ct_buf[i] = std.fmt.parseInt(u8, expected_ct_hex[i * 2 .. i * 2 + 2], 16) catch unreachable;
    }
    try std.testing.expectEqualSlices(u8, expected_ct_buf[0 .. expected_ct_hex.len / 2], sealed);
}
