//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap PDF font & encoding subsystem:
//! - TrueType/OpenType SFNT metrics interface (`head`/`hhea`/`maxp`/`hmtx`/`cmap`)
//! - Type1 / CFF basic header & matrix parser
//! - Standard-14 width tables, WinAnsi/MacRoman/PDFDoc + `/Differences`
//! - CIDFont (`/W` widths) & ToUnicode / CJK CMap decoding

const std = @import("std");
const types = @import("types.zig");
const lexer = @import("lexer.zig");
const xref = @import("xref.zig");
const pages = @import("pages.zig");

const PdfError = types.PdfError;

pub const FontKind = enum {
    type1,
    truetype,
    type0_cid,
    cid_type0,
    cid_type2,
    type3,
};

pub const BaseEncoding = enum {
    standard,
    win_ansi,
    mac_roman,
    pdf_doc,
    identity_h,
    identity_v,
    cjk_utf16_h,
    cjk_utf16_v,
    shift_jis,
    gbk,
};

pub const StandardFamily = enum {
    helvetica,
    helvetica_bold,
    times_roman,
    times_bold,
    courier,
};

pub const WritingMode = enum { horizontal, vertical };

/// Zero-heap TrueType / OpenType SFNT metrics reader.
pub const SfntMetrics = struct {
    data: []const u8,
    units_per_em: u16 = 1000,
    ascent: i16 = 800,
    descent: i16 = -200,
    num_glyphs: u16 = 0,
    num_hmetrics: u16 = 0,
    hmtx_off: u32 = 0,
    hmtx_len: u32 = 0,
    cmap_off: u32 = 0,
    cmap_len: u32 = 0,

    pub fn parse(data: []const u8) PdfError!SfntMetrics {
        if (data.len < 12) return PdfError.InvalidFont;
        const sfnt_ver = std.mem.readInt(u32, data[0..4], .big);
        if (sfnt_ver != 0x00010000 and sfnt_ver != 0x4F54544F and sfnt_ver != 0x74727565) {
            return PdfError.InvalidFont;
        }
        const num_tables = std.mem.readInt(u16, data[4..6], .big);
        if (12 + @as(usize, num_tables) * 16 > data.len) return PdfError.InvalidFont;

        var m = SfntMetrics{ .data = data };
        var head_off: u32 = 0;
        var hhea_off: u32 = 0;
        var maxp_off: u32 = 0;

        for (0..num_tables) |i| {
            const rec = data[12 + i * 16 ..][0..16];
            const tag = rec[0..4];
            const off = std.mem.readInt(u32, rec[8..12], .big);
            const len = std.mem.readInt(u32, rec[12..16], .big);
            if (@as(u64, off) + len > data.len) continue;
            if (std.mem.eql(u8, tag, "head") and len >= 54) head_off = off;
            if (std.mem.eql(u8, tag, "hhea") and len >= 36) hhea_off = off;
            if (std.mem.eql(u8, tag, "maxp") and len >= 6) maxp_off = off;
            if (std.mem.eql(u8, tag, "hmtx")) {
                m.hmtx_off = off;
                m.hmtx_len = len;
            }
            if (std.mem.eql(u8, tag, "cmap")) {
                m.cmap_off = off;
                m.cmap_len = len;
            }
        }

        if (head_off == 0 or hhea_off == 0) return PdfError.InvalidFont;
        m.units_per_em = std.mem.readInt(u16, data[head_off + 18 ..][0..2], .big);
        if (m.units_per_em == 0) return PdfError.InvalidFont;
        m.ascent = std.mem.readInt(i16, data[hhea_off + 4 ..][0..2], .big);
        m.descent = std.mem.readInt(i16, data[hhea_off + 6 ..][0..2], .big);
        m.num_hmetrics = std.mem.readInt(u16, data[hhea_off + 34 ..][0..2], .big);
        if (maxp_off != 0) {
            m.num_glyphs = std.mem.readInt(u16, data[maxp_off + 4 ..][0..2], .big);
        }
        return m;
    }

    pub fn advanceWidth1000(self: *const SfntMetrics, glyph_id: u16) u16 {
        if (self.hmtx_off == 0 or self.num_hmetrics == 0) return 500;
        const idx: usize = if (glyph_id < self.num_hmetrics) glyph_id else self.num_hmetrics - 1;
        const rel = idx * 4;
        if (rel > self.hmtx_len or self.hmtx_len - rel < 2) return 500;
        const off = std.math.add(usize, @as(usize, self.hmtx_off), rel) catch return 500;
        if (off > self.data.len or self.data.len - off < 2) return 500;
        const raw = std.mem.readInt(u16, self.data[off..][0..2], .big);
        const scaled = (@as(u32, raw) * 1000) / @max(@as(u32, 1), self.units_per_em);
        return @intCast(@min(scaled, std.math.maxInt(u16)));
    }

    /// Maps a Unicode codepoint to a glyph index using cmap format 4 or format 12.
    pub fn glyphForCodepoint(self: *const SfntMetrics, cp: u21) u16 {
        if (self.cmap_off == 0 or self.cmap_len < 4) return 0;
        const base: usize = self.cmap_off;
        const cmap_end = @min(self.data.len, std.math.add(usize, base, self.cmap_len) catch self.data.len);
        if (base >= cmap_end or cmap_end - base < 4) return 0;
        const cmap_slice = self.data[0..cmap_end];
        const num_sub = std.mem.readInt(u16, cmap_slice[base + 2 ..][0..2], .big);
        if (@as(usize, num_sub) * 8 > cmap_end - (base + 4)) return 0;

        var fmt4_off: ?usize = null;
        var fmt12_off: ?usize = null;
        for (0..num_sub) |i| {
            const rec = cmap_slice[base + 4 + i * 8 ..][0..8];
            const pid = std.mem.readInt(u16, rec[0..2], .big);
            const sub_rel = std.mem.readInt(u32, rec[4..8], .big);
            const sub = std.math.add(usize, base, sub_rel) catch continue;
            if (sub >= cmap_end or cmap_end - sub < 2) continue;
            const fmt = std.mem.readInt(u16, cmap_slice[sub..][0..2], .big);
            if (pid == 0 or pid == 3) {
                if (fmt == 12) fmt12_off = sub;
                if (fmt == 4 and fmt4_off == null) fmt4_off = sub;
            }
        }
        if (fmt12_off) |sub| {
            if (lookupCmap12(cmap_slice, sub, cp)) |gid| return gid;
        }
        if (fmt4_off) |sub| {
            if (cp <= 0xFFFF) return lookupCmap4(cmap_slice, sub, @intCast(cp));
        }
        return 0;
    }
};

