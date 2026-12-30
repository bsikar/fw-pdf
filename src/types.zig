//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Shared zero-heap types, error sets, 2D affine math, color conversion, and
//! bounded-RAM grayscale band canvas for `fw_pdf`.

const std = @import("std");

pub const PdfError = error{
    InvalidHeader,
    InvalidSyntax,
    UnexpectedEof,
    InvalidXref,
    ObjectNotFound,
    UnsupportedVersion,
    UnsupportedFilter,
    CorruptStream,
    BufferTooSmall,
    DepthExceeded,
    CycleDetected,
    InvalidPassword,
    UnsupportedEncryption,
    InvalidPageTree,
    PageOutOfRange,
    InvalidFont,
    InvalidImage,
    InvalidContentStream,
    InvalidDjVu,
    LimitExceeded,
    OutOfBounds,
    Cancelled,
    PasswordRequired,
};

/// Recommended minimum caller scratch buffer size for general PDF rendering
/// (covers LZW tables + multi-filter streams + typical page/image objects).
pub const recommended_scratch_bytes: usize = 64 * 1024;

/// Minimum recommended scratch buffer when single-filter LZW streams may appear.
pub const min_lzw_scratch_bytes: usize = 32 * 1024;

/// Zero-heap random-access byte reader for streaming large PDFs off storage
/// (e.g. microSD / flash / host files) without loading the entire file into RAM.
pub const SeekReader = struct {
    ctx: *anyopaque,
    size: u64,
    readAtFn: *const fn (ctx: *anyopaque, offset: u64, dst: []u8) PdfError!usize,

    pub fn readAt(self: SeekReader, offset: u64, dst: []u8) PdfError!usize {
        if (offset >= self.size or dst.len == 0) return 0;
        const avail = self.size - offset;
        const want: usize = @intCast(@min(@as(u64, dst.len), avail));
        return self.readAtFn(self.ctx, offset, dst[0..want]);
    }

    pub fn readExactAt(self: SeekReader, offset: u64, dst: []u8) PdfError!void {
        var done: usize = 0;
        while (done < dst.len) {
            const n = try self.readAt(offset + done, dst[done..]);
            if (n == 0) return PdfError.UnexpectedEof;
            done += n;
        }
    }
};

/// Adapts an in-memory byte slice to the `SeekReader` interface.
pub const SliceReader = struct {
    data: []const u8,

    pub fn reader(self: *SliceReader) SeekReader {
        return .{
            .ctx = self,
            .size = self.data.len,
            .readAtFn = readAtImpl,
        };
    }

    fn readAtImpl(ctx: *anyopaque, offset: u64, dst: []u8) PdfError!usize {
        const self: *const SliceReader = @ptrCast(@alignCast(ctx));
        if (offset >= self.data.len) return 0;
        const off: usize = @intCast(offset);
        const take = @min(dst.len, self.data.len - off);
        @memcpy(dst[0..take], self.data[off .. off + take]);
        return take;
    }
};

