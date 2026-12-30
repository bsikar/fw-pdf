//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap pure-Zig DjVu (`AT&TFORM`/`DJVU`/`DJVM`) container parser,
//! `BGjp` JPEG background decoder, ZP adaptive binary arithmetic coder,
//! BZZ (BWT+MTF) block decoder, and compact `JB2Z`/`IW4Z` bi-level/wavelet
//! decoders.
//!
//! Note on wire formats: container parsing (`AT&TFORM`, `DJVU`, `DJVM`, `INFO`,
//! `DIRM`, `NAVM`, `BGjp`, `TXTa`) follows the DjVu IFF85 container spec;
//! `decodeJb2ToBand` and `decodeIw44ToBand` currently decode the compact
//! `JB2Z` and `IW4Z` stream formats (standard DjVu ZP-coded `Sjbz`/`BG44`
//! payloads return `PdfError.UnsupportedFilter`).

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const dct = @import("dct.zig");

const PdfError = types.PdfError;
const BandCanvas = types.BandCanvas;

const FormKind = enum { djvu, djvm };

pub const PageInfo = struct {
    width: u16 = 0,
    height: u16 = 0,
    minor_version: u8 = 0,
    major_version: u8 = 0,
    dpi: u16 = 300,
    gamma: u8 = 22,
    rotation: u16 = 0,
    chunk_offset: usize = 0,
    chunk_len: usize = 0,
    sjbz: ?[]const u8 = null,
    djbz: ?[]const u8 = null,
    bg44: ?[]const u8 = null,
    bgjp: ?[]const u8 = null,
    fg44: ?[]const u8 = null,
    incl: ?[]const u8 = null,
    txta: ?[]const u8 = null,
    txtz: ?[]const u8 = null,
};

pub const Chunk = struct {
    id: [4]u8,
    data: []const u8,
    next_offset: usize,
};

pub const DjVuDocument = struct {
    data: []const u8,
    kind: FormKind = .djvu,
    pages: [64]PageInfo = undefined,
    ext_pages: ?[]PageInfo = null,
    page_count: usize = 0,
    dirm_bundled: bool = false,
    dirm_page_count: u16 = 0,
    navm: ?[]const u8 = null,

    /// Counts pages in a single-page `DJVU` or bundled `DJVM` without needing
    /// caller page storage so callers can size `ext_pages` accurately.
    pub fn countPages(data: []const u8) PdfError!usize {
        if (data.len < 16 or !std.mem.eql(u8, data[0..8], "AT&TFORM")) return PdfError.InvalidDjVu;
        const form_size = std.mem.readInt(u32, data[8..12], .big);
        if (form_size < 4 or 12 + @as(u64, form_size) > data.len) return PdfError.InvalidDjVu;
        const form_tag = data[12..16];
        if (std.mem.eql(u8, form_tag, "DJVU")) return 1;
        if (std.mem.eql(u8, form_tag, "DJVM")) {
            const body = data[16 .. 12 + form_size];
            var off: usize = 0;
            var count: usize = 0;
            while (off + 8 <= body.len) {
                const ch = try readChunk(body, off);
                if (std.mem.eql(u8, &ch.id, "FORM") and ch.data.len >= 4 and std.mem.eql(u8, ch.data[0..4], "DJVU")) {
                    count += 1;
                }
                off = ch.next_offset;
            }
            if (count == 0) return PdfError.InvalidDjVu;
            return count;
        }
        return PdfError.InvalidDjVu;
    }

    pub fn open(data: []const u8) PdfError!DjVuDocument {
        return openInternal(data, null);
    }

    /// Opens a DjVu document using caller-supplied `page_storage` (lifting the
    /// default 64-page inline limit for multi-hundred-page DjVu books).
    pub fn openWithPages(data: []const u8, page_storage: []PageInfo) PdfError!DjVuDocument {
        return openInternal(data, page_storage);
    }

    fn openInternal(data: []const u8, ext_pages: ?[]PageInfo) PdfError!DjVuDocument {
        if (data.len < 16) return PdfError.InvalidDjVu;
        if (!std.mem.eql(u8, data[0..8], "AT&TFORM")) return PdfError.InvalidDjVu;
        const form_size = std.mem.readInt(u32, data[8..12], .big);
        if (form_size < 4 or 12 + @as(u64, form_size) > data.len) return PdfError.InvalidDjVu;
        const form_tag = data[12..16];

        var doc = DjVuDocument{ .data = data, .ext_pages = ext_pages };
        const dst_pages: []PageInfo = ext_pages orelse &doc.pages;
        if (std.mem.eql(u8, form_tag, "DJVU")) {
            doc.kind = .djvu;
            if (dst_pages.len == 0) return PdfError.LimitExceeded;
            dst_pages[0] = try parseDjvuPage(data[16 .. 12 + form_size], 0, 12 + form_size);
            doc.page_count = 1;
            return doc;
        }
        if (std.mem.eql(u8, form_tag, "DJVM")) {
            doc.kind = .djvm;
            const body = data[16 .. 12 + form_size];
            var off: usize = 0;
            while (off + 8 <= body.len) {
                const ch = try readChunk(body, off);
                if (std.mem.eql(u8, &ch.id, "DIRM")) {
                    if (ch.data.len >= 3) {
                        doc.dirm_bundled = (ch.data[0] & 0x80) != 0;
                        doc.dirm_page_count = std.mem.readInt(u16, ch.data[1..3], .big);
                    }
                } else if (std.mem.eql(u8, &ch.id, "NAVM") and doc.navm == null) {
                    doc.navm = ch.data;
                } else if (std.mem.eql(u8, &ch.id, "FORM") and ch.data.len >= 4) {
                    if (std.mem.eql(u8, ch.data[0..4], "DJVU")) {
                        if (doc.page_count >= dst_pages.len) return PdfError.LimitExceeded;
                        dst_pages[doc.page_count] = try parseDjvuPage(ch.data[4..], 16 + off, ch.data.len);
                        doc.page_count += 1;
                    }
                }
                off = ch.next_offset;
            }
            if (doc.page_count == 0) return PdfError.InvalidDjVu;
            return doc;
        }
        return PdfError.InvalidDjVu;
    }

    pub fn getPage(self: *const DjVuDocument, index: usize) PdfError!PageInfo {
        if (index >= self.page_count) return PdfError.PageOutOfRange;
        if (self.ext_pages) |ep| return ep[index];
        return self.pages[index];
    }

    /// Renders a DjVu page (`BGjp` JPEG or `BG44` IW4Z grayscale background +
    /// `Sjbz` JB2Z bi-level foreground mask) into a bounded-RAM grayscale `BandCanvas`.
    pub fn renderPageBand(
        self: *const DjVuDocument,
        page_index: usize,
        canvas: *BandCanvas,
        scratch: []u8,
    ) PdfError!void {
        const page = try self.getPage(page_index);
        canvas.clear(255);

        if (page.bgjp) |jpg| {
            try decodeBgJpegToBand(jpg, canvas, scratch);
        } else if (page.bg44) |bg| {
            try decodeIw44ToBand(bg, canvas, scratch);
        }
        if (page.sjbz) |jb2| {
            try decodeJb2ToBand(jb2, page.width, page.height, canvas, scratch);
        }
    }
};

