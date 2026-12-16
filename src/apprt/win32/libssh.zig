//! Termarchy: the part of libssh's C API (pkg/libssh) the server connection uses, declared by
//! hand: Zig 0.17 has no @cImport, and these few are stable. Values from libssh 0.12's libssh.h.

pub const Session = opaque {};
pub const Channel = opaque {};
pub const PkiCtx = opaque {};

/// OpenSSH's security key API (sk-api.h, version 10): libssh's callbacks have the provider's
/// own shape, so the provider's functions go in as they are.
pub const SkCallbacks = extern struct {
    size: usize = @sizeOf(SkCallbacks),
    api_version: ?*const anyopaque,
    enroll: ?*const anyopaque,
    sign: ?*const anyopaque,
    load_resident_keys: ?*const anyopaque,
};

pub const OK = 0;
pub const ERROR = -1;
pub const AGAIN = -2;
pub const EOF = -127;

pub const OPTIONS_HOST = 0;
pub const OPTIONS_LOG_VERBOSITY = 13;
pub const OPTIONS_PKI_CONTEXT = 49;
pub const PKI_OPTION_SK_CALLBACKS = 5;

pub const KNOWN_HOSTS_OK = 1;
pub const AUTH_SUCCESS = 0;

pub extern fn ssh_init() c_int;
pub extern fn ssh_new() ?*Session;
pub extern fn ssh_free(session: *Session) void;
pub extern fn ssh_options_set(session: *Session, option: c_int, value: ?*const anyopaque) c_int;
pub extern fn ssh_options_parse_config(session: *Session, filename: ?[*:0]const u8) c_int;
pub extern fn ssh_connect(session: *Session) c_int;
pub extern fn ssh_disconnect(session: *Session) void;
pub extern fn ssh_is_connected(session: *Session) c_int;
pub extern fn ssh_get_error(error_object: *anyopaque) [*:0]const u8;
pub extern fn ssh_session_is_known_server(session: *Session) c_int;
pub extern fn ssh_userauth_publickey_auto(session: *Session, username: ?[*:0]const u8, passphrase: ?[*:0]const u8) c_int;
pub extern fn ssh_send_ignore(session: *Session, data: [*:0]const u8) c_int;

pub extern fn ssh_pki_ctx_new() ?*PkiCtx;
pub extern fn ssh_pki_ctx_options_set(context: *PkiCtx, option: c_int, value: ?*const anyopaque) c_int;
pub extern fn ssh_pki_ctx_free(context: *PkiCtx) void;

pub extern fn ssh_channel_new(session: *Session) ?*Channel;
pub extern fn ssh_channel_free(channel: *Channel) void;
pub extern fn ssh_channel_open_session(channel: *Channel) c_int;
pub extern fn ssh_channel_open_forward(channel: *Channel, remote_host: [*:0]const u8, remote_port: c_int, source_host: [*:0]const u8, local_port: c_int) c_int;
pub extern fn ssh_channel_request_pty_size(channel: *Channel, term: [*:0]const u8, cols: c_int, rows: c_int) c_int;
pub extern fn ssh_channel_change_pty_size(channel: *Channel, cols: c_int, rows: c_int) c_int;
pub extern fn ssh_channel_request_exec(channel: *Channel, command: [*:0]const u8) c_int;
pub extern fn ssh_channel_read_nonblocking(channel: *Channel, dest: [*]u8, count: u32, is_stderr: c_int) c_int;
pub extern fn ssh_channel_write(channel: *Channel, data: [*]const u8, len: u32) c_int;
pub extern fn ssh_channel_send_eof(channel: *Channel) c_int;
pub extern fn ssh_channel_close(channel: *Channel) c_int;
pub extern fn ssh_channel_is_eof(channel: *Channel) c_int;
pub extern fn ssh_channel_is_closed(channel: *Channel) c_int;
pub extern fn ssh_channel_get_exit_state(channel: *Channel, exit_code: ?*u32, exit_signal: ?*?[*:0]u8, core_dumped: ?*c_int) c_int;