fn lookupCmap4(data: []const u8, sub: usize, cp: u16) u16 {
    if (sub > data.len or data.len - sub < 14) return 0;
    const seg_count_x2 = std.mem.readInt(u16, data[sub + 6 ..][0..2], .big);
    if (seg_count_x2 == 0 or (seg_count_x2 & 1) != 0) return 0;
    const seg_count: usize = seg_count_x2 / 2;
    const seg_bytes = seg_count * 2;
    const end_off = sub + 14;
    const tail_need = seg_bytes * 4 + 2;
    if (tail_need > data.len - end_off) return 0;
    const start_off = end_off + seg_bytes + 2;
    const delta_off = start_off + seg_bytes;
    const range_off = delta_off + seg_bytes;

    for (0..seg_count) |i| {
        const end_c = std.mem.readInt(u16, data[end_off + i * 2 ..][0..2], .big);
        if (cp > end_c) continue;
        const start_c = std.mem.readInt(u16, data[start_off + i * 2 ..][0..2], .big);
        if (cp < start_c) return 0;
        const delta = std.mem.readInt(i16, data[delta_off + i * 2 ..][0..2], .big);
        const roff_pos = range_off + i * 2;
        const roff = std.mem.readInt(u16, data[roff_pos..][0..2], .big);
        if (roff == 0) {
            return @bitCast(@as(i16, @bitCast(cp)) +% delta);
        }
        const gid_off = @as(usize, roff) + @as(usize, cp - start_c) * 2;
        const gid_pos = std.math.add(usize, roff_pos, gid_off) catch return 0;
        if (gid_pos > data.len or data.len - gid_pos < 2) return 0;
        const gid = std.mem.readInt(u16, data[gid_pos..][0..2], .big);
        if (gid == 0) return 0;
        return @bitCast(@as(i16, @bitCast(gid)) +% delta);
    }
    return 0;
}

fn lookupCmap12(data: []const u8, sub: usize, cp: u21) ?u16 {
    if (sub > data.len or data.len - sub < 16) return null;
    const num_groups = std.mem.readInt(u32, data[sub + 12 ..][0..4], .big);
    const groups_off = sub + 16;
    if (num_groups > (data.len - groups_off) / 12) return null;
    for (0..num_groups) |i| {
        const g = data[groups_off + i * 12 ..][0..12];
        const start_c = std.mem.readInt(u32, g[0..4], .big);
        const end_c = std.mem.readInt(u32, g[4..8], .big);
        const start_g = std.mem.readInt(u32, g[8..12], .big);
        if (cp >= start_c and cp <= end_c) {
            const gid = @as(u64, start_g) + @as(u64, cp - start_c);
            return if (gid <= std.math.maxInt(u16)) @intCast(gid) else null;
        }
    }
    return null;
}

/// Basic Type1 (PFB/PFA) and CFF header/metrics extractor.
pub const Type1CffInfo = struct {
    is_cff: bool = false,
    font_name: types.FixedBuf(64) = .{},
    units_per_em: f32 = 1000.0,
    bbox: types.Rect = .{ .x0 = 0, .y0 = -200, .x1 = 1000, .y1 = 800 },

    pub fn parse(data: []const u8) PdfError!Type1CffInfo {
        if (data.len < 4) return PdfError.InvalidFont;
        var info = Type1CffInfo{};
        // CFF 1.0 header: major=1, minor=0, hdrSize>=4, offSize 1..4
        if (data[0] == 1 and data[1] == 0 and data[2] >= 4 and data[3] >= 1 and data[3] <= 4) {
            info.is_cff = true;
            const hdr_size: usize = data[2];
            if (hdr_size + 3 <= data.len) {
                const count = std.mem.readInt(u16, data[hdr_size..][0..2], .big);
                const off_size = data[hdr_size + 2];
                if (count >= 1 and off_size >= 1 and off_size <= 4) {
                    const off_start = hdr_size + 3;
                    const data_start = off_start + (@as(usize, count) + 1) * off_size;
                    if (data_start <= data.len) {
                        const o0 = readBe(data[off_start..][0..off_size]);
                        const o1 = readBe(data[off_start + off_size ..][0..off_size]);
                        if (o0 >= 1 and o1 >= o0 and o1 - 1 <= data.len - data_start) {
                            const name = data[data_start + (o0 - 1) .. data_start + (o1 - 1)];
                            info.font_name.appendSlice(name[0..@min(name.len, 64)]) catch {};
                        }
                    }
                }
            }
            return info;
        }
        // PostScript Type1 ASCII header (`%!PS-AdobeFont` or PFB 0x80 0x01)
        const text = if (data[0] == 0x80 and data[1] == 0x01 and data.len > 6) data[6..] else data;
        if (std.mem.indexOf(u8, text, "/FontName")) |fn_pos| {
            var lex = lexer.Lexer.initAt(text, fn_pos + 9);
            const tok = lex.nextToken() catch .eof;
            if (tok == .name) {
                info.font_name.appendSlice(tok.name[0..@min(tok.name.len, 64)]) catch {};
            }
        }
        if (std.mem.indexOf(u8, text, "/FontBBox")) |bb_pos| {
            var lex = lexer.Lexer.initAt(text, bb_pos + 9);
            if (lex.parseValue(0)) |val| {
                if (val.asArray()) |arr| {
                    if (pages.parseRectArray(arr)) |r| info.bbox = r else |_| {}
                }
            } else |_| {}
        }
        if (std.mem.indexOf(u8, text, "/FontMatrix")) |fm_pos| {
            var lex = lexer.Lexer.initAt(text, fm_pos + 11);
            if (lex.parseValue(0)) |val| {
                if (val.asArray()) |arr| {
                    var it = lexer.ArrayIter.init(arr);
                    if (it.next() catch null) |first| {
                        if (first.asF32()) |sx| {
                            if (std.math.isFinite(sx) and @abs(sx) > 1e-6) {
                                const upm = 1.0 / @abs(sx);
                                if (std.math.isFinite(upm) and upm >= 16.0 and upm <= 16384.0) {
                                    info.units_per_em = upm;
                                }
                            }
                        }
                    }
                }
            } else |_| {}
        }
        return info;
    }
};

fn readBe(bytes: []const u8) usize {
    var v: usize = 0;
    for (bytes) |b| v = (v << 8) | b;
    return v;
}

pub const BfChar = struct {
    src: u32,
    dst: u21,
};

pub const BfRange = struct {
    lo: u32,
    hi: u32,
    dst_start: u21,
};

pub const CodeSpaceRange = struct {
    lo: u32,
    hi: u32,
    byte_len: u8,
};