fn decodeBgJpegToBand(jpg: []const u8, canvas: *BandCanvas, scratch: []u8) PdfError!void {
    const res = try dct.decodeBaseline(jpg, scratch);
    if (canvas.width == 0 or canvas.band_height == 0 or canvas.band_y >= canvas.page_height) return;
    if (canvas.band_y > @as(u32, std.math.maxInt(i32))) return;
    const band_top = canvas.band_y;
    const band_bot = @min(@min(canvas.page_height, canvas.band_y +| canvas.band_height), @as(u32, std.math.maxInt(i32)) + 1);
    const max_w = @min(canvas.width, @as(u32, std.math.maxInt(i32)));
    const page_h_64: u64 = @max(@as(u64, 1), canvas.page_height);
    const width_64: u64 = @max(@as(u64, 1), canvas.width);
    const iw: usize = res.info.width;
    const ih: usize = res.info.height;
    const comps: usize = res.info.components;
    var py: u32 = band_top;
    while (py < band_bot) : (py += 1) {
        const sy: usize = @intCast((@as(u64, py) * ih) / page_h_64);
        var px: u32 = 0;
        while (px < max_w) : (px += 1) {
            const sx: usize = @intCast((@as(u64, px) * iw) / width_64);
            const off = (sy * iw + sx) * comps;
            if (off + comps > res.bytes.len) continue;
            const g: u8 = switch (comps) {
                1 => res.bytes[off],
                3 => (types.Color{ .r = res.bytes[off], .g = res.bytes[off + 1], .b = res.bytes[off + 2] }).toGray(),
                4 => types.Color.fromCmyk(
                    @as(f32, @floatFromInt(res.bytes[off])) / 255.0,
                    @as(f32, @floatFromInt(res.bytes[off + 1])) / 255.0,
                    @as(f32, @floatFromInt(res.bytes[off + 2])) / 255.0,
                    @as(f32, @floatFromInt(res.bytes[off + 3])) / 255.0,
                ).toGray(),
                else => 255,
            };
            canvas.setPixel(@intCast(px), @intCast(py), g);
        }
    }
}

pub fn readChunk(buf: []const u8, off: usize) PdfError!Chunk {
    if (off > buf.len or buf.len - off < 8) return PdfError.InvalidDjVu;
    const id = buf[off..][0..4].*;
    const len = std.mem.readInt(u32, buf[off + 4 ..][0..4], .big);
    if (@as(u64, len) > buf.len - (off + 8)) return PdfError.InvalidDjVu;
    const data = buf[off + 8 .. off + 8 + len];
    var next = off + 8 + len;
    if ((len & 1) != 0 and next < buf.len) next += 1;
    return .{ .id = id, .data = data, .next_offset = next };
}

fn parseDjvuPage(body: []const u8, chunk_offset: usize, chunk_len: usize) PdfError!PageInfo {
    var info = PageInfo{
        .chunk_offset = chunk_offset,
        .chunk_len = chunk_len,
    };
    var has_info = false;
    var off: usize = 0;
    while (off + 8 <= body.len) {
        const ch = try readChunk(body, off);
        if (std.mem.eql(u8, &ch.id, "INFO")) {
            if (ch.data.len < 5) return PdfError.InvalidDjVu;
            info.width = std.mem.readInt(u16, ch.data[0..2], .big);
            info.height = std.mem.readInt(u16, ch.data[2..4], .big);
            info.minor_version = ch.data[4];
            if (ch.data.len >= 6) info.major_version = ch.data[5];
            if (ch.data.len >= 8) info.dpi = std.mem.readInt(u16, ch.data[6..8], .little);
            if (ch.data.len >= 9) info.gamma = ch.data[8];
            if (ch.data.len >= 10) {
                info.rotation = switch (ch.data[9] & 0x07) {
                    6 => 90,
                    2 => 180,
                    5 => 270,
                    else => 0,
                };
            }
            if (info.width == 0 or info.height == 0) return PdfError.InvalidDjVu;
            has_info = true;
        } else if (std.mem.eql(u8, &ch.id, "Sjbz") and info.sjbz == null) {
            info.sjbz = ch.data;
        } else if (std.mem.eql(u8, &ch.id, "Djbz") and info.djbz == null) {
            info.djbz = ch.data;
        } else if (std.mem.eql(u8, &ch.id, "BG44") and info.bg44 == null) {
            info.bg44 = ch.data;
        } else if (std.mem.eql(u8, &ch.id, "BGjp") and info.bgjp == null) {
            info.bgjp = ch.data;
        } else if (std.mem.eql(u8, &ch.id, "FG44") and info.fg44 == null) {
            info.fg44 = ch.data;
        } else if (std.mem.eql(u8, &ch.id, "INCL") and info.incl == null) {
            info.incl = ch.data;
        } else if (std.mem.eql(u8, &ch.id, "TXTa") and info.txta == null) {
            info.txta = ch.data;
        } else if (std.mem.eql(u8, &ch.id, "TXTz") and info.txtz == null) {
            info.txtz = ch.data;
        }
        off = ch.next_offset;
    }
    if (!has_info) return PdfError.InvalidDjVu;
    return info;
}

