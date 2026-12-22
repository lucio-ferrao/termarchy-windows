//! Termarchy: a resposta de `krdp-pedido start` (`{"host","port","user","password","sha256"}`, ou
//! `{"erro":"…"}`), que diz à janela "Desktop" (`rdp.zig`) onde ligar. Nada aqui é Win32 (os testes
//! correm também em Linux).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// O que `krdp-pedido start` dá para a ligação.
pub const Offer = struct {
    host: []const u8,
    port: u16,
    user: []const u8,
    password: []const u8,
    /// A impressão SHA-256 do certificado, 64 algarismos hexadecimais minúsculos.
    sha256: [64]u8,
};

const OfferJson = struct {
    host: ?[]const u8 = null,
    port: ?u16 = null,
    user: ?[]const u8 = null,
    password: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    erro: ?[]const u8 = null,
};

pub const ParsedOffer = union(enum) {
    offer: Offer,
    /// O próprio comando disse o que falhou (`{"erro":"…"}`).
    refused: []const u8,
    /// Não veio uma linha que se perceba.
    invalid,
};

/// A última linha da saída que começa por `{`: uma shell de login pode escrever outras coisas
/// antes (um `motd`, avisos do perfil).
pub fn offerLine(output: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len > 0 and line[0] == '{') found = line;
    }
    return found;
}

/// Lê a resposta de `krdp-pedido start`. As cadeias de `offer`/`refused` apontam para `arena`.
pub fn parseOffer(arena: Allocator, output: []const u8) ParsedOffer {
    const line = offerLine(output) orelse return .invalid;
    const json = std.json.parseFromSliceLeaky(OfferJson, arena, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return .invalid;
    if (json.erro) |text| return .{ .refused = text };
    const host = json.host orelse return .invalid;
    const user = json.user orelse return .invalid;
    const password = json.password orelse return .invalid;
    const port = json.port orelse return .invalid;
    if (host.len == 0 or host.len > 255 or port == 0 or user.len == 0) return .invalid;
    var offer: Offer = .{ .host = host, .port = port, .user = user, .password = password, .sha256 = undefined };
    if (!normalizeFingerprint(json.sha256 orelse return .invalid, &offer.sha256)) return .invalid;
    return .{ .offer = offer };
}

/// Uma impressão em hexadecimal, com ou sem `:` e em qualquer caixa, como 64 algarismos
/// minúsculos.
fn normalizeFingerprint(text: []const u8, out: *[64]u8) bool {
    var len: usize = 0;
    for (text) |byte| {
        if (byte == ':') continue;
        const lower = std.ascii.toLower(byte);
        if (!std.ascii.isHex(lower) or len == out.len) return false;
        out[len] = lower;
        len += 1;
    }
    return len == out.len;
}

// ---------------------------------------------------------------------------------------------

test "parseOffer reads krdp-pedido's line after the shell's noise" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const zeros: [60]u8 = @splat('0');
    const output = "Bem-vindo\n{\"host\":\"127.0.0.1\",\"port\":3399,\"user\":\"termarchy\",\"password\":\"x\",\"sha256\":\"AB:cd" ++ zeros ++ "\"}\n";
    const parsed = parseOffer(arena.allocator(), output);
    try std.testing.expect(parsed == .offer);
    try std.testing.expectEqualStrings("127.0.0.1", parsed.offer.host);
    try std.testing.expectEqual(@as(u16, 3399), parsed.offer.port);
    try std.testing.expectEqualStrings("abcd" ++ zeros, &parsed.offer.sha256);
}

test "parseOffer gives the command's own error" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parsed = parseOffer(arena.allocator(), "{\"erro\":\"o krdpserver não arrancou\"}\n");
    try std.testing.expectEqualStrings("o krdpserver não arrancou", parsed.refused);
    try std.testing.expect(parseOffer(arena.allocator(), "bash: krdp-pedido: command not found\n") == .invalid);
    try std.testing.expect(parseOffer(arena.allocator(), "{\"host\":\"h\",\"port\":1,\"user\":\"u\",\"password\":\"p\",\"sha256\":\"12\"}") == .invalid);
}
