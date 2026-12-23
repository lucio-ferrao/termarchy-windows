//! Termarchy: "Desktop", o ambiente de trabalho do servidor por RDP, numa janela própria.
//!
//! O servidor tem um comando (`termarchy-desktop-command`, por omissão `krdp-pedido`) que liga o
//! seu servidor RDP só em 127.0.0.1 e diz numa linha JSON onde, com que conta e com que
//! certificado (`rdp_offer.Offer`). O caminho até lá é a ligação SSH do servidor que a coluna do
//! skiff já tem (`sshconn.zig`): a app escuta numa porta livre de 127.0.0.1 deste PC e leva cada
//! cliente por um canal `direct-tcpip` dessa ligação, como o browser faz com o seu `LocalForward`.
//! Assim não há outra ligação SSH, nem outra aprovação da chave.
//!
//! O cliente RDP é o FreeRDP, na `termarchy-rdp.dll` ao lado do executável (pkg/termarchy-rdp), como
//! no Termarchy para Android. O H.264 é descodificado pelo FFmpeg, por software: o descodificador do
//! Windows (o do controlo RDP da Microsoft) só aceita até 4096×2304, e o ambiente de trabalho de
//! vários monitores passa disso. O certificado só é aceite se a sua impressão SHA-256 for a que o
//! comando deu: o FreeRDP compara-a e recusa qualquer outro, sem perguntar nada.
//!
//! O fio de trabalho corre a ligação; cada quadro é copiado para a janela, que o desenha reduzido
//! a caber nela. O rato e o teclado (por scancodes) vão do fio da interface para o servidor.
//!
//! Se o comando disser os monitores do servidor, a janela mostra um de cada vez: uma barra em cima
//! tem um botão por monitor, da esquerda para a direita, e começa no principal. O quadro continua
//! a ser o ambiente de trabalho inteiro; só se desenha a parte desse monitor, e o rato vai para lá.
//!
//! Ao fechar a janela, a ligação e o túnel acabam e o servidor recebe `<comando> stop`.

const std = @import("std");
const win32 = @import("../win32.zig");
const c = @import("consts.zig");
const gdi = @import("gdi.zig");
const global = @import("../../global.zig");
const browser = @import("browser.zig");
const offer_mod = @import("rdp_offer.zig");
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
const HCURSOR = ?*anyopaque;

const log = std.log.scoped(.termarchy_desktop);

/// O comando do servidor quando a configuração não diz outro.
pub const default_command = "krdp-pedido";

/// O rótulo da linha da coluna e o começo do título da janela.
pub const label = "Desktop";

const background: u32 = 0x00251818; // o #181825 da coluna, como COLORREF
const text_color: u32 = 0x00b29993;
const button_selected: u32 = 0x00473a36; // o #363a47 de uma linha escolhida
const text_selected: u32 = 0x00f4d6cd;

/// A barra dos monitores e os seus botões, em píxeis a 96 ppp.
const bar_height_96: i32 = 32;
const button_width_96: i32 = 96;
const button_gap_96: i32 = 4;

const WS_OVERLAPPEDWINDOW: u32 = 0x00CF0000;
const DT_WORDBREAK: u32 = 0x00000010;
const HALFTONE: i32 = 4;
const COLORONCOLOR: i32 = 3;
const SRCCOPY: u32 = 0x00CC0020;
const LOAD_WITH_ALTERED_SEARCH_PATH: u32 = 0x00000008;

// Os PTR_FLAGS_* do RDP (MS-RDPBCGR 2.2.8.1.1.3.1.1.3).
const PTR_FLAGS_HWHEEL: u16 = 0x0400;
const PTR_FLAGS_WHEEL: u16 = 0x0200;
const PTR_FLAGS_MOVE: u16 = 0x0800;
const PTR_FLAGS_DOWN: u16 = 0x8000;
const PTR_FLAGS_BUTTON1: u16 = 0x1000; // esquerdo
const PTR_FLAGS_BUTTON2: u16 = 0x2000; // direito
const PTR_FLAGS_BUTTON3: u16 = 0x4000; // do meio

/// O scancode do NumLock, que o Windows dá como estendido e o RDP não.
const SCANCODE_NUMLOCK: u32 = 0x45;

const BITMAPINFOHEADER = extern struct {
    biSize: u32 = @sizeOf(BITMAPINFOHEADER),
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16 = 1,
    biBitCount: u16 = 32,
    biCompression: u32 = 0, // BI_RGB
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};

const ICONINFO = extern struct {
    fIcon: i32,
    xHotspot: u32,
    yHotspot: u32,
    hbmMask: ?*anyopaque,
    hbmColor: ?*anyopaque,
};

