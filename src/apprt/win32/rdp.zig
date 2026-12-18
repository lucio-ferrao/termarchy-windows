//! Termarchy: "Ecrã do PC", o ambiente de trabalho do servidor por RDP, numa janela própria.
//!
//! O servidor tem um comando (`termarchy-desktop-command`, por omissão `krdp-pedido`) que liga o
//! seu servidor RDP só em 127.0.0.1 e diz numa linha JSON onde, com que conta e com que
//! certificado (`rdp_probe.Offer`). O caminho até lá é a ligação SSH do servidor que a coluna do
//! skiff já tem (`sshconn.zig`): a app escuta numa porta livre de 127.0.0.1 deste PC e leva cada
//! cliente por um canal `direct-tcpip` dessa ligação, como o browser faz com o seu `LocalForward`.
//! Assim não há outra ligação SSH, nem outra aprovação da chave.
//!
//! O cliente RDP é o controlo ActiveX da Microsoft (mstscax.dll, o mesmo do mstsc), alojado numa
//! janela da app pelo `AtlAxWin` do atl.dll do Windows e comandado só por `IDispatch` (pelos nomes
//! das propriedades), sem copiar as tabelas de métodos das suas interfaces.
//!
//! O certificado: o controlo não aceita uma impressão para fixar. Antes de o ligar, a app abre ela
//! própria uma ligação pelo mesmo túnel, negoceia o RDP com TLS 1.2 até ao certificado do servidor
//! (`rdp_probe.probe`) e compara a sua impressão SHA-256 com a do comando; se não for a mesma, não
//! liga. Depois, durante a ligação do controlo, compara a chave pública que ele recebe
//! (`OnReceivedTSPublicKey`) com a desse certificado, e recusa-a se for outra; por isso o aviso do
//! próprio controlo sobre o certificado (autoassinado) fica desligado (`AuthenticationLevel` 0).
//!
//! Ao fechar a janela, o túnel acaba e o servidor recebe `<comando> stop`.

const std = @import("std");
const win32 = @import("../win32.zig");
const c = @import("consts.zig");
const com = @import("../win32_uia/com.zig");
const gdi = @import("gdi.zig");
const global = @import("../../global.zig");
const browser = @import("browser.zig");
const probe = @import("rdp_probe.zig");
const skiff = @import("skiff.zig");
const sshconn = @import("sshconn.zig");
const sys = @import("sys.zig");
const thread_role = @import("../../sync/thread_role.zig");

const Host = win32.Host;
const HWND = win32.HWND;
const LPARAM = win32.LPARAM;
const LRESULT = win32.LRESULT;
const PAINTSTRUCT = win32.PAINTSTRUCT;
const RECT = win32.RECT;
const WNDCLASSEXW = win32.WNDCLASSEXW;
const WPARAM = win32.WPARAM;
const GUID = com.GUID;
const HRESULT = com.HRESULT;
const VARIANT = com.VARIANT;

const log = std.log.scoped(.termarchy_desktop);

/// O comando do servidor quando a configuração não diz outro.
pub const default_command = "krdp-pedido";

/// O rótulo da linha da coluna e o começo do título da janela.
pub const label = "Desktop";

const background: u32 = 0x00251818; // o #181825 da coluna, como COLORREF
const text_color: u32 = 0x00b29993;

const WS_OVERLAPPEDWINDOW: u32 = 0x00CF0000;
const DT_WORDBREAK: u32 = 0x00000010;

fn io() std.Io {
    return global.io();
}

// ---------------------------------------------------------------------------------------------
// COM: o pouco que é preciso para falar com o controlo por IDispatch e receber os seus eventos.

const IID_IDispatch = GUID.parse("{00020400-0000-0000-C000-000000000046}");
const IID_IConnectionPointContainer = GUID.parse("{B196B284-BAB4-101A-B69C-00AA00341D07}");
const IID_NULL: GUID = .{ .Data1 = 0, .Data2 = 0, .Data3 = 0, .Data4 = @splat(0) };
/// Os eventos do controlo (IMsTscAxEvents, uma dispinterface).
const DIID_IMsTscAxEvents = GUID.parse("{336D5562-EFA8-482E-8CB3-C5C0FC7A7DB6}");

/// As classes do controlo, da mais recente para a mais antiga, nas versões "NotSafeForScripting",
/// que são as que deixam dar a palavra-passe em texto.
const control_classes = [_][:0]const u16{
    std.unicode.utf8ToUtf16LeStringLiteral("{A0C63C30-F08D-4AB4-907C-34905D770C7D}"), // MsRdpClient10NotSafeForScripting
    std.unicode.utf8ToUtf16LeStringLiteral("{8B918B82-7985-4C24-89DF-C33AD2BBFBCD}"), // MsRdpClient9NotSafeForScripting
    std.unicode.utf8ToUtf16LeStringLiteral("{A3BC03A0-041D-42E3-AD22-882B7865C9C5}"), // MsRdpClient8NotSafeForScripting
};

/// As propriedades `AdvancedSettingsN` a tentar, da mais completa para a mais simples.
const advanced_settings_names = [_][:0]const u16{
    std.unicode.utf8ToUtf16LeStringLiteral("AdvancedSettings9"),
    std.unicode.utf8ToUtf16LeStringLiteral("AdvancedSettings8"),
    std.unicode.utf8ToUtf16LeStringLiteral("AdvancedSettings7"),
};

const DISPATCH_METHOD: u16 = 1;
const DISPATCH_PROPERTYGET: u16 = 2;
const DISPATCH_PROPERTYPUT: u16 = 4;
const DISPID_PROPERTYPUT: i32 = -3;
const LOCALE_USER_DEFAULT: u32 = 0x0400;
const VT_BYREF: u16 = 0x4000;
const VT_DISPATCH: u16 = 9;
const S_OK: HRESULT = 0;
const E_NOTIMPL: HRESULT = @bitCast(@as(u32, 0x80004001));
const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));

