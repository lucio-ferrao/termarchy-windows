//! Termarchy: a Chromium's DevTools protocol (CDP) at a local endpoint (`ip:port`, or
//! `[ipv6]:port`), the end of a tunnel to the server's browser. Only what the browser windows
//! need: the list of tabs (`GET /json/list`) and a WebSocket to one tab, with its frames as
//! text. Nothing here is Win32: it runs on any `Io`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// A tab, as `/json/list` has it.
pub const Page = struct {
    id: []const u8,
    type: []const u8 = "",
    title: []const u8 = "",
    url: []const u8 = "",
};

/// The browser's tabs and other targets, in its order (the last used first). Free with `deinit`.
pub fn listTargets(alloc: Allocator, io: Io, endpoint: []const u8) !std.json.Parsed([]Page) {
    const body = try httpGet(alloc, io, endpoint, "/json/list");
    defer alloc.free(body);
    return try std.json.parseFromSlice([]Page, alloc, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

/// Whether a target is a tab worth showing: a page, not DevTools' own.
pub fn isTab(page: Page) bool {
    return std.mem.eql(u8, page.type, "page") and !std.mem.startsWith(u8, page.url, "devtools://");
}

/// The address of an endpoint written `ip:port` or `[ipv6]:port`.
pub fn parseEndpoint(endpoint: []const u8) !Io.net.IpAddress {
    const colon = std.mem.lastIndexOfScalar(u8, endpoint, ':') orelse return error.InvalidEndpoint;
    const port = try std.fmt.parseInt(u16, endpoint[colon + 1 ..], 10);
    var host = endpoint[0..colon];
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
    return try Io.net.IpAddress.parse(host, port);
}

/// The local end of a forward as `ssh -G` writes it (`[127.0.0.1]:19222`, `19222`,
/// `[localhost]:19222`), as an endpoint to connect to; null for a Unix socket's.
pub fn forwardEndpoint(listen: []const u8, out: []u8) ?[]const u8 {
    var host: []const u8 = "";
    var port_text = listen;
    if (std.mem.startsWith(u8, listen, "[")) {
        const close = std.mem.indexOfScalar(u8, listen, ']') orelse return null;
        host = listen[1..close];
        if (close + 2 > listen.len or listen[close + 1] != ':') return null;
        port_text = listen[close + 2 ..];
    } else if (std.mem.lastIndexOfScalar(u8, listen, ':')) |colon| {
        host = listen[0..colon];
        port_text = listen[colon + 1 ..];
    }
    const port = std.fmt.parseInt(u16, port_text, 10) catch return null;
    if (host.len == 0 or std.mem.eql(u8, host, "*") or std.mem.eql(u8, host, "0.0.0.0") or std.ascii.eqlIgnoreCase(host, "localhost")) host = "127.0.0.1";
    if (std.mem.eql(u8, host, "::")) host = "::1";
    const text = if (std.mem.indexOfScalar(u8, host, ':') != null)
        std.fmt.bufPrint(out, "[{s}]:{d}", .{ host, port }) catch return null
    else
        std.fmt.bufPrint(out, "{s}:{d}", .{ host, port }) catch return null;
    return text;
}

fn connect(io: Io, endpoint: []const u8) !Io.net.Stream {
    const address = try parseEndpoint(endpoint);
    return try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
}

/// The body of the browser's answer to `GET path`, on a connection of its own.
fn httpGet(alloc: Allocator, io: Io, endpoint: []const u8, path: []const u8) ![]u8 {
    const stream = try connect(io, endpoint);
    defer stream.close(io);
    var write_buf: [512]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.print("GET {s} HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{ path, endpoint });
    try writer.interface.flush();
    var read_buf: [16 * 1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;
    // Chromium keeps the connection open whatever the request says: the body is as long as
    // its Content-Length (written `Content-Length:7062`, with no space).
    const status = try r.takeDelimiterInclusive('\n');
    if (!std.mem.startsWith(u8, status, "HTTP/1.1 200")) return error.HttpStatus;
    var length: ?usize = null;
    while (true) {
        const line = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length"))
            length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10);
    }
    const body = try alloc.alloc(u8, length orelse return error.HttpResponse);
    errdefer alloc.free(body);
    try r.readSliceAll(body);
    return body;
}

/// A WebSocket to one of the browser's targets (`/devtools/page/<id>`). One thread reads
/// (`receive`); any thread may send (`send`), one at a time.
pub const Socket = struct {
    alloc: Allocator,
    io: Io,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    read_buf: [64 * 1024]u8,
    /// The message `receive` returned last, gathered from its frames.
    message: std.ArrayList(u8) = .empty,
    /// A control frame's payload (ping, close), apart from a message being gathered.
    control: [125]u8 = undefined,
    write_mutex: Io.Mutex = .init,
    next_id: std.atomic.Value(u32) = .init(1),

    /// Connects and makes the WebSocket handshake. Free with `deinit`.
    pub fn open(alloc: Allocator, io: Io, endpoint: []const u8, path: []const u8) !*Socket {
        const self = try alloc.create(Socket);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .io = io,
            .stream = try connect(io, endpoint),
            .reader = undefined,
            .read_buf = undefined,
        };
        errdefer self.stream.close(io);
        self.reader = self.stream.reader(io, &self.read_buf);

        var key_raw: [16]u8 = undefined;
        io.random(&key_raw);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &key_raw);
        var write_buf: [512]u8 = undefined;
        var writer = self.stream.writer(io, &write_buf);
        try writer.interface.print(
            "GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{ path, endpoint, &key },
        );
        try writer.interface.flush();

        const status = try self.reader.interface.takeDelimiterInclusive('\n');
        if (!std.mem.startsWith(u8, status, "HTTP/1.1 101")) return error.WebSocketRefused;
        while (true) {
            const line = try self.reader.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r\n"), "")) break;
        }
        return self;
    }

    /// Ends the connection; a `receive` blocked in another thread returns with an error.
    pub fn shutdown(self: *Socket) void {
        self.stream.shutdown(self.io, .both) catch {};
    }

    /// Frees the socket; nothing may use it any more.
    pub fn deinit(self: *Socket) void {
        self.stream.close(self.io);
        self.message.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    /// Calls `method` with `params` (a JSON object, or null for none), without waiting for
    /// its answer: the answer comes through `receive` with the id this returns.
    pub fn call(self: *Socket, method: []const u8, params: ?[]const u8) !u32 {
        const id = self.next_id.fetchAdd(1, .monotonic);
        var buf: [256]u8 = undefined;
        const head = try std.fmt.bufPrint(&buf, "{{\"id\":{d},\"method\":\"{s}\",\"params\":", .{ id, method });
        try self.sendParts(&.{ head, params orelse "{}", "}" });
        return id;
    }

    /// Sends one text frame holding `parts` one after another.
    fn sendParts(self: *Socket, parts: []const []const u8) !void {
        var len: usize = 0;
        for (parts) |part| len += part.len;
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        var write_buf: [8 * 1024]u8 = undefined;
        var writer = self.stream.writer(self.io, &write_buf);
        const w = &writer.interface;
        try w.writeByte(0x81); // FIN, text
        if (len < 126) {
            try w.writeByte(0x80 | @as(u8, @intCast(len)));
        } else if (len <= 0xffff) {
            try w.writeByte(0x80 | 126);
            try w.writeInt(u16, @intCast(len), .big);
        } else {
            try w.writeByte(0x80 | 127);
            try w.writeInt(u64, len, .big);
        }
        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        try w.writeAll(&mask);
        var at: usize = 0;
        var chunk: [1024]u8 = undefined;
        for (parts) |part| {
            var rest = part;
            while (rest.len > 0) {
                const n = @min(rest.len, chunk.len);
                for (rest[0..n], 0..) |byte, i| chunk[i] = byte ^ mask[(at + i) % 4];
                try w.writeAll(chunk[0..n]);
                at += n;
                rest = rest[n..];
            }
        }
        try w.flush();
    }

    fn sendControl(self: *Socket, opcode: u8, payload: []const u8) !void {
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        var write_buf: [256]u8 = undefined;
        var writer = self.stream.writer(self.io, &write_buf);
        const w = &writer.interface;
        try w.writeByte(0x80 | opcode);
        try w.writeByte(0x80 | @as(u8, @intCast(payload.len)));
        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        try w.writeAll(&mask);
        for (payload, 0..) |byte, i| try w.writeByte(byte ^ mask[i % 4]);
        try w.flush();
    }

    /// The next message from the browser, valid until the next call. Answers pings on the way.
    pub fn receive(self: *Socket) ![]const u8 {
        self.message.clearRetainingCapacity();
        const r = &self.reader.interface;
        while (true) {
            const head = try r.takeByte();
            const second = try r.takeByte();
            const fin = head & 0x80 != 0;
            const opcode = head & 0x0f;
            var len: u64 = second & 0x7f;
            if (len == 126) len = try r.takeInt(u16, .big) else if (len == 127) len = try r.takeInt(u64, .big);
            var mask: ?[4]u8 = null;
            if (second & 0x80 != 0) mask = (try r.takeArray(4)).*;
            switch (opcode) {
                0x0, 0x1, 0x2 => {
                    if (len > 64 << 20) return error.MessageTooLarge;
                    const start = self.message.items.len;
                    try self.message.resize(self.alloc, start + @as(usize, @intCast(len)));
                    const payload = self.message.items[start..];
                    try r.readSliceAll(payload);
                    if (mask) |m| for (payload, 0..) |*byte, i| {
                        byte.* ^= m[i % 4];
                    };
                    if (fin) return self.message.items;
                },
                0x8, 0x9, 0xa => {
                    if (len > self.control.len) return error.WebSocketProtocol;
                    const payload = self.control[0..@intCast(len)];
                    try r.readSliceAll(payload);
                    if (mask) |m| for (payload, 0..) |*byte, i| {
                        byte.* ^= m[i % 4];
                    };
                    if (opcode == 0x8) return error.WebSocketClosed;
                    if (opcode == 0x9) try self.sendControl(0xa, payload);
                },
                else => return error.WebSocketProtocol,
            }
        }
    }
};

/// What the browser windows read from a message: an event's name and, for frames, the frame.
pub const Frame = struct {
    data: []const u8,
    sessionId: u32,
    metadata: struct {
        deviceWidth: f64 = 0,
        deviceHeight: f64 = 0,
        offsetTop: f64 = 0,
        pageScaleFactor: f64 = 1,
    } = .{},
};

/// The method of an event message (`{"method":"Page.screencastFrame",...}`), null for answers.
pub fn eventMethod(message: []const u8) ?[]const u8 {
    const key = "\"method\":\"";
    const at = std.mem.indexOf(u8, message[0..@min(message.len, 96)], key) orelse return null;
    const start = at + key.len;
    const end = std.mem.indexOfScalarPos(u8, message, start, '"') orelse return null;
    return message[start..end];
}

/// The params of a `Page.screencastFrame` event.
pub fn parseFrame(alloc: Allocator, message: []const u8) !std.json.Parsed(Frame) {
    const Message = struct { params: Frame };
    const parsed = try std.json.parseFromSlice(Message, alloc, message, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    // Re-wrap so the caller frees the same arena and reads the frame directly.
    return .{ .arena = parsed.arena, .value = parsed.value.params };
}

/// `text` as a JSON string, for a call's params.
pub fn jsonString(text: []const u8) std.json.Formatter([]const u8) {
    return std.json.fmt(text, .{});
}

test "forwardEndpoint reads the local ends ssh -G writes" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("127.0.0.1:19222", forwardEndpoint("[127.0.0.1]:19222", &buf).?);
    try std.testing.expectEqualStrings("127.0.0.1:8080", forwardEndpoint("8080", &buf).?);
    try std.testing.expectEqualStrings("127.0.0.1:9000", forwardEndpoint("[localhost]:9000", &buf).?);
    try std.testing.expectEqualStrings("127.0.0.1:9001", forwardEndpoint("[*]:9001", &buf).?);
    try std.testing.expectEqualStrings("[::1]:9002", forwardEndpoint("[::1]:9002", &buf).?);
    try std.testing.expectEqual(@as(?[]const u8, null), forwardEndpoint("/tmp/socket", &buf));
}

test "parseEndpoint takes IPv4 and bracketed IPv6" {
    _ = try parseEndpoint("127.0.0.1:19222");
    _ = try parseEndpoint("[::1]:19222");
    try std.testing.expectError(error.InvalidEndpoint, parseEndpoint("19222"));
}