extern "gdi32" fn StretchDIBits(hdc: win32.HDC, xDest: i32, yDest: i32, DestWidth: i32, DestHeight: i32, xSrc: i32, ySrc: i32, SrcWidth: i32, SrcHeight: i32, lpBits: ?*const anyopaque, lpbmi: *const BITMAPINFOHEADER, iUsage: u32, rop: u32) callconv(.winapi) i32;
extern "gdi32" fn SetStretchBltMode(hdc: win32.HDC, mode: i32) callconv(.winapi) i32;
extern "gdi32" fn CreateDIBSection(hdc: win32.HDC, pbmi: *const BITMAPINFOHEADER, usage: u32, bits: *?*anyopaque, section: ?*anyopaque, offset: u32) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn CreateBitmap(width: i32, height: i32, planes: u32, bits_per_pixel: u32, bits: ?*const anyopaque) callconv(.winapi) ?*anyopaque;
extern "user32" fn CreateIconIndirect(info: *const ICONINFO) callconv(.winapi) HCURSOR;
extern "user32" fn DestroyCursor(cursor: HCURSOR) callconv(.winapi) i32;

fn io() std.Io {
    return global.io();
}

// ---------------------------------------------------------------------------------------------
// A termarchy-rdp.dll (pkg/termarchy-rdp/termarchy_rdp.h).

const Callbacks = extern struct {
    user: ?*anyopaque,
    connected: *const fn (?*anyopaque) callconv(.c) void,
    frame: *const fn (?*anyopaque, [*]const u8, u32, i32, i32, i32, i32, i32, i32) callconv(.c) void,
    pointer: *const fn (?*anyopaque, ?[*]const u32, i32, i32, i32, i32) callconv(.c) void,
    pointer_default: *const fn (?*anyopaque) callconv(.c) void,
};

const Lib = struct {
    new: *const fn (*const Callbacks) callconv(.c) ?*anyopaque,
    run: *const fn (?*anyopaque, [*:0]const u8, u16, [*:0]const u8, [*:0]const u8, [*:0]const u8, u32, u32, [*]u8, usize) callconv(.c) void,
    stop: *const fn (?*anyopaque) callconv(.c) void,
    free: *const fn (?*anyopaque) callconv(.c) void,
    mouse: *const fn (?*anyopaque, u16, i32, i32) callconv(.c) void,
    key: *const fn (?*anyopaque, c_int, u32) callconv(.c) void,
};

/// Só do fio da interface (`open`).
var lib: ?Lib = null;

/// A DLL da pasta do executável (as do FFmpeg, ao lado dela, vêm com ela).
fn loadLib() ?Lib {
    if (lib) |loaded| return loaded;
    var buf: [1024]u16 = undefined;
    const exe = sys.getModuleFileNameW(null, &buf, buf.len - 32) catch return null;
    const slash = std.mem.lastIndexOfScalar(u16, exe, '\\') orelse return null;
    const name = std.unicode.utf8ToUtf16LeStringLiteral("termarchy-rdp.dll");
    @memcpy(buf[slash + 1 ..][0..name.len], name);
    buf[slash + 1 + name.len] = 0;
    const module = sys.LoadLibraryExW(@ptrCast(&buf), null, LOAD_WITH_ALTERED_SEARCH_PATH) orelse {
        log.warn("termarchy-rdp.dll not loaded", .{});
        return null;
    };
    lib = .{
        .new = @ptrCast(@alignCast(sys.GetProcAddress(module, "termarchy_rdp_new") orelse return null)),
        .run = @ptrCast(@alignCast(sys.GetProcAddress(module, "termarchy_rdp_run") orelse return null)),
        .stop = @ptrCast(@alignCast(sys.GetProcAddress(module, "termarchy_rdp_stop") orelse return null)),
        .free = @ptrCast(@alignCast(sys.GetProcAddress(module, "termarchy_rdp_free") orelse return null)),
        .mouse = @ptrCast(@alignCast(sys.GetProcAddress(module, "termarchy_rdp_mouse") orelse return null)),
        .key = @ptrCast(@alignCast(sys.GetProcAddress(module, "termarchy_rdp_key") orelse return null)),
    };
    return lib;
}

// ---------------------------------------------------------------------------------------------
// O estado de uma janela "Desktop": só uma de cada vez, porque o comando do servidor serve um
// cliente.

const Stage = enum {
    /// A pedir ao servidor que ligue o RDP.
    asking,
    /// O FreeRDP está a ligar-se.
    connecting,
    connected,
    /// Acabou (falhou ou desligou-se): `message` diz porquê.
    ended,
};

/// O ponteiro que o servidor pediu.
const Pointer = union(enum) {
    default,
    hidden,
    custom: HCURSOR,

    fn destroy(self: Pointer) void {
        if (self == .custom) _ = DestroyCursor(self.custom);
    }
};

