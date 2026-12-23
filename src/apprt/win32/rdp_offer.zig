//! Termarchy: a resposta de `krdp-pedido start` (`{"host","port","user","password","sha256",
//! "monitors"}`, ou `{"erro":"…"}`), que diz à janela "Desktop" (`rdp.zig`) onde ligar e que
//! monitores o ambiente de trabalho tem. Nada aqui é Win32 (os testes
//! correm também em Linux).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Um monitor do servidor, em coordenadas lógicas do ambiente de trabalho.
pub const Monitor = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    primary: bool = false,
};

/// Os monitores que a janela distingue; os que passarem disto ficam de fora.
pub const max_monitors = 8;

/// O que `krdp-pedido start` dá para a ligação.
pub const Offer = struct {
    host: []const u8,
    port: u16,
    user: []const u8,
    password: []const u8,
    /// A impressão SHA-256 do certificado, 64 algarismos hexadecimais minúsculos.
    sha256: [64]u8,
    /// Da esquerda para a direita, como o comando os dá; vazio se ele não os deu.
    monitors: [max_monitors]Monitor = undefined,
    monitor_count: usize = 0,
};

const MonitorJson = struct {
    x: ?i32 = null,
    y: ?i32 = null,
    w: ?i32 = null,
    h: ?i32 = null,
    primary: ?bool = null,
};

const OfferJson = struct {
    host: ?[]const u8 = null,
    port: ?u16 = null,
    user: ?[]const u8 = null,
    password: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    monitors: ?[]const MonitorJson = null,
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
    // Um monitor sem posição ou sem tamanho não conta.
    for (json.monitors orelse &.{}) |m| {
        if (offer.monitor_count == max_monitors) break;
        const x = m.x orelse continue;
        const y = m.y orelse continue;
        const w = m.w orelse continue;
        const h = m.h orelse continue;
        if (w <= 0 or h <= 0) continue;
        offer.monitors[offer.monitor_count] = .{ .x = x, .y = y, .w = w, .h = h, .primary = m.primary orelse false };
        offer.monitor_count += 1;
    }
    return .{ .offer = offer };
}

/// Um retângulo do quadro, em píxeis.
pub const Rect = struct { left: i32, top: i32, right: i32, bottom: i32 };

/// A parte do quadro (`frame_w`×`frame_h`) que o monitor `index` ocupa. Os monitores vêm em
/// coordenadas lógicas e o quadro cobre todos, por isso a escala é a do conjunto. O quadro
/// inteiro se não há esse monitor.
pub fn monitorView(monitors: []const Monitor, index: usize, frame_w: i32, frame_h: i32) Rect {
    const whole: Rect = .{ .left = 0, .top = 0, .right = frame_w, .bottom = frame_h };
    if (index >= monitors.len or frame_w <= 0 or frame_h <= 0) return whole;
    var min_x: i32 = std.math.maxInt(i32);
    var min_y: i32 = std.math.maxInt(i32);
    var max_x: i32 = std.math.minInt(i32);
    var max_y: i32 = std.math.minInt(i32);
    for (monitors) |m| {
        min_x = @min(min_x, m.x);
        min_y = @min(min_y, m.y);
        max_x = @max(max_x, m.x + m.w);
        max_y = @max(max_y, m.y + m.h);
    }
    const span_x: i64 = max_x - min_x;
    const span_y: i64 = max_y - min_y;
    const m = monitors[index];
    const toFrame = struct {
        fn at(v: i64, span: i64, size: i32) i32 {
            return @intCast(std.math.clamp(@divFloor(v * size + @divFloor(span, 2), span), 0, size));
        }
    }.at;
    const view: Rect = .{
        .left = toFrame(m.x - min_x, span_x, frame_w),
        .top = toFrame(m.y - min_y, span_y, frame_h),
        .right = toFrame(m.x + m.w - min_x, span_x, frame_w),
        .bottom = toFrame(m.y + m.h - min_y, span_y, frame_h),
    };
    if (view.right <= view.left or view.bottom <= view.top) return whole;
    return view;
}

/// O nome do botão do monitor `index` de `count`, da esquerda para a direita.
pub fn monitorLabel(index: usize, count: usize, buf: []u8) []const u8 {
    const names: []const []const u8 = switch (count) {
        2 => &.{ "Left", "Right" },
        3 => &.{ "Left", "Middle", "Right" },
        else => &.{},
    };
    if (index < names.len) return names[index];
    return std.fmt.bufPrint(buf, "{d}", .{index + 1}) catch "";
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

test "parseOffer reads the monitors, and none from an older krdp-pedido" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const zeros: [64]u8 = @splat('0');
    const head = "{\"host\":\"127.0.0.1\",\"port\":3399,\"user\":\"termarchy\",\"password\":\"x\",\"sha256\":\"" ++ zeros ++ "\"";
    const three = parseOffer(arena.allocator(), head ++ ",\"monitors\":[{\"x\":0,\"y\":0,\"w\":2259,\"h\":1271,\"primary\":false},{\"x\":2259,\"y\":0,\"w\":2259,\"h\":1271,\"primary\":true},{\"x\":4518,\"y\":0,\"w\":0,\"h\":1271}]}");
    try std.testing.expect(three == .offer);
    try std.testing.expectEqual(@as(usize, 2), three.offer.monitor_count);
    try std.testing.expectEqual(@as(i32, 2259), three.offer.monitors[1].x);
    try std.testing.expect(three.offer.monitors[1].primary);
    const old = parseOffer(arena.allocator(), head ++ "}");
    try std.testing.expect(old == .offer);
    try std.testing.expectEqual(@as(usize, 0), old.offer.monitor_count);
}

test "monitorView maps each monitor onto the frame" {
    const three = [_]Monitor{
        .{ .x = 0, .y = 0, .w = 2259, .h = 1271 },
        .{ .x = 2259, .y = 0, .w = 2259, .h = 1271 },
        .{ .x = 4518, .y = 0, .w = 2259, .h = 1271 },
    };
    try std.testing.expectEqual(Rect{ .left = 2259, .top = 0, .right = 4518, .bottom = 1271 }, monitorView(&three, 1, 6777, 1271));
    // Um quadro a metade do tamanho lógico.
    try std.testing.expectEqual(Rect{ .left = 2259, .top = 0, .right = 3389, .bottom = 636 }, monitorView(&three, 2, 3389, 636));
    try std.testing.expectEqual(Rect{ .left = 0, .top = 0, .right = 6777, .bottom = 1271 }, monitorView(&three, 3, 6777, 1271));
    try std.testing.expectEqual(Rect{ .left = 0, .top = 0, .right = 100, .bottom = 50 }, monitorView(&.{}, 0, 100, 50));
}

test "parseOffer gives the command's own error" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parsed = parseOffer(arena.allocator(), "{\"erro\":\"o krdpserver não arrancou\"}\n");
    try std.testing.expectEqualStrings("o krdpserver não arrancou", parsed.refused);
    try std.testing.expect(parseOffer(arena.allocator(), "bash: krdp-pedido: command not found\n") == .invalid);
    try std.testing.expect(parseOffer(arena.allocator(), "{\"host\":\"h\",\"port\":1,\"user\":\"u\",\"password\":\"p\",\"sha256\":\"12\"}") == .invalid);
}
