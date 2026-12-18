//! Termarchy: o que o "Ecrã do PC" (`rdp.zig`) verifica antes de mostrar o ambiente de trabalho
//! do servidor por RDP. Nada aqui é Win32 (os testes correm também em Linux).
//!
//! - `Offer`: a linha JSON de `krdp-pedido start` (`{"host","port","user","password","sha256"}`,
//!   ou `{"erro":"…"}`).
//! - `probe`: abre a negociação RDP (X.224 com TLS pedido) e um aperto de mão TLS 1.2 só até ao
//!   certificado do servidor, que em TLS 1.2 ainda viaja em claro; daí sai o certificado, cuja
//!   impressão SHA-256 se compara com a do `krdp-pedido`, e a chave pública, que o controlo RDP
//!   da Microsoft volta a mostrar durante a sua própria ligação (`OnReceivedTSPublicKey`).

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

/// Se a impressão SHA-256 de `der` é `expected` (64 algarismos minúsculos).
pub fn fingerprintMatches(der: []const u8, expected: *const [64]u8) bool {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(der, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    // Não é segredo nenhum, mas não custa comparar em tempo constante.
    var diff: u8 = 0;
    for (hex, expected) |a, b| diff |= a ^ b;
    return diff == 0;
}

// ---------------------------------------------------------------------------------------------
// A negociação RDP (MS-RDPBCGR 2.2.1.1 e 2.2.1.2).

/// Os protocolos de segurança do RDP_NEG_REQ: TLS e CredSSP (que também começa por TLS).
const PROTOCOL_SSL: u32 = 0x1;
const PROTOCOL_HYBRID: u32 = 0x2;

/// TPKT + X.224 Connection Request + RDP_NEG_REQ, sem cookie.
pub const x224_request = [_]u8{
    0x03, 0x00, 0x00, 0x13, // TPKT, versão 3, 19 bytes
    0x0e, 0xe0, 0x00, 0x00, 0x00, 0x00, 0x00, // X.224 CR: LI 14, CR, dst-ref, src-ref, classe 0
    0x01, 0x00, 0x08, 0x00, // RDP_NEG_REQ: tipo, flags, comprimento 8
    @truncate(PROTOCOL_SSL | PROTOCOL_HYBRID), 0x00, 0x00, 0x00, // requestedProtocols
};

pub const ProbeError = error{
    /// A ligação acabou antes do certificado.
    EndOfStream,
    /// O servidor respondeu sem negociar TLS (segurança RDP antiga) ou recusou-o.
    NoTls,
    /// O servidor mandou um alerta TLS em vez do certificado.
    TlsAlert,
    /// Uma resposta que não se percebe.
    Malformed,
    OutOfMemory,
};

/// O protocolo que o servidor escolheu, do X.224 Connection Confirm (`tpdu` inteiro, com o TPKT).
pub fn parseConfirm(tpdu: []const u8) ProbeError!u32 {
    // TPKT (4) + LI, código CC (0xD0), dst-ref, src-ref, classe (7) + RDP_NEG_RSP/FAILURE (8).
    if (tpdu.len < 11 or tpdu[0] != 0x03 or tpdu[5] & 0xf0 != 0xd0) return error.Malformed;
    if (tpdu.len < 19) return error.NoTls; // sem dados de negociação: só segurança RDP antiga
    const neg = tpdu[11..19];
    if (neg[0] != 0x02) return error.NoTls; // 0x03 é RDP_NEG_FAILURE
    const selected = std.mem.readInt(u32, neg[4..8], .little);
    if (selected & (PROTOCOL_SSL | PROTOCOL_HYBRID | 0x8) == 0) return error.NoTls;
    return selected;
}

// ---------------------------------------------------------------------------------------------
// O começo de um aperto de mão TLS 1.2.

/// Um ClientHello de TLS 1.2 (sem `supported_versions`, por isso o servidor não pode escolher
/// TLS 1.3, que cifra o certificado), com as cifras e as curvas que um OpenSSL aceita.
pub fn clientHello(out: *std.ArrayList(u8), alloc: Allocator, random: *const [32]u8) !void {
    const suites = [_]u16{
        0xc02f, 0xc030, 0xc02b, 0xc02c, 0xcca8, 0xcca9, // ECDHE com GCM e ChaCha20
        0x009e, 0x009f, 0xc013, 0xc014, 0xc009, 0xc00a, // DHE com GCM, ECDHE com CBC
        0x009c, 0x009d, 0x002f, 0x0035, // RSA
    };
    const groups = [_]u16{ 0x001d, 0x0017, 0x0018, 0x0019 }; // x25519, P-256, P-384, P-521
    const signatures = [_]u16{ 0x0804, 0x0805, 0x0806, 0x0401, 0x0501, 0x0601, 0x0403, 0x0503, 0x0603, 0x0201 };

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try body.appendSlice(alloc, &.{ 0x03, 0x03 });
    try body.appendSlice(alloc, random);
    try body.append(alloc, 0); // sem sessão
    try putU16(&body, alloc, suites.len * 2);
    for (suites) |suite| try putU16(&body, alloc, suite);
    try body.appendSlice(alloc, &.{ 0x01, 0x00 }); // sem compressão

    var ext: std.ArrayList(u8) = .empty;
    defer ext.deinit(alloc);
    // supported_groups
    try putU16(&ext, alloc, 0x000a);
    try putU16(&ext, alloc, groups.len * 2 + 2);
    try putU16(&ext, alloc, groups.len * 2);
    for (groups) |group| try putU16(&ext, alloc, group);
    // ec_point_formats: só o não comprimido
    try ext.appendSlice(alloc, &.{ 0x00, 0x0b, 0x00, 0x02, 0x01, 0x00 });
    // signature_algorithms
    try putU16(&ext, alloc, 0x000d);
    try putU16(&ext, alloc, signatures.len * 2 + 2);
    try putU16(&ext, alloc, signatures.len * 2);
    for (signatures) |signature| try putU16(&ext, alloc, signature);
    // extended_master_secret e renegotiation_info, que alguns servidores exigem
    try ext.appendSlice(alloc, &.{ 0x00, 0x17, 0x00, 0x00 });
    try ext.appendSlice(alloc, &.{ 0xff, 0x01, 0x00, 0x01, 0x00 });
    try putU16(&body, alloc, ext.items.len);
    try body.appendSlice(alloc, ext.items);

    // Registo de handshake (versão 1.0 no registo, como os clientes fazem) com o ClientHello.
    try out.appendSlice(alloc, &.{ 0x16, 0x03, 0x01 });
    try putU16(out, alloc, body.items.len + 4);
    try out.append(alloc, 0x01);
    try out.appendSlice(alloc, &.{ @truncate(body.items.len >> 16), @truncate(body.items.len >> 8), @truncate(body.items.len) });
    try out.appendSlice(alloc, body.items);
}

fn putU16(list: *std.ArrayList(u8), alloc: Allocator, value: usize) !void {
    try list.appendSlice(alloc, &.{ @truncate(value >> 8), @truncate(value) });
}

/// Junta os registos TLS do servidor até ao primeiro certificado.
pub const Flight = struct {
    /// As mensagens de handshake, já fora dos registos.
    handshake: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Flight, alloc: Allocator) void {
        self.handshake.deinit(alloc);
    }

    /// Um registo inteiro (`header` de 5 bytes e o seu conteúdo).
    pub fn addRecord(self: *Flight, alloc: Allocator, header: [5]u8, payload: []const u8) ProbeError!void {
        switch (header[0]) {
            22 => try self.handshake.appendSlice(alloc, payload),
            21 => return error.TlsAlert,
            else => return error.Malformed,
        }
    }

    /// O certificado do servidor (o primeiro da cadeia, em DER), se já chegou; aponta para
    /// dentro do `Flight`.
    pub fn leafCertificate(self: *const Flight) ProbeError!?[]const u8 {
        var rest = self.handshake.items;
        while (rest.len >= 4) {
            const kind = rest[0];
            const len = readU24(rest[1..4]);
            if (rest.len < 4 + len) return null;
            const body = rest[4 .. 4 + len];
            switch (kind) {
                11 => {
                    if (body.len < 6) return error.Malformed;
                    const list_len = readU24(body[0..3]);
                    if (list_len + 3 > body.len or list_len < 3) return error.Malformed;
                    const cert_len = readU24(body[3..6]);
                    if (cert_len == 0 or 6 + cert_len > body.len) return error.Malformed;
                    return body[6 .. 6 + cert_len];
                },
                14 => return error.Malformed, // ServerHelloDone sem certificado
                else => {},
            }
            rest = rest[4 + len ..];
        }
        return null;
    }
};