// Os eventos que interessam (os DISPID da documentação de IMsTscAxEvents).
const DISPID_CONNECTED: i32 = 2;
const DISPID_LOGINCOMPLETE: i32 = 3;
const DISPID_DISCONNECTED: i32 = 4;
const DISPID_FATALERROR: i32 = 10;
const DISPID_WARNING: i32 = 11;
const DISPID_CONFIRMCLOSE: i32 = 15;
const DISPID_RECEIVEDTSPUBLICKEY: i32 = 16;
const DISPID_LOGONERROR: i32 = 22;

const DISPPARAMS = extern struct {
    rgvarg: ?[*]VARIANT,
    rgdispidNamedArgs: ?[*]i32,
    cArgs: u32,
    cNamedArgs: u32,
};

const IDispatch = extern struct {
    vtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const fn (*IDispatch, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
        AddRef: *const fn (*IDispatch) callconv(.winapi) u32,
        Release: *const fn (*IDispatch) callconv(.winapi) u32,
        GetTypeInfoCount: *const fn (*IDispatch, *u32) callconv(.winapi) HRESULT,
        GetTypeInfo: *const fn (*IDispatch, u32, u32, *?*anyopaque) callconv(.winapi) HRESULT,
        GetIDsOfNames: *const fn (*IDispatch, *const GUID, [*]const [*:0]const u16, u32, u32, [*]i32) callconv(.winapi) HRESULT,
        Invoke: *const fn (*IDispatch, i32, *const GUID, u32, u16, *DISPPARAMS, ?*VARIANT, ?*anyopaque, ?*u32) callconv(.winapi) HRESULT,
    };

    fn release(self: *IDispatch) void {
        _ = self.vtbl.Release(self);
    }

    /// Chama `name` (um método, ou uma propriedade a ler ou a escrever) com `args` pela ordem
    /// normal; `result`, se não for nulo, recebe o que vier (o chamador faz VariantClear).
    fn invoke(self: *IDispatch, name: [:0]const u16, flags: u16, args: []VARIANT, result: ?*VARIANT) HRESULT {
        var dispid: i32 = 0;
        const names = [_][*:0]const u16{name.ptr};
        const found = self.vtbl.GetIDsOfNames(self, &IID_NULL, &names, 1, LOCALE_USER_DEFAULT, @ptrCast(&dispid));
        if (found < 0) return found;
        // O IDispatch quer os argumentos do último para o primeiro.
        std.mem.reverse(VARIANT, args);
        var put_id: i32 = DISPID_PROPERTYPUT;
        var params: DISPPARAMS = .{
            .rgvarg = if (args.len > 0) args.ptr else null,
            .rgdispidNamedArgs = if (flags == DISPATCH_PROPERTYPUT) @ptrCast(&put_id) else null,
            .cArgs = @intCast(args.len),
            .cNamedArgs = if (flags == DISPATCH_PROPERTYPUT) 1 else 0,
        };
        return self.vtbl.Invoke(self, dispid, &IID_NULL, LOCALE_USER_DEFAULT, flags, &params, result, null, null);
    }

    /// Escreve uma propriedade; diz no registo (só o nome) se não deu.
    fn put(self: *IDispatch, name: [:0]const u16, value: VARIANT) bool {
        var args = [_]VARIANT{value};
        const hr = self.invoke(name, DISPATCH_PROPERTYPUT, &args, null);
        if (hr < 0) log.warn("rdp property not set name={f} hr=0x{x:0>8}", .{ std.unicode.fmtUtf16Le(name), @as(u32, @bitCast(hr)) });
        return hr >= 0;
    }

    /// Lê uma propriedade que é outro objeto (como `AdvancedSettings9`).
    fn getObject(self: *IDispatch, name: [:0]const u16) ?*IDispatch {
        var result: VARIANT = .empty();
        if (self.invoke(name, DISPATCH_PROPERTYGET, &.{}, &result) < 0) return null;
        if (result.vt != VT_DISPATCH or result.value.unknown == null) {
            _ = com.VariantClear(&result);
            return null;
        }
        // Fica com a referência que veio no VARIANT.
        return @ptrCast(@alignCast(result.value.unknown.?));
    }

    fn getInt(self: *IDispatch, name: [:0]const u16) ?i32 {
        var result: VARIANT = .empty();
        if (self.invoke(name, DISPATCH_PROPERTYGET, &.{}, &result) < 0) return null;
        defer _ = com.VariantClear(&result);
        return if (result.vt == com.VT_I4 or result.vt == 19 or result.vt == 22 or result.vt == 23) result.value.i4 else null;
    }
};