const Desk = struct {
    hwnd: ?HWND = null,
    connection: ?*sshconn.Connection,
    lib: Lib,
    command: [512]u8 = undefined,
    command_len: usize = 0,
    /// A janela (o fio da interface) e o fio de trabalho; o último a largar liberta.
    refs: std.atomic.Value(u32) = .init(2),

    /// Guarda o que está abaixo, até `pending_pointer`.
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// A janela fechou: o fio de trabalho acaba a ligação, larga o túnel e manda parar o RDP do
    /// servidor.
    closing: bool = false,
    stage: Stage = .asking,
    message: [512]u8 = undefined,
    message_len: usize = 0,
    /// O canal que o fio de trabalho está a ler, para o fechar se a janela fechar entretanto.
    active: ?*sshconn.Stream = null,
    /// A ligação do FreeRDP enquanto corre; a entrada vai por ela.
    handle: ?*anyopaque = null,
    /// O ponteiro que o servidor pediu e a janela ainda não aplicou.
    pending_pointer: ?Pointer = null,

    /// Guarda o quadro, entre o fio da ligação, que o escreve, e a janela, que o desenha.
    frame_mutex: std.Io.Mutex = .init,
    pixels: []u8 = &.{},
    frame_width: i32 = 0,
    frame_height: i32 = 0,
    /// Onde a janela desenhou o quadro da última vez.
    fit: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    /// A parte do quadro que a janela desenhou da última vez (o monitor escolhido).
    view: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    /// Os monitores do servidor (vazio se o comando não os disse) e o que a janela mostra.
    monitors: [offer_mod.max_monitors]offer_mod.Monitor = undefined,
    monitor_count: usize = 0,
    selected: usize = 0,

    // Só do fio da interface.
    /// A fonte da barra e os ppp para que foi feita.
    font: ?*anyopaque = null,
    font_dpi: u32 = 0,
    pointer: Pointer = .default,
    buttons: u16 = 0,
    last_x: i32 = 0,
    last_y: i32 = 0,
    /// As teclas premidas (por scancode), para as largar quando a janela perde o foco.
    pressed: std.StaticBitSet(512) = .empty,
    /// O Ctrl esquerdo que o Windows inventa antes do AltGr ficou por mandar.
    skipped_altgr_ctrl: bool = false,

    fn lock(self: *Desk) void {
        self.mutex.lockUncancelable(io());
    }

    fn unlock(self: *Desk) void {
        self.mutex.unlock(io());
    }

    fn release(self: *Desk) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.pending_pointer) |p| p.destroy();
        std.heap.page_allocator.free(self.pixels);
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

    /// Manda o rato ou uma tecla pela ligação, se estiver a correr (fio da interface).
    fn mouse(self: *Desk, flags: u16, x: i32, y: i32) void {
        self.lock();
        defer self.unlock();
        if (self.handle) |h| self.lib.mouse(h, flags, x, y);
    }

    fn key(self: *Desk, down: bool, scancode: u32) void {
        if (scancode < self.pressed.capacity()) self.pressed.setValue(scancode, down);
        self.lock();
        defer self.unlock();
        if (self.handle) |h| self.lib.key(h, @intFromBool(down), scancode);
    }
};

/// A janela "Desktop" aberta, só do fio da interface.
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
    const loaded = loadLib();

    const desk = std.heap.page_allocator.create(Desk) catch return;
    desk.* = .{ .connection = skiff.currentConnection(), .lib = loaded orelse undefined };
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
            .hCursor = null, // WM_SETCURSOR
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
    const hwnd = sys.CreateWindowExW(0, class_name, &title_w, WS_OVERLAPPEDWINDOW, c.CW_USEDEFAULT, c.CW_USEDEFAULT, 1440, 900, null, null, hinstance, desk) orelse {
        std.heap.page_allocator.destroy(desk);
        return;
    };
    desk.hwnd = hwnd;
    current = desk;
    if (loaded == null) {
        desk.show(.ended, "termarchy-rdp.dll, the Remote Desktop client, is missing next to termarchy.exe.");
        _ = desk.refs.fetchSub(1, .acq_rel); // o fio de trabalho que não há
        _ = sys.ShowWindow(hwnd, c.SW_SHOW);
        return;
    }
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
// O fio de trabalho: pedir o RDP ao servidor, abrir o túnel, correr a ligação; e, quando a janela
// fechar, desfazer tudo.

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

/// Os passos até a ligação acabar; `asked` diz se o servidor chegou a ser chamado (e por isso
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
    const offer = switch (offer_mod.parseOffer(arena.allocator(), output.items)) {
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
    desk.frame_mutex.lockUncancelable(io());
    desk.monitors = offer.monitors;
    desk.monitor_count = if (offer.monitor_count >= 2) offer.monitor_count else 0;
    desk.selected = 0;
    for (offer.monitors[0..offer.monitor_count], 0..) |m, i| {
        if (m.primary) desk.selected = i;
    }
    desk.frame_mutex.unlock(io());

    // 2. O túnel: uma porta livre de 127.0.0.1 deste PC, cada cliente num canal até ao servidor.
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

    // 3. A ligação, até acabar.
    const user = try arena.allocator().dupeSentinel(u8, offer.user, 0);
    const password = try arena.allocator().dupeSentinel(u8, offer.password, 0);
    defer std.crypto.secureZero(u8, password);
    var sha256: [65]u8 = undefined;
    @memcpy(sha256[0..64], &offer.sha256);
    sha256[64] = 0;
    connect(desk, server.socket.address.getPort(), user, password, sha256[0..64 :0]);
}