/// Zero-heap caller-backed LRU page cache wrapping any `SeekReader`.
/// Divides caller-supplied `cache_buf` into `page_size`-byte slots (default 4 KiB).
pub const CachedSeekReader = struct {
    pub const page_size: usize = 4096;
    pub const max_slots: usize = 64;

    inner: SeekReader,
    cache_buf: []u8,
    slot_count: usize,
    slot_page: [max_slots]u64 = @splat(std.math.maxInt(u64)),
    slot_len: [max_slots]u16 = @splat(0),
    slot_age: [max_slots]u32 = @splat(0),
    tick: u32 = 0,

    pub fn init(inner: SeekReader, cache_buf: []u8) CachedSeekReader {
        const slots = @min(cache_buf.len / page_size, max_slots);
        return .{
            .inner = inner,
            .cache_buf = cache_buf,
            .slot_count = slots,
        };
    }

    pub fn reader(self: *CachedSeekReader) SeekReader {
        return .{
            .ctx = self,
            .size = self.inner.size,
            .readAtFn = readAtImpl,
        };
    }

    fn readAtImpl(ctx: *anyopaque, offset: u64, dst: []u8) PdfError!usize {
        const self: *CachedSeekReader = @ptrCast(@alignCast(ctx));
        if (self.slot_count == 0) return self.inner.readAt(offset, dst);
        if (offset >= self.inner.size or dst.len == 0) return 0;

        var done: usize = 0;
        var cur_off = offset;
        while (done < dst.len and cur_off < self.inner.size) {
            const pg = cur_off / page_size;
            const in_pg: usize = @intCast(cur_off % page_size);
            const slot = try self.ensurePage(pg);
            const valid_len: usize = self.slot_len[slot];
            if (in_pg >= valid_len) break;
            const take = @min(dst.len - done, valid_len - in_pg);
            const base = slot * page_size;
            @memcpy(dst[done .. done + take], self.cache_buf[base + in_pg .. base + in_pg + take]);
            done += take;
            cur_off += take;
        }
        return done;
    }

    fn ensurePage(self: *CachedSeekReader, pg: u64) PdfError!usize {
        self.tick +%= 1;
        var oldest_slot: usize = 0;
        var oldest_age: u32 = std.math.maxInt(u32);
        for (0..self.slot_count) |i| {
            if (self.slot_page[i] == pg) {
                self.slot_age[i] = self.tick;
                return i;
            }
            if (self.slot_page[i] == std.math.maxInt(u64)) {
                oldest_slot = i;
                oldest_age = 0;
                break;
            }
            if (self.slot_age[i] < oldest_age) {
                oldest_age = self.slot_age[i];
                oldest_slot = i;
            }
        }
        const base = oldest_slot * page_size;
        const n = try self.inner.readAt(pg * page_size, self.cache_buf[base .. base + page_size]);
        self.slot_page[oldest_slot] = pg;
        self.slot_len[oldest_slot] = @intCast(n);
        self.slot_age[oldest_slot] = self.tick;
        return oldest_slot;
    }
};

pub const Point = struct {
    x: f32 = 0,
    y: f32 = 0,
};

/// 2D affine matrix in PDF row-vector convention:
/// `[x' y' 1] = [x y 1] * [a b 0; c d 0; e f 1]`
/// i.e. `x' = a*x + c*y + e`, `y' = b*x + d*y + f`.
pub const Matrix = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f32 = 0,
    f: f32 = 0,

    pub const identity: Matrix = .{};

    pub fn multiply(lhs: Matrix, rhs: Matrix) Matrix {
        return .{
            .a = lhs.a * rhs.a + lhs.b * rhs.c,
            .b = lhs.a * rhs.b + lhs.b * rhs.d,
            .c = lhs.c * rhs.a + lhs.d * rhs.c,
            .d = lhs.c * rhs.b + lhs.d * rhs.d,
            .e = lhs.e * rhs.a + lhs.f * rhs.c + rhs.e,
            .f = lhs.e * rhs.b + lhs.f * rhs.d + rhs.f,
        };
    }

    pub fn transformPoint(self: Matrix, pt: Point) Point {
        return .{
            .x = self.a * pt.x + self.c * pt.y + self.e,
            .y = self.b * pt.x + self.d * pt.y + self.f,
        };
    }

    pub fn translate(tx: f32, ty: f32) Matrix {
        return .{ .e = tx, .f = ty };
    }

    pub fn scale(sx: f32, sy: f32) Matrix {
        return .{ .a = sx, .d = sy };
    }

    pub fn rotateDegrees(deg: i32) Matrix {
        const norm = @mod(deg, 360);
        return switch (norm) {
            0 => identity,
            90 => .{ .a = 0, .b = 1, .c = -1, .d = 0 },
            180 => .{ .a = -1, .b = 0, .c = 0, .d = -1 },
            270 => .{ .a = 0, .b = -1, .c = 1, .d = 0 },
            else => {
                const rad = @as(f32, @floatFromInt(norm)) * (std.math.pi / 180.0);
                const cs = @cos(rad);
                const sn = @sin(rad);
                return .{ .a = cs, .b = sn, .c = -sn, .d = cs };
            },
        };
    }

    pub fn determinant(self: Matrix) f32 {
        return self.a * self.d - self.b * self.c;
    }

    pub fn invert(self: Matrix) ?Matrix {
        const det = self.determinant();
        if (!std.math.isFinite(det) or @abs(det) < 1e-12) return null;
        const inv = 1.0 / det;
        const out = Matrix{
            .a = self.d * inv,
            .b = -self.b * inv,
            .c = -self.c * inv,
            .d = self.a * inv,
            .e = (self.c * self.f - self.d * self.e) * inv,
            .f = (self.b * self.e - self.a * self.f) * inv,
        };
        if (!out.isFinite()) return null;
        return out;
    }

    pub fn isFinite(self: Matrix) bool {
        return std.math.isFinite(self.a) and std.math.isFinite(self.b) and
            std.math.isFinite(self.c) and std.math.isFinite(self.d) and
            std.math.isFinite(self.e) and std.math.isFinite(self.f);
    }
};

