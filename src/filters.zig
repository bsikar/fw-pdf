//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap PDF 1.7 / 2.0 stream filter chain:
//! `FlateDecode` (+ TIFF/PNG predictors), `LZWDecode`, `ASCII85Decode`,
//! `ASCIIHexDecode`, `RunLengthDecode`, `DCTDecode`, `CCITTFaxDecode`.

const std = @import("std");
const types = @import("types.zig");
const lexer = @import("lexer.zig");
const flate = @import("flate.zig");
const dct = @import("dct.zig");
const ccitt = @import("ccitt.zig");

const PdfError = types.PdfError;

pub const PredictorParams = struct {
    predictor: u32 = 1,
    colors: u32 = 1,
    bits_per_component: u32 = 8,
    columns: u32 = 1,
    early_change: bool = true,
};

pub fn decodeAsciiHex(src: []const u8, out: []u8) PdfError![]u8 {
    var w: usize = 0;
    var hi: ?u4 = null;
    for (src) |c| {
        if (lexer.isWhitespace(c)) continue;
        if (c == '>') break;
        const nib = lexer.hexVal(c) orelse return PdfError.CorruptStream;
        if (hi) |h| {
            if (w >= out.len) return PdfError.BufferTooSmall;
            out[w] = (@as(u8, h) << 4) | nib;
            w += 1;
            hi = null;
        } else {
            hi = nib;
        }
    }
    if (hi) |h| {
        if (w >= out.len) return PdfError.BufferTooSmall;
        out[w] = @as(u8, h) << 4;
        w += 1;
    }
    return out[0..w];
}

pub fn decodeAscii85(src: []const u8, out: []u8) PdfError![]u8 {
    var w: usize = 0;
    var tuple: u64 = 0;
    var count: u8 = 0;
    var i: usize = 0;

    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (lexer.isWhitespace(c)) continue;
        if (c == '~') {
            if (i + 1 < src.len and src[i + 1] == '>') break;
            return PdfError.CorruptStream;
        }
        if (c == 'z') {
            if (count != 0) return PdfError.CorruptStream;
            if (4 > out.len - w) return PdfError.BufferTooSmall;
            @memset(out[w .. w + 4], 0);
            w += 4;
            continue;
        }
        if (c < '!' or c > 'u') return PdfError.CorruptStream;
        tuple = tuple * 85 + (c - '!');
        count += 1;
        if (count == 5) {
            if (tuple > 0xFFFF_FFFF) return PdfError.CorruptStream;
            if (4 > out.len - w) return PdfError.BufferTooSmall;
            std.mem.writeInt(u32, out[w..][0..4], @intCast(tuple), .big);
            w += 4;
            tuple = 0;
            count = 0;
        }
    }
    if (count == 1) return PdfError.CorruptStream;
    if (count > 1) {
        var pad: u8 = count;
        while (pad < 5) : (pad += 1) {
            tuple = tuple * 85 + 84;
        }
        if (tuple > 0xFFFF_FFFF) return PdfError.CorruptStream;
        const val: u32 = @intCast(tuple);
        const emit: usize = count - 1;
        if (emit > out.len - w) return PdfError.BufferTooSmall;
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, val, .big);
        @memcpy(out[w .. w + emit], bytes[0..emit]);
        w += emit;
    }
    return out[0..w];
}

pub fn decodeRunLength(src: []const u8, out: []u8) PdfError![]u8 {
    var i: usize = 0;
    var w: usize = 0;
    while (i < src.len) {
        const len = src[i];
        i += 1;
        if (len == 128) break;
        if (len < 128) {
            const count: usize = @as(usize, len) + 1;
            if (count > src.len - i) return PdfError.CorruptStream;
            if (count > out.len - w) return PdfError.BufferTooSmall;
            @memcpy(out[w .. w + count], src[i .. i + count]);
            i += count;
            w += count;
        } else {
            const count: usize = 257 - @as(usize, len);
            if (i >= src.len) return PdfError.CorruptStream;
            if (count > out.len - w) return PdfError.BufferTooSmall;
            @memset(out[w .. w + count], src[i]);
            i += 1;
            w += count;
        }
    }
    return out[0..w];
}

