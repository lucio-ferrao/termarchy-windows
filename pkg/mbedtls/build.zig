//! Termarchy: mbedTLS's crypto library (mbedcrypto), for libssh. The stock configuration,
//! without threads: libssh runs in one thread of Termarchy's.
const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lib = b.addLibrary(.{
        .name = "mbedcrypto",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .linkage = .static,
    });

    if (b.lazyDependency("mbedtls", .{})) |upstream| {
        lib.root_module.addIncludePath(upstream.path("include"));
        lib.root_module.addIncludePath(upstream.path("library"));
        lib.installHeadersDirectory(upstream.path("include"), "", .{ .include_extensions = &.{".h"} });
        lib.root_module.addCSourceFiles(.{
            .root = upstream.path("library"),
            .files = srcs,
            .flags = &.{ "-std=c99", "-fno-sanitize=undefined", "-fno-sanitize-trap=undefined" },
        });
        if (target.result.os.tag == .windows) lib.root_module.linkSystemLibrary("bcrypt", .{});
    }

    b.installArtifact(lib);
}

/// library/*.c less the TLS and X.509 parts, which libssh does not use.
const srcs: []const []const u8 = &.{
    "aes.c",                    "aesce.c",                     "aesni.c",                "aria.c",
    "asn1parse.c",              "asn1write.c",                 "base64.c",               "bignum.c",
    "bignum_core.c",            "bignum_mod.c",                "bignum_mod_raw.c",       "block_cipher.c",
    "camellia.c",               "ccm.c",                       "chacha20.c",             "chachapoly.c",
    "cipher.c",                 "cipher_wrap.c",               "cmac.c",                 "constant_time.c",
    "ctr_drbg.c",               "des.c",                       "dhm.c",                  "ecdh.c",
    "ecdsa.c",                  "ecjpake.c",                   "ecp.c",                  "ecp_curves.c",
    "ecp_curves_new.c",         "entropy.c",                   "entropy_poll.c",         "error.c",
    "gcm.c",                    "hkdf.c",                      "hmac_drbg.c",            "lmots.c",
    "lms.c",                    "md.c",                        "md5.c",                  "memory_buffer_alloc.c",
    "nist_kw.c",                "oid.c",                       "padlock.c",              "pem.c",
    "pk.c",                     "pk_ecc.c",                    "pk_wrap.c",              "pkcs12.c",
    "pkcs5.c",                  "pkparse.c",                   "pkwrite.c",              "platform.c",
    "platform_util.c",          "poly1305.c",                  "psa_crypto.c",           "psa_crypto_aead.c",
    "psa_crypto_cipher.c",      "psa_crypto_client.c",         "psa_crypto_driver_wrappers_no_static.c", "psa_crypto_ecp.c",
    "psa_crypto_ffdh.c",        "psa_crypto_hash.c",           "psa_crypto_mac.c",       "psa_crypto_pake.c",
    "psa_crypto_random.c",      "psa_crypto_rsa.c",         "psa_crypto_se.c",             "psa_crypto_slot_management.c", "psa_crypto_storage.c",
    "psa_its_file.c",           "psa_util.c",                  "ripemd160.c",            "rsa.c",
    "rsa_alt_helpers.c",        "sha1.c",                      "sha256.c",               "sha3.c",
    "sha512.c",                 "threading.c",                 "timing.c",               "version.c",
    "version_features.c",
};