const IConnectionPoint = extern struct {
    vtbl: *const extern struct {
        QueryInterface: *const fn (*IConnectionPoint, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
        AddRef: *const fn (*IConnectionPoint) callconv(.winapi) u32,
        Release: *const fn (*IConnectionPoint) callconv(.winapi) u32,
        GetConnectionInterface: *const fn (*IConnectionPoint, *GUID) callconv(.winapi) HRESULT,
        GetConnectionPointContainer: *const fn (*IConnectionPoint, *?*anyopaque) callconv(.winapi) HRESULT,
        Advise: *const fn (*IConnectionPoint, *Sink, *u32) callconv(.winapi) HRESULT,
        Unadvise: *const fn (*IConnectionPoint, u32) callconv(.winapi) HRESULT,
    },
};

const IConnectionPointContainer = extern struct {
    vtbl: *const extern struct {
        QueryInterface: *const fn (*IConnectionPointContainer, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
        AddRef: *const fn (*IConnectionPointContainer) callconv(.winapi) u32,
        Release: *const fn (*IConnectionPointContainer) callconv(.winapi) u32,
        EnumConnectionPoints: *const fn (*IConnectionPointContainer, *?*anyopaque) callconv(.winapi) HRESULT,
        FindConnectionPoint: *const fn (*IConnectionPointContainer, *const GUID, *?*IConnectionPoint) callconv(.winapi) HRESULT,
    },
};

extern "oleaut32" fn SysStringByteLen(bstr: ?[*]const u16) callconv(.winapi) u32;

fn bstrFromUtf8(text: []const u8) com.BSTR {
    var wide: [1024]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&wide, text) catch return null;
    defer std.crypto.secureZero(u16, wide[0..len]);
    return com.SysAllocStringLen(&wide, @intCast(len));
}

/// O atl.dll do Windows (ATL 3), que regista a classe de janela `AtlAxWin`: uma janela que aloja
/// um controlo ActiveX dado pelo seu CLSID no título, com o site OLE todo feito.
const Atl = struct {
    get_control: *const fn (HWND, *?*com.IUnknown) callconv(.winapi) HRESULT,
};
var atl: ?Atl = null;

fn loadAtl() ?Atl {
    if (atl) |loaded| return loaded;
    const module = sys.LoadLibraryExW(
        std.unicode.utf8ToUtf16LeStringLiteral("atl.dll"),
        null,
        0x00000800, // LOAD_LIBRARY_SEARCH_SYSTEM32
    ) orelse return null;
    const init: *const fn () callconv(.winapi) i32 = @ptrCast(@alignCast(sys.GetProcAddress(module, "AtlAxWinInit") orelse return null));
    const get_control: *const fn (HWND, *?*com.IUnknown) callconv(.winapi) HRESULT = @ptrCast(@alignCast(sys.GetProcAddress(module, "AtlAxGetControl") orelse return null));
    if (init() == 0) return null;
    atl = .{ .get_control = get_control };
    return atl;
}

// ---------------------------------------------------------------------------------------------
// O estado de um "Ecrã do PC": só um de cada vez, porque o comando do servidor serve um cliente.

const Stage = enum {
    /// A pedir ao servidor que ligue o RDP.
    asking,
    /// A conferir o certificado.
    checking,
    /// O controlo está a ligar-se.
    connecting,
    connected,
    /// Acabou (falhou ou desligou-se): `message` diz porquê.
    ended,
};

const Desk = struct {
    hwnd: ?HWND = null,
    connection: ?*sshconn.Connection,
    command: [512]u8 = undefined,
    command_len: usize = 0,
    /// A janela (o fio da interface) e o fio de trabalho; o último a largar liberta.
    refs: std.atomic.Value(u32) = .init(2),

    /// Guarda o que está abaixo, até `ready`.
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// A janela fechou: o fio de trabalho larga o túnel e manda parar o RDP do servidor.
    closing: bool = false,
    stage: Stage = .asking,
    message: [512]u8 = undefined,
    message_len: usize = 0,
    /// O canal que o fio de trabalho está a ler, para o fechar se a janela fechar entretanto.
    active: ?*sshconn.Stream = null,
    /// O que o fio de trabalho deixou para o controlo, quando o túnel está pronto.
    ready: ?Ready = null,

    // Só do fio da interface.
    ax: ?HWND = null,
    control: ?*IDispatch = null,
    point: ?*IConnectionPoint = null,
    cookie: u32 = 0,
    sink: ?*Sink = null,

    fn lock(self: *Desk) void {
        self.mutex.lockUncancelable(io());
    }

    fn unlock(self: *Desk) void {
        self.mutex.unlock(io());
    }

    fn release(self: *Desk) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.ready) |*r| r.deinit();
        std.heap.page_allocator.destroy(self);
    }

    fn commandText(self: *const Desk) []const u8 {
        return self.command[0..self.command_len];
    }

    /// Muda de fase e de mensagem (qualquer fio) e pede à janela que a mostre.
    fn show(self: *Desk, stage: Stage, message: []const u8) void {
        self.lock();
        // Uma falha não se apaga com o que vier depois (o fim da ligação que ela causou).
        if (self.stage == .ended and stage == .ended and self.message_len > 0) {
            self.unlock();
            return;
        }
        self.stage = stage;
        self.message_len = @min(message.len, self.message.len);
        @memcpy(self.message[0..self.message_len], message[0..self.message_len]);
        const hwnd = self.hwnd;
        self.unlock();
        if (hwnd) |h| _ = sys.InvalidateRect(h, null, 0);
    }

    fn isClosing(self: *Desk) bool {
        self.lock();
        defer self.unlock();
        return self.closing;
    }
};

/// O que o controlo precisa para se ligar.
const Ready = struct {
    port: u16,
    user: [256]u8 = undefined,
    user_len: usize = 0,
    password: [256]u8 = undefined,
    password_len: usize = 0,
    /// O certificado conferido, para comparar a chave que o controlo recebe.
    certificate: []u8,

    fn deinit(self: *Ready) void {
        std.crypto.secureZero(u8, &self.password);
        std.heap.page_allocator.free(self.certificate);
    }
};

/// O "Ecrã do PC" aberto, só do fio da interface.
var current: ?*Desk = null;
var class_registered = false;
const class_name = std.unicode.utf8ToUtf16LeStringLiteral("termarchy.desktop");