/// Zero-heap ToUnicode CMap table supporting `beginbfchar` and `beginbfrange`.
pub const ToUnicodeCMap = struct {
    codespaces: [16]CodeSpaceRange = undefined,
    codespace_len: usize = 0,
    chars: [1024]BfChar = undefined,
    char_len: usize = 0,
    ranges: [128]BfRange = undefined,
    range_len: usize = 0,
    code_bytes: u8 = 1,

    /// In-place parser avoiding multi-KiB return-by-value copies on Cortex-M85 stacks.
    pub fn parseInto(out: *ToUnicodeCMap, stream_data: []const u8) void {
        out.codespace_len = 0;
        out.char_len = 0;
        out.range_len = 0;
        out.code_bytes = 1;
        var lex = lexer.Lexer.init(stream_data);
        while (true) {
            const tok = lex.nextToken() catch break;
            if (tok == .eof) break;
            if (tok != .keyword) continue;
            if (std.mem.eql(u8, tok.keyword, "begincodespacerange")) {
                parseCodeSpace(&lex, out);
            } else if (std.mem.eql(u8, tok.keyword, "beginbfchar")) {
                parseBfChar(&lex, out);
            } else if (std.mem.eql(u8, tok.keyword, "beginbfrange")) {
                parseBfRange(&lex, out);
            }
        }
    }

    pub fn parse(stream_data: []const u8) ToUnicodeCMap {
        var cmap: ToUnicodeCMap = undefined;
        parseInto(&cmap, stream_data);
        return cmap;
    }

    pub fn isTwoByteLead(self: *const ToUnicodeCMap, b: u8) bool {
        if (self.codespace_len > 0) {
            for (self.codespaces[0..self.codespace_len]) |cs| {
                if (cs.byte_len == 1 and b >= cs.lo and b <= cs.hi) return false;
            }
            for (self.codespaces[0..self.codespace_len]) |cs| {
                if (cs.byte_len == 2) {
                    const lo_hi: u8 = @intCast((cs.lo >> 8) & 0xFF);
                    const hi_hi: u8 = @intCast((cs.hi >> 8) & 0xFF);
                    if (b >= lo_hi and b <= hi_hi) return true;
                }
            }
            return false;
        }
        return self.code_bytes == 2;
    }

    pub fn matchCodeLen(self: *const ToUnicodeCMap, raw: []const u8) usize {
        if (raw.len == 0) return 0;
        for (self.codespaces[0..self.codespace_len]) |cs| {
            if (cs.byte_len == 1) {
                const v: u32 = raw[0];
                if (v >= cs.lo and v <= cs.hi) return 1;
            } else if (cs.byte_len == 2 and raw.len >= 2) {
                const v: u32 = (@as(u32, raw[0]) << 8) | raw[1];
                if (v >= cs.lo and v <= cs.hi) return 2;
            }
        }
        return if (self.code_bytes == 2 and raw.len >= 2) 2 else 1;
    }

    pub fn lookup(self: *const ToUnicodeCMap, code: u32) ?u21 {
        for (self.chars[0..self.char_len]) |c| {
            if (c.src == code) return c.dst;
        }
        for (self.ranges[0..self.range_len]) |r| {
            if (code >= r.lo and code <= r.hi) {
                const delta = code - r.lo;
                const cp = std.math.add(u32, r.dst_start, delta) catch continue;
                if (cp <= 0x10FFFF and !(cp >= 0xD800 and cp <= 0xDFFF)) return @intCast(cp);
            }
        }
        return null;
    }
};

fn hexTokenToUint(tok: lexer.Token) ?struct { val: u32, byte_len: u8 } {
    if (tok != .hex_string) return null;
    var buf: [4]u8 = @splat(0);
    const dec = lexer.decodeHexString(tok.hex_string, &buf) catch return null;
    if (dec.len == 0) return null;
    var v: u32 = 0;
    for (dec) |b| v = (v << 8) | b;
    return .{ .val = v, .byte_len = @intCast(dec.len) };
}

fn hexTokenToCodepoint(tok: lexer.Token) ?u21 {
    if (tok != .hex_string) return null;
    var buf: [4]u8 = @splat(0);
    const dec = lexer.decodeHexString(tok.hex_string, &buf) catch return null;
    if (dec.len == 2) {
        const cp = std.mem.readInt(u16, dec[0..2], .big);
        if (cp >= 0xD800 and cp <= 0xDFFF) return null;
        return cp;
    }
    if (dec.len == 1) return dec[0];
    if (dec.len == 4) {
        const hi = std.mem.readInt(u16, dec[0..2], .big);
        const lo = std.mem.readInt(u16, dec[2..4], .big);
        if (hi >= 0xD800 and hi <= 0xDBFF and lo >= 0xDC00 and lo <= 0xDFFF) {
            return 0x10000 + (@as(u21, hi - 0xD800) << 10) + (lo - 0xDC00);
        }
        if (hi >= 0xD800 and hi <= 0xDFFF) return null;
        return hi;
    }
    return null;
}

fn parseCodeSpace(lex: *lexer.Lexer, cmap: *ToUnicodeCMap) void {
    while (true) {
        const t1 = lex.nextToken() catch return;
        if (t1 == .eof or (t1 == .keyword and std.mem.eql(u8, t1.keyword, "endcodespacerange"))) return;
        const t2 = lex.nextToken() catch return;
        if (hexTokenToUint(t1)) |a| {
            if (hexTokenToUint(t2)) |b| {
                if (a.byte_len > cmap.code_bytes) cmap.code_bytes = a.byte_len;
                if (a.byte_len == b.byte_len and a.val <= b.val and cmap.codespace_len < cmap.codespaces.len) {
                    cmap.codespaces[cmap.codespace_len] = .{ .lo = a.val, .hi = b.val, .byte_len = a.byte_len };
                    cmap.codespace_len += 1;
                }
            }
        }
    }
}

fn parseBfChar(lex: *lexer.Lexer, cmap: *ToUnicodeCMap) void {
    while (true) {
        const t1 = lex.nextToken() catch return;
        if (t1 == .eof or (t1 == .keyword and std.mem.eql(u8, t1.keyword, "endbfchar"))) return;
        const t2 = lex.nextToken() catch return;
        const src = hexTokenToUint(t1) orelse continue;
        const dst = hexTokenToCodepoint(t2) orelse continue;
        if (src.byte_len > cmap.code_bytes) cmap.code_bytes = src.byte_len;
        if (cmap.char_len < cmap.chars.len) {
            cmap.chars[cmap.char_len] = .{ .src = src.val, .dst = dst };
            cmap.char_len += 1;
        }
    }
}

fn parseBfRange(lex: *lexer.Lexer, cmap: *ToUnicodeCMap) void {
    while (true) {
        const t1 = lex.nextToken() catch return;
        if (t1 == .eof or (t1 == .keyword and std.mem.eql(u8, t1.keyword, "endbfrange"))) return;
        const t2 = lex.nextToken() catch return;
        const t3 = lex.nextToken() catch return;
        const lo = hexTokenToUint(t1) orelse continue;
        const hi = hexTokenToUint(t2) orelse continue;
        if (lo.byte_len > cmap.code_bytes) cmap.code_bytes = lo.byte_len;
        if (t3 == .array_start) {
            var code = lo.val;
            while (true) {
                const elem = lex.nextToken() catch return;
                if (elem == .eof or elem == .array_end) break;
                if (hexTokenToCodepoint(elem)) |cp| {
                    if (cmap.char_len < cmap.chars.len) {
                        cmap.chars[cmap.char_len] = .{ .src = code, .dst = cp };
                        cmap.char_len += 1;
                    }
                }
                code = std.math.add(u32, code, 1) catch break;
            }
        } else if (hexTokenToCodepoint(t3)) |dst_start| {
            if (lo.val <= hi.val and cmap.range_len < cmap.ranges.len) {
                cmap.ranges[cmap.range_len] = .{ .lo = lo.val, .hi = hi.val, .dst_start = dst_start };
                cmap.range_len += 1;
            }
        }
    }
}

pub const CidWidthRange = struct {
    first: u32,
    last: u32,
    width: u16,
};

