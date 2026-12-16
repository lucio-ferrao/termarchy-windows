//! Termarchy: libssh, on mbedTLS's crypto (pkg/mbedtls), as a client only: no server, SFTP, GSSAPI,
//! PKCS #11 or zlib. FIDO2 keys go through the provider of `SecurityKeyProvider`, which the
//! app hands libssh as its security key callbacks (no libfido2 here).
const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const windows = target.result.os.tag == .windows;

    const lib = b.addLibrary(.{
        .name = "ssh",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .linkage = .static,
    });

    const mbedtls = b.dependency("mbedtls", .{ .target = target, .optimize = optimize });
    const mbedcrypto = mbedtls.artifact("mbedcrypto");
    lib.root_module.linkLibrary(mbedcrypto);

    const config = b.addConfigHeader(.{ .style = .blank, .include_path = "config.h" }, .{
        .PACKAGE = "libssh",
        .VERSION = "0.12.2",
        .GLOBAL_CLIENT_CONFIG = if (windows) "C:/ProgramData/ssh/ssh_config" else "/etc/ssh/ssh_config",
        .GLOBAL_BIND_CONFIG = if (windows) "C:/ProgramData/ssh/libssh_server_config" else "/etc/ssh/libssh_server_config",
        .GLOBAL_CONF_DIR = if (windows) "C:/ProgramData/ssh" else "/etc/ssh",
        .HAVE_LIBMBEDCRYPTO = 1,
        .HAVE_MBEDTLS_CURVE25519 = 1,
        .HAVE_ECC = 1,
        .WITH_FIDO2 = 1,
        .HAVE_STDINT_H = 1,
        .HAVE_SNPRINTF = 1,
        .HAVE_VSNPRINTF = 1,
        .HAVE_ISBLANK = 1,
        .HAVE_STRNCPY = 1,
        .HAVE_GETADDRINFO = 1,
        .HAVE_SELECT = 1,
        .HAVE_STRTOULL = 1,
        .HAVE_COMPILER__FUNC__ = 1,
        .HAVE_COMPILER__FUNCTION__ = 1,
        .HAVE_FALLTHROUGH_ATTRIBUTE = 1,
        .HAVE_UNUSED_ATTRIBUTE = 1,
        // Windows
        .HAVE_IO_H = boolInt(windows),
        .HAVE_SYS_UTIME_H = boolInt(windows),
        .HAVE__SNPRINTF = boolInt(windows),
        .HAVE__VSNPRINTF = boolInt(windows),
        .HAVE__SNPRINTF_S = boolInt(windows),
        .HAVE__VSNPRINTF_S = boolInt(windows),
        .HAVE__STRTOUI64 = boolInt(windows),
        .HAVE_SECURE_ZERO_MEMORY = boolInt(windows),
        .HAVE_MSC_THREAD_LOCAL_STORAGE = boolInt(windows),
        // POSIX
        .HAVE_ARPA_INET_H = boolInt(!windows),
        .HAVE_SYS_TIME_H = boolInt(!windows),
        .HAVE_TERMIOS_H = boolInt(!windows),
        .HAVE_UNISTD_H = boolInt(!windows),
        .HAVE_IFADDRS_H = boolInt(!windows),
        .HAVE_PTHREAD_H = boolInt(!windows),
        .HAVE_PTHREAD = boolInt(!windows),
        .HAVE_GLOB_H = boolInt(!windows),
        .HAVE_GLOB = boolInt(!windows),
        .HAVE_GLOB_GL_FLAGS_MEMBER = boolInt(!windows),
        .HAVE_STRNDUP = boolInt(!windows),
        .HAVE_CFMAKERAW = boolInt(!windows),
        .HAVE_POLL = boolInt(!windows),
        .HAVE_CLOCK_GETTIME = boolInt(!windows),
        .HAVE_EXPLICIT_BZERO = boolInt(!windows),
        .HAVE_GCC_THREAD_LOCAL_STORAGE = boolInt(!windows),
        .HAVE_WEAK_ATTRIBUTE = boolInt(!windows),
        .HAVE_CONSTRUCTOR_ATTRIBUTE = boolInt(!windows),
        .HAVE_DESTRUCTOR_ATTRIBUTE = boolInt(!windows),
    });
    lib.root_module.addConfigHeader(config);

    if (b.lazyDependency("libssh", .{})) |upstream| {
        const version = b.addConfigHeader(.{
            .style = .{ .cmake = upstream.path("include/libssh/libssh_version.h.cmake") },
            .include_path = "libssh/libssh_version.h",
        }, .{
            .libssh_VERSION_MAJOR = 0,
            .libssh_VERSION_MINOR = 12,
            .libssh_VERSION_PATCH = 2,
        });
        lib.root_module.addConfigHeader(version);
        lib.installConfigHeader(version);
        lib.root_module.addIncludePath(upstream.path("include"));
        lib.installHeadersDirectory(upstream.path("include/libssh"), "libssh", .{ .include_extensions = &.{".h"} });

        var flags: std.ArrayList([]const u8) = .empty;
        try flags.appendSlice(b.allocator, &.{ "-std=gnu99", "-DLIBSSH_STATIC", "-fno-sanitize=undefined", "-fno-sanitize-trap=undefined" });
        if (!windows) try flags.append(b.allocator, "-D_GNU_SOURCE");
        if (windows) try flags.appendSlice(b.allocator, &.{ "-DWIN32_LEAN_AND_MEAN", "-D_CRT_SECURE_NO_WARNINGS" });
        // Microsoft's C library exports these POSIX names only with an underscore (MSVC's linker
        // finds the plain ones in oldnames.lib, Zig's does not); MinGW's has both.
        if (windows) try flags.appendSlice(b.allocator, &.{ "-Dstrdup=_strdup", "-Dfdopen=_fdopen", "-Dfileno=_fileno" });
        lib.root_module.addCSourceFiles(.{ .root = upstream.path("src"), .files = srcs, .flags = flags.items });
        lib.root_module.addCSourceFiles(.{
            .root = upstream.path("src"),
            .files = if (windows) &.{ "threads/noop.c", "threads/winlocks.c" } else &.{ "threads/noop.c", "threads/pthread.c" },
            .flags = flags.items,
        });
        lib.root_module.addCSourceFiles(.{ .root = b.path(""), .files = &.{"threads_none.c"}, .flags = flags.items });
        if (windows) {
            lib.root_module.addCSourceFiles(.{ .root = b.path(""), .files = &.{"misc_windows.c"}, .flags = flags.items });
            lib.root_module.addIncludePath(upstream.path("src"));
        } else {
            lib.root_module.addCSourceFiles(.{ .root = upstream.path("src"), .files = &.{"misc.c"}, .flags = flags.items });
        }
    }
    lib.root_module.addIncludePath(config.getOutputDir());
    lib.installHeadersDirectory(mbedcrypto.getEmittedIncludeTree(), "", .{});
    if (windows) {
        for ([_][]const u8{ "ws2_32", "iphlpapi", "bcrypt", "shell32", "advapi32" }) |name| lib.root_module.linkSystemLibrary(name, .{});
    } else {
        lib.root_module.linkSystemLibrary("pthread", .{});
    }
    b.installArtifact(lib);
}