/// Abre o ambiente de trabalho do servidor da coluna numa janela própria, ou traz para a frente a
/// que já o mostra. Fio da interface (`c.WM_TERMARCHY_DESKTOP`).
pub fn open(host: *Host) void {
    if (current) |desk| if (desk.hwnd) |hwnd| {
        if (sys.IsIconic(hwnd) != 0) _ = sys.ShowWindow(hwnd, c.SW_RESTORE);
        _ = sys.SetForegroundWindow(hwnd);
        return;
    };
    const server = skiff.currentServer().server;
    if (server.len == 0) return;
    const command = host.app.config.@"termarchy-desktop-command" orelse default_command;
    if (std.mem.trim(u8, command, " \t").len == 0 or command.len > 512) return;

    const desk = std.heap.page_allocator.create(Desk) catch return;
    desk.* = .{ .connection = skiff.currentConnection() };
    @memcpy(desk.command[0..command.len], command);
    desk.command_len = command.len;

    const hinstance = sys.GetModuleHandleW(null);
    if (!class_registered) {
        var wc: WNDCLASSEXW = .{
            .cbSize = @sizeOf(WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = &deskProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = win32.loadAppIcon(hinstance, false),
            .hCursor = sys.LoadCursorW(null, c.IDC_ARROW),
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = class_name,
            .hIconSm = win32.loadAppIcon(hinstance, true),
        };
        if (sys.RegisterClassExW(&wc) == 0) {
            std.heap.page_allocator.destroy(desk);
            return;
        }
        class_registered = true;
    }
    var title_buf: [512]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "{s} — {s}", .{ label, server.get() }) catch label;
    var title_w: [512:0]u16 = undefined;
    const title_len = std.unicode.utf8ToUtf16Le(title_w[0 .. title_w.len - 1], title) catch 0;
    title_w[title_len] = 0;
    // WS_CLIPCHILDREN: a janela não pinta por cima do controlo.
    const hwnd = sys.CreateWindowExW(0, class_name, &title_w, WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN, c.CW_USEDEFAULT, c.CW_USEDEFAULT, 1440, 900, null, null, hinstance, desk) orelse {
        std.heap.page_allocator.destroy(desk);
        return;
    };
    desk.hwnd = hwnd;
    current = desk;
    const worker = std.Thread.spawn(.{}, deskMain, .{desk}) catch {
        desk.show(.ended, "Could not start.");
        _ = desk.refs.fetchSub(1, .acq_rel); // o fio de trabalho que não houve
        _ = sys.ShowWindow(hwnd, c.SW_SHOW);
        return;
    };
    worker.detach();
    _ = sys.ShowWindow(hwnd, c.SW_SHOW);
    _ = sys.SetForegroundWindow(hwnd);
}

/// O servidor mudou (fio da interface): o ecrã do anterior fecha.
pub fn serverChanged() void {
    if (current) |desk| if (desk.hwnd) |hwnd| {
        _ = sys.DestroyWindow(hwnd);
    };
}

// ---------------------------------------------------------------------------------------------
// O fio de trabalho: pedir o RDP ao servidor, conferir o certificado, abrir o túnel; e, quando a
// janela fechar, desfazer tudo.

fn deskMain(desk: *Desk) void {
    const role_scope = thread_role.enter(.{ .worker = "desktop" });
    defer role_scope.exit();
    defer desk.release();
    var listener: ?*std.Io.net.Server = null;
    var asked = false;
    prepare(desk, &listener, &asked) catch |err| {
        log.warn("desktop not prepared err={}", .{err});
        var buf: [256]u8 = undefined;
        desk.show(.ended, std.fmt.bufPrint(&buf, "Could not prepare the connection ({s}).", .{@errorName(err)}) catch "Could not prepare the connection.");
    };

    // Espera que a janela feche.
    desk.lock();
    while (!desk.closing) desk.changed.waitUncancelable(io(), &desk.mutex);
    desk.unlock();

    if (listener) |server| {
        server.socket.close(io());
        // O fio que aceita pode ainda estar a sair do `accept`: o `Server` fica (são uns bytes).
    }
    if (asked) runCommand(desk, "stop");
}

/// Os passos até o túnel estar pronto; `asked` diz se o servidor chegou a ser chamado (e por isso
/// precisa do `stop` no fim).
fn prepare(desk: *Desk, listener: *?*std.Io.net.Server, asked: *bool) !void {
    const alloc = std.heap.page_allocator;
    const connection = desk.connection orelse {
        desk.show(.ended, "Not connected to the server yet: choose it in the column first.");
        return;
    };

    // 1. `<comando> start`, que responde numa linha JSON.
    // O `start` pode pedir primeiro uma aprovação no telemóvel (até um minuto).
    desk.show(.asking, "Waiting for approval on the phone…");
    const command = try commandLine(alloc, desk, "start");
    defer alloc.free(command);
    const stream = try connection.open(.{ .exec = .{ .command = command } });
    asked.* = true;
    var output: std.ArrayList(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, output.items);
        output.deinit(alloc);
    }
    const status = readAll(desk, stream, &output, 64 * 1024);
    if (desk.isClosing()) return;

    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const offer = switch (probe.parseOffer(arena.allocator(), output.items)) {
        .offer => |offer| offer,
        .refused => |why| {
            var buf: [512]u8 = undefined;
            desk.show(.ended, std.fmt.bufPrint(&buf, "The server said: {s}", .{why}) catch "The server refused.");
            return;
        },
        .invalid => {
            var buf: [512]u8 = undefined;
            const text = if (status == 127)
                std.fmt.bufPrint(&buf, "The server has no '{s}'.", .{desk.commandText()}) catch "The server has no such command."
            else if (status) |code|
                std.fmt.bufPrint(&buf, "'{s} start' did not answer as expected (exit status {d}).", .{ desk.commandText(), code }) catch "Unexpected answer."
            else
                std.fmt.bufPrint(&buf, "'{s} start' did not answer (the connection ended).", .{desk.commandText()}) catch "No answer.";
            desk.show(.ended, text);
            return;
        },
    };

    // 2. O certificado, pelo mesmo caminho que o controlo vai usar.
    desk.show(.checking, "Checking the server's certificate…");
    const certificate = check: {
        const forward = try connection.open(.{ .forward = .{ .host = offer.host, .port = offer.port } });
        desk.lock();
        desk.active = forward;
        desk.unlock();
        defer {
            desk.lock();
            desk.active = null;
            desk.unlock();
            forward.close();
            forward.release();
        }
        var random: [32]u8 = undefined;
        io().random(&random);
        const transport: StreamTransport = .{ .stream = forward };
        break :check probe.probe(alloc, &transport, &random) catch |err| {
            if (desk.isClosing()) return;
            var buf: [256]u8 = undefined;
            desk.show(.ended, std.fmt.bufPrint(&buf, "Could not read the RDP server's certificate ({s}).", .{@errorName(err)}) catch "Could not read the certificate.");
            return;
        };
    };
    var keep_certificate = false;
    defer if (!keep_certificate) alloc.free(certificate);
    if (!probe.fingerprintMatches(certificate, &offer.sha256)) {
        log.warn("desktop certificate fingerprint mismatch", .{});
        desk.show(.ended, "The RDP server's certificate is not the one the server announced: not connecting.");
        return;
    }
    if (probe.publicKey(certificate) == null) {
        desk.show(.ended, "The RDP server's certificate has no public key that can be read.");
        return;
    }

    // 3. O túnel: uma porta livre de 127.0.0.1 deste PC, cada cliente num canal até ao servidor.
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const server = try alloc.create(std.Io.net.Server);
    server.* = address.listen(io(), .{}) catch |err| {
        alloc.destroy(server);
        return err;
    };
    listener.* = server;
    var target: Target = .{ .port = offer.port };
    if (offer.host.len > target.host.len) return error.NameTooLong;
    @memcpy(target.host[0..offer.host.len], offer.host);
    target.host_len = offer.host.len;
    const thread = try std.Thread.spawn(.{}, acceptMain, .{ connection, server, target });
    thread.detach();

    // 4. Tudo pronto: a janela liga o controlo.
    var ready: Ready = .{ .port = server.socket.address.getPort(), .certificate = certificate };
    if (offer.user.len > ready.user.len or offer.password.len > ready.password.len) return error.NameTooLong;
    @memcpy(ready.user[0..offer.user.len], offer.user);
    ready.user_len = offer.user.len;
    @memcpy(ready.password[0..offer.password.len], offer.password);
    ready.password_len = offer.password.len;
    keep_certificate = true;
    desk.lock();
    desk.ready = ready;
    desk.stage = .connecting;
    desk.message_len = 0;
    const hwnd = desk.hwnd;
    desk.unlock();
    if (hwnd) |h| _ = sys.PostMessageW(h, c.WM_TERMARCHY_DESKTOP_READY, 0, 0);
}

