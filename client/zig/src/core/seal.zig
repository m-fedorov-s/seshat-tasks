//! The sealed payload of schema/SCHEMA.md → Encryption: `e1:` and the standard base64 of
//! nonce ‖ ciphertext ‖ tag, XChaCha20-Poly1305 under the account key, the task id as the
//! associated data. Pure: the caller supplies the nonce.
const std = @import("std");
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const base64 = std.base64.standard;

pub const nonce_length = Aead.nonce_length;
const tag_length = Aead.tag_length;
const prefix = "e1:";

// `plaintext` padded with spaces to a multiple of 256 bytes, sealed under `key` for the task `id`.
pub fn seal(alloc: std.mem.Allocator, key: [32]u8, nonce: [nonce_length]u8, id: []const u8, plaintext: []const u8) ![]u8 {
    const padded = try alloc.alloc(u8, std.mem.alignForward(usize, plaintext.len, 256));
    defer alloc.free(padded);
    @memcpy(padded[0..plaintext.len], plaintext);
    @memset(padded[plaintext.len..], ' ');

    const raw = try alloc.alloc(u8, nonce_length + padded.len + tag_length);
    defer alloc.free(raw);
    raw[0..nonce_length].* = nonce;
    Aead.encrypt(raw[nonce_length..][0..padded.len], raw[nonce_length + padded.len ..][0..tag_length], padded, id, nonce, key);

    const out = try alloc.alloc(u8, prefix.len + base64.Encoder.calcSize(raw.len));
    @memcpy(out[0..prefix.len], prefix);
    _ = base64.Encoder.encode(out[prefix.len..], raw);
    return out;
}

pub const OpenError = error{ NotCiphertext, DoesNotDecrypt, OutOfMemory };

// The padded plaintext of a payload sealed under `key` for the task `id`. The decoder refuses
// every non-canonical base64 form itself.
pub fn open(alloc: std.mem.Allocator, key: [32]u8, id: []const u8, payload: []const u8) OpenError![]u8 {
    if (!std.mem.startsWith(u8, payload, prefix)) return error.NotCiphertext;
    const text = payload[prefix.len..];
    const n = base64.Decoder.calcSizeForSlice(text) catch return error.NotCiphertext;
    if (n < nonce_length + tag_length) return error.NotCiphertext;
    const raw = try alloc.alloc(u8, n);
    defer alloc.free(raw);
    base64.Decoder.decode(raw, text) catch return error.NotCiphertext;

    const plaintext = try alloc.alloc(u8, n - nonce_length - tag_length);
    errdefer alloc.free(plaintext);
    Aead.decrypt(plaintext, raw[nonce_length .. n - tag_length], raw[n - tag_length ..][0..tag_length].*, id, raw[0..nonce_length].*, key) catch
        return error.DoesNotDecrypt;
    return plaintext;
}