pub const PdfFont = struct {
    kind: FontKind = .type1,
    base_font: types.FixedBuf(64) = .{},
    standard_family: StandardFamily = .helvetica,
    encoding: BaseEncoding = .win_ansi,
    writing_mode: WritingMode = .horizontal,
    first_char: u16 = 0,
    last_char: u16 = 255,
    widths: [256]u16 = @splat(0),
    width_present: [256]bool = @splat(false),
    has_widths: bool = false,
    default_width: u16 = 600,
    cid_widths: [64]CidWidthRange = undefined,
    cid_width_len: usize = 0,
    differences: [256]u21 = @splat(0),
    has_to_unicode: bool = false,
    to_unicode: ToUnicodeCMap = .{},
    is_monospace: bool = false,

    pub fn reset(self: *PdfFont) void {
        self.kind = .type1;
        self.base_font.clear();
        self.standard_family = .helvetica;
        self.encoding = .win_ansi;
        self.writing_mode = .horizontal;
        self.first_char = 0;
        self.last_char = 255;
        @memset(&self.widths, 0);
        @memset(&self.width_present, false);
        self.has_widths = false;
        self.default_width = 600;
        self.cid_width_len = 0;
        @memset(&self.differences, 0);
        self.has_to_unicode = false;
        self.to_unicode.codespace_len = 0;
        self.to_unicode.char_len = 0;
        self.to_unicode.range_len = 0;
        self.to_unicode.code_bytes = 1;
        self.is_monospace = false;
    }

    /// Out-pointer font parser that initializes `*out` in place with minimal stack usage.
    pub fn parseInto(out: *PdfFont, doc: *const xref.Document, font_dict: []const u8, scratch: []u8) PdfError!void {
        out.reset();
        const work = types.scratchAfter(scratch, font_dict);
        if (try lexer.dictLookup(font_dict, "Subtype")) |sv| {
            if (sv.asName()) |n| {
                if (lexer.nameEql(n, "Type1")) out.kind = .type1 else if (lexer.nameEql(n, "TrueType")) out.kind = .truetype else if (lexer.nameEql(n, "Type0")) out.kind = .type0_cid else if (lexer.nameEql(n, "Type3")) out.kind = .type3 else if (lexer.nameEql(n, "CIDFontType0")) out.kind = .cid_type0 else if (lexer.nameEql(n, "CIDFontType2")) out.kind = .cid_type2;
            }
        }
        if (try lexer.dictLookup(font_dict, "BaseFont")) |bv| {
            if (bv.asName()) |n| {
                out.base_font.appendSlice(n[0..@min(n.len, 64)]) catch {};
                out.standard_family = detectStandardFamily(n);
                if (out.standard_family == .courier) {
                    out.is_monospace = true;
                    out.default_width = 600;
                }
            }
        }
        if (try lexer.dictLookup(font_dict, "FirstChar")) |fv| {
            if (fv.asU32()) |u| out.first_char = @intCast(@min(u, 255));
        }
        if (try lexer.dictLookup(font_dict, "LastChar")) |lv| {
            if (lv.asU32()) |u| out.last_char = @intCast(@min(u, 255));
        }
        if (try lexer.dictLookup(font_dict, "Widths")) |wv| {
            const res = try doc.resolve(wv, work);
            if (res.asArray()) |arr| {
                var it = lexer.ArrayIter.init(arr);
                var c: usize = out.first_char;
                while (try it.next()) |item| : (c += 1) {
                    if (c >= 256) break;
                    if (item.asU32()) |w| {
                        out.widths[c] = @intCast(@min(w, 4000));
                        out.width_present[c] = true;
                    }
                }
                out.has_widths = true;
            }
        }
        if (try lexer.dictLookup(font_dict, "Encoding")) |ev| {
            try parseEncoding(doc, ev, out, work);
        }
        // CIDFont descendant metrics (/DescendantFonts -> /DW, /W)
        if (out.kind == .type0_cid) {
            out.default_width = 1000;
            if (try lexer.dictLookup(font_dict, "DescendantFonts")) |dfv| {
                const df_res = try doc.resolve(dfv, work);
                if (df_res.asArray()) |arr| {
                    const df_work = types.scratchAfter(work, arr);
                    var it = lexer.ArrayIter.init(arr);
                    if (try it.next()) |first_df| {
                        const cid_obj = try doc.resolve(first_df, df_work);
                        if (cid_obj.asDict()) |cid_d| {
                            const cid_work = types.scratchAfter(df_work, cid_d);
                            if (try lexer.dictLookup(cid_d, "DW")) |dwv| {
                                if (dwv.asU32()) |dw| out.default_width = @intCast(@min(dw, 4000));
                            }
                            if (try lexer.dictLookup(cid_d, "W")) |wv| {
                                const wres = try doc.resolve(wv, cid_work);
                                if (wres.asArray()) |warr| parseCidWidths(warr, out);
                            }
                        }
                    }
                }
            }
        }
        // Decode /ToUnicode CMap last so reusing `scratch` cannot clobber `font_dict`
        // if `font_dict` itself was resolved from a compressed ObjStm inside `scratch`.
        if (try lexer.dictLookup(font_dict, "ToUnicode")) |tuv| {
            if (tuv.asRef()) |ref| {
                const obj = doc.resolveObjNoDecrypt(ref, work) catch .null_val;
                if (obj == .stream) {
                    const has_filter = (lexer.dictLookup(obj.stream.dict_bytes, "Filter") catch null) != null;
                    const cm_opt: ?[]const u8 = if (doc.sec == null and !has_filter)
                        obj.stream.raw_data
                    else if (scratch.len >= 64) blk: {
                        const stm_work = types.scratchAfter(scratch, obj.stream.raw_data);
                        if (stm_work.len >= 64) {
                            const half = stm_work.len / 2;
                            break :blk doc.decodeStreamBytes(
                                obj.stream,
                                ref.num,
                                ref.gen,
                                stm_work[0..half],
                                stm_work[half..],
                            ) catch null;
                        }
                        break :blk null;
                    } else null;
                    if (cm_opt) |cm_bytes| {
                        ToUnicodeCMap.parseInto(&out.to_unicode, cm_bytes);
                        out.has_to_unicode = true;
                    }
                }
            }
        }
    }

    pub fn parse(doc: *const xref.Document, font_dict: []const u8, scratch: []u8) PdfError!PdfFont {
        var f: PdfFont = undefined;
        try parseInto(&f, doc, font_dict, scratch);
        return f;
    }

    pub fn glyphWidth(self: *const PdfFont, code: u32) f32 {
        if (self.kind == .type0_cid or self.kind == .cid_type0 or self.kind == .cid_type2) {
            for (self.cid_widths[0..self.cid_width_len]) |r| {
                if (code >= r.first and code <= r.last) return @floatFromInt(r.width);
            }
            return @floatFromInt(self.default_width);
        }
        if (self.has_widths and code < 256 and self.width_present[code]) {
            return @floatFromInt(self.widths[code]);
        }
        if (self.is_monospace or self.standard_family == .courier) return 600.0;
        if (code < 128) return @floatFromInt(standardFamilyWidth(self.standard_family, @intCast(code)));
        return @floatFromInt(self.default_width);
    }

    pub const DecodedGlyph = struct {
        code: u32,
        cp: u21,
    };

    /// Returns true if the final byte of `chunk` starts an incomplete 2-byte code
    /// under this font's encoding / codespace table (used at 512B stream chunk splits).
    pub fn hasTrailingIncompleteCode(self: *const PdfFont, chunk: []const u8) bool {
        if (chunk.len == 0) return false;
        var pos: usize = 0;
        while (pos < chunk.len) {
            const rem = chunk[pos..];
            if (rem.len == 1) {
                if (self.has_to_unicode and self.to_unicode.codespace_len > 0) {
                    return self.to_unicode.isTwoByteLead(rem[0]);
                }
                if (self.encoding == .shift_jis) {
                    return isShiftJisLead(rem[0]);
                }
                if (self.encoding == .gbk) {
                    return rem[0] >= 0x81 and rem[0] <= 0xFE;
                }
                if (self.kind == .type0_cid or
                    self.encoding == .identity_h or self.encoding == .identity_v or
                    self.encoding == .cjk_utf16_h or self.encoding == .cjk_utf16_v or
                    (self.has_to_unicode and self.to_unicode.code_bytes == 2))
                {
                    return true;
                }
                return false;
            }
            const step = self.codeStep(rem);
            pos += step;
        }
        return false;
    }

    fn codeStep(self: *const PdfFont, rem: []const u8) usize {
        if (self.has_to_unicode and self.to_unicode.codespace_len > 0) {
            return self.to_unicode.matchCodeLen(rem);
        }
        if (self.encoding == .shift_jis) {
            if (isShiftJisLead(rem[0]) and rem.len >= 2) return 2;
            return 1;
        }
        if (self.encoding == .gbk) {
            if (rem[0] >= 0x81 and rem[0] <= 0xFE and rem.len >= 2) return 2;
            return 1;
        }
        if ((self.kind == .type0_cid or
            self.encoding == .identity_h or self.encoding == .identity_v or
            self.encoding == .cjk_utf16_h or self.encoding == .cjk_utf16_v or
            (self.has_to_unicode and self.to_unicode.code_bytes == 2)) and rem.len >= 2)
        {
            return 2;
        }
        return 1;
    }

    /// Consumes the next character code from `raw[pos.*..]`, supporting mixed
    /// 1-byte / 2-byte codespace ranges, Shift-JIS/GBK, CID/UTF-16, and simple 1-byte fonts.
    pub fn nextGlyph(self: *const PdfFont, raw: []const u8, pos: *usize) ?DecodedGlyph {
        if (pos.* >= raw.len) return null;
        const rem = raw[pos.*..];
        const step = self.codeStep(rem);
        const code: u32 = if (step == 2)
            (@as(u32, rem[0]) << 8) | rem[1]
        else
            rem[0];
        pos.* += step;
        return .{ .code = code, .cp = self.codeToUnicode(code) };
    }

    pub fn decodeText(self: *const PdfFont, raw: []const u8, out_utf8: []u8) PdfError![]u8 {
        var i: usize = 0;
        var w: usize = 0;
        while (self.nextGlyph(raw, &i)) |g| {
            if (g.cp == 0) continue;
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(g.cp, &enc) catch continue;
            if (n > out_utf8.len - w) break;
            @memcpy(out_utf8[w .. w + n], enc[0..n]);
            w += n;
        }
        return out_utf8[0..w];
    }

    pub fn codeToUnicode(self: *const PdfFont, code: u32) u21 {
        if (self.has_to_unicode) {
            if (self.to_unicode.lookup(code)) |cp| return cp;
        }
        if (self.encoding == .shift_jis) {
            return shiftJisToUnicode(code);
        }
        if (self.encoding == .gbk) {
            return gbkToUnicode(code);
        }
        if (self.encoding == .cjk_utf16_h or self.encoding == .cjk_utf16_v or
            self.encoding == .identity_h or self.encoding == .identity_v)
        {
            if (code <= 0x10FFFF and !(code >= 0xD800 and code <= 0xDFFF)) return @intCast(code);
            return 0xFFFD;
        }
        if (code < 256) {
            if (self.differences[code] != 0) return self.differences[code];
            return switch (self.encoding) {
                .win_ansi => winAnsiToUnicode(@intCast(code)),
                .mac_roman => macRomanToUnicode(@intCast(code)),
                .pdf_doc => pages.pdfDocToUnicode(@intCast(code)),
                else => @intCast(code),
            };
        }
        return 0xFFFD;
    }
};