/// `<comando> <ação>` na shell de login do servidor (`skiff.remoteCommand`).
fn commandLine(alloc: std.mem.Allocator, desk: *const Desk, action: []const u8) ![:0]u8 {
    const script = try std.fmt.allocPrint(alloc, "exec {s} {s}", .{ desk.commandText(), action });
    defer alloc.free(script);
    return try skiff.remoteCommand(alloc, script);
}

/// Corre `<comando> <ação>` sem esperar pela resposta.
fn runCommand(desk: *Desk, action: []const u8) void {
    const connection = desk.connection orelse return;
    const alloc = std.heap.page_allocator;
    const command = commandLine(alloc, desk, action) catch return;
    defer alloc.free(command);
    const stream = connection.open(.{ .exec = .{ .command = command } }) catch |err| {
        log.info("desktop command not sent action={s} err={}", .{ action, err });
        return;
    };
    stream.release();
}

/// Lê tudo o que `stream` mandar (até `limit` bytes) e devolve o código de saída; larga o canal.
fn readAll(desk: *Desk, stream: *sshconn.Stream, out: *std.ArrayList(u8), limit: usize) ?u32 {
    const alloc = std.heap.page_allocator;
    desk.lock();
    desk.active = stream;
    desk.unlock();
    defer {
        desk.lock();
        desk.active = null;
        desk.unlock();
        stream.release();
    }
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = stream.read(&buf);
        if (n == 0) break;
        if (out.items.len + n > limit) {
            stream.close();
            continue;
        }
        out.appendSlice(alloc, buf[0..n]) catch {};
        std.crypto.secureZero(u8, buf[0..n]);
    }
    return stream.exitStatus();
}

/// Um canal do `sshconn` com o `read`/`writeAll` que `rdp_probe.probe` usa.
const StreamTransport = struct {
    stream: *sshconn.Stream,

    pub fn read(self: *const StreamTransport, buf: []u8) !usize {
        return self.stream.read(buf);
    }

    pub fn writeAll(self: *const StreamTransport, bytes: []const u8) !void {
        try self.stream.write(bytes);
    }
};

/// Onde o servidor liga cada cliente do túnel.
const Target = struct {
    host: [256]u8 = undefined,
    host_len: usize = 0,
    port: u16,
};

/// Aceita na porta do túnel até ela fechar; cada cliente vai por um canal seu (`browser.pumpIn`).
fn acceptMain(connection: *sshconn.Connection, server: *std.Io.net.Server, target: Target) void {
    const role_scope = thread_role.enter(.{ .worker = "desktop-forward" });
    defer role_scope.exit();
    while (true) {
        const client = server.accept(io()) catch break;
        const stream = connection.open(.{ .forward = .{ .host = target.host[0..target.host_len], .port = target.port } }) catch {
            client.close(io());
            continue;
        };
        const thread = std.Thread.spawn(.{}, browser.pumpIn, .{ client, stream }) catch {
            client.close(io());
            stream.close();
            stream.release();
            continue;
        };
        thread.detach();
    }
}

// ---------------------------------------------------------------------------------------------
// A janela e o controlo (fio da interface).