fn readU24(bytes: []const u8) usize {
    return (@as(usize, bytes[0]) << 16) | (@as(usize, bytes[1]) << 8) | bytes[2];
}

// ---------------------------------------------------------------------------------------------
// A chave pública do certificado.

/// A chave pública de um certificado X.509: a `SubjectPublicKeyInfo` inteira, em DER, e só os bits
/// da chave (o conteúdo do BIT STRING, sem o byte dos bits que sobram), que é o que o CredSSP usa.
pub const PublicKey = struct {
    info: []const u8,
    key: []const u8,
};

const Tlv = struct { tag: u8, contents: []const u8, whole: []const u8 };

fn readTlv(bytes: []const u8, pos: *usize) ?Tlv {
    const start = pos.*;
    if (start + 2 > bytes.len) return null;
    const tag = bytes[start];
    var at = start + 1;
    var len: usize = bytes[at];
    at += 1;
    if (len & 0x80 != 0) {
        const count = len & 0x7f;
        if (count == 0 or count > 4 or at + count > bytes.len) return null;
        len = 0;
        for (bytes[at .. at + count]) |byte| len = (len << 8) | byte;
        at += count;
    }
    if (at + len > bytes.len) return null;
    pos.* = at + len;
    return .{ .tag = tag, .contents = bytes[at .. at + len], .whole = bytes[start .. at + len] };
}