fn parseEncoding(doc: *const xref.Document, ev: lexer.Value, f: *PdfFont, scratch: []u8) PdfError!void {
    const res = try doc.resolve(ev, scratch);
    if (res.asName()) |n| {
        applyEncodingName(n, f);
    } else if (res.asDict()) |d| {
        const d_work = types.scratchAfter(scratch, d);
        if (try lexer.dictLookup(d, "BaseEncoding")) |bv| {
            if (bv.asName()) |bn| applyEncodingName(bn, f);
        }
        if (try lexer.dictLookup(d, "Differences")) |dv| {
            const dres = try doc.resolve(dv, d_work);
            if (dres.asArray()) |arr| {
                var it = lexer.ArrayIter.init(arr);
                var code: usize = 0;
                while (try it.next()) |elem| {
                    if (elem.asU32()) |c| {
                        code = c;
                    } else if (elem.asName()) |gname| {
                        if (code < 256) f.differences[code] = glyphNameToUnicode(gname);
                        code +|= 1;
                    }
                }
            }
        }
    }
}

fn applyEncodingName(n: []const u8, f: *PdfFont) void {
    if (lexer.nameEql(n, "WinAnsiEncoding")) {
        f.encoding = .win_ansi;
    } else if (lexer.nameEql(n, "MacRomanEncoding")) {
        f.encoding = .mac_roman;
    } else if (lexer.nameEql(n, "PDFDocEncoding")) {
        f.encoding = .pdf_doc;
    } else if (lexer.nameEql(n, "Identity-H")) {
        f.encoding = .identity_h;
        f.writing_mode = .horizontal;
    } else if (lexer.nameEql(n, "Identity-V")) {
        f.encoding = .identity_v;
        f.writing_mode = .vertical;
    } else if (std.mem.indexOf(u8, n, "RKSJ") != null) {
        f.encoding = .shift_jis;
        f.writing_mode = if (std.mem.endsWith(u8, n, "-V")) .vertical else .horizontal;
    } else if (std.mem.indexOf(u8, n, "GBK") != null or std.mem.indexOf(u8, n, "GB-EUC") != null) {
        f.encoding = .gbk;
        f.writing_mode = if (std.mem.endsWith(u8, n, "-V")) .vertical else .horizontal;
    } else if (std.mem.indexOf(u8, n, "UTF16-V") != null or std.mem.endsWith(u8, n, "-V")) {
        f.encoding = .cjk_utf16_v;
        f.writing_mode = .vertical;
    } else if (std.mem.indexOf(u8, n, "UTF16-H") != null or std.mem.indexOf(u8, n, "UniJIS") != null or
        std.mem.indexOf(u8, n, "UniGB") != null or std.mem.indexOf(u8, n, "UniCNS") != null or
        std.mem.indexOf(u8, n, "UniKS") != null)
    {
        f.encoding = .cjk_utf16_h;
        f.writing_mode = .horizontal;
    }
}

fn detectStandardFamily(name: []const u8) StandardFamily {
    if (std.mem.indexOf(u8, name, "Courier") != null or std.mem.indexOf(u8, name, "Mono") != null) {
        return .courier;
    }
    const is_bold = std.mem.indexOf(u8, name, "Bold") != null;
    if (std.mem.indexOf(u8, name, "Times") != null or std.mem.indexOf(u8, name, "Serif") != null) {
        return if (is_bold) .times_bold else .times_roman;
    }
    return if (is_bold) .helvetica_bold else .helvetica;
}