pub const Rect = struct {
    x0: f32 = 0,
    y0: f32 = 0,
    x1: f32 = 0,
    y1: f32 = 0,

    pub fn normalize(self: Rect) Rect {
        return .{
            .x0 = @min(self.x0, self.x1),
            .y0 = @min(self.y0, self.y1),
            .x1 = @max(self.x0, self.x1),
            .y1 = @max(self.y0, self.y1),
        };
    }

    pub fn width(self: Rect) f32 {
        const n = self.normalize();
        return n.x1 - n.x0;
    }

    pub fn height(self: Rect) f32 {
        const n = self.normalize();
        return n.y1 - n.y0;
    }

    pub fn isEmpty(self: Rect) bool {
        if (!std.math.isFinite(self.x0) or !std.math.isFinite(self.y0) or
            !std.math.isFinite(self.x1) or !std.math.isFinite(self.y1)) return true;
        return self.width() <= 0 or self.height() <= 0;
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        if (a.isEmpty() or b.isEmpty()) return .{};
        const na = a.normalize();
        const nb = b.normalize();
        const x0 = @max(na.x0, nb.x0);
        const y0 = @max(na.y0, nb.y0);
        const x1 = @min(na.x1, nb.x1);
        const y1 = @min(na.y1, nb.y1);
        if (x1 <= x0 or y1 <= y0) return .{};
        return .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
    }

    pub fn unionWith(a: Rect, b: Rect) Rect {
        if (a.isEmpty()) return b.normalize();
        if (b.isEmpty()) return a.normalize();
        const na = a.normalize();
        const nb = b.normalize();
        return .{
            .x0 = @min(na.x0, nb.x0),
            .y0 = @min(na.y0, nb.y0),
            .x1 = @max(na.x1, nb.x1),
            .y1 = @max(na.y1, nb.y1),
        };
    }

    pub fn transform(self: Rect, m: Matrix) Rect {
        const p0 = m.transformPoint(.{ .x = self.x0, .y = self.y0 });
        const p1 = m.transformPoint(.{ .x = self.x1, .y = self.y0 });
        const p2 = m.transformPoint(.{ .x = self.x1, .y = self.y1 });
        const p3 = m.transformPoint(.{ .x = self.x0, .y = self.y1 });
        return .{
            .x0 = @min(@min(p0.x, p1.x), @min(p2.x, p3.x)),
            .y0 = @min(@min(p0.y, p1.y), @min(p2.y, p3.y)),
            .x1 = @max(@max(p0.x, p1.x), @max(p2.x, p3.x)),
            .y1 = @max(@max(p0.y, p1.y), @max(p2.y, p3.y)),
        };
    }
};

pub const Color = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,

    pub const black: Color = .{ .r = 0, .g = 0, .b = 0 };
    pub const white: Color = .{ .r = 255, .g = 255, .b = 255 };

    pub fn fromGray(g: f32) Color {
        const v = clampByte(g * 255.0);
        return .{ .r = v, .g = v, .b = v };
    }

    pub fn fromRgb(r: f32, g: f32, b: f32) Color {
        return .{
            .r = clampByte(r * 255.0),
            .g = clampByte(g * 255.0),
            .b = clampByte(b * 255.0),
        };
    }

    pub fn fromCmyk(c: f32, m: f32, y: f32, k: f32) Color {
        const r = (1.0 - @min(1.0, c + k));
        const g = (1.0 - @min(1.0, m + k));
        const b = (1.0 - @min(1.0, y + k));
        return fromRgb(r, g, b);
    }

    pub fn toGray(self: Color) u8 {
        const sum: u32 = @as(u32, self.r) * 77 + @as(u32, self.g) * 150 + @as(u32, self.b) * 29;
        return @intCast(sum >> 8);
    }
};