/// A chave pública do certificado `der`; aponta para dentro dele.
pub fn publicKey(der: []const u8) ?PublicKey {
    var pos: usize = 0;
    const cert = readTlv(der, &pos) orelse return null;
    if (cert.tag != 0x30) return null;
    pos = 0;
    const tbs = readTlv(cert.contents, &pos) orelse return null;
    if (tbs.tag != 0x30) return null;
    var at: usize = 0;
    var field = readTlv(tbs.contents, &at) orelse return null;
    // [0] version, opcional
    if (field.tag == 0xa0) field = readTlv(tbs.contents, &at) orelse return null;
    // serialNumber já lido; seguem signature, issuer, validity, subject e a chave.
    for (0..4) |_| _ = readTlv(tbs.contents, &at) orelse return null;
    const info = readTlv(tbs.contents, &at) orelse return null;
    if (info.tag != 0x30) return null;
    var inner: usize = 0;
    _ = readTlv(info.contents, &inner) orelse return null; // algoritmo
    const bits = readTlv(info.contents, &inner) orelse return null;
    if (bits.tag != 0x03 or bits.contents.len < 2 or bits.contents[0] != 0) return null;
    return .{ .info = info.whole, .key = bits.contents[1..] };
}

/// Se a chave que o controlo RDP mostrou (`shown`) é a do certificado: os bits da chave (o que o
/// CredSSP usa) ou a `SubjectPublicKeyInfo` inteira.
pub fn sameKey(known: PublicKey, shown: []const u8) bool {
    return std.mem.eql(u8, shown, known.key) or std.mem.eql(u8, shown, known.info);
}

// ---------------------------------------------------------------------------------------------
// A sonda.