fn isShiftJisLead(b: u8) bool {
    return (b >= 0x81 and b <= 0x9F) or (b >= 0xE0 and b <= 0xFC);
}

pub fn shiftJisToUnicode(code: u32) u21 {
    if (code < 0x80) {
        return switch (code) {
            0x5C => 0x00A5, // Yen sign in JIS X 0201 (or ASCII backslash)
            0x7E => 0x203E,
            else => @intCast(code),
        };
    }
    if (code >= 0xA1 and code <= 0xDF) {
        return @intCast(0xFF61 + (code - 0xA1)); // Halfwidth Katakana
    }
    if (code <= 0xFFFF) {
        // Common JIS X 0208 non-kanji rows (punctuation, fullwidth ASCII, Hiragana, Katakana)
        if (code == 0x8140) return 0x3000; // Ideographic space
        if (code == 0x8141) return 0x3001; // 、
        if (code == 0x8142) return 0x3002; // 。
        if (code == 0x8145) return 0x30FB; // ・
        if (code == 0x815B) return 0x30FC; // ー
        if (code == 0x8175) return 0x300C; // 「
        if (code == 0x8176) return 0x300D; // 」
        if (code == 0x8177) return 0x300E; // 『
        if (code == 0x8178) return 0x300F; // 』
        if (code >= 0x824F and code <= 0x8258) return @intCast(0xFF10 + (code - 0x824F)); // Fullwidth 0-9
        if (code >= 0x8260 and code <= 0x8279) return @intCast(0xFF21 + (code - 0x8260)); // Fullwidth A-Z
        if (code >= 0x8281 and code <= 0x829A) return @intCast(0xFF41 + (code - 0x8281)); // Fullwidth a-z
        if (code >= 0x829F and code <= 0x82F1) return @intCast(0x3041 + (code - 0x829F)); // Hiragana ぁ..ん
        if (code >= 0x8340 and code <= 0x837E) return @intCast(0x30A1 + (code - 0x8340)); // Katakana ァ..ミ
        if (code >= 0x8380 and code <= 0x8396) return @intCast(0x30E0 + (code - 0x8380)); // Katakana ム..ヶ
    }
    return 0xFFFD;
}

pub fn gbkToUnicode(code: u32) u21 {
    if (code < 0x80) return @intCast(code);
    if (code == 0xA1A1) return 0x3000;
    if (code == 0xA1A2) return 0x3001;
    if (code == 0xA1A3) return 0x3002;
    if (code >= 0xA3B0 and code <= 0xA3B9) return @intCast(0xFF10 + (code - 0xA3B0));
    if (code >= 0xA3C1 and code <= 0xA3DA) return @intCast(0xFF21 + (code - 0xA3C1));
    if (code >= 0xA3E1 and code <= 0xA3FA) return @intCast(0xFF41 + (code - 0xA3E1));
    if (code >= 0xA4A1 and code <= 0xA4F3) return @intCast(0x3041 + (code - 0xA4A1)); // Hiragana
    if (code >= 0xA5A1 and code <= 0xA5F6) return @intCast(0x30A1 + (code - 0xA5A1)); // Katakana
    return 0xFFFD;
}

fn parseCidWidths(arr_bytes: []const u8, f: *PdfFont) void {
    var it = lexer.ArrayIter.init(arr_bytes);
    while (it.next() catch null) |first_v| {
        const c1 = first_v.asU32() orelse break;
        const second = (it.next() catch null) orelse break;
        if (second.asArray()) |w_arr| {
            var wit = lexer.ArrayIter.init(w_arr);
            var cid = c1;
            while (wit.next() catch null) |wv| {
                const w = wv.asU32() orelse {
                    cid = std.math.add(u32, cid, 1) catch break;
                    continue;
                };
                if (f.cid_width_len < f.cid_widths.len) {
                    f.cid_widths[f.cid_width_len] = .{ .first = cid, .last = cid, .width = @intCast(@min(w, 4000)) };
                    f.cid_width_len += 1;
                }
                cid = std.math.add(u32, cid, 1) catch break;
            }
        } else if (second.asU32()) |c2| {
            const wv = (it.next() catch null) orelse break;
            const w = wv.asU32() orelse continue;
            if (f.cid_width_len < f.cid_widths.len) {
                f.cid_widths[f.cid_width_len] = .{ .first = c1, .last = c2, .width = @intCast(@min(w, 4000)) };
                f.cid_width_len += 1;
            }
        }
    }
}

pub fn winAnsiToUnicode(b: u8) u21 {
    if (b < 0x80 or b >= 0xA0) return b;
    return switch (b) {
        0x80 => 0x20AC,
        0x82 => 0x201A,
        0x83 => 0x0192,
        0x84 => 0x201E,
        0x85 => 0x2026,
        0x86 => 0x2020,
        0x87 => 0x2021,
        0x88 => 0x02C6,
        0x89 => 0x2030,
        0x8A => 0x0160,
        0x8B => 0x2039,
        0x8C => 0x0152,
        0x8E => 0x017D,
        0x91 => 0x2018,
        0x92 => 0x2019,
        0x93 => 0x201C,
        0x94 => 0x201D,
        0x95 => 0x2022,
        0x96 => 0x2013,
        0x97 => 0x2014,
        0x98 => 0x02DC,
        0x99 => 0x2122,
        0x9A => 0x0161,
        0x9B => 0x203A,
        0x9C => 0x0153,
        0x9E => 0x017E,
        0x9F => 0x0178,
        else => b,
    };
}

/// Complete 128-entry MacRoman high-byte (`0x80..0xFF`) to Unicode table.
const mac_roman_high = [128]u21{
    0x00C4, 0x00C5, 0x00C7, 0x00C9, 0x00D1, 0x00D6, 0x00DC, 0x00E1, // 80-87
    0x00E0, 0x00E2, 0x00E4, 0x00E3, 0x00E5, 0x00E7, 0x00E9, 0x00E8, // 88-8F
    0x00EA, 0x00EB, 0x00ED, 0x00EC, 0x00EE, 0x00EF, 0x00F1, 0x00F3, // 90-97
    0x00F2, 0x00F4, 0x00F6, 0x00F5, 0x00FA, 0x00F9, 0x00FB, 0x00FC, // 98-9F
    0x2020, 0x00B0, 0x00A2, 0x00A3, 0x00A7, 0x2022, 0x00B6, 0x00DF, // A0-A7
    0x00AE, 0x00A9, 0x2122, 0x00B4, 0x00A8, 0x2260, 0x00C6, 0x00D8, // A8-AF
    0x221E, 0x00B1, 0x2264, 0x2265, 0x00A5, 0x00B5, 0x2202, 0x2211, // B0-B7
    0x220F, 0x03C0, 0x222B, 0x00AA, 0x00BA, 0x03A9, 0x00E6, 0x00F8, // B8-BF
    0x00BF, 0x00A1, 0x00AC, 0x221A, 0x0192, 0x2248, 0x2206, 0x00AB, // C0-C7
    0x00BB, 0x2026, 0x00A0, 0x00C0, 0x00C3, 0x00D5, 0x0152, 0x0153, // C8-CF
    0x2013, 0x2014, 0x201C, 0x201D, 0x2018, 0x2019, 0x00F7, 0x25CA, // D0-D7
    0x00FF, 0x0178, 0x2044, 0x20AC, 0x2039, 0x203A, 0xFB01, 0xFB02, // D8-DF
    0x2021, 0x00B7, 0x201A, 0x201E, 0x2030, 0x00C2, 0x00CA, 0x00C1, // E0-E7
    0x00CB, 0x00C8, 0x00CD, 0x00CE, 0x00CF, 0x00CC, 0x00D3, 0x00D4, // E8-EF
    0xF8FF, 0x00D2, 0x00DA, 0x00DB, 0x00D9, 0x0131, 0x02C6, 0x02DC, // F0-F7
    0x00AF, 0x02D8, 0x02D9, 0x02DA, 0x00B8, 0x02DD, 0x02DB, 0x02C7, // F8-FF
};