pub fn clampByte(v: f32) u8 {
    if (std.math.isNan(v) or v <= 0.0) return 0;
    if (v >= 255.0) return 255;
    return @intFromFloat(@round(v));
}

/// Bounded-RAM 8-bit grayscale band canvas (`0` = black, `255` = white).
/// A full page of height `page_height` can be rendered in strips by advancing
/// `band_y` in increments of `band_height` while reusing one small pixel buffer.
pub const BandCanvas = struct {
    pixels: []u8,
    width: u32,
    band_y: u32,
    band_height: u32,
    page_height: u32,

    pub fn init(
        pixels: []u8,
        width: u32,
        band_y: u32,
        band_height: u32,
        page_height: u32,
    ) PdfError!BandCanvas {
        if (width == 0 or band_height == 0 or page_height == 0 or band_y > page_height) return PdfError.InvalidImage;
        const needed = std.math.mul(u64, width, band_height) catch return PdfError.BufferTooSmall;
        if (pixels.len < needed) return PdfError.BufferTooSmall;
        return .{
            .pixels = pixels[0..@intCast(needed)],
            .width = width,
            .band_y = band_y,
            .band_height = band_height,
            .page_height = page_height,
        };
    }

    pub fn clear(self: *BandCanvas, gray: u8) void {
        @memset(self.pixels, gray);
    }

    pub fn inBand(self: BandCanvas, x: i32, y: i32) bool {
        if (x < 0 or y < 0) return false;
        const ux: u32 = @intCast(x);
        const uy: u32 = @intCast(y);
        return ux < self.width and uy >= self.band_y and uy < self.band_y +| self.band_height and uy < self.page_height;
    }

    pub fn setPixel(self: *BandCanvas, x: i32, y: i32, gray: u8) void {
        if (!self.inBand(x, y)) return;
        const ux: usize = @intCast(x);
        const ly: usize = @intCast(@as(u32, @intCast(y)) - self.band_y);
        self.pixels[ly * self.width + ux] = gray;
    }

    pub fn getPixel(self: BandCanvas, x: i32, y: i32) u8 {
        if (!self.inBand(x, y)) return 255;
        const ux: usize = @intCast(x);
        const ly: usize = @intCast(@as(u32, @intCast(y)) - self.band_y);
        return self.pixels[ly * self.width + ux];
    }

    /// Blends `gray` onto destination with coverage `alpha` in `[0, 255]`.
    pub fn blendPixel(self: *BandCanvas, x: i32, y: i32, gray: u8, alpha: u8) void {
        if (alpha == 0 or !self.inBand(x, y)) return;
        if (alpha == 255) {
            self.setPixel(x, y, gray);
            return;
        }
        const ux: usize = @intCast(x);
        const ly: usize = @intCast(@as(u32, @intCast(y)) - self.band_y);
        const idx = ly * self.width + ux;
        const dst: u32 = self.pixels[idx];
        const a: u32 = alpha;
        const out = (@as(u32, gray) * a + dst * (255 - a) + 127) / 255;
        self.pixels[idx] = @intCast(out);
    }

    pub fn drawHLine(self: *BandCanvas, x0: i32, x1: i32, y: i32, gray: u8, alpha: u8) void {
        if (alpha == 0 or y < 0 or self.width == 0 or self.band_height == 0) return;
        const uy: u32 = @intCast(y);
        if (uy < self.band_y or uy >= self.band_y +| self.band_height or uy >= self.page_height) return;
        const max_x: i32 = @intCast(@min(self.width, @as(u32, std.math.maxInt(i32))) - 1);
        const lo = @max(x0, 0);
        const hi = @min(x1, max_x);
        if (lo > hi) return;
        const ly: usize = @intCast(uy - self.band_y);
        const row_start = std.math.mul(usize, ly, self.width) catch return;
        const row_end = std.math.add(usize, row_start, self.width) catch return;
        if (row_end > self.pixels.len) return;
        const row = self.pixels[row_start..row_end];
        const lo_u: usize = @intCast(lo);
        const hi_excl: usize = @as(usize, @intCast(hi)) + 1;
        if (alpha == 255) {
            @memset(row[lo_u..hi_excl], gray);
            return;
        }
        const a: u32 = alpha;
        const inv_a: u32 = 255 - a;
        const src_term: u32 = @as(u32, gray) * a + 127;
        for (row[lo_u..hi_excl]) |*px| {
            px.* = @intCast((src_term + @as(u32, px.*) * inv_a) / 255);
        }
    }

    pub fn fillRect(self: *BandCanvas, x: i32, y: i32, w: i32, h: i32, gray: u8) void {
        if (w <= 0 or h <= 0 or self.width == 0 or self.band_height == 0) return;
        const band_top: i64 = self.band_y;
        const max_i32_excl: i64 = @as(i64, std.math.maxInt(i32)) + 1;
        const band_bot: i64 = @min(@as(i64, @min(self.page_height, self.band_y +| self.band_height)), max_i32_excl);
        const y0: i64 = @max(@as(i64, y), band_top);
        const y1: i64 = @min(@as(i64, y) + @as(i64, h), band_bot);
        if (y0 >= y1) return;

        const max_x: i64 = @as(i64, self.width) - 1;
        const x0_64: i64 = @max(@as(i64, x), 0);
        const x1_64: i64 = @min(@as(i64, x) + @as(i64, w) - 1, max_x);
        if (x0_64 > x1_64) return;
        const x0: i32 = @intCast(@min(x0_64, std.math.maxInt(i32)));
        const x1: i32 = @intCast(@min(x1_64, std.math.maxInt(i32)));

        var row: i64 = y0;
        while (row < y1) : (row += 1) {
            self.drawHLine(x0, x1, @intCast(row), gray, 255);
        }
    }
};