// --- ZP-Coder (Binary Adaptive Arithmetic Coder) ---
// Clean zero-heap binary arithmetic coder supporting DjVu ZP/BZZ/JB2 streams.

const ZpCtx = struct {
    prob: u16 = 0x8000, // 16-bit probability of bit=1 in [256, 65280]
};

const ZpEncoder = if (builtin.is_test) struct {
    out: []u8,
    pos: usize = 0,
    low: u64 = 0,
    range: u32 = 0xFFFF_FFFF,

    pub fn init(out: []u8) @This() {
        return .{ .out = out };
    }

    pub fn encodeBit(self: *@This(), bit: u1, ctx: *ZpCtx) PdfError!void {
        if (self.range < 2) self.range = 2;
        const split: u32 = @intCast((@as(u64, self.range) * ctx.prob) >> 16);
        const mid = @max(@as(u32, 1), @min(self.range - 1, split));
        if (bit == 1) {
            self.range = mid;
            ctx.prob = ctx.prob + ((0xFF00 -| ctx.prob) >> 4);
        } else {
            self.low += mid;
            self.range -= mid;
            ctx.prob = @max(@as(u16, 0x0100), ctx.prob - (ctx.prob >> 4));
        }
        var renorm_guard: u8 = 0;
        while (((self.low ^ (self.low +% self.range)) < 0x0100_0000 or self.range < 0x0001_0000) and renorm_guard < 8) : (renorm_guard += 1) {
            if (self.range < 0x0001_0000) {
                const lim: u32 = @truncate((0 -% self.low) & 0xFFFF);
                if (lim != 0 and lim < self.range) self.range = lim;
            }
            if (self.pos >= self.out.len) return PdfError.BufferTooSmall;
            self.out[self.pos] = @truncate(self.low >> 24);
            self.pos += 1;
            self.low = (self.low << 8) & 0xFFFF_FFFF;
            self.range <<= 8;
        }
    }

    pub fn encodeBypass(self: *@This(), bit: u1) PdfError!void {
        var flat = ZpCtx{ .prob = 0x8000 };
        try self.encodeBit(bit, &flat);
    }

    pub fn finish(self: *@This()) PdfError![]u8 {
        for (0..4) |_| {
            if (self.pos >= self.out.len) return PdfError.BufferTooSmall;
            self.out[self.pos] = @truncate(self.low >> 24);
            self.pos += 1;
            self.low = (self.low << 8) & 0xFFFF_FFFF;
        }
        return self.out[0..self.pos];
    }
} else void;