pub fn macRomanToUnicode(b: u8) u21 {
    if (b < 0x80) return b;
    return mac_roman_high[b - 0x80];
}

const AglEntry = struct { name: []const u8, cp: u21 };

const agl_table = [_]AglEntry{
    .{ .name = "space", .cp = ' ' },
    .{ .name = "exclam", .cp = '!' },
    .{ .name = "quotedbl", .cp = '"' },
    .{ .name = "numbersign", .cp = '#' },
    .{ .name = "dollar", .cp = '$' },
    .{ .name = "percent", .cp = '%' },
    .{ .name = "ampersand", .cp = '&' },
    .{ .name = "quotesingle", .cp = '\'' },
    .{ .name = "parenleft", .cp = '(' },
    .{ .name = "parenright", .cp = ')' },
    .{ .name = "asterisk", .cp = '*' },
    .{ .name = "plus", .cp = '+' },
    .{ .name = "comma", .cp = ',' },
    .{ .name = "hyphen", .cp = '-' },
    .{ .name = "period", .cp = '.' },
    .{ .name = "slash", .cp = '/' },
    .{ .name = "zero", .cp = '0' },
    .{ .name = "one", .cp = '1' },
    .{ .name = "two", .cp = '2' },
    .{ .name = "three", .cp = '3' },
    .{ .name = "four", .cp = '4' },
    .{ .name = "five", .cp = '5' },
    .{ .name = "six", .cp = '6' },
    .{ .name = "seven", .cp = '7' },
    .{ .name = "eight", .cp = '8' },
    .{ .name = "nine", .cp = '9' },
    .{ .name = "colon", .cp = ':' },
    .{ .name = "semicolon", .cp = ';' },
    .{ .name = "less", .cp = '<' },
    .{ .name = "equal", .cp = '=' },
    .{ .name = "greater", .cp = '>' },
    .{ .name = "question", .cp = '?' },
    .{ .name = "at", .cp = '@' },
    .{ .name = "bracketleft", .cp = '[' },
    .{ .name = "backslash", .cp = '\\' },
    .{ .name = "bracketright", .cp = ']' },
    .{ .name = "asciicircum", .cp = '^' },
    .{ .name = "underscore", .cp = '_' },
    .{ .name = "grave", .cp = '`' },
    .{ .name = "braceleft", .cp = '{' },
    .{ .name = "bar", .cp = '|' },
    .{ .name = "braceright", .cp = '}' },
    .{ .name = "asciitilde", .cp = '~' },
    .{ .name = "minus", .cp = 0x2212 },
    .{ .name = "endash", .cp = 0x2013 },
    .{ .name = "emdash", .cp = 0x2014 },
    .{ .name = "bullet", .cp = 0x2022 },
    .{ .name = "ellipsis", .cp = 0x2026 },
    .{ .name = "dagger", .cp = 0x2020 },
    .{ .name = "daggerdbl", .cp = 0x2021 },
    .{ .name = "trademark", .cp = 0x2122 },
    .{ .name = "copyright", .cp = 0x00A9 },
    .{ .name = "registered", .cp = 0x00AE },
    .{ .name = "degree", .cp = 0x00B0 },
    .{ .name = "plusminus", .cp = 0x00B1 },
    .{ .name = "multiply", .cp = 0x00D7 },
    .{ .name = "divide", .cp = 0x00F7 },
    .{ .name = "section", .cp = 0x00A7 },
    .{ .name = "paragraph", .cp = 0x00B6 },
    .{ .name = "sterling", .cp = 0x00A3 },
    .{ .name = "yen", .cp = 0x00A5 },
    .{ .name = "cent", .cp = 0x00A2 },
    .{ .name = "fi", .cp = 0xFB01 },
    .{ .name = "fl", .cp = 0xFB02 },
    .{ .name = "Euro", .cp = 0x20AC },
    .{ .name = "quoteleft", .cp = 0x2018 },
    .{ .name = "quoteright", .cp = 0x2019 },
    .{ .name = "quotesinglbase", .cp = 0x201A },
    .{ .name = "quotedblleft", .cp = 0x201C },
    .{ .name = "quotedblright", .cp = 0x201D },
    .{ .name = "quotedblbase", .cp = 0x201E },
    .{ .name = "guilsinglleft", .cp = 0x2039 },
    .{ .name = "guilsinglright", .cp = 0x203A },
    .{ .name = "guillemotleft", .cp = 0x00AB },
    .{ .name = "guillemotright", .cp = 0x00BB },
    .{ .name = "Agrave", .cp = 0x00C0 },
    .{ .name = "Aacute", .cp = 0x00C1 },
    .{ .name = "Acircumflex", .cp = 0x00C2 },
    .{ .name = "Atilde", .cp = 0x00C3 },
    .{ .name = "Adieresis", .cp = 0x00C4 },
    .{ .name = "Aring", .cp = 0x00C5 },
    .{ .name = "AE", .cp = 0x00C6 },
    .{ .name = "Ccedilla", .cp = 0x00C7 },
    .{ .name = "Egrave", .cp = 0x00C8 },
    .{ .name = "Eacute", .cp = 0x00C9 },
    .{ .name = "Ecircumflex", .cp = 0x00CA },
    .{ .name = "Edieresis", .cp = 0x00CB },
    .{ .name = "Igrave", .cp = 0x00CC },
    .{ .name = "Iacute", .cp = 0x00CD },
    .{ .name = "Icircumflex", .cp = 0x00CE },
    .{ .name = "Idieresis", .cp = 0x00CF },
    .{ .name = "Ntilde", .cp = 0x00D1 },
    .{ .name = "Ograve", .cp = 0x00D2 },
    .{ .name = "Oacute", .cp = 0x00D3 },
    .{ .name = "Ocircumflex", .cp = 0x00D4 },
    .{ .name = "Otilde", .cp = 0x00D5 },
    .{ .name = "Odieresis", .cp = 0x00D6 },
    .{ .name = "Oslash", .cp = 0x00D8 },
    .{ .name = "Ugrave", .cp = 0x00D9 },
    .{ .name = "Uacute", .cp = 0x00DA },
    .{ .name = "Ucircumflex", .cp = 0x00DB },
    .{ .name = "Udieresis", .cp = 0x00DC },
    .{ .name = "Yacute", .cp = 0x00DD },
    .{ .name = "germandbls", .cp = 0x00DF },
    .{ .name = "agrave", .cp = 0x00E0 },
    .{ .name = "aacute", .cp = 0x00E1 },
    .{ .name = "acircumflex", .cp = 0x00E2 },
    .{ .name = "atilde", .cp = 0x00E3 },
    .{ .name = "adieresis", .cp = 0x00E4 },
    .{ .name = "aring", .cp = 0x00E5 },
    .{ .name = "ae", .cp = 0x00E6 },
    .{ .name = "ccedilla", .cp = 0x00E7 },
    .{ .name = "egrave", .cp = 0x00E8 },
    .{ .name = "eacute", .cp = 0x00E9 },
    .{ .name = "ecircumflex", .cp = 0x00EA },
    .{ .name = "edieresis", .cp = 0x00EB },
    .{ .name = "igrave", .cp = 0x00EC },
    .{ .name = "iacute", .cp = 0x00ED },
    .{ .name = "icircumflex", .cp = 0x00EE },
    .{ .name = "idieresis", .cp = 0x00EF },
    .{ .name = "ntilde", .cp = 0x00F1 },
    .{ .name = "ograve", .cp = 0x00F2 },
    .{ .name = "oacute", .cp = 0x00F3 },
    .{ .name = "ocircumflex", .cp = 0x00F4 },
    .{ .name = "otilde", .cp = 0x00F5 },
    .{ .name = "odieresis", .cp = 0x00F6 },
    .{ .name = "oslash", .cp = 0x00F8 },
    .{ .name = "ugrave", .cp = 0x00F9 },
    .{ .name = "uacute", .cp = 0x00FA },
    .{ .name = "ucircumflex", .cp = 0x00FB },
    .{ .name = "udieresis", .cp = 0x00FC },
    .{ .name = "yacute", .cp = 0x00FD },
    .{ .name = "ydieresis", .cp = 0x00FF },
    .{ .name = "OE", .cp = 0x0152 },
    .{ .name = "oe", .cp = 0x0153 },
    .{ .name = "Scaron", .cp = 0x0160 },
    .{ .name = "scaron", .cp = 0x0161 },
    .{ .name = "Ydieresis", .cp = 0x0178 },
    .{ .name = "Zcaron", .cp = 0x017D },
    .{ .name = "zcaron", .cp = 0x017E },
    .{ .name = "Lslash", .cp = 0x0141 },
    .{ .name = "lslash", .cp = 0x0142 },
};