const LzwReader = struct {
    data: []const u8,
    pos: usize = 0,
    bit_buf: u32 = 0,
    bit_cnt: u5 = 0,

    fn readCode(self: *LzwReader, width: u5) ?u16 {
        while (self.bit_cnt < width and self.pos < self.data.len) {
            self.bit_buf = (self.bit_buf << 8) | self.data[self.pos];
            self.pos += 1;
            self.bit_cnt += 8;
        }
        if (self.bit_cnt < width) return null;
        const shift: u5 = self.bit_cnt - width;
        const mask: u32 = (@as(u32, 1) << width) - 1;
        const code: u16 = @intCast((self.bit_buf >> shift) & mask);
        self.bit_cnt -= width;
        self.bit_buf &= if (self.bit_cnt == 0) 0 else (@as(u32, 1) << self.bit_cnt) - 1;
        return code;
    }
};

const lzw_table_entries: usize = 4096 - 256;

/// Minimum caller scratch bytes required by `decodeLzwWithScratch` (prefix + suffix + alignment).
pub const lzw_scratch_min: usize = lzw_table_entries * @sizeOf(u16) + lzw_table_entries + (@alignOf(u16) - 1);

fn decodeLzwCore(
    src: []const u8,
    early_change: bool,
    out: []u8,
    prefix: *[lzw_table_entries]u16,
    suffix: *[lzw_table_entries]u8,
) PdfError![]u8 {
    var br = LzwReader{ .data = src };
    var code_size: u5 = 9;
    var next_code: u16 = 258;
    var prev_code: ?u16 = null;
    var first_byte: u8 = 0;
    var w: usize = 0;
    const early: u16 = @intFromBool(early_change);

    while (br.readCode(code_size)) |code| {
        if (code == 257) break;
        if (code == 256) {
            code_size = 9;
            next_code = 258;
            prev_code = null;
            continue;
        }

        var sp: usize = 0;
        var cur: u16 = code;
        if (code == next_code) {
            if (prev_code == null) return PdfError.CorruptStream;
            if (sp >= out.len - w) return PdfError.BufferTooSmall;
            out[w + sp] = first_byte;
            sp += 1;
            cur = prev_code.?;
        } else if (code > next_code) {
            return PdfError.CorruptStream;
        }

        var chain: usize = 0;
        while (cur >= 256) {
            if (chain >= 4096) return PdfError.CorruptStream;
            if (sp >= out.len - w) return PdfError.BufferTooSmall;
            const slot = cur - 256;
            out[w + sp] = suffix[slot];
            sp += 1;
            cur = prefix[slot];
            chain += 1;
        }
        first_byte = @intCast(cur);
        if (sp >= out.len - w) return PdfError.BufferTooSmall;
        out[w + sp] = first_byte;
        sp += 1;

        std.mem.reverse(u8, out[w .. w + sp]);
        w += sp;

        if (prev_code) |pc| {
            if (next_code < 4096) {
                const slot = next_code - 256;
                prefix[slot] = pc;
                suffix[slot] = first_byte;
                next_code += 1;
                const limit: u16 = (@as(u16, 1) << @intCast(code_size)) - early;
                if (next_code == limit and code_size < 12) {
                    code_size += 1;
                }
            }
        }
        prev_code = code;
    }
    return out[0..w];
}

/// Decodes LZW using caller-supplied `scratch` (at least `lzw_scratch_min` bytes)
/// so the decoder allocates zero large tables on the stack.
pub fn decodeLzwWithScratch(src: []const u8, early_change: bool, out: []u8, scratch: []u8) PdfError![]u8 {
    const align_bytes = @alignOf(u16);
    const misalign = @intFromPtr(scratch.ptr) % align_bytes;
    const pad: usize = if (misalign == 0) 0 else align_bytes - misalign;
    const prefix_bytes = lzw_table_entries * @sizeOf(u16);
    const total_need = prefix_bytes + lzw_table_entries;
    if (pad > scratch.len or total_need > scratch.len - pad) return PdfError.BufferTooSmall;

    const aligned_ptr: [*]align(@alignOf(u16)) u8 = @alignCast(scratch.ptr + pad);
    const prefix_slice = std.mem.bytesAsSlice(u16, aligned_ptr[0..prefix_bytes]);
    const prefix: *[lzw_table_entries]u16 = @ptrCast(prefix_slice.ptr);
    const suffix: *[lzw_table_entries]u8 = @ptrCast(scratch[pad + prefix_bytes ..][0..lzw_table_entries].ptr);
    return decodeLzwCore(src, early_change, out, prefix, suffix);
}