/// Cria o controlo RDP na janela, dá-lhe a ligação e liga-o.
fn startControl(desk: *Desk, hwnd: HWND) void {
    desk.lock();
    var ready = desk.ready orelse {
        desk.unlock();
        return;
    };
    desk.unlock();

    const loaded = loadAtl() orelse return desk.show(.ended, "This Windows has no atl.dll to host the Remote Desktop control.");
    var client: RECT = undefined;
    _ = sys.GetClientRect(hwnd, &client);
    const hinstance = sys.GetModuleHandleW(null);
    const ax = for (control_classes) |class| {
        if (sys.CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("AtlAxWin"), class.ptr, c.WS_CHILD | c.WS_VISIBLE, 0, 0, client.right, client.bottom, hwnd, null, hinstance, null)) |made| break made;
    } else return desk.show(.ended, "The Remote Desktop control (mstscax.dll) did not load.");
    desk.ax = ax;

    var unknown: ?*com.IUnknown = null;
    if (loaded.get_control(ax, &unknown) < 0 or unknown == null) return desk.show(.ended, "The Remote Desktop control did not start.");
    defer _ = unknown.?.vtbl.Release(unknown.?);
    var dispatch: ?*anyopaque = null;
    if (unknown.?.vtbl.QueryInterface(unknown.?, &IID_IDispatch, &dispatch) < 0 or dispatch == null) return desk.show(.ended, "The Remote Desktop control cannot be driven.");
    const control: *IDispatch = @ptrCast(@alignCast(dispatch.?));
    desk.control = control;
    advise(desk, unknown.?);

    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const server_name = com.SysAllocString(L("127.0.0.1"));
    defer com.SysFreeString(server_name);
    const user = bstrFromUtf8(ready.user[0..ready.user_len]);
    defer com.SysFreeString(user);
    const password = bstrFromUtf8(ready.password[0..ready.password_len]);
    defer {
        if (password) |p| std.crypto.secureZero(u16, p[0..com.SysStringLen(p)]);
        com.SysFreeString(password);
    }
    std.crypto.secureZero(u8, &ready.password);
    desk.lock();
    if (desk.ready) |*r| std.crypto.secureZero(u8, &r.password);
    desk.unlock();

    var ok = control.put(L("Server"), .fromBstr(server_name));
    ok = control.put(L("UserName"), .fromBstr(user)) and ok;
    // O tamanho pedido; o servidor do KDE manda o do seu ecrã, que o SmartSizing ajusta à janela.
    _ = control.put(L("DesktopWidth"), .fromI4(std.math.clamp(client.right, 200, 8192)));
    _ = control.put(L("DesktopHeight"), .fromI4(std.math.clamp(client.bottom, 200, 8192)));
    _ = control.put(L("ColorDepth"), .fromI4(32));
    const settings = for (advanced_settings_names) |name| {
        if (control.getObject(name)) |found| break found;
    } else return desk.show(.ended, "The Remote Desktop control has no advanced settings.");
    defer settings.release();
    ok = settings.put(L("RDPPort"), .fromI4(ready.port)) and ok;
    ok = settings.put(L("ClearTextPassword"), .fromBstr(password)) and ok;
    // CredSSP (NLA), que o KRdp usa; o certificado confere-se aqui (`OnReceivedTSPublicKey`), por
    // isso o controlo não avisa nem pergunta nada sobre ele.
    _ = settings.put(L("EnableCredSspSupport"), .fromBool(true));
    _ = settings.put(L("AuthenticationLevel"), .fromI4(0));
    ok = settings.put(L("NotifyTSPublicKey"), .fromBool(true)) and ok;
    _ = settings.put(L("SmartSizing"), .fromBool(true));
    _ = settings.put(L("RedirectClipboard"), .fromBool(true));
    if (!ok) return desk.show(.ended, "The Remote Desktop control did not take the connection's settings.");

    desk.show(.connecting, "");
    if (control.invoke(L("Connect"), DISPATCH_METHOD, &.{}, null) < 0) return desk.show(.ended, "The Remote Desktop control did not connect.");
    _ = sys.SetFocus(ax);
}

/// Liga o `Sink` aos eventos do controlo.
fn advise(desk: *Desk, unknown: *com.IUnknown) void {
    var raw: ?*anyopaque = null;
    if (unknown.vtbl.QueryInterface(unknown, &IID_IConnectionPointContainer, &raw) < 0 or raw == null) return;
    const container: *IConnectionPointContainer = @ptrCast(@alignCast(raw.?));
    defer _ = container.vtbl.Release(container);
    var point: ?*IConnectionPoint = null;
    if (container.vtbl.FindConnectionPoint(container, &DIID_IMsTscAxEvents, &point) < 0 or point == null) return;
    const sink = std.heap.page_allocator.create(Sink) catch {
        _ = point.?.vtbl.Release(point.?);
        return;
    };
    sink.* = .{ .vtbl = &sink_vtbl, .refs = 1, .desk = desk };
    if (point.?.vtbl.Advise(point.?, sink, &desk.cookie) < 0) {
        _ = point.?.vtbl.Release(point.?);
        _ = sinkRelease(sink);
        return;
    }
    desk.point = point;
    desk.sink = sink;
}

/// Larga o controlo e a sua janela; a janela do ecrã passa a mostrar `message`.
fn dropControl(desk: *Desk) void {
    if (desk.point) |point| {
        _ = point.vtbl.Unadvise(point, desk.cookie);
        _ = point.vtbl.Release(point);
        desk.point = null;
    }
    if (desk.sink) |sink| {
        sink.desk_gone = true;
        _ = sinkRelease(sink);
        desk.sink = null;
    }
    if (desk.control) |control| {
        control.release();
        desk.control = null;
    }
    if (desk.ax) |ax| {
        desk.ax = null;
        _ = sys.DestroyWindow(ax);
    }
}

// Os eventos do controlo: um IDispatch nosso, que só olha para os DISPID.

const Sink = extern struct {
    vtbl: *const SinkVtbl,
    refs: u32,
    desk: *Desk,
    /// A janela já largou o controlo: os eventos que ainda venham não lhe tocam.
    desk_gone: bool = false,
};