pub fn glyphNameToUnicode(name: []const u8) u21 {
    if (name.len == 1) return name[0];
    if (std.mem.startsWith(u8, name, "uni") and name.len == 7) {
        if (std.fmt.parseInt(u21, name[3..7], 16)) |cp| {
            if (!(cp >= 0xD800 and cp <= 0xDFFF)) return cp;
        } else |_| {}
    }
    if (name.len >= 5 and name.len <= 7 and name[0] == 'u') {
        if (std.fmt.parseInt(u21, name[1..], 16)) |cp| {
            if (cp <= 0x10FFFF and !(cp >= 0xD800 and cp <= 0xDFFF)) return cp;
        } else |_| {}
    }
    // Adobe Cyrillic afii10017..afii10097 (А..Я, а..я, Ё/ё)
    if (std.mem.startsWith(u8, name, "afii") and name.len == 9) {
        if (std.fmt.parseInt(u32, name[4..9], 10)) |code| {
            if (code >= 10017 and code <= 10048) return @intCast(0x0410 + (code - 10017)); // А..Я
            if (code >= 10065 and code <= 10096) return @intCast(0x0430 + (code - 10065)); // а..я
            if (code == 10023) return 0x0401; // Ё
            if (code == 10071) return 0x0451; // ё
        } else |_| {}
    }
    for (agl_table) |e| {
        if (std.mem.eql(u8, name, e.name)) return e.cp;
    }
    return '?';
}

/// Accurate Adobe AFM Standard-14 width tables (1/1000 em) for printable ASCII `0x20..0x7E`.
const helvetica_widths = [95]u16{
    278, 278, 355, 556, 556, 889, 667, 191, 333, 333, 389, 584, 278, 333, 278, 278, // ' '..'/'
    556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 278, 278, 584, 584, 584, 556, // '0'..'?'
    1015, 667, 667, 722, 722, 667, 611, 778, 722, 278, 500, 667, 556, 833, 722, 778, // '@'..'O'
    667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 278, 278, 278, 469, 556, // 'P'..'_'
    333, 556, 556, 500, 556, 556, 278, 556, 556, 222, 222, 500, 222, 833, 556, 556, // '`'..'o'
    556, 556, 333, 500, 278, 556, 500, 722, 500, 500, 500, 334, 260, 334, 584, // 'p'..'~'
};

const helvetica_bold_widths = [95]u16{
    278, 333, 474, 556, 556, 889, 722, 238, 333, 333, 389, 584, 278, 333, 278, 278,
    556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 333, 333, 584, 584, 584, 611,
    975, 722, 722, 722, 722, 667, 611, 778, 722, 278, 556, 722, 611, 833, 722, 778,
    667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 333, 278, 333, 584, 556,
    333, 556, 611, 556, 611, 556, 333, 611, 611, 278, 278, 556, 278, 889, 611, 611,
    611, 611, 389, 556, 333, 611, 556, 778, 556, 556, 500, 389, 280, 389, 584,
};

const times_roman_widths = [95]u16{
    250, 333, 408, 500, 500, 833, 778, 180, 333, 333, 500, 564, 250, 333, 250, 278,
    500, 500, 500, 500, 500, 500, 500, 500, 500, 500, 278, 278, 564, 564, 564, 444,
    921, 722, 667, 667, 722, 611, 556, 722, 722, 333, 389, 722, 611, 889, 722, 722,
    556, 722, 667, 556, 611, 722, 722, 944, 722, 722, 611, 333, 278, 333, 469, 500,
    333, 444, 500, 444, 500, 444, 333, 500, 500, 278, 278, 500, 278, 778, 500, 500,
    500, 500, 333, 389, 278, 500, 500, 722, 500, 500, 444, 480, 200, 480, 541,
};

const times_bold_widths = [95]u16{
    250, 333, 555, 500, 500, 1000, 833, 278,  333, 333, 500, 570, 250, 333, 250, 278,
    500, 500, 500, 500, 500, 500,  500, 500,  500, 500, 333, 333, 570, 570, 570, 500,
    930, 722, 667, 722, 722, 667,  611, 778,  778, 389, 500, 778, 667, 944, 722, 778,
    611, 778, 722, 556, 667, 722,  722, 1000, 722, 722, 667, 333, 278, 333, 581, 500,
    333, 500, 556, 444, 556, 444,  333, 500,  556, 278, 333, 556, 278, 833, 556, 500,
    556, 556, 444, 389, 333, 556,  500, 722,  500, 500, 444, 394, 220, 394, 520,
};

pub fn standardFamilyWidth(fam: StandardFamily, ch: u8) u16 {
    if (fam == .courier) return 600;
    if (ch < 0x20 or ch > 0x7E) return 556;
    const idx = ch - 0x20;
    return switch (fam) {
        .helvetica => helvetica_widths[idx],
        .helvetica_bold => helvetica_bold_widths[idx],
        .times_roman => times_roman_widths[idx],
        .times_bold => times_bold_widths[idx],
        .courier => 600,
    };
}

pub fn standardHelveticaWidth(ch: u8) u16 {
    return standardFamilyWidth(.helvetica, ch);
}