/// Corre a ligação do FreeRDP até acabar, e diz na janela porquê.
fn connect(desk: *Desk, port: u16, user: [:0]const u8, password: [:0]const u8, sha256: [:0]const u8) void {
    const callbacks: Callbacks = .{
        .user = desk,
        .connected = &onConnected,
        .frame = &onFrame,
        .pointer = &onPointer,
        .pointer_default = &onPointerDefault,
    };
    const handle = desk.lib.new(&callbacks) orelse return desk.show(.ended, "The Remote Desktop client did not start.");
    defer desk.lib.free(handle);

    var width: u32 = 1440;
    var height: u32 = 900;
    desk.lock();
    if (desk.closing) {
        desk.unlock();
        return;
    }
    desk.handle = handle;
    if (desk.hwnd) |hwnd| {
        var client: RECT = undefined;
        _ = sys.GetClientRect(hwnd, &client);
        width = @intCast(std.math.clamp(client.right, 200, 8192));
        height = @intCast(std.math.clamp(client.bottom, 200, 8192));
    }
    desk.unlock();
    desk.show(.connecting, "");

    var reason: [512]u8 = @splat(0);
    desk.lib.run(handle, "127.0.0.1", port, user.ptr, password.ptr, sha256.ptr, width, height, &reason, reason.len);

    desk.lock();
    desk.handle = null;
    const closing = desk.closing;
    desk.unlock();
    if (closing) return;
    const text = std.mem.sliceTo(&reason, 0);
    desk.show(.ended, if (text.len > 0) text else "Disconnected.");
    setPointer(desk, .default);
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
// As callbacks da ligação (no fio que corre `connect`).

fn deskFrom(user: ?*anyopaque) *Desk {
    return @ptrCast(@alignCast(user.?));
}

fn onConnected(user: ?*anyopaque) callconv(.c) void {
    deskFrom(user).show(.connected, "");
}

/// Copia o retângulo que mudou para o quadro da janela e pede-lhe que o volte a desenhar.
fn onFrame(user: ?*anyopaque, pixels: [*]const u8, stride: u32, width: i32, height: i32, x: i32, y: i32, w: i32, h: i32) callconv(.c) void {
    const desk = deskFrom(user);
    if (width <= 0 or height <= 0) return;
    const row_bytes: usize = 4 * @as(usize, @intCast(width));
    desk.frame_mutex.lockUncancelable(io());
    var dirty: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    resized: {
        if (desk.frame_width == width and desk.frame_height == height) break :resized;
        const fresh = std.heap.page_allocator.alloc(u8, row_bytes * @as(usize, @intCast(height))) catch {
            desk.frame_mutex.unlock(io());
            return;
        };
        std.heap.page_allocator.free(desk.pixels);
        desk.pixels = fresh;
        desk.frame_width = width;
        desk.frame_height = height;
        // O quadro novo copia-se todo.
        for (0..@intCast(height)) |row| {
            @memcpy(fresh[row * row_bytes ..][0..row_bytes], pixels[row * stride ..][0..row_bytes]);
        }
        dirty = .{ .left = 0, .top = 0, .right = width, .bottom = height };
    }
    if (dirty.right == 0) {
        const left: usize = @intCast(x);
        const bytes: usize = 4 * @as(usize, @intCast(w));
        var row: usize = @intCast(y);
        while (row < @as(usize, @intCast(y + h))) : (row += 1) {
            @memcpy(desk.pixels[row * row_bytes + 4 * left ..][0..bytes], pixels[row * stride + 4 * left ..][0..bytes]);
        }
        dirty = .{ .left = x, .top = y, .right = x + w, .bottom = y + h };
    }
    // O retângulo na janela, com a margem de um píxel que a redução espalha.
    const fit = desk.fit;
    const view = desk.view;
    desk.frame_mutex.unlock(io());
    desk.lock();
    const hwnd = desk.hwnd;
    desk.unlock();
    const target = hwnd orelse return;
    const fw = fit.right - fit.left;
    const fh = fit.bottom - fit.top;
    const vw = view.right - view.left;
    const vh = view.bottom - view.top;
    if (fw <= 0 or fh <= 0 or vw <= 0 or vh <= 0) {
        _ = sys.InvalidateRect(target, null, 0);
        return;
    }
    // Só o que muda no monitor que a janela mostra.
    const left = @max(dirty.left, view.left) - view.left;
    const top = @max(dirty.top, view.top) - view.top;
    const right = @min(dirty.right, view.right) - view.left;
    const bottom = @min(dirty.bottom, view.bottom) - view.top;
    if (right <= left or bottom <= top) return;
    const rect: RECT = .{
        .left = fit.left + @divTrunc(left * fw, vw) - 2,
        .top = fit.top + @divTrunc(top * fh, vh) - 2,
        .right = fit.left + @divTrunc(right * fw + vw - 1, vw) + 2,
        .bottom = fit.top + @divTrunc(bottom * fh + vh - 1, vh) + 2,
    };
    _ = sys.InvalidateRect(target, &rect, 0);
}

fn onPointer(user: ?*anyopaque, pixels: ?[*]const u32, width: i32, height: i32, hot_x: i32, hot_y: i32) callconv(.c) void {
    const desk = deskFrom(user);
    const bgra = pixels orelse return setPointer(desk, .hidden);
    const cursor = makeCursor(bgra, width, height, hot_x, hot_y) orelse return setPointer(desk, .default);
    setPointer(desk, .{ .custom = cursor });
}

fn onPointerDefault(user: ?*anyopaque) callconv(.c) void {
    setPointer(deskFrom(user), .default);
}

/// Deixa o ponteiro para a janela aplicar (qualquer fio).
fn setPointer(desk: *Desk, pointer: Pointer) void {
    desk.lock();
    if (desk.pending_pointer) |old| old.destroy();
    desk.pending_pointer = pointer;
    const hwnd = desk.hwnd;
    desk.unlock();
    if (hwnd) |h| _ = sys.PostMessageW(h, c.WM_TERMARCHY_DESKTOP_CURSOR, 0, 0);
}

/// Um cursor do Windows com a imagem BGRA (com transparência) do servidor.
fn makeCursor(bgra: [*]const u32, width: i32, height: i32, hot_x: i32, hot_y: i32) HCURSOR {
    if (width <= 0 or height <= 0 or width > 384 or height > 384) return null;
    const info: BITMAPINFOHEADER = .{ .biWidth = width, .biHeight = -height };
    var bits: ?*anyopaque = null;
    const color = CreateDIBSection(null, &info, 0, &bits, null, 0) orelse return null;
    defer _ = sys.DeleteObject(color);
    const count: usize = @intCast(width * height);
    const dest: [*]u32 = @ptrCast(@alignCast(bits orelse return null));
    @memcpy(dest[0..count], bgra[0..count]);
    // A máscara fica toda a zeros: a transparência vem do alfa da imagem.
    const mask = CreateBitmap(width, height, 1, 1, null) orelse return null;
    defer _ = sys.DeleteObject(mask);
    const icon: ICONINFO = .{
        .fIcon = 0,
        .xHotspot = @intCast(std.math.clamp(hot_x, 0, width - 1)),
        .yHotspot = @intCast(std.math.clamp(hot_y, 0, height - 1)),
        .hbmMask = mask,
        .hbmColor = color,
    };
    return CreateIconIndirect(&icon);
}

// ---------------------------------------------------------------------------------------------
// A janela (fio da interface).

fn paint(desk: *Desk, hwnd: HWND) void {
    var ps: PAINTSTRUCT = undefined;
    const hdc = sys.BeginPaint(hwnd, &ps) orelse return;
    defer _ = sys.EndPaint(hwnd, &ps);
    var client: RECT = undefined;
    _ = sys.GetClientRect(hwnd, &client);
    desk.lock();
    var text_buf: [512]u8 = undefined;
    const len = desk.message_len;
    @memcpy(text_buf[0..len], desk.message[0..len]);
    const stage = desk.stage;
    desk.unlock();

    if (stage == .connected) {
        const bar = barHeight(desk, hwnd);
        var area = client;
        area.top = @min(bar, client.bottom);
        if (paintFrame(desk, hdc, area)) {
            if (bar > 0) paintBar(desk, hwnd, hdc, client);
            return;
        }
    }

    gdi.fillSolidRect(hdc, client, background);
    const text = if (len > 0) text_buf[0..len] else switch (stage) {
        .connecting, .connected => "Connecting…",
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

/// A parte do monitor escolhido tão grande quanto cabe em `area`, ao centro, com as proporções;
/// falso se ainda não há quadro.
fn paintFrame(desk: *Desk, hdc: win32.HDC, area: RECT) bool {
    desk.frame_mutex.lockUncancelable(io());
    defer desk.frame_mutex.unlock(io());
    if (desk.frame_width <= 0 or desk.frame_height <= 0) return false;
    const r = offer_mod.monitorView(desk.monitors[0..desk.monitor_count], desk.selected, desk.frame_width, desk.frame_height);
    const view: RECT = .{ .left = r.left, .top = r.top, .right = r.right, .bottom = r.bottom };
    desk.view = view;
    const vw_i = view.right - view.left;
    const vh_i = view.bottom - view.top;
    const aw = area.right - area.left;
    const ah = area.bottom - area.top;
    const cw: f64 = @floatFromInt(@max(aw, 1));
    const ch: f64 = @floatFromInt(@max(ah, 1));
    const vw: f64 = @floatFromInt(vw_i);
    const vh: f64 = @floatFromInt(vh_i);
    const scale = @min(cw / vw, ch / vh);
    const w: i32 = @intFromFloat(@round(vw * scale));
    const h: i32 = @intFromFloat(@round(vh * scale));
    const left = area.left + @divTrunc(aw - w, 2);
    const top = area.top + @divTrunc(ah - h, 2);
    desk.fit = .{ .left = left, .top = top, .right = left + w, .bottom = top + h };
    if (top > area.top) {
        gdi.fillSolidRect(hdc, .{ .left = area.left, .top = area.top, .right = area.right, .bottom = top }, background);
        gdi.fillSolidRect(hdc, .{ .left = area.left, .top = top + h, .right = area.right, .bottom = area.bottom }, background);
    }
    if (left > area.left) {
        gdi.fillSolidRect(hdc, .{ .left = area.left, .top = top, .right = left, .bottom = top + h }, background);
        gdi.fillSolidRect(hdc, .{ .left = left + w, .top = top, .right = area.right, .bottom = top + h }, background);
    }
    // A primeira linha do monitor passa no ponteiro e não no ySrc, que num DIB de cima para baixo
    // o StretchDIBits não lê sempre a contar de cima.
    const row_bytes: usize = 4 * @as(usize, @intCast(desk.frame_width));
    const first = desk.pixels.ptr + @as(usize, @intCast(view.top)) * row_bytes;
    const info: BITMAPINFOHEADER = .{ .biWidth = desk.frame_width, .biHeight = -vh_i };
    // Reduzido com média (o texto continua legível); ampliado, píxel a píxel.
    _ = SetStretchBltMode(hdc, if (scale < 1) HALFTONE else COLORONCOLOR);
    _ = StretchDIBits(hdc, left, top, w, h, view.left, 0, vw_i, vh_i, first, &info, 0, SRCCOPY);
    return true;
}

fn scaled(base: i32, dpi: u32) i32 {
    return @divTrunc(base * @as(i32, @intCast(dpi)), 96);
}

/// A altura da barra dos monitores; 0 sem monitores para escolher.
fn barHeight(desk: *Desk, hwnd: HWND) i32 {
    desk.frame_mutex.lockUncancelable(io());
    const count = desk.monitor_count;
    desk.frame_mutex.unlock(io());
    if (count < 2) return 0;
    return scaled(bar_height_96, sys.GetDpiForWindow(hwnd));
}

/// O botão do monitor `index` na barra.
fn barButton(index: usize, dpi: u32) RECT {
    const gap = scaled(button_gap_96, dpi);
    const width = scaled(button_width_96, dpi);
    const left = gap + @as(i32, @intCast(index)) * (width + gap);
    return .{ .left = left, .top = gap, .right = left + width, .bottom = scaled(bar_height_96, dpi) - gap };
}

/// A fonte das mensagens do Windows, ao tamanho da barra.
fn barFont(desk: *Desk, dpi: u32) ?*anyopaque {
    if (desk.font != null and desk.font_dpi == dpi) return desk.font;
    if (desk.font) |old| _ = sys.DeleteObject(old);
    desk.font = null;
    var ncm: sys.NONCLIENTMETRICSW = undefined;
    ncm.cbSize = @sizeOf(sys.NONCLIENTMETRICSW);
    if (sys.SystemParametersInfoW(c.SPI_GETNONCLIENTMETRICS, @sizeOf(sys.NONCLIENTMETRICSW), @ptrCast(&ncm), 0) == 0) return null;
    var lf = ncm.lfMessageFont;
    lf.lfHeight = -scaled(14, dpi);
    lf.lfQuality = c.CLEARTYPE_QUALITY;
    desk.font = sys.CreateFontIndirectW(&lf);
    desk.font_dpi = dpi;
    return desk.font;
}

fn paintBar(desk: *Desk, hwnd: HWND, hdc: win32.HDC, client: RECT) void {
    const dpi = sys.GetDpiForWindow(hwnd);
    desk.frame_mutex.lockUncancelable(io());
    const count = desk.monitor_count;
    const selected = desk.selected;
    desk.frame_mutex.unlock(io());
    gdi.fillSolidRect(hdc, .{ .left = 0, .top = 0, .right = client.right, .bottom = scaled(bar_height_96, dpi) }, background);
    const font = barFont(desk, dpi);
    const old_font = if (font) |f| sys.SelectObject(hdc, f) else null;
    defer if (font != null) {
        _ = sys.SelectObject(hdc, old_font);
    };
    _ = sys.SetBkMode(hdc, c.TRANSPARENT);
    for (0..count) |i| {
        var rect = barButton(i, dpi);
        const chosen = i == selected;
        if (chosen) gdi.drawRoundedRect(hdc, rect, button_selected, button_selected, scaled(6, dpi));
        _ = sys.SetTextColor(hdc, if (chosen) text_selected else text_color);
        var name_buf: [8]u8 = undefined;
        const name = offer_mod.monitorLabel(i, count, &name_buf);
        var wide: [16:0]u16 = undefined;
        const wlen = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], name) catch 0;
        wide[wlen] = 0;
        gdi.drawTextWz(hdc, wide[0..wlen :0], &rect, c.DT_CENTER | c.DT_VCENTER | c.DT_SINGLELINE | c.DT_NOPREFIX);
    }
}

/// O monitor cujo botão está em (`x`, `y`), se há um.
fn barHit(desk: *Desk, hwnd: HWND, x: i32, y: i32) ?usize {
    desk.frame_mutex.lockUncancelable(io());
    const count = desk.monitor_count;
    desk.frame_mutex.unlock(io());
    const dpi = sys.GetDpiForWindow(hwnd);
    for (0..count) |i| {
        const r = barButton(i, dpi);
        if (x >= r.left and x < r.right and y >= r.top and y < r.bottom) return i;
    }
    return null;
}

/// Passa a mostrar o monitor `index`.
fn selectMonitor(desk: *Desk, hwnd: HWND, index: usize) void {
    desk.frame_mutex.lockUncancelable(io());
    const changed = index < desk.monitor_count and index != desk.selected;
    if (changed) desk.selected = index;
    desk.frame_mutex.unlock(io());
    if (changed) _ = sys.InvalidateRect(hwnd, null, 0);
}

/// Onde um ponto da janela fica no ambiente de trabalho do servidor.
fn desktopPoint(desk: *Desk, x: i32, y: i32) [2]i32 {
    desk.frame_mutex.lockUncancelable(io());
    defer desk.frame_mutex.unlock(io());
    const fit = desk.fit;
    const view = desk.view;
    const w = fit.right - fit.left;
    const h = fit.bottom - fit.top;
    const vw = view.right - view.left;
    const vh = view.bottom - view.top;
    if (w <= 0 or h <= 0 or vw <= 0 or vh <= 0) return .{ 0, 0 };
    return .{
        view.left + std.math.clamp(@divTrunc((x - fit.left) * vw, w), 0, vw - 1),
        view.top + std.math.clamp(@divTrunc((y - fit.top) * vh, h), 0, vh - 1),
    };
}

fn lparamPoint(lParam: LPARAM) [2]i32 {
    const bits: usize = @bitCast(lParam);
    return .{
        @as(i16, @bitCast(@as(u16, @truncate(bits)))),
        @as(i16, @bitCast(@as(u16, @truncate(bits >> 16)))),
    };
}

fn button(desk: *Desk, hwnd: HWND, flag: u16, down: bool, lParam: LPARAM) void {
    const at = lparamPoint(lParam);
    if (down and desk.buttons == 0 and at[1] < barHeight(desk, hwnd)) {
        // Na barra: o botão escolhe o monitor e não vai para o servidor.
        if (flag == PTR_FLAGS_BUTTON1) if (barHit(desk, hwnd, at[0], at[1])) |index| selectMonitor(desk, hwnd, index);
        return;
    }
    // O largar de um clique que não foi para o servidor (o da barra) também não vai.
    if (!down and desk.buttons & flag == 0) return;
    const p = desktopPoint(desk, at[0], at[1]);
    if (down) {
        if (desk.buttons == 0) _ = sys.SetCapture(hwnd);
        desk.buttons |= flag;
    } else {
        desk.buttons &= ~flag;
        if (desk.buttons == 0) _ = sys.ReleaseCapture();
    }
    desk.mouse(flag | (if (down) PTR_FLAGS_DOWN else 0), p[0], p[1]);
}

/// A roda: o RDP leva o passo em complemento para dois de 9 bits.
fn wheel(desk: *Desk, flag: u16, wParam: WPARAM) void {
    const delta: i16 = @bitCast(@as(u16, @truncate(wParam >> 16)));
    const step: i16 = std.math.clamp(delta, -255, 255);
    const bits: u16 = @as(u16, @bitCast(step)) & 0x01FF;
    const p = desktopPoint(desk, desk.last_x, desk.last_y);
    desk.mouse(flag | bits, p[0], p[1]);
}

/// O scancode RDP de uma tecla (o código, com 0x100 numa tecla estendida).
fn scancodeOf(lParam: LPARAM) u32 {
    const bits: usize = @bitCast(lParam);
    const code: u32 = @intCast((bits >> 16) & 0xFF);
    const extended = (bits >> 24) & 1 != 0;
    if (code == SCANCODE_NUMLOCK) return code;
    return code | (if (extended) @as(u32, 0x100) else 0);
}

/// O Ctrl esquerdo que o Windows manda antes do AltGr (Alt direito) não é uma tecla: o servidor,
/// que tem o seu próprio AltGr, veria Ctrl+AltGr.
fn isAltGrCtrl(hwnd: HWND, wParam: WPARAM, lParam: LPARAM) bool {
    if (wParam != c.VK_CONTROL or scancodeOf(lParam) != 0x1D) return false;
    var next: sys.MSG = undefined;
    if (sys.PeekMessageW(&next, hwnd, 0, 0, c.PM_NOREMOVE) == 0) return false;
    const is_key = next.message == c.WM_KEYDOWN or next.message == c.WM_SYSKEYDOWN;
    return is_key and next.wParam == c.VK_MENU and scancodeOf(next.lParam) == 0x138 and next.time == @as(u32, @bitCast(sys.GetMessageTime()));
}

fn keyMessage(desk: *Desk, hwnd: HWND, down: bool, wParam: WPARAM, lParam: LPARAM) void {
    const scancode = scancodeOf(lParam);
    if (scancode == 0) return;
    if (down and isAltGrCtrl(hwnd, wParam, lParam)) {
        desk.skipped_altgr_ctrl = true;
        return;
    }
    if (!down and scancode == 0x1D and desk.skipped_altgr_ctrl) {
        desk.skipped_altgr_ctrl = false;
        return;
    }
    desk.key(down, scancode);
}

/// A janela perdeu o foco: as teclas que ficaram premidas (o Alt de um Alt+Tab) largam-se no
/// servidor, e os botões do rato também.
fn releaseAll(desk: *Desk) void {
    var it = desk.pressed.iterator(.{});
    while (it.next()) |scancode| desk.key(false, @intCast(scancode));
    desk.pressed = .empty;
    desk.skipped_altgr_ctrl = false;
    const p = desktopPoint(desk, desk.last_x, desk.last_y);
    inline for (.{ PTR_FLAGS_BUTTON1, PTR_FLAGS_BUTTON2, PTR_FLAGS_BUTTON3 }) |flag| {
        if (desk.buttons & flag != 0) desk.mouse(flag, p[0], p[1]);
    }
    if (desk.buttons != 0) _ = sys.ReleaseCapture();
    desk.buttons = 0;
}

/// Aplica o ponteiro que o servidor pediu.
fn applyPointer(desk: *Desk, hwnd: HWND) void {
    desk.lock();
    const pending = desk.pending_pointer;
    desk.pending_pointer = null;
    desk.unlock();
    const pointer = pending orelse return;
    desk.pointer.destroy();
    desk.pointer = pointer;
    // Se o rato está na janela, muda já.
    var point: win32.POINT = undefined;
    if (sys.GetCursorPos(&point) == 0) return;
    if (sys.WindowFromPoint(point) != hwnd) return;
    _ = sys.ScreenToClient(hwnd, &point);
    var client: RECT = undefined;
    _ = sys.GetClientRect(hwnd, &client);
    if (point.x >= 0 and point.y >= 0 and point.x < client.right and point.y < client.bottom) showPointer(desk);
}

fn showPointer(desk: *Desk) void {
    _ = sys.SetCursor(switch (desk.pointer) {
        .default => sys.LoadCursorW(null, c.IDC_ARROW),
        .hidden => null,
        .custom => |cursor| cursor,
    });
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
        c.WM_PAINT => paint(desk, hwnd),
        c.WM_ERASEBKGND => return 1,
        c.WM_SIZE => _ = sys.InvalidateRect(hwnd, null, 0),
        c.WM_SETCURSOR => {
            if (@as(u16, @truncate(@as(usize, @bitCast(lParam)))) != c.HTCLIENT) return sys.DefWindowProcW(hwnd, msg, wParam, lParam);
            showPointer(desk);
            return 1;
        },
        c.WM_TERMARCHY_DESKTOP_CURSOR => applyPointer(desk, hwnd),
        c.WM_MOUSEMOVE => {
            const p = lparamPoint(lParam);
            if (p[0] == desk.last_x and p[1] == desk.last_y) return 0;
            desk.last_x = p[0];
            desk.last_y = p[1];
            // Sobre a barra o rato fica onde estava no servidor, salvo a arrastar.
            if (desk.buttons == 0 and p[1] < barHeight(desk, hwnd)) return 0;
            const d = desktopPoint(desk, p[0], p[1]);
            desk.mouse(PTR_FLAGS_MOVE, d[0], d[1]);
        },
        c.WM_LBUTTONDOWN => button(desk, hwnd, PTR_FLAGS_BUTTON1, true, lParam),
        c.WM_LBUTTONUP => button(desk, hwnd, PTR_FLAGS_BUTTON1, false, lParam),
        c.WM_RBUTTONDOWN => button(desk, hwnd, PTR_FLAGS_BUTTON2, true, lParam),
        c.WM_RBUTTONUP => button(desk, hwnd, PTR_FLAGS_BUTTON2, false, lParam),
        c.WM_MBUTTONDOWN => button(desk, hwnd, PTR_FLAGS_BUTTON3, true, lParam),
        c.WM_MBUTTONUP => button(desk, hwnd, PTR_FLAGS_BUTTON3, false, lParam),
        c.WM_MOUSEWHEEL => wheel(desk, PTR_FLAGS_WHEEL, wParam),
        c.WM_MOUSEHWHEEL => wheel(desk, PTR_FLAGS_HWHEEL, wParam),
        // Todas as teclas vão para o servidor, Alt incluído (sem o menu da janela).
        c.WM_KEYDOWN, c.WM_SYSKEYDOWN => keyMessage(desk, hwnd, true, wParam, lParam),
        c.WM_KEYUP, c.WM_SYSKEYUP => keyMessage(desk, hwnd, false, wParam, lParam),
        c.WM_CHAR, c.WM_SYSCHAR => {},
        c.WM_KILLFOCUS => releaseAll(desk),
        c.WM_CLOSE => _ = sys.DestroyWindow(hwnd),
        c.WM_DESTROY => {
            _ = sys.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            if (current == desk) current = null;
            desk.pointer.destroy();
            desk.pointer = .default;
            if (desk.font) |font| _ = sys.DeleteObject(font);
            desk.font = null;
            desk.lock();
            desk.hwnd = null;
            desk.closing = true;
            // O fio de trabalho pode estar à espera de um canal ou a correr a ligação: acaba-os,
            // para ele seguir. Com o trinco, porque é com ele que o fio de trabalho os larga.
            if (desk.active) |stream| stream.close();
            if (desk.handle) |h| desk.lib.stop(h);
            desk.unlock();
            desk.changed.broadcast(io());
            desk.release();
        },
        else => return sys.DefWindowProcW(hwnd, msg, wParam, lParam),
    }
    return 0;
}

test {
    _ = offer_mod;
}