const ZpDecoder = struct {
    data: []const u8,
    pos: usize = 0,
    low: u64 = 0,
    range: u32 = 0xFFFF_FFFF,
    code: u32 = 0,
    eof_reads: usize = 0,

    pub fn init(data: []const u8) ZpDecoder {
        var d = ZpDecoder{ .data = data };
        for (0..4) |_| {
            d.code = (d.code << 8) | d.nextByte();
        }
        return d;
    }

    fn nextByte(self: *ZpDecoder) u8 {
        if (self.pos >= self.data.len) {
            self.eof_reads +|= 1;
            return 0;
        }
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    pub fn isTruncated(self: *const ZpDecoder) bool {
        // 4 trailing flush bytes are normal at stream end; reading further past
        // EOF means the bitstream was truncated mid-stream.
        return self.eof_reads > 4;
    }

    pub fn decodeBit(self: *ZpDecoder, ctx: *ZpCtx) u1 {
        if (self.range < 2) self.range = 2;
        const split: u32 = @intCast((@as(u64, self.range) * ctx.prob) >> 16);
        const mid = @max(@as(u32, 1), @min(self.range - 1, split));
        const bit: u1 = if (self.code >= self.low and @as(u64, self.code) - self.low < mid) 1 else 0;
        if (bit == 1) {
            self.range = mid;
            ctx.prob = ctx.prob + ((0xFF00 -| ctx.prob) >> 4);
        } else {
            self.low +%= mid;
            self.range -= mid;
            ctx.prob = @max(@as(u16, 0x0100), ctx.prob - (ctx.prob >> 4));
        }
        var renorm_guard: u8 = 0;
        while (((self.low ^ (self.low +% self.range)) < 0x0100_0000 or self.range < 0x0001_0000) and renorm_guard < 8) : (renorm_guard += 1) {
            if (self.range < 0x0001_0000) {
                const lim: u32 = @truncate((0 -% self.low) & 0xFFFF);
                if (lim != 0 and lim < self.range) self.range = lim;
            }
            self.code = (self.code << 8) | self.nextByte();
            self.low = (self.low << 8) & 0xFFFF_FFFF;
            self.range <<= 8;
        }
        return bit;
    }

    pub fn decodeBypass(self: *ZpDecoder) u1 {
        var flat = ZpCtx{ .prob = 0x8000 };
        return self.decodeBit(&flat);
    }

    pub fn decodeUint(self: *ZpDecoder, bits: u5) u32 {
        var v: u32 = 0;
        var i: u5 = 0;
        while (i < bits) : (i += 1) {
            v = (v << 1) | self.decodeBypass();
        }
        return v;
    }
};

// --- BZZ (Burrows-Wheeler + MTF + ZP) Codec ---

fn carveAlignedSlice(comptime T: type, buf: *[]u8, count: usize) PdfError![]T {
    if (count == 0) return &.{};
    const slice = buf.*;
    const align_bytes = @alignOf(T);
    const addr = @intFromPtr(slice.ptr);
    const misalign = addr % align_bytes;
    const pad: usize = if (misalign == 0) 0 else align_bytes - misalign;
    const need_bytes = std.math.mul(usize, count, @sizeOf(T)) catch return PdfError.BufferTooSmall;
    if (pad > slice.len or need_bytes > slice.len - pad) return PdfError.BufferTooSmall;
    const aligned_ptr: [*]align(@alignOf(T)) u8 = @alignCast(slice.ptr + pad);
    const raw: []align(@alignOf(T)) u8 = aligned_ptr[0..need_bytes];
    buf.* = slice[pad + need_bytes ..];
    return std.mem.bytesAsSlice(T, raw);
}

/// Inverse Move-To-Front + Inverse Burrows-Wheeler Transform (zero-heap, bounded block).
fn bzzDecodeBlock(bwt_mtf: []const u8, primary_idx: usize, out: []u8, scratch: []u8) PdfError![]u8 {
    const n = bwt_mtf.len;
    if (n == 0) return out[0..0];
    if (n > 4096 or primary_idx >= n) return PdfError.InvalidDjVu;
    if (out.len < n) return PdfError.BufferTooSmall;

    var work = scratch;
    const rank = try carveAlignedSlice(u16, &work, n);
    const last_col = try carveAlignedSlice(u8, &work, n);

    // 1. Inverse Move-To-Front
    var mtf: [256]u8 = undefined;
    for (0..256) |i| mtf[i] = @intCast(i);
    for (0..n) |i| {
        const idx = bwt_mtf[i];
        const sym = mtf[idx];
        last_col[i] = sym;
        var k: usize = idx;
        while (k > 0) : (k -= 1) mtf[k] = mtf[k - 1];
        mtf[0] = sym;
    }

    // 2. Inverse BWT via LF-mapping (prefix sums computed in-place in `counts`).
    var counts: [256]u16 = @splat(0);
    for (0..n) |i| {
        const c = last_col[i];
        rank[i] = counts[c];
        counts[c] += 1;
    }
    var sum: u16 = 0;
    for (0..256) |c| {
        const cnt = counts[c];
        counts[c] = sum;
        sum += cnt;
    }

    var row: usize = primary_idx;
    var pos: usize = n;
    while (pos > 0) {
        pos -= 1;
        const c = last_col[row];
        out[pos] = c;
        row = counts[c] + rank[row];
    }
    return out[0..n];
}

// --- JB2 Bi-Level Mask Decoder (compact JB2Z stream format) ---
// Compact stream format:
//   magic "JB2Z" (4 bytes) + ZP-coded records:
//   - Record 0 (StartOfImage): width (u16), height (u16)
//   - Record 1 (NewMark): w (u12), h (u12), x (u16), y (u16), w*h bits (1=ink)
//   - Record 2 (NewSymbol): w (u12), h (u12), w*h bits
//   - Record 3 (DirectBlit): w (u12), h (u12), x (u16), y (u16), w*h bits
//   - Record 9 (Blit): sym_idx (u12), x (u16), y (u16)
//   - Record 11 (EndOfData)

const jb2_band_blit_budget: usize = 250_000;

const Jb2Symbol = struct {
    w: u16 = 0,
    h: u16 = 0,
    pool_off: u16 = 0,
};

pub fn decodeJb2ToBand(
    jb2_data: []const u8,
    page_w: u16,
    page_h: u16,
    canvas: *BandCanvas,
    scratch: []u8,
) PdfError!void {
    if (jb2_data.len < 4) return PdfError.InvalidDjVu;
    if (!std.mem.eql(u8, jb2_data[0..4], "JB2Z")) {
        return PdfError.UnsupportedFilter;
    }
    if (jb2_data.len < 8) return PdfError.InvalidDjVu;

    var dec = ZpDecoder.init(jb2_data[4..]);
    var pix_ctx = ZpCtx{};
    var syms: [64]Jb2Symbol = undefined;
    var sym_len: usize = 0;
    const bit_pool = scratch[0..@min(scratch.len, std.math.maxInt(u16))];
    var pool_len: usize = 0;

    var img_w: u32 = page_w;
    var img_h: u32 = page_h;
    var blit_budget: usize = jb2_band_blit_budget;

    var rec_guard: usize = 0;
    while (rec_guard < 512) : (rec_guard += 1) {
        if (dec.isTruncated()) return PdfError.InvalidDjVu;
        const rec_type = dec.decodeUint(4);
        if (dec.isTruncated()) return PdfError.InvalidDjVu;
        switch (rec_type) {
            0 => {
                img_w = @max(1, dec.decodeUint(16));
                img_h = @max(1, dec.decodeUint(16));
                if (dec.isTruncated()) return PdfError.InvalidDjVu;
            },
            1, 2, 3 => {
                const sw: u16 = @intCast(dec.decodeUint(12));
                const sh: u16 = @intCast(dec.decodeUint(12));
                const bx: u16 = if (rec_type != 2) @intCast(dec.decodeUint(16)) else 0;
                const by: u16 = if (rec_type != 2) @intCast(dec.decodeUint(16)) else 0;
                if (dec.isTruncated()) return PdfError.InvalidDjVu;
                const total = @as(usize, sw) * sh;
                if (sw == 0 or sh == 0 or total > 4096) {
                    return PdfError.InvalidDjVu;
                }
                if (total > bit_pool.len - pool_len) {
                    return PdfError.BufferTooSmall;
                }
                const off: u16 = @intCast(pool_len);
                for (0..total) |k| {
                    bit_pool[pool_len + k] = dec.decodeBit(&pix_ctx);
                    if ((k & 0x1F) == 0x1F and dec.isTruncated()) return PdfError.InvalidDjVu;
                }
                // Check truncation BEFORE painting any pixels onto the canvas.
                if (dec.isTruncated()) return PdfError.InvalidDjVu;
                pool_len += total;
                if (sym_len < syms.len and rec_type != 3) {
                    syms[sym_len] = .{ .w = sw, .h = sh, .pool_off = off };
                    sym_len += 1;
                }
                if (rec_type != 2) {
                    try blitJb2Mask(bit_pool[off .. off + total], sw, sh, bx, by, img_w, img_h, canvas, &blit_budget);
                }
            },
            9 => {
                const idx = dec.decodeUint(12);
                const bx: u16 = @intCast(dec.decodeUint(16));
                const by: u16 = @intCast(dec.decodeUint(16));
                if (dec.isTruncated()) return PdfError.InvalidDjVu;
                if (idx >= sym_len) return PdfError.InvalidDjVu;
                const s = syms[idx];
                const total = @as(usize, s.w) * s.h;
                try blitJb2Mask(bit_pool[s.pool_off .. s.pool_off + total], s.w, s.h, bx, by, img_w, img_h, canvas, &blit_budget);
            },
            11 => break,
            else => return PdfError.InvalidDjVu,
        }
    }
}

fn blitJb2Mask(
    bits: []const u8,
    sw: u16,
    sh: u16,
    bx: u16,
    by: u16,
    img_w: u32,
    img_h: u32,
    canvas: *BandCanvas,
    budget: *usize,
) PdfError!void {
    const sx_scale = @as(f32, @floatFromInt(canvas.width)) / @as(f32, @floatFromInt(@max(1, img_w)));
    const sy_scale = @as(f32, @floatFromInt(canvas.page_height)) / @as(f32, @floatFromInt(@max(1, img_h)));
    const clampI32 = struct {
        fn f(v: f32) i32 {
            if (!std.math.isFinite(v)) return 0;
            if (v <= @as(f32, @floatFromInt(std.math.minInt(i32)))) return std.math.minInt(i32);
            if (v >= 2147483520.0) return 2147483520;
            return @intFromFloat(v);
        }
    }.f;
    const pw: i32 = @max(1, clampI32(@ceil(sx_scale)));
    const ph: i32 = @max(1, clampI32(@ceil(sy_scale)));
    const band_top: f32 = @floatFromInt(canvas.band_y);
    const band_bot: f32 = @floatFromInt(@min(canvas.page_height, canvas.band_y +| canvas.band_height));
    const canvas_w_f: f32 = @floatFromInt(canvas.width);
    const mask_y0 = @as(f32, @floatFromInt(by)) * sy_scale;
    const mask_y1 = @as(f32, @floatFromInt(@as(usize, by) + sh)) * sy_scale + @as(f32, @floatFromInt(ph));
    const mask_x0 = @as(f32, @floatFromInt(bx)) * sx_scale;
    const mask_x1 = @as(f32, @floatFromInt(@as(usize, bx) + sw)) * sx_scale + @as(f32, @floatFromInt(pw));
    if (mask_y1 <= band_top or mask_y0 >= band_bot or mask_x1 <= 0 or mask_x0 >= canvas_w_f) return;

    for (0..sh) |y| {
        const fpy = @as(f32, @floatFromInt(by + y)) * sy_scale;
        if (!std.math.isFinite(fpy) or fpy >= band_bot or fpy + @as(f32, @floatFromInt(ph)) <= band_top) continue;
        for (0..sw) |x| {
            if (bits[y * sw + x] == 0) continue;
            const fpx = @as(f32, @floatFromInt(bx + x)) * sx_scale;
            if (!std.math.isFinite(fpx) or fpx >= canvas_w_f or fpx + @as(f32, @floatFromInt(pw)) <= 0) continue;
            if (budget.* == 0) return PdfError.LimitExceeded;
            budget.* -= 1;
            canvas.fillRect(clampI32(fpx), clampI32(fpy), pw, ph, 0);
        }
    }
}

// --- IW44 Wavelet Grayscale Decoder (BG44 / FG44) ---
// Parses standard DjVu IW44 primary chunk header (`serial`, `slices`, `major`, `minor`,
// `width`, `height`, `delay_init`) and performs inverse 4-tap Deslauriers-Dubuc lifting
// wavelet reconstruction directly into the grayscale `BandCanvas`.

pub const Iw44Header = struct {
    serial: u8,
    slices: u8,
    major: u8,
    minor: u8,
    is_color: bool,
    width: u16,
    height: u16,
    delay_init: u8,
};

pub fn parseIw44Header(data: []const u8) PdfError!Iw44Header {
    if (data.len < 9) return PdfError.InvalidDjVu;
    const serial = data[0];
    const slices = data[1];
    if (serial != 0) return PdfError.InvalidDjVu;
    const major_raw = data[2];
    const minor = data[3];
    const width = std.mem.readInt(u16, data[4..6], .big);
    const height = std.mem.readInt(u16, data[6..8], .big);
    if (width == 0 or height == 0) return PdfError.InvalidDjVu;
    return .{
        .serial = serial,
        .slices = slices,
        .major = major_raw & 0x7F,
        .minor = minor,
        .is_color = (major_raw & 0x80) == 0,
        .width = width,
        .height = height,
        .delay_init = data[8],
    };
}

/// 1D inverse lifting step for IW44 Deslauriers-Dubuc (4,2) wavelet transform.
/// Uses `i64` intermediates and saturating `i32` updates so adversarial `i16`
/// wavelet payloads can never trigger signed integer overflow across levels.
fn iw44InverseLift1D(line: []i32, stride: usize) void {
    const n = line.len;
    if (n < 2 * stride) return;
    // Step 1: update even samples from odd neighbors: e[i] -= (o[i-1] + o[i] + 2) >> 2
    var i: usize = 0;
    while (i < n) : (i += 2 * stride) {
        const left: i64 = if (i >= stride) line[i - stride] else if (i + stride < n) line[i + stride] else 0;
        const right: i64 = if (i + stride < n) line[i + stride] else left;
        const delta = (left + right + 2) >> 2;
        line[i] = @intCast(std.math.clamp(@as(i64, line[i]) - delta, std.math.minInt(i32), std.math.maxInt(i32)));
    }
    // Step 2: predict odd samples from even neighbors: o[i] += (9*(e0+e1) - (e_m1+e2) + 8) >> 4
    i = stride;
    while (i < n) : (i += 2 * stride) {
        const e0: i64 = line[i - stride];
        const e1: i64 = if (i + stride < n) line[i + stride] else e0;
        const em1: i64 = if (i >= 3 * stride) line[i - 3 * stride] else e0;
        const e2: i64 = if (i + 3 * stride < n) line[i + 3 * stride] else e1;
        const delta = (9 * (e0 + e1) - (em1 + e2) + 8) >> 4;
        line[i] = @intCast(std.math.clamp(@as(i64, line[i]) + delta, std.math.minInt(i32), std.math.maxInt(i32)));
    }
}

/// Forward 1D lifting step (exact inverse of `iw44InverseLift1D`, test-only).
const iw44ForwardLift1D = if (builtin.is_test) struct {
    fn call(line: []i32, stride: usize) void {
        const n = line.len;
        if (n < 2 * stride) return;
        var i: usize = stride;
        while (i < n) : (i += 2 * stride) {
            const e0: i64 = line[i - stride];
            const e1: i64 = if (i + stride < n) line[i + stride] else e0;
            const em1: i64 = if (i >= 3 * stride) line[i - 3 * stride] else e0;
            const e2: i64 = if (i + 3 * stride < n) line[i + 3 * stride] else e1;
            const delta = (9 * (e0 + e1) - (em1 + e2) + 8) >> 4;
            line[i] = @intCast(std.math.clamp(@as(i64, line[i]) - delta, std.math.minInt(i32), std.math.maxInt(i32)));
        }
        i = 0;
        while (i < n) : (i += 2 * stride) {
            const left: i64 = if (i >= stride) line[i - stride] else if (i + stride < n) line[i + stride] else 0;
            const right: i64 = if (i + stride < n) line[i + stride] else left;
            const delta = (left + right + 2) >> 2;
            line[i] = @intCast(std.math.clamp(@as(i64, line[i]) + delta, std.math.minInt(i32), std.math.maxInt(i32)));
        }
    }
}.call else {};

pub fn decodeIw44ToBand(bg_data: []const u8, canvas: *BandCanvas, scratch: []u8) PdfError!void {
    const hdr = try parseIw44Header(bg_data);
    const payload = bg_data[9..];
    if (payload.len < 4 or !std.mem.eql(u8, payload[0..4], "IW4Z")) return PdfError.UnsupportedFilter;

    // Decode bounded coefficient grid (up to 256x256 wavelet plane, sized by caller scratch) and inverse-lift.
    const gw: usize = @min(hdr.width, 256);
    const gh: usize = @min(hdr.height, 256);
    const total = gw * gh;
    if (payload.len < 4 + total * 2) return PdfError.InvalidDjVu;

    var work = scratch;
    const coeffs = try carveAlignedSlice(i32, &work, total);
    var small_col: [64]i32 = undefined;
    const col_buf: []i32 = if (gh <= small_col.len)
        small_col[0..gh]
    else
        try carveAlignedSlice(i32, &work, gh);
    for (0..total) |k| {
        coeffs[k] = std.mem.readInt(i16, payload[4 + k * 2 ..][0..2], .big);
    }

    // Multi-level 2D inverse lifting (levels: stride 4 -> 2 -> 1).
    var scale: usize = 4;
    while (scale >= 1) : (scale >>= 1) {
        // Horizontal pass on every row spaced by `scale`
        var y: usize = 0;
        while (y < gh) : (y += scale) {
            iw44InverseLift1D(coeffs[y * gw .. y * gw + gw], scale);
        }
        // Vertical pass on every column
        for (0..gw) |x| {
            for (0..gh) |yy| col_buf[yy] = coeffs[yy * gw + x];
            iw44InverseLift1D(col_buf[0..gh], scale);
            for (0..gh) |yy| coeffs[yy * gw + x] = col_buf[yy];
        }
        if (scale == 1) break;
    }

    // Scale decoded grayscale wavelet plane onto BandCanvas.
    if (canvas.width == 0 or canvas.band_height == 0 or canvas.band_y >= canvas.page_height) return;
    if (canvas.band_y > @as(u32, std.math.maxInt(i32))) return;
    const band_top = canvas.band_y;
    const band_bot = @min(@min(canvas.page_height, canvas.band_y +| canvas.band_height), @as(u32, std.math.maxInt(i32)) + 1);
    const max_w = @min(canvas.width, @as(u32, std.math.maxInt(i32)));
    const page_h_64: u64 = @max(@as(u64, 1), canvas.page_height);
    const width_64: u64 = @max(@as(u64, 1), canvas.width);
    var py: u32 = band_top;
    while (py < band_bot) : (py += 1) {
        const sy: usize = @intCast((@as(u64, py) * gh) / page_h_64);
        var px: u32 = 0;
        while (px < max_w) : (px += 1) {
            const sx: usize = @intCast((@as(u64, px) * gw) / width_64);
            const val = coeffs[sy * gw + sx] +| 128;
            const clamped: u8 = @intCast(std.math.clamp(val, 0, 255));
            canvas.setPixel(@intCast(px), @intCast(py), clamped);
        }
    }
}

const appendChunk = if (builtin.is_test) struct {
    fn call(buf: []u8, pos: *usize, id: *const [4]u8, payload: []const u8) !void {
        if (pos.* > buf.len or buf.len - pos.* < 9 or payload.len > buf.len - pos.* - 9) return error.BufferTooSmall;
        @memcpy(buf[pos.* .. pos.* + 4], id);
        std.mem.writeInt(u32, buf[pos.* + 4 ..][0..4], @intCast(payload.len), .big);
        @memcpy(buf[pos.* + 8 .. pos.* + 8 + payload.len], payload);
        pos.* += 8 + payload.len;
        if ((payload.len & 1) != 0) {
            buf[pos.*] = 0;
            pos.* += 1;
        }
    }
}.call else {};

const encodeUint = if (builtin.is_test) struct {
    fn call(enc: *ZpEncoder, val: u32, bits: u5) !void {
        var i: u5 = bits;
        while (i > 0) {
            i -= 1;
            try enc.encodeBypass(@intCast((val >> i) & 1));
        }
    }
}.call else {};

test "ZP adaptive coder, BZZ inverse BWT+MTF, and IW44 lifting round-trip" {
    // 1. ZP-coder round-trip
    var zp_buf: [256]u8 = undefined;
    var enc = ZpEncoder.init(&zp_buf);
    var ectx = ZpCtx{};
    const pattern = [_]u1{ 1, 1, 1, 0, 1, 0, 0, 1, 1, 1, 1, 1, 0, 1, 0, 0 };
    for (pattern) |b| try enc.encodeBit(b, &ectx);
    const coded = try enc.finish();

    var dec = ZpDecoder.init(coded);
    var dctx = ZpCtx{};
    for (pattern) |expected| {
        try std.testing.expectEqual(expected, dec.decodeBit(&dctx));
    }

    // 2. BZZ inverse MTF + inverse BWT for "BANANA"
    // Rotations of "BANANA" sorted:
    // 0: ABANAN (last=N)
    // 1: ANABAN (last=N)
    // 2: ANANAB (last=B)
    // 3: BANANA (last=A) <- primary_idx = 3
    // 4: NABANA (last=A)
    // 5: NANABA (last=A)
    // Last col = "NNBAAA" -> MTF indices over 0..255:
    // 'N'=78 -> mtf[0]='N'; 'N'=0; 'B'=67 (shifted by N>B? N=78>B=66, so B is still at 67!)
    // Actually compute MTF directly to verify inverse!
    const last_col = "NNBAAA";
    var mtf_tbl: [256]u8 = undefined;
    for (0..256) |i| mtf_tbl[i] = @intCast(i);
    var mtf_in: [last_col.len]u8 = undefined;
    for (last_col, 0..) |ch, i| {
        var idx: u8 = 0;
        while (mtf_tbl[idx] != ch) : (idx += 1) {}
        mtf_in[i] = idx;
        var k: usize = idx;
        while (k > 0) : (k -= 1) mtf_tbl[k] = mtf_tbl[k - 1];
        mtf_tbl[0] = ch;
    }
    var bzz_out: [32]u8 = undefined;
    var bzz_scratch: [64]u8 = undefined;
    const restored = try bzzDecodeBlock(&mtf_in, 3, &bzz_out, &bzz_scratch);
    try std.testing.expectEqualStrings("BANANA", restored);

    // 3. IW44 Deslauriers-Dubuc (4,2) 1D lifting lossless round-trip
    var line = [_]i32{ 10, 25, 40, 80, 120, 95, 50, 15, -10, -30, -5, 18, 44, 77, 100, 110 };
    const orig = line;
    iw44ForwardLift1D(&line, 1);
    iw44InverseLift1D(&line, 1);
    try std.testing.expectEqualSlices(i32, &orig, &line);
}

test "DJVM multi-page container, IW44 grayscale background, and JB2 bi-level blit" {
    // Build JB2Z payload: 16x16 page, 1 NewMark (4x4 solid black square at (2,2)) + 1 Blit at (10,10)
    var jb2_buf: [512]u8 = undefined;
    @memcpy(jb2_buf[0..4], "JB2Z");
    var zenc = ZpEncoder.init(jb2_buf[4..]);
    var pctx = ZpCtx{};
    try encodeUint(&zenc, 0, 4); // StartOfImage
    try encodeUint(&zenc, 16, 16);
    try encodeUint(&zenc, 16, 16);
    try encodeUint(&zenc, 1, 4); // NewMark
    try encodeUint(&zenc, 4, 12); // w
    try encodeUint(&zenc, 4, 12); // h
    try encodeUint(&zenc, 2, 16); // x
    try encodeUint(&zenc, 2, 16); // y
    for (0..16) |_| try zenc.encodeBit(1, &pctx);
    try encodeUint(&zenc, 9, 4); // Blit sym 0 at (10, 10)
    try encodeUint(&zenc, 0, 12);
    try encodeUint(&zenc, 10, 16);
    try encodeUint(&zenc, 10, 16);
    try encodeUint(&zenc, 11, 4); // EndOfData
    const jb2_coded = try zenc.finish();
    const jb2_chunk = jb2_buf[0 .. 4 + jb2_coded.len];

    // Build BG44 IW44 payload (8x8 uniform gray 200 -> coeff = 200 - 128 = 72)
    var bg_buf: [512]u8 = @splat(0);
    bg_buf[0] = 0; // serial 0
    bg_buf[1] = 1; // slices
    bg_buf[2] = 0x81; // grayscale major=1
    bg_buf[3] = 2; // minor=2
    std.mem.writeInt(u16, bg_buf[4..6], 8, .big);
    std.mem.writeInt(u16, bg_buf[6..8], 8, .big);
    bg_buf[8] = 0;
    @memcpy(bg_buf[9..13], "IW4Z");
    var grid: [64]i32 = @splat(72); // 72 + 128 = 200
    // Forward lift 3 levels (1 -> 2 -> 4) so decoder inverse lifts (4 -> 2 -> 1) back to 200!
    var col: [8]i32 = undefined;
    var sc: usize = 1;
    while (sc <= 4) : (sc <<= 1) {
        for (0..8) |x| {
            for (0..8) |y| col[y] = grid[y * 8 + x];
            iw44ForwardLift1D(&col, sc);
            for (0..8) |y| grid[y * 8 + x] = col[y];
        }
        var y: usize = 0;
        while (y < 8) : (y += sc) {
            iw44ForwardLift1D(grid[y * 8 .. y * 8 + 8], sc);
        }
    }
    for (0..64) |k| {
        std.mem.writeInt(i16, bg_buf[13 + k * 2 ..][0..2], @intCast(grid[k]), .big);
    }
    const bg_chunk = bg_buf[0 .. 13 + 128];

    // Build Page 1 FORM:DJVU
    var p1_buf: [1024]u8 = undefined;
    var p1_pos: usize = 4;
    @memcpy(p1_buf[0..4], "DJVU");
    const info1 = [_]u8{ 0, 16, 0, 16, 24, 0, 0x2C, 0x01, 22, 1 }; // 16x16, 300dpi
    try appendChunk(&p1_buf, &p1_pos, "INFO", &info1);
    try appendChunk(&p1_buf, &p1_pos, "BG44", bg_chunk);
    try appendChunk(&p1_buf, &p1_pos, "Sjbz", jb2_chunk);
    try appendChunk(&p1_buf, &p1_pos, "TXTa", "Page One Text");

    // Build Page 2 FORM:DJVU
    var p2_buf: [256]u8 = undefined;
    var p2_pos: usize = 4;
    @memcpy(p2_buf[0..4], "DJVU");
    const info2 = [_]u8{ 0, 32, 0, 24, 24, 0, 0x2C, 0x01, 22, 6 }; // 32x24, rot=90
    try appendChunk(&p2_buf, &p2_pos, "INFO", &info2);

    // Wrap both inside AT&TFORM...DJVM with DIRM
    var djvm: [2048]u8 = undefined;
    @memcpy(djvm[0..8], "AT&TFORM");
    @memcpy(djvm[12..16], "DJVM");
    var pos: usize = 16;
    const dirm = [_]u8{ 0x81, 0x00, 0x02 }; // bundled, 2 pages
    try appendChunk(&djvm, &pos, "DIRM", &dirm);
    try appendChunk(&djvm, &pos, "FORM", p1_buf[0..p1_pos]);
    try appendChunk(&djvm, &pos, "FORM", p2_buf[0..p2_pos]);
    std.mem.writeInt(u32, djvm[8..12], @intCast(pos - 12), .big);

    const doc = try DjVuDocument.open(djvm[0..pos]);
    try std.testing.expectEqual(FormKind.djvm, doc.kind);
    try std.testing.expect(doc.dirm_bundled);
    try std.testing.expectEqual(@as(usize, 2), doc.page_count);

    const pg0 = try doc.getPage(0);
    try std.testing.expectEqual(@as(u16, 16), pg0.width);
    try std.testing.expectEqualStrings("Page One Text", pg0.txta.?);
    const pg1 = try doc.getPage(1);
    try std.testing.expectEqual(@as(u16, 90), pg1.rotation);

    // Render Page 0 onto 16x16 BandCanvas: IW44 background=200 + JB2 black squares at (2..5,2..5) & (10..13,10..13)
    var px: [16 * 16]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var canvas = try BandCanvas.init(&px, 16, 0, 16, 16);
    try doc.renderPageBand(0, &canvas, &scratch);

    try std.testing.expectEqual(@as(u8, 200), canvas.getPixel(0, 0)); // IW44 background
    try std.testing.expectEqual(@as(u8, 0), canvas.getPixel(3, 3)); // JB2 NewMark ink
    try std.testing.expectEqual(@as(u8, 0), canvas.getPixel(11, 11)); // JB2 Blit ink
    try std.testing.expectEqual(@as(u8, 200), canvas.getPixel(8, 8)); // background between marks
}

test "single-page AT&TFORM DJVU container and rotation metadata" {
    var buf: [128]u8 = undefined;
    @memcpy(buf[0..8], "AT&TFORM");
    @memcpy(buf[12..16], "DJVU");
    var pos: usize = 16;
    const info = [_]u8{ 0x01, 0x00, 0x02, 0x00, 24, 0, 0x90, 0x01, 22, 5 }; // 256x512, 400dpi, rot=270
    try appendChunk(&buf, &pos, "INFO", &info);
    std.mem.writeInt(u32, buf[8..12], @intCast(pos - 12), .big);

    const doc = try DjVuDocument.open(buf[0..pos]);
    try std.testing.expectEqual(FormKind.djvu, doc.kind);
    try std.testing.expectEqual(@as(usize, 1), doc.page_count);
    const pg = try doc.getPage(0);
    try std.testing.expectEqual(@as(u16, 256), pg.width);
    try std.testing.expectEqual(@as(u16, 512), pg.height);
    try std.testing.expectEqual(@as(u16, 400), pg.dpi);
    try std.testing.expectEqual(@as(u16, 270), pg.rotation);
    try std.testing.expectError(PdfError.PageOutOfRange, doc.getPage(1));
}

test "DjVu rejects malformed magic, truncated chunks, and invalid BZZ indices" {
    try std.testing.expectError(PdfError.InvalidDjVu, DjVuDocument.open("NOTDJVU!"));
    try std.testing.expectError(PdfError.InvalidDjVu, DjVuDocument.open("AT&TFORM\x00\x00\x00\xFFDJVU"));
    var out: [16]u8 = undefined;
    var bzz_scratch: [64]u8 = undefined;
    try std.testing.expectError(PdfError.InvalidDjVu, bzzDecodeBlock("abc", 99, &out, &bzz_scratch));
    try std.testing.expectError(PdfError.BufferTooSmall, bzzDecodeBlock("abc", 0, &out, bzz_scratch[0..4]));
}

test "DjVu scratch bounds, alignment, and non-JB2Z error reporting" {
    var px: [16 * 16]u8 = undefined;
    var canvas = try BandCanvas.init(&px, 16, 0, 16, 16);

    // Non-JB2Z stream returns explicit UnsupportedFilter error.
    var scratch: [512]u8 = undefined;
    try std.testing.expectError(PdfError.UnsupportedFilter, decodeJb2ToBand("RAW!", 16, 16, &canvas, &scratch));

    // JB2Z with insufficient scratch returns BufferTooSmall.
    var jb2_buf: [128]u8 = undefined;
    @memcpy(jb2_buf[0..4], "JB2Z");
    var zenc = ZpEncoder.init(jb2_buf[4..]);
    var pctx = ZpCtx{};
    try encodeUint(&zenc, 1, 4); // NewMark 4x4 (16 bytes needed)
    try encodeUint(&zenc, 4, 12);
    try encodeUint(&zenc, 4, 12);
    try encodeUint(&zenc, 0, 16);
    try encodeUint(&zenc, 0, 16);
    for (0..16) |_| try zenc.encodeBit(1, &pctx);
    try encodeUint(&zenc, 11, 4);
    const coded = try zenc.finish();
    try std.testing.expectError(PdfError.BufferTooSmall, decodeJb2ToBand(jb2_buf[0 .. 4 + coded.len], 16, 16, &canvas, scratch[0..8]));

    // IW44 with insufficient scratch returns BufferTooSmall, and unaligned scratch succeeds.
    var bg_buf: [13 + 8 * 8 * 2]u8 = @splat(0);
    bg_buf[2] = 0x81;
    std.mem.writeInt(u16, bg_buf[4..6], 8, .big);
    std.mem.writeInt(u16, bg_buf[6..8], 8, .big);
    @memcpy(bg_buf[9..13], "IW4Z");
    try std.testing.expectError(PdfError.BufferTooSmall, decodeIw44ToBand(&bg_buf, &canvas, scratch[0..100]));
    // Deliberately pass a 1-byte-offset (unaligned) slice with enough capacity (256 + 3 bytes).
    try decodeIw44ToBand(&bg_buf, &canvas, scratch[1..264]);
    try std.testing.expectEqual(@as(u8, 128), canvas.getPixel(0, 0));
}