const SinkVtbl = extern struct {
    QueryInterface: *const fn (*Sink, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*Sink) callconv(.winapi) u32,
    Release: *const fn (*Sink) callconv(.winapi) u32,
    GetTypeInfoCount: *const fn (*Sink, *u32) callconv(.winapi) HRESULT,
    GetTypeInfo: *const fn (*Sink, u32, u32, *?*anyopaque) callconv(.winapi) HRESULT,
    GetIDsOfNames: *const fn (*Sink, *const GUID, [*]const [*:0]const u16, u32, u32, [*]i32) callconv(.winapi) HRESULT,
    Invoke: *const fn (*Sink, i32, *const GUID, u32, u16, *DISPPARAMS, ?*VARIANT, ?*anyopaque, ?*u32) callconv(.winapi) HRESULT,
};

const sink_vtbl: SinkVtbl = .{
    .QueryInterface = &sinkQueryInterface,
    .AddRef = &sinkAddRef,
    .Release = &sinkRelease,
    .GetTypeInfoCount = &sinkGetTypeInfoCount,
    .GetTypeInfo = &sinkGetTypeInfo,
    .GetIDsOfNames = &sinkGetIDsOfNames,
    .Invoke = &sinkInvoke,
};

fn sinkQueryInterface(self: *Sink, riid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
    if (std.meta.eql(riid.*, com.IID_IUnknown) or std.meta.eql(riid.*, IID_IDispatch) or std.meta.eql(riid.*, DIID_IMsTscAxEvents)) {
        self.refs += 1;
        out.* = self;
        return S_OK;
    }
    out.* = null;
    return E_NOINTERFACE;
}

fn sinkAddRef(self: *Sink) callconv(.winapi) u32 {
    self.refs += 1;
    return self.refs;
}

fn sinkRelease(self: *Sink) callconv(.winapi) u32 {
    self.refs -= 1;
    const left = self.refs;
    if (left == 0) std.heap.page_allocator.destroy(self);
    return left;
}

fn sinkGetTypeInfoCount(_: *Sink, count: *u32) callconv(.winapi) HRESULT {
    count.* = 0;
    return S_OK;
}

fn sinkGetTypeInfo(_: *Sink, _: u32, _: u32, out: *?*anyopaque) callconv(.winapi) HRESULT {
    out.* = null;
    return E_NOTIMPL;
}

fn sinkGetIDsOfNames(_: *Sink, _: *const GUID, _: [*]const [*:0]const u16, _: u32, _: u32, _: [*]i32) callconv(.winapi) HRESULT {
    return E_NOTIMPL;
}

/// O argumento `index` (pela ordem da assinatura) de um evento com `count` argumentos.
fn eventArg(params: *const DISPPARAMS, count: u32, index: u32) ?*VARIANT {
    if (params.cArgs != count or index >= count) return null;
    const args = params.rgvarg orelse return null;
    return &args[count - 1 - index];
}

fn argInt(arg: ?*VARIANT) i32 {
    const v = arg orelse return 0;
    return if (v.vt & VT_BYREF != 0) 0 else v.value.i4;
}

/// Um `VARIANT_BOOL*` de saída de um evento.
fn setOutBool(arg: ?*VARIANT, value: bool) void {
    const v = arg orelse return;
    if (v.vt != (com.VT_BOOL | VT_BYREF)) return;
    const target: ?*i16 = @ptrCast(@alignCast(v.value.record.value));
    if (target) |t| t.* = if (value) com.VARIANT_TRUE else com.VARIANT_FALSE;
}

fn sinkInvoke(self: *Sink, dispid: i32, _: *const GUID, _: u32, _: u16, params: *DISPPARAMS, _: ?*VARIANT, _: ?*anyopaque, _: ?*u32) callconv(.winapi) HRESULT {
    if (self.desk_gone) return S_OK;
    const desk = self.desk;
    switch (dispid) {
        DISPID_CONNECTED => desk.show(.connected, ""),
        DISPID_LOGINCOMPLETE => log.info("desktop login complete", .{}),
        DISPID_RECEIVEDTSPUBLICKEY => {
            const key_arg = eventArg(params, 2, 0);
            const shown: []const u8 = if (key_arg) |v| (if (v.vt == com.VT_BSTR) bstrBytes(v.value.bstr) else &.{}) else &.{};
            const same = sameKey(desk, shown);
            if (!same) {
                log.warn("desktop public key mismatch shown_len={d}", .{shown.len});
                desk.show(.ended, "The key the RDP server presented is not the one of the certificate checked before: not connecting.");
            }
            setOutBool(eventArg(params, 2, 1), same);
        },
        DISPID_CONFIRMCLOSE => setOutBool(eventArg(params, 1, 0), true),
        DISPID_DISCONNECTED => {
            const reason = argInt(eventArg(params, 1, 0));
            disconnected(desk, reason);
        },
        DISPID_FATALERROR => {
            var buf: [128]u8 = undefined;
            desk.show(.ended, std.fmt.bufPrint(&buf, "The Remote Desktop control failed (error {d}).", .{argInt(eventArg(params, 1, 0))}) catch "The Remote Desktop control failed.");
            if (desk.hwnd) |h| _ = sys.PostMessageW(h, c.WM_TERMARCHY_DESKTOP_ENDED, 0, 0);
        },
        DISPID_WARNING => log.info("desktop warning code={d}", .{argInt(eventArg(params, 1, 0))}),
        DISPID_LOGONERROR => log.info("desktop logon event code={d}", .{argInt(eventArg(params, 1, 0))}),
        else => {},
    }
    return S_OK;
}

fn bstrBytes(bstr: com.BSTR) []const u8 {
    const value = bstr orelse return &.{};
    const bytes: [*]const u8 = @ptrCast(value);
    return bytes[0..SysStringByteLen(value)];
}

/// Se a chave que o controlo recebeu é a do certificado conferido.
fn sameKey(desk: *Desk, shown: []const u8) bool {
    desk.lock();
    defer desk.unlock();
    const ready = desk.ready orelse return false;
    const known = probe.publicKey(ready.certificate) orelse return false;
    return probe.sameKey(known, shown);
}