pub fn decodeLzw(src: []const u8, early_change: bool, out: []u8) PdfError![]u8 {
    var prefix: [lzw_table_entries]u16 = undefined;
    var suffix: [lzw_table_entries]u8 = undefined;
    return decodeLzwCore(src, early_change, out, &prefix, &suffix);
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const ia: i32 = a;
    const ib: i32 = b;
    const ic: i32 = c;
    const p = ia + ib - ic;
    const pa = @abs(p - ia);
    const pb = @abs(p - ib);
    const pc = @abs(p - ic);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

pub fn applyPredictor(src: []const u8, p: PredictorParams, out: []u8) PdfError![]u8 {
    if (p.predictor <= 1) {
        if (src.len > out.len) return PdfError.BufferTooSmall;
        @memcpy(out[0..src.len], src);
        return out[0..src.len];
    }
    if (p.colors == 0 or p.columns == 0) return PdfError.CorruptStream;
    switch (p.bits_per_component) {
        1, 2, 4, 8, 16 => {},
        else => return PdfError.UnsupportedFilter,
    }
    const color_bits = std.math.mul(usize, p.colors, p.bits_per_component) catch return PdfError.CorruptStream;
    const color_bits_round = std.math.add(usize, color_bits, 7) catch return PdfError.CorruptStream;
    const bpp: usize = @max(1, color_bits_round / 8);
    const row_bits = std.math.mul(usize, @as(usize, p.columns), color_bits) catch return PdfError.CorruptStream;
    const row_bits_round = std.math.add(usize, row_bits, 7) catch return PdfError.CorruptStream;
    const row_bytes: usize = row_bits_round / 8;
    if (row_bytes == 0) return PdfError.CorruptStream;

    if (p.predictor == 2) {
        if (src.len > out.len) return PdfError.BufferTooSmall;
        var pos: usize = 0;
        while (pos < src.len) {
            const take = @min(row_bytes, src.len - pos);
            if (p.bits_per_component == 8) {
                for (0..take) |x| {
                    const left: u8 = if (x >= bpp) out[pos + x - bpp] else 0;
                    out[pos + x] = src[pos + x] +% left;
                }
            } else if (p.bits_per_component == 16) {
                var x: usize = 0;
                while (x + 1 < take) : (x += 2) {
                    const cur = std.mem.readInt(u16, src[pos + x ..][0..2], .big);
                    const left: u16 = if (x >= bpp) std.mem.readInt(u16, out[pos + x - bpp ..][0..2], .big) else 0;
                    std.mem.writeInt(u16, out[pos + x ..][0..2], cur +% left, .big);
                }
                if (x < take) out[pos + x] = src[pos + x];
            } else {
                // 1, 2, or 4 bits per component: accumulate component-wise modulo (1 << bpc).
                const bpc_u4: u4 = @intCast(p.bits_per_component);
                const mask: u8 = @intCast((@as(u16, 1) << bpc_u4) - 1);
                @memset(out[pos .. pos + take], 0);
                var prev_comp: [16]u8 = @splat(0);
                const total_samples: usize = @min(take * (8 / @as(usize, p.bits_per_component)), @as(usize, p.columns) * p.colors);
                for (0..total_samples) |s_idx| {
                    const bit_off = s_idx * p.bits_per_component;
                    const byte_i = bit_off / 8;
                    if (byte_i >= take) break;
                    const shift: u3 = @intCast(8 - p.bits_per_component - (bit_off % 8));
                    const raw_s: u8 = (src[pos + byte_i] >> shift) & mask;
                    const c_idx = s_idx % p.colors;
                    const acc: u8 = if (c_idx < prev_comp.len) blk: {
                        const v = (raw_s +% prev_comp[c_idx]) & mask;
                        prev_comp[c_idx] = v;
                        break :blk v;
                    } else raw_s;
                    out[pos + byte_i] |= acc << shift;
                }
            }
            pos += take;
        }
        return out[0..src.len];
    }

    if (p.predictor >= 10 and p.predictor <= 15) {
        var r: usize = 0;
        var w: usize = 0;
        while (r < src.len) {
            const filter_type = src[r];
            if (filter_type > 4) return PdfError.CorruptStream;
            r += 1;
            const take = @min(row_bytes, src.len - r);
            if (take > out.len - w) return PdfError.BufferTooSmall;
            const has_prev = w >= row_bytes;
            for (0..take) |x| {
                const raw_b = src[r + x];
                const left: u8 = if (x >= bpp) out[w + x - bpp] else 0;
                const up: u8 = if (has_prev) out[w - row_bytes + x] else 0;
                const up_left: u8 = if (has_prev and x >= bpp) out[w - row_bytes + x - bpp] else 0;
                out[w + x] = switch (filter_type) {
                    0 => raw_b,
                    1 => raw_b +% left,
                    2 => raw_b +% up,
                    3 => raw_b +% @as(u8, @intCast((@as(u16, left) + up) >> 1)),
                    4 => raw_b +% paeth(left, up, up_left),
                    else => return PdfError.CorruptStream,
                };
            }
            r += take;
            w += take;
            if (take < row_bytes) break;
        }
        return out[0..w];
    }

    return PdfError.UnsupportedFilter;
}

fn parsePredictorParams(parms_dict: ?[]const u8) PdfError!PredictorParams {
    var p = PredictorParams{};
    const d = parms_dict orelse return p;
    if (try lexer.dictLookup(d, "Predictor")) |v| if (v.asU32()) |u| {
        p.predictor = u;
    };
    if (try lexer.dictLookup(d, "Colors")) |v| if (v.asU32()) |u| {
        p.colors = u;
    };
    if (try lexer.dictLookup(d, "BitsPerComponent")) |v| if (v.asU32()) |u| {
        p.bits_per_component = u;
    };
    if (try lexer.dictLookup(d, "Columns")) |v| if (v.asU32()) |u| {
        p.columns = u;
    };
    if (try lexer.dictLookup(d, "EarlyChange")) |v| if (v.asU32()) |u| {
        p.early_change = u != 0;
    };
    return p;
}

fn parseCcittParams(parms_dict: ?[]const u8) PdfError!ccitt.Params {
    var p = ccitt.Params{};
    const d = parms_dict orelse return p;
    if (try lexer.dictLookup(d, "K")) |v| if (v.asInt()) |k| {
        p.k = @intCast(std.math.clamp(k, -1000, 1000));
    };
    if (try lexer.dictLookup(d, "EndOfLine")) |v| if (v.asBool()) |b| {
        p.end_of_line = b;
    };
    if (try lexer.dictLookup(d, "EncodedByteAlign")) |v| if (v.asBool()) |b| {
        p.encoded_byte_align = b;
    };
    if (try lexer.dictLookup(d, "Columns")) |v| if (v.asU32()) |u| {
        p.columns = u;
    };
    if (try lexer.dictLookup(d, "Rows")) |v| if (v.asU32()) |u| {
        p.rows = u;
    };
    if (try lexer.dictLookup(d, "EndOfBlock")) |v| if (v.asBool()) |b| {
        p.end_of_block = b;
    };
    if (try lexer.dictLookup(d, "BlackIs1")) |v| if (v.asBool()) |b| {
        p.black_is_1 = b;
    };
    return p;
}

pub fn decodeSingleFilter(
    name: []const u8,
    src: []const u8,
    parms_dict: ?[]const u8,
    out: []u8,
    scratch: []u8,
) PdfError![]u8 {
    if (lexer.nameEql(name, "ASCIIHexDecode") or lexer.nameEql(name, "AHx")) {
        return decodeAsciiHex(src, out);
    }
    if (lexer.nameEql(name, "ASCII85Decode") or lexer.nameEql(name, "A85")) {
        return decodeAscii85(src, out);
    }
    if (lexer.nameEql(name, "RunLengthDecode") or lexer.nameEql(name, "RL")) {
        return decodeRunLength(src, out);
    }
    if (lexer.nameEql(name, "FlateDecode") or lexer.nameEql(name, "Fl")) {
        const pred = try parsePredictorParams(parms_dict);
        if (pred.predictor <= 1) {
            return flate.inflateZlib(src, out);
        }
        const raw = try flate.inflateZlib(src, scratch);
        return applyPredictor(raw, pred, out);
    }
    if (lexer.nameEql(name, "LZWDecode") or lexer.nameEql(name, "LZW")) {
        const pred = try parsePredictorParams(parms_dict);
        if (pred.predictor <= 1) {
            return decodeLzwWithScratch(src, pred.early_change, out, scratch);
        }
        if (scratch.len <= lzw_scratch_min) return PdfError.BufferTooSmall;
        const split = scratch.len - lzw_scratch_min;
        const raw = try decodeLzwWithScratch(src, pred.early_change, scratch[0..split], scratch[split..]);
        return applyPredictor(raw, pred, out);
    }
    if (lexer.nameEql(name, "DCTDecode") or lexer.nameEql(name, "DCT")) {
        const res = try dct.decodeBaseline(src, out);
        return res.bytes;
    }
    if (lexer.nameEql(name, "CCITTFaxDecode") or lexer.nameEql(name, "CCF")) {
        const cp = try parseCcittParams(parms_dict);
        return ccitt.decode(src, cp, out);
    }
    return PdfError.UnsupportedFilter;
}

pub fn decodeStreamChain(
    raw: []const u8,
    stream_dict: []const u8,
    out: []u8,
    scratch: []u8,
) PdfError![]u8 {
    const filter_val = (try lexer.dictLookup(stream_dict, "Filter")) orelse {
        if (raw.len > out.len) return PdfError.BufferTooSmall;
        @memcpy(out[0..raw.len], raw);
        return out[0..raw.len];
    };
    const parms_val = try lexer.dictLookup(stream_dict, "DecodeParms");

    var names: [8][]const u8 = undefined;
    var parms: [8]?[]const u8 = @splat(null);
    var count: usize = 0;

    switch (filter_val) {
        .name => |n| {
            names[0] = n;
            parms[0] = if (parms_val) |pv| pv.asDict() else null;
            count = 1;
        },
        .array => |arr| {
            var it = lexer.ArrayIter.init(arr);
            while (try it.next()) |item| {
                if (count >= names.len) return PdfError.LimitExceeded;
                names[count] = item.asName() orelse return PdfError.InvalidSyntax;
                count += 1;
            }
            if (parms_val) |pv| {
                if (pv.asArray()) |parr| {
                    var pit = lexer.ArrayIter.init(parr);
                    var pi: usize = 0;
                    while (try pit.next()) |pitem| : (pi += 1) {
                        if (pi < count) parms[pi] = pitem.asDict();
                    }
                } else if (pv.asDict()) |pd| {
                    if (count > 0) parms[0] = pd;
                }
            }
        },
        else => return PdfError.InvalidSyntax,
    }

    return decodeFilterList(raw, names[0..count], parms[0..count], out, scratch);
}

pub fn decodeFilterList(
    raw: []const u8,
    names: []const []const u8,
    parms: []const ?[]const u8,
    out: []u8,
    scratch: []u8,
) PdfError![]u8 {
    const count = names.len;
    if (count == 0) {
        if (raw.len > out.len) return PdfError.BufferTooSmall;
        @memcpy(out[0..raw.len], raw);
        return out[0..raw.len];
    }
    if (count == 1) {
        return decodeSingleFilter(names[0], raw, parms[0], out, scratch);
    }

    if (scratch.len < 96) return PdfError.BufferTooSmall;
    const third = scratch.len / 3;
    const tmp_a = scratch[0..third];
    const tmp_b = scratch[third .. third * 2];
    const work = scratch[third * 2 ..];
    var cur: []const u8 = raw;
    for (0..count) |idx| {
        const is_last = (idx + 1 == count);
        if (is_last) {
            return decodeSingleFilter(names[idx], cur, parms[idx], out, work);
        }
        const dst = if (idx % 2 == 0) tmp_a else tmp_b;
        cur = try decodeSingleFilter(names[idx], cur, parms[idx], dst, work);
    }
    return out[0..0];
}