/// Faz a negociação e o começo do TLS em `transport` (com `read(buf) !usize`, 0 no fim, e
/// `writeAll(bytes) !void`) e devolve o certificado do servidor, em DER, de `alloc`.
pub fn probe(alloc: Allocator, transport: anytype, random: *const [32]u8) ![]u8 {
    var reader: Reader(@TypeOf(transport)) = .{ .transport = transport };
    defer reader.buf.deinit(alloc);

    try transport.writeAll(&x224_request);
    var tpkt: [4]u8 = undefined;
    try reader.exact(alloc, &tpkt);
    const tpkt_len = std.mem.readInt(u16, tpkt[2..4], .big);
    if (tpkt[0] != 0x03 or tpkt_len < 11 or tpkt_len > 512) return error.Malformed;
    var confirm: [512]u8 = undefined;
    @memcpy(confirm[0..4], &tpkt);
    try reader.exact(alloc, confirm[4..tpkt_len]);
    _ = try parseConfirm(confirm[0..tpkt_len]);

    var hello: std.ArrayList(u8) = .empty;
    defer hello.deinit(alloc);
    try clientHello(&hello, alloc, random);
    try transport.writeAll(hello.items);

    var flight: Flight = .{};
    defer flight.deinit(alloc);
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    while (true) {
        var header: [5]u8 = undefined;
        try reader.exact(alloc, &header);
        const len = std.mem.readInt(u16, header[3..5], .big);
        if (len == 0 or len > 18432) return error.Malformed;
        try payload.resize(alloc, len);
        try reader.exact(alloc, payload.items);
        try flight.addRecord(alloc, header, payload.items);
        if (try flight.leafCertificate()) |der| return try alloc.dupe(u8, der);
        if (flight.handshake.items.len > 1 << 20) return error.Malformed;
    }
}

fn Reader(comptime T: type) type {
    return struct {
        transport: T,
        buf: std.ArrayList(u8) = .empty,

        fn exact(self: *@This(), alloc: Allocator, out: []u8) !void {
            while (self.buf.items.len < out.len) {
                var chunk: [16 * 1024]u8 = undefined;
                const n = try self.transport.read(&chunk);
                if (n == 0) return error.EndOfStream;
                try self.buf.appendSlice(alloc, chunk[0..n]);
            }
            @memcpy(out, self.buf.items[0..out.len]);
            self.buf.replaceRangeAssumeCapacity(0, out.len, &.{});
        }
    };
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

test "parseConfirm takes TLS and CredSSP, and refuses the old RDP security" {
    const tls = [_]u8{ 0x03, 0x00, 0x00, 0x13, 0x0e, 0xd0, 0, 0, 0x12, 0x34, 0, 0x02, 0x1f, 0x08, 0x00, 0x02, 0, 0, 0 };
    try std.testing.expectEqual(@as(u32, 2), try parseConfirm(&tls));
    const failure = [_]u8{ 0x03, 0x00, 0x00, 0x13, 0x0e, 0xd0, 0, 0, 0x12, 0x34, 0, 0x03, 0x00, 0x08, 0x00, 0x05, 0, 0, 0 };
    try std.testing.expectError(error.NoTls, parseConfirm(&failure));
    const bare = [_]u8{ 0x03, 0x00, 0x00, 0x0b, 0x06, 0xd0, 0, 0, 0x12, 0x34, 0 };
    try std.testing.expectError(error.NoTls, parseConfirm(&bare));
}

test "Flight finds the first certificate across records" {
    const alloc = std.testing.allocator;
    var flight: Flight = .{};
    defer flight.deinit(alloc);
    // ServerHello vazio e o começo do Certificate num registo; o resto noutro.
    try flight.addRecord(alloc, .{ 22, 3, 3, 0, 0 }, &.{ 2, 0, 0, 0, 11, 0, 0, 10, 0, 0, 7 });
    try std.testing.expect(try flight.leafCertificate() == null);
    try flight.addRecord(alloc, .{ 22, 3, 3, 0, 0 }, &.{ 0, 0, 4, 0xde, 0xad, 0xbe, 0xef });
    try std.testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, (try flight.leafCertificate()).?);
    try std.testing.expectError(error.TlsAlert, flight.addRecord(alloc, .{ 21, 3, 3, 0, 2 }, &.{ 2, 40 }));
}

test "clientHello is one handshake record holding a TLS 1.2 ClientHello" {
    const alloc = std.testing.allocator;
    var hello: std.ArrayList(u8) = .empty;
    defer hello.deinit(alloc);
    try clientHello(&hello, alloc, &@as([32]u8, @splat(7)));
    try std.testing.expectEqual(@as(u8, 0x16), hello.items[0]);
    try std.testing.expectEqual(hello.items.len - 5, std.mem.readInt(u16, hello.items[3..5], .big));
    try std.testing.expectEqual(@as(u8, 0x01), hello.items[5]);
    try std.testing.expectEqual(hello.items.len - 9, readU24(hello.items[6..9]));
    try std.testing.expectEqualSlices(u8, &.{ 0x03, 0x03 }, hello.items[9..11]);
}