/// A ligação acabou: a janela diz porquê (como o controlo o explica) e larga o controlo.
fn disconnected(desk: *Desk, reason: i32) void {
    var buf: [512]u8 = undefined;
    var text: []const u8 = std.fmt.bufPrint(&buf, "Disconnected (reason {d}).", .{reason}) catch "Disconnected.";
    if (desk.control) |control| describe: {
        const extended = control.getInt(std.unicode.utf8ToUtf16LeStringLiteral("ExtendedDisconnectReason")) orelse 0;
        var args = [_]VARIANT{ .{ .vt = 19, .value = .{ .i4 = reason } }, .{ .vt = 19, .value = .{ .i4 = extended } } }; // VT_UI4
        var result: VARIANT = .empty();
        if (control.invoke(std.unicode.utf8ToUtf16LeStringLiteral("GetErrorDescription"), DISPATCH_METHOD, &args, &result) < 0) break :describe;
        defer _ = com.VariantClear(&result);
        if (result.vt != com.VT_BSTR) break :describe;
        const value = result.value.bstr orelse break :describe;
        const wide = value[0..com.SysStringLen(value)];
        const len = std.unicode.utf16LeToUtf8(&buf, wide[0..@min(wide.len, buf.len / 3)]) catch break :describe;
        if (len > 0) text = buf[0..len];
    }
    desk.show(.ended, text);
    if (desk.hwnd) |h| _ = sys.PostMessageW(h, c.WM_TERMARCHY_DESKTOP_ENDED, 0, 0);
}

fn paint(desk: *Desk, hwnd: HWND) void {
    var ps: PAINTSTRUCT = undefined;
    const hdc = sys.BeginPaint(hwnd, &ps) orelse return;
    defer _ = sys.EndPaint(hwnd, &ps);
    var client: RECT = undefined;
    _ = sys.GetClientRect(hwnd, &client);
    gdi.fillSolidRect(hdc, client, background);
    desk.lock();
    var text_buf: [512]u8 = undefined;
    const len = desk.message_len;
    @memcpy(text_buf[0..len], desk.message[0..len]);
    const stage = desk.stage;
    desk.unlock();
    const text = if (len > 0) text_buf[0..len] else switch (stage) {
        .connecting => "Connecting…",
        else => "",
    };
    var wide: [512:0]u16 = undefined;
    const wlen = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], text) catch 0;
    wide[wlen] = 0;
    _ = sys.SetBkMode(hdc, c.TRANSPARENT);
    _ = sys.SetTextColor(hdc, text_color);
    var rect: RECT = .{ .left = client.left + 32, .top = @divTrunc(client.bottom, 2) - 40, .right = client.right - 32, .bottom = client.bottom };
    gdi.drawTextWz(hdc, wide[0..wlen :0], &rect, c.DT_CENTER | DT_WORDBREAK | c.DT_NOPREFIX);
}

fn deskOf(hwnd: HWND) ?*Desk {
    const raw = sys.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA);
    if (raw == 0) return null;
    return @ptrFromInt(@as(usize, @bitCast(raw)));
}

fn deskProc(hwnd: HWND, msg: u32, wParam: WPARAM, lParam: LPARAM) callconv(.winapi) LRESULT {
    if (msg == c.WM_NCCREATE) {
        const create: *const sys.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lParam)));
        _ = sys.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, @bitCast(@intFromPtr(create.lpCreateParams)));
        return sys.DefWindowProcW(hwnd, msg, wParam, lParam);
    }
    const desk = deskOf(hwnd) orelse return sys.DefWindowProcW(hwnd, msg, wParam, lParam);
    switch (msg) {
        c.WM_PAINT => {
            paint(desk, hwnd);
            return 0;
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_SIZE => {
            if (desk.ax) |ax| {
                var client: RECT = undefined;
                _ = sys.GetClientRect(hwnd, &client);
                _ = sys.MoveWindow(ax, 0, 0, client.right, client.bottom, 1);
            }
            _ = sys.InvalidateRect(hwnd, null, 0);
            return 0;
        },
        c.WM_SETFOCUS => {
            if (desk.ax) |ax| _ = sys.SetFocus(ax);
            return 0;
        },
        c.WM_TERMARCHY_DESKTOP_READY => {
            if (desk.ax == null) startControl(desk, hwnd);
            if (desk.ax != null and desk.stage == .ended) dropControl(desk);
            _ = sys.InvalidateRect(hwnd, null, 0);
            return 0;
        },
        c.WM_TERMARCHY_DESKTOP_ENDED => {
            dropControl(desk);
            _ = sys.InvalidateRect(hwnd, null, 0);
            return 0;
        },
        c.WM_CLOSE => {
            if (desk.control) |control| _ = control.invoke(std.unicode.utf8ToUtf16LeStringLiteral("Disconnect"), DISPATCH_METHOD, &.{}, null);
            _ = sys.DestroyWindow(hwnd);
            return 0;
        },
        c.WM_DESTROY => {
            dropControl(desk);
            _ = sys.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            if (current == desk) current = null;
            desk.lock();
            desk.hwnd = null;
            desk.closing = true;
            // O fio de trabalho pode estar à espera de um canal: fecha-o, para ele seguir. Com o
            // trinco, porque é com ele que o fio de trabalho larga o canal.
            if (desk.active) |stream| stream.close();
            desk.unlock();
            desk.changed.broadcast(io());
            desk.release();
            return 0;
        },
        else => return sys.DefWindowProcW(hwnd, msg, wParam, lParam),
    }
}

test {
    _ = probe;
}

comptime {
    // O `Sink` é um objeto COM: o ponteiro para a tabela tem de ser o primeiro campo.
    if (@offsetOf(Sink, "vtbl") != 0) @compileError("Sink.vtbl must come first");
}