fn boolInt(value: bool) ?u1 {
    return if (value) 1 else null;
}

/// libssh's src/CMakeLists.txt for a client on mbedTLS, with FIDO2 (no libfido2), the
/// bundled ChaCha20-Poly1305 and ML-KEM, and no server, SFTP, GSSAPI, PCAP or zlib.
const srcs: []const []const u8 = &.{
    "agent.c",                 "auth.c",                    "base64.c",               "bignum.c",
    "buffer.c",                "callbacks.c",               "channels.c",             "client.c",
    "config.c",                "connect.c",                 "connector.c",            "crypto_common.c",
    "curve25519.c",            "sntrup761.c",               "dh.c",                   "ecdh.c",
    "error.c",                 "getpass.c",                 "gzip.c",                 "hybrid_mlkem.c",
    "init.c",                  "kdf.c",                     "kex.c",                  "known_hosts.c",
    "knownhosts.c",            "legacy.c",                  "log.c",                  "match.c",
    "messages.c",              "mlkem.c",                   "options.c",
    "packet.c",                "packet_cb.c",               "packet_crypt.c",         "pcap.c",
    "pki.c",                   "pki_context.c",             "pki_container_openssh.c", "poll.c",
    "session.c",               "scp.c",                     "socket.c",               "string.c",
    "threads.c",               "ttyopts.c",                 "wrapper.c",              "external/bcrypt_pbkdf.c",
    "external/blowfish.c",     "config_parser.c",           "token.c",                "pki_ed25519_common.c",
    // mbedTLS
    "libmbedcrypto.c",         "mbedcrypto_missing.c",      "pki_mbedcrypto.c",       "ecdh_mbedcrypto.c",
    "getrandom_mbedcrypto.c",  "md_mbedcrypto.c",           "dh_key.c",               "pki_ed25519.c",
    "external/ed25519.c",      "external/fe25519.c",        "external/ge25519.c",     "external/sc25519.c",
    "external/sntrup761.c",    "external/chacha.c",         "external/poly1305.c",    "chachapoly.c",
    "curve25519_mbedcrypto.c", "mlkem_native.c",            "external/libcrux_mlkem768_sha3.c",
    // FIDO2, through the app's callbacks
    "sk_common.c",             "pki_sk.c",
};
