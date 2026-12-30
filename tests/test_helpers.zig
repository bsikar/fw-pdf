//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Test-only stream compressors and AES/CBC encryptors used to synthesize
//! conformance PDFs in `tests/` (kept strictly out of production `src/`).

const std = @import("std");
const pdf = @import("fw_pdf");
const PdfError = pdf.PdfError;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;

/// Wraps raw data into a valid RFC 1950 zlib stream using stored DEFLATE blocks.
pub fn zlibCompressStored(src: []const u8, out: []u8) PdfError![]u8 {
    var w: usize = 0;
    if (out.len < 6) return PdfError.BufferTooSmall;
    out[w] = 0x78;
    out[w + 1] = 0x01;
    w += 2;

    var pos: usize = 0;
    while (true) {
        const chunk = @min(src.len - pos, 65535);
        const is_last = pos + chunk == src.len;
        if (5 + chunk + 4 > out.len - w) return PdfError.BufferTooSmall;
        out[w] = @intFromBool(is_last);
        const len16: u16 = @intCast(chunk);
        const nlen16: u16 = ~len16;
        out[w + 1] = @truncate(len16);
        out[w + 2] = @truncate(len16 >> 8);
        out[w + 3] = @truncate(nlen16);
        out[w + 4] = @truncate(nlen16 >> 8);
        w += 5;
        @memcpy(out[w .. w + chunk], src[pos .. pos + chunk]);
        w += chunk;
        pos += chunk;
        if (is_last) break;
    }

    const chk = pdf.flate.adler32(src);
    std.mem.writeInt(u32, out[w..][0..4], chk, .big);
    w += 4;
    return out[0..w];
}

pub fn aes128CbcEncryptPkcs7(key: [16]u8, iv: [16]u8, plain: []const u8, out: []u8) PdfError![]u8 {
    const pad: usize = 16 - (plain.len % 16);
    const total = std.math.add(usize, plain.len, pad) catch return PdfError.BufferTooSmall;
    if (out.len < 16 or out.len - 16 < total) return PdfError.BufferTooSmall;
    @memcpy(out[0..16], &iv);
    const ctx = Aes128.initEnc(key);
    var prev = iv;
    var pos: usize = 0;
    while (pos < total) : (pos += 16) {
        var blk: [16]u8 = undefined;
        for (0..16) |j| {
            const p_byte: u8 = if (pos + j < plain.len) plain[pos + j] else @intCast(pad);
            blk[j] = p_byte ^ prev[j];
        }
        ctx.encrypt(out[16 + pos ..][0..16], &blk);
        prev = out[16 + pos ..][0..16].*;
    }
    return out[0 .. 16 + total];
}

pub fn aes256CbcEncryptRaw(key: [32]u8, iv: [16]u8, plain: []const u8, out: []u8) PdfError![]u8 {
    if (plain.len == 0 or (plain.len % 16) != 0) return PdfError.CorruptStream;
    if (out.len < plain.len) return PdfError.BufferTooSmall;
    const ctx = Aes256.initEnc(key);
    var prev = iv;
    var pos: usize = 0;
    while (pos < plain.len) : (pos += 16) {
        var blk: [16]u8 = undefined;
        for (0..16) |j| blk[j] = plain[pos + j] ^ prev[j];
        ctx.encrypt(out[pos..][0..16], &blk);
        prev = out[pos..][0..16].*;
    }
    return out[0..plain.len];
}

pub fn aes256CbcEncryptPkcs7(key: [32]u8, iv: [16]u8, plain: []const u8, out: []u8) PdfError![]u8 {
    const pad: usize = 16 - (plain.len % 16);
    const total = std.math.add(usize, plain.len, pad) catch return PdfError.BufferTooSmall;
    if (out.len < 16 or out.len - 16 < total) return PdfError.BufferTooSmall;
    @memcpy(out[0..16], &iv);
    const ctx = Aes256.initEnc(key);
    var prev = iv;
    var pos: usize = 0;
    while (pos < total) : (pos += 16) {
        var blk: [16]u8 = undefined;
        for (0..16) |j| {
            const p_byte: u8 = if (pos + j < plain.len) plain[pos + j] else @intCast(pad);
            blk[j] = p_byte ^ prev[j];
        }
        ctx.encrypt(out[16 + pos ..][0..16], &blk);
        prev = out[16 + pos ..][0..16].*;
    }
    return out[0 .. 16 + total];
}