/// Fixed-capacity stack byte buffer (zero heap allocation).
pub fn FixedBuf(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        data: [capacity]u8 = undefined,
        len: usize = 0,

        pub fn clear(self: *Self) void {
            self.len = 0;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.data[0..self.len];
        }

        pub fn sliceMut(self: *Self) []u8 {
            return self.data[0..self.len];
        }

        pub fn append(self: *Self, byte: u8) PdfError!void {
            if (self.len >= capacity) return PdfError.BufferTooSmall;
            self.data[self.len] = byte;
            self.len += 1;
        }

        pub fn appendSlice(self: *Self, bytes: []const u8) PdfError!void {
            if (bytes.len > capacity - self.len) return PdfError.BufferTooSmall;
            @memcpy(self.data[self.len .. self.len + bytes.len], bytes);
            self.len += bytes.len;
        }
    };
}

/// Returns the subslice of `scratch` strictly after `used` if `used` overlaps
/// `scratch`; otherwise returns `scratch` unchanged. Used to prevent nested
/// `ObjStm` decodes from overwriting live slices returned into caller scratch.
pub fn scratchAfter(scratch: []u8, used: []const u8) []u8 {
    if (used.len == 0 or scratch.len == 0) return scratch;
    const s_start = @intFromPtr(scratch.ptr);
    const s_end = s_start + scratch.len;
    const u_start = @intFromPtr(used.ptr);
    const u_end = u_start + used.len;
    if (u_end > s_start and u_start < s_end) {
        if (u_end >= s_end) return scratch[scratch.len..];
        return scratch[u_end - s_start ..];
    }
    return scratch;
}

/// Copies up to `dst.len` bytes from `src` without splitting a multi-byte UTF-8 codepoint.
pub fn copyUtf8Truncated(dst: []u8, src: []const u8) usize {
    if (src.len <= dst.len) {
        @memcpy(dst[0..src.len], src);
        return src.len;
    }
    var n = dst.len;
    // If the cut lands in the middle of a multi-byte sequence, back up to its start byte.
    if (n > 0 and (src[n] & 0xC0) == 0x80) {
        while (n > 0 and (src[n - 1] & 0xC0) == 0x80) {
            n -= 1;
        }
        if (n > 0) n -= 1;
    }
    @memcpy(dst[0..n], src[0..n]);
    return n;
}
