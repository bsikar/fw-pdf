//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap PDF 1.7 / 2.0 cross-reference table, PDF 1.5 XRef stream,
//! compressed `ObjStm`, and incremental update chain loader.

const std = @import("std");
const types = @import("types.zig");
const lexer = @import("lexer.zig");
const filters = @import("filters.zig");
const security = @import("security.zig");

const PdfError = types.PdfError;

pub const EntryKind = enum(u2) {
    free = 0,
    in_use = 1,
    compressed = 2,
};

pub const XrefEntry = struct {
    obj_num: u32 = 0,
    kind: EntryKind = .free,
    offset_or_stm: u64 = 0,
    gen_or_index: u16 = 0,
};

pub const PdfVersion = struct {
    major: u8 = 1,
    minor: u8 = 7,
};

pub const DefaultXrefStorage = [1024]XrefEntry;

pub const Document = struct {
    data: []const u8,
    version: PdfVersion = .{},
    entries: []XrefEntry,
    entry_count: usize = 0,
    root_ref: ?lexer.ObjRef = null,
    info_ref: ?lexer.ObjRef = null,
    encrypt_ref: ?lexer.ObjRef = null,
    encrypt_dict: ?[]const u8 = null,
    file_id: [64]u8 = @splat(0),
    file_id_len: usize = 0,
    update_count: u8 = 0,
    sec: ?security.SecurityHandler = null,

    pub fn open(data: []const u8, entries_buf: []XrefEntry, scratch: []u8) PdfError!Document {
        const version = try parseHeader(data);
        var doc = Document{
            .data = data,
            .version = version,
            .entries = entries_buf,
        };

        const start_xref = try findStartXref(data);
        var visited: [32]u64 = undefined;
        var visited_cnt: usize = 0;

        var loader = XrefLoader{ .doc = &doc };
        var cur_off: ?u64 = start_xref;
        while (cur_off) |off| {
            if (visited_cnt >= visited.len) return PdfError.CycleDetected;
            for (visited[0..visited_cnt]) |prev| {
                if (prev == off) return PdfError.CycleDetected;
            }
            visited[visited_cnt] = off;
            visited_cnt += 1;
            doc.update_count = @intCast(visited_cnt);
            cur_off = try doc.loadXrefAt(&loader, off, scratch);
        }

        if (doc.root_ref == null) return PdfError.InvalidXref;

        // Initialize security handler if /Encrypt is present (try empty user password).
        if (doc.encrypt_ref) |eref| {
            const eval = try doc.resolveObjNoDecrypt(eref, scratch);
            if (eval.asDict()) |ed| doc.encrypt_dict = ed;
        }
        if (doc.encrypt_dict) |ed| {
            var handler = try security.SecurityHandler.parseEncryptDict(ed, doc.file_id[0..doc.file_id_len]);
            handler.authenticateUser("") catch |err| if (err != PdfError.InvalidPassword) return err;
            doc.sec = handler;
        }
        return doc;
    }

    pub fn authenticate(self: *Document, password: []const u8) PdfError!void {
        if (self.sec) |*handler| {
            try handler.authenticateUser(password);
        }
    }

    pub fn isEncrypted(self: *const Document) bool {
        return self.sec != null;
    }

    pub fn isAuthenticated(self: *const Document) bool {
        if (self.sec) |h| return h.authenticated;
        return true;
    }

    pub fn findEntry(self: *const Document, obj_num: u32) ?XrefEntry {
        return findInSorted(self.entries[0..self.entry_count], obj_num);
    }

    fn loadXrefAt(self: *Document, loader: *XrefLoader, offset: u64, scratch: []u8) PdfError!?u64 {
        if (offset >= self.data.len) return PdfError.InvalidXref;
        var lex = lexer.Lexer.initAt(self.data, @intCast(offset));
        lex.skipWhitespaceAndComments();
        if (lex.pos >= self.data.len) return PdfError.InvalidXref;

        if (lex.pos + 4 <= self.data.len and std.mem.eql(u8, self.data[lex.pos .. lex.pos + 4], "xref")) {
            return self.loadClassicXref(loader, &lex, scratch);
        }
        return self.loadXrefStream(loader, @intCast(offset), scratch);
    }

    fn loadClassicXref(self: *Document, loader: *XrefLoader, lex: *lexer.Lexer, scratch: []u8) PdfError!?u64 {
        const kw = try lex.nextToken();
        if (kw != .keyword or !std.mem.eql(u8, kw.keyword, "xref")) return PdfError.InvalidXref;

        while (true) {
            lex.skipWhitespaceAndComments();
            if (lex.pos >= self.data.len) return PdfError.InvalidXref;
            if (lex.pos + 7 <= self.data.len and std.mem.eql(u8, self.data[lex.pos .. lex.pos + 7], "trailer")) {
                break;
            }
            const first_tok = try lex.nextToken();
            const cnt_tok = try lex.nextToken();
            const first_num = switch (first_tok) {
                .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @as(u32, @intCast(n)) else return PdfError.InvalidXref,
                else => return PdfError.InvalidXref,
            };
            const count = switch (cnt_tok) {
                .integer => |n| if (n >= 0 and n <= 1_000_000) @as(u32, @intCast(n)) else return PdfError.InvalidXref,
                else => return PdfError.InvalidXref,
            };

            var i: u32 = 0;
            while (i < count) : (i += 1) {
                const off_tok = try lex.nextToken();
                const gen_tok = try lex.nextToken();
                const flag_tok = try lex.nextToken();
                const ent_off: u64 = switch (off_tok) {
                    .integer => |v| if (v >= 0) @intCast(v) else return PdfError.InvalidXref,
                    else => return PdfError.InvalidXref,
                };
                const ent_gen: u16 = switch (gen_tok) {
                    .integer => |v| if (v >= 0 and v <= 65535) @intCast(v) else return PdfError.InvalidXref,
                    else => return PdfError.InvalidXref,
                };
                const kind: EntryKind = switch (flag_tok) {
                    .keyword => |k| if (std.mem.eql(u8, k, "n"))
                        .in_use
                    else if (std.mem.eql(u8, k, "f"))
                        .free
                    else
                        return PdfError.InvalidXref,
                    else => return PdfError.InvalidXref,
                };
                const obj_num = std.math.add(u32, first_num, i) catch return PdfError.InvalidXref;
                try loader.insert(.{
                    .obj_num = obj_num,
                    .kind = kind,
                    .offset_or_stm = ent_off,
                    .gen_or_index = ent_gen,
                });
            }
        }
        loader.commit();

        const tr_kw = try lex.nextToken();
        if (tr_kw != .keyword or !std.mem.eql(u8, tr_kw.keyword, "trailer")) return PdfError.InvalidXref;
        const tr_val = try lex.parseValue(0);
        const tr_dict = tr_val.asDict() orelse return PdfError.InvalidXref;
        try self.applyTrailerDict(tr_dict);

        // Hybrid-reference file: also load /XRefStm if present.
        if (try lexer.dictLookup(tr_dict, "XRefStm")) |xsv| {
            if (xsv.asInt()) |xoff| {
                if (xoff >= 0 and @as(u64, @intCast(xoff)) < self.data.len) {
                    _ = try self.loadXrefStream(loader, @intCast(xoff), scratch);
                }
            }
        }

        if (try lexer.dictLookup(tr_dict, "Prev")) |pv| {
            if (pv.asInt()) |poff| {
                if (poff >= 0) return @intCast(poff);
            }
        }
        return null;
    }

    fn loadXrefStream(self: *Document, loader: *XrefLoader, offset: usize, scratch: []u8) PdfError!?u64 {
        const obj = try lexer.parseIndirectObject(self.data, offset);
        const stm = switch (obj.value) {
            .stream => |s| s,
            else => return PdfError.InvalidXref,
        };
        const type_val = (try lexer.dictLookup(stm.dict_bytes, "Type")) orelse return PdfError.InvalidXref;
        const type_name = type_val.asName() orelse return PdfError.InvalidXref;
        if (!lexer.nameEql(type_name, "XRef")) return PdfError.InvalidXref;

        try self.applyTrailerDict(stm.dict_bytes);

        const size_val = (try lexer.dictLookup(stm.dict_bytes, "Size")) orelse return PdfError.InvalidXref;
        const size_u32 = size_val.asU32() orelse return PdfError.InvalidXref;

        const w_val = (try lexer.dictLookup(stm.dict_bytes, "W")) orelse return PdfError.InvalidXref;
        const w_arr = w_val.asArray() orelse return PdfError.InvalidXref;
        var w_it = lexer.ArrayIter.init(w_arr);
        var w: [3]u8 = .{ 0, 0, 0 };
        for (0..3) |i| {
            const v = (try w_it.next()) orelse return PdfError.InvalidXref;
            const n = v.asU32() orelse return PdfError.InvalidXref;
            if (n > 8) return PdfError.InvalidXref;
            w[i] = @intCast(n);
        }
        const row_size: usize = @as(usize, w[0]) + w[1] + w[2];
        if (row_size == 0) return PdfError.InvalidXref;

        if (scratch.len < 128) return PdfError.BufferTooSmall;
        const half = scratch.len / 2;
        const decoded = try filters.decodeStreamChain(stm.raw_data, stm.dict_bytes, scratch[0..half], scratch[half..]);

        // Parse /Index [first count ...] or default [0 Size].
        var pairs: [32][2]u32 = undefined;
        var pair_cnt: usize = 0;
        if (try lexer.dictLookup(stm.dict_bytes, "Index")) |idx_v| {
            const arr = idx_v.asArray() orelse return PdfError.InvalidXref;
            var it = lexer.ArrayIter.init(arr);
            while (try it.next()) |first_v| {
                const cnt_v = (try it.next()) orelse return PdfError.InvalidXref;
                if (pair_cnt >= pairs.len) return PdfError.LimitExceeded;
                pairs[pair_cnt] = .{
                    first_v.asU32() orelse return PdfError.InvalidXref,
                    cnt_v.asU32() orelse return PdfError.InvalidXref,
                };
                pair_cnt += 1;
            }
        } else {
            pairs[0] = .{ 0, size_u32 };
            pair_cnt = 1;
        }

        var pos: usize = 0;
        for (pairs[0..pair_cnt]) |pair| {
            const first = pair[0];
            const count = pair[1];
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                if (row_size > decoded.len - pos) return PdfError.InvalidXref;
                const f1: u64 = if (w[0] == 0) 1 else readBeUint(decoded[pos .. pos + w[0]]);
                const f2: u64 = if (w[1] == 0) 0 else readBeUint(decoded[pos + w[0] .. pos + w[0] + w[1]]);
                const f3: u64 = if (w[2] == 0) 0 else readBeUint(decoded[pos + w[0] + w[1] .. pos + row_size]);
                pos += row_size;
                const kind: EntryKind = switch (f1) {
                    0 => .free,
                    1 => .in_use,
                    2 => .compressed,
                    else => continue,
                };
                const obj_num = std.math.add(u32, first, i) catch return PdfError.InvalidXref;
                if (f3 > std.math.maxInt(u16)) return PdfError.InvalidXref;
                try loader.insert(.{
                    .obj_num = obj_num,
                    .kind = kind,
                    .offset_or_stm = f2,
                    .gen_or_index = @intCast(f3),
                });
            }
        }
        loader.commit();

        if (try lexer.dictLookup(stm.dict_bytes, "Prev")) |pv| {
            if (pv.asInt()) |poff| {
                if (poff >= 0) return @intCast(poff);
            }
        }
        return null;
    }

    fn applyTrailerDict(self: *Document, dict: []const u8) PdfError!void {
        if (self.root_ref == null) {
            if (try lexer.dictLookup(dict, "Root")) |v| self.root_ref = v.asRef();
        }
        if (self.info_ref == null) {
            if (try lexer.dictLookup(dict, "Info")) |v| self.info_ref = v.asRef();
        }
        if (self.encrypt_ref == null and self.encrypt_dict == null) {
            if (try lexer.dictLookup(dict, "Encrypt")) |v| {
                if (v.asRef()) |r| self.encrypt_ref = r else if (v.asDict()) |d| self.encrypt_dict = d;
            }
        }
        if (self.file_id_len == 0) {
            if (try lexer.dictLookup(dict, "ID")) |v| {
                if (v.asArray()) |arr| {
                    var it = lexer.ArrayIter.init(arr);
                    if (try it.next()) |first_id| {
                        if (first_id.asString()) |sv| {
                            const dec = sv.decode(&self.file_id) catch &.{};
                            self.file_id_len = dec.len;
                        }
                    }
                }
            }
        }
    }

    pub fn resolveObjNoDecrypt(self: *const Document, ref: lexer.ObjRef, scratch: []u8) PdfError!lexer.Value {
        return self.resolveObjInner(ref, scratch, 0);
    }

    pub fn resolve(self: *const Document, val: lexer.Value, scratch: []u8) PdfError!lexer.Value {
        return switch (val) {
            .ref => |r| self.resolveObjInner(r, scratch, 0),
            else => val,
        };
    }

    fn resolveObjInner(self: *const Document, ref: lexer.ObjRef, scratch: []u8, depth: u8) PdfError!lexer.Value {
        if (depth >= 12) return PdfError.CycleDetected;
        const entry = self.findEntry(ref.num) orelse return PdfError.ObjectNotFound;
        switch (entry.kind) {
            .free => return .null_val,
            .in_use => {
                if (entry.offset_or_stm >= self.data.len) return PdfError.InvalidXref;
                const obj = try lexer.parseIndirectObject(self.data, @intCast(entry.offset_or_stm));
                return obj.value;
            },
            .compressed => {
                const stm_num = std.math.cast(u32, entry.offset_or_stm) orelse return PdfError.InvalidXref;
                if (stm_num == ref.num) return PdfError.CycleDetected;
                const stm_val = try self.resolveObjInner(.{ .num = stm_num, .gen = 0 }, scratch, depth + 1);
                const stm = switch (stm_val) {
                    .stream => |s| s,
                    else => return PdfError.InvalidXref,
                };
                return self.extractFromObjStm(stm, stm_num, entry.gen_or_index, scratch);
            },
        }
    }

    fn extractFromObjStm(
        self: *const Document,
        stm: lexer.StreamVal,
        stm_num: u32,
        index: u16,
        scratch: []u8,
    ) PdfError!lexer.Value {
        const n_val = (try lexer.dictLookup(stm.dict_bytes, "N")) orelse return PdfError.InvalidXref;
        const first_val = (try lexer.dictLookup(stm.dict_bytes, "First")) orelse return PdfError.InvalidXref;
        const n_objs = n_val.asU32() orelse return PdfError.InvalidXref;
        const first_off = first_val.asU32() orelse return PdfError.InvalidXref;
        if (index >= n_objs) return PdfError.ObjectNotFound;

        if (scratch.len < 256) return PdfError.BufferTooSmall;
        const half = scratch.len / 2;
        const raw_bytes = try self.decodeStreamBytes(stm, stm_num, 0, scratch[0..half], scratch[half..]);
        if (first_off > raw_bytes.len) return PdfError.CorruptStream;

        var hdr_lex = lexer.Lexer.init(raw_bytes[0..first_off]);
        var target_rel: usize = 0;
        var i: u32 = 0;
        while (i <= index) : (i += 1) {
            _ = try hdr_lex.nextToken(); // obj num
            const off_tok = try hdr_lex.nextToken();
            target_rel = switch (off_tok) {
                .integer => |o| if (o >= 0 and o < raw_bytes.len) @intCast(o) else return PdfError.CorruptStream,
                else => return PdfError.CorruptStream,
            };
        }
        const abs_off = std.math.add(usize, first_off, target_rel) catch return PdfError.CorruptStream;
        if (abs_off >= raw_bytes.len) return PdfError.CorruptStream;
        var obj_lex = lexer.Lexer.initAt(raw_bytes, abs_off);
        return obj_lex.parseValue(0);
    }

    /// Decrypts (if needed) and decodes the filter chain for a stream object.
    pub fn decodeStreamBytes(
        self: *const Document,
        stm: lexer.StreamVal,
        obj_num: u32,
        gen: u16,
        out: []u8,
        scratch: []u8,
    ) PdfError![]u8 {
        var input: []const u8 = stm.raw_data;
        var work = scratch;
        if (self.sec) |*handler| {
            // Skip decryption for XRef streams or unencrypted metadata streams.
            const is_xref = if (try lexer.dictLookup(stm.dict_bytes, "Type")) |tv|
                (if (tv.asName()) |n| lexer.nameEql(n, "XRef") else false)
            else
                false;
            if (!is_xref) {
                const min_work = std.math.add(usize, stm.raw_data.len, 64) catch return PdfError.BufferTooSmall;
                if (work.len < min_work) return PdfError.BufferTooSmall;
                const dec_cap = @min(work.len - 64, stm.raw_data.len + 32);
                input = try handler.decryptStream(obj_num, gen, stm.raw_data, work[0..dec_cap]);
                work = work[dec_cap..];
            }
        }
        return filters.decodeStreamChain(input, stm.dict_bytes, out, work);
    }

    pub fn decodeStringBytes(
        self: *const Document,
        sv: lexer.StringVal,
        obj_num: u32,
        gen: u16,
        out: []u8,
    ) PdfError![]u8 {
        if (self.sec) |*handler| {
            var tmp: [512]u8 = undefined;
            const raw = try sv.decode(&tmp);
            return handler.decryptString(obj_num, gen, raw, out);
        }
        return sv.decode(out);
    }
};

pub fn parseHeader(data: []const u8) PdfError!PdfVersion {
    const scan_len = @min(data.len, 1024);
    const pos = std.mem.indexOf(u8, data[0..scan_len], "%PDF-") orelse return PdfError.InvalidHeader;
    if (pos + 8 > data.len) return PdfError.InvalidHeader;
    const maj = data[pos + 5];
    const dot = data[pos + 6];
    const min = data[pos + 7];
    if (dot != '.' or maj < '1' or maj > '2' or min < '0' or min > '9') return PdfError.InvalidHeader;
    const major: u8 = maj - '0';
    const minor: u8 = min - '0';
    if (major == 2 and minor > 0) return PdfError.UnsupportedVersion;
    return .{ .major = major, .minor = minor };
}

pub fn findStartXref(data: []const u8) PdfError!u64 {
    const tail_len = @min(data.len, 2048);
    const tail_start = data.len - tail_len;
    const idx = std.mem.lastIndexOf(u8, data[tail_start..], "startxref") orelse return PdfError.InvalidXref;
    var lex = lexer.Lexer.initAt(data, tail_start + idx + 9);
    const tok = try lex.nextToken();
    return switch (tok) {
        .integer => |n| if (n >= 0) @intCast(n) else PdfError.InvalidXref,
        else => PdfError.InvalidXref,
    };
}

fn readBeUint(bytes: []const u8) u64 {
    var acc: u64 = 0;
    for (bytes) |b| acc = (acc << 8) | b;
    return acc;
}

const XrefLoader = struct {
    doc: *Document,
    sorted_count: usize = 0,
    staged_sorted_strict: bool = true,

    fn insert(self: *XrefLoader, entry: XrefEntry) PdfError!void {
        if (findInSorted(self.doc.entries[0..self.sorted_count], entry.obj_num) != null) {
            return;
        }
        if (self.doc.entry_count > self.sorted_count and
            self.doc.entries[self.doc.entry_count - 1].obj_num == entry.obj_num)
        {
            return;
        }
        if (self.doc.entry_count >= self.doc.entries.len) {
            if (self.compactStagedFor(entry.obj_num)) return;
            if (self.doc.entry_count >= self.doc.entries.len) return PdfError.LimitExceeded;
        }
        if (self.doc.entry_count > self.sorted_count and
            entry.obj_num <= self.doc.entries[self.doc.entry_count - 1].obj_num)
        {
            self.staged_sorted_strict = false;
        }
        self.doc.entries[self.doc.entry_count] = entry;
        self.doc.entry_count += 1;
    }

    fn compactStagedFor(self: *XrefLoader, obj_num: u32) bool {
        const staged = self.doc.entries[self.sorted_count..self.doc.entry_count];
        if (staged.len == 0) return false;

        const cap_rem = self.doc.entries.len - self.sorted_count;
        const unique_len = if (self.staged_sorted_strict) staged.len else blk: {
            stableSortEntries(staged);
            break :blk dedupSorted(staged);
        };
        self.doc.entry_count = self.sorted_count + unique_len;
        self.staged_sorted_strict = true;

        const dup = findInSorted(self.doc.entries[self.sorted_count..self.doc.entry_count], obj_num) != null;

        // Merge into the sorted prefix when free or when at least half of the
        // remaining buffer holds unique entries, bounding total merges to O(log N).
        if (self.sorted_count == 0 or unique_len * 2 >= cap_rem) {
            self.mergeCommitted();
        }
        return dup;
    }

    fn commit(self: *XrefLoader) void {
        const staged = self.doc.entries[self.sorted_count..self.doc.entry_count];
        if (staged.len == 0) return;

        if (!self.staged_sorted_strict) {
            stableSortEntries(staged);
            self.doc.entry_count = self.sorted_count + dedupSorted(staged);
        }
        self.mergeCommitted();
    }

    fn mergeCommitted(self: *XrefLoader) void {
        const total = self.doc.entry_count;
        if (self.sorted_count > 0 and self.sorted_count < total) {
            inPlaceMerge(self.doc.entries[0..total], self.sorted_count);
        }
        self.sorted_count = total;
        self.staged_sorted_strict = true;
    }
};

fn findInSorted(entries: []const XrefEntry, obj_num: u32) ?XrefEntry {
    if (obj_num < entries.len and entries[obj_num].obj_num == obj_num) {
        return entries[obj_num];
    }
    const idx = lowerBoundObj(entries, obj_num);
    if (idx < entries.len and entries[idx].obj_num == obj_num) {
        return entries[idx];
    }
    return null;
}

fn lowerBoundObj(entries: []const XrefEntry, obj_num: u32) usize {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (entries[mid].obj_num < obj_num) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

fn upperBoundObj(entries: []const XrefEntry, obj_num: u32) usize {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (entries[mid].obj_num <= obj_num) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// Stable in-place merge of two adjacent sorted runs `items[0..mid]` and
/// `items[mid..items.len]`. Recurses only on the smaller half so call depth
/// stays bounded to O(log N) with zero heap allocation.
fn inPlaceMerge(items_in: []XrefEntry, mid_in: usize) void {
    var items = items_in;
    var mid = mid_in;
    while (mid > 0 and mid < items.len) {
        if (items[mid - 1].obj_num <= items[mid].obj_num) return;
        if (items.len == 2) {
            std.mem.swap(XrefEntry, &items[0], &items[1]);
            return;
        }

        var left_len: usize = undefined;
        var left_mid: usize = undefined;
        var right_start: usize = undefined;
        var right_mid: usize = undefined;

        if (mid >= items.len - mid) {
            const q1 = mid / 2;
            const q2 = mid + lowerBoundObj(items[mid..], items[q1].obj_num);
            std.mem.rotate(XrefEntry, items[q1..q2], mid - q1);
            const pivot = q1 + (q2 - mid);
            left_len = pivot;
            left_mid = q1;
            right_start = pivot + 1;
            right_mid = mid - q1 - 1;
        } else {
            const r_mid = (items.len - mid) / 2;
            const q2 = mid + r_mid;
            const q1 = upperBoundObj(items[0..mid], items[q2].obj_num);
            std.mem.rotate(XrefEntry, items[q1 .. q2 + 1], mid - q1);
            const pivot = q1 + r_mid;
            left_len = pivot;
            left_mid = q1;
            right_start = pivot + 1;
            right_mid = mid - q1;
        }

        const right_len = items.len - right_start;
        if (left_len <= right_len) {
            inPlaceMerge(items[0..left_len], left_mid);
            items = items[right_start..];
            mid = right_mid;
        } else {
            inPlaceMerge(items[right_start..], right_mid);
            items = items[0..left_len];
            mid = left_mid;
        }
    }
}

fn stableSortEntries(items: []XrefEntry) void {
    var start: usize = 0;
    while (start < items.len) : (start += 16) {
        const end = @min(start + 16, items.len);
        var i: usize = start + 1;
        while (i < end) : (i += 1) {
            const key = items[i];
            var j = i;
            while (j > start and items[j - 1].obj_num > key.obj_num) : (j -= 1) {
                items[j] = items[j - 1];
            }
            items[j] = key;
        }
    }

    var width: usize = 16;
    while (width < items.len) : (width *= 2) {
        var left: usize = 0;
        while (left + width < items.len) : (left += width * 2) {
            const right = @min(left + width * 2, items.len);
            inPlaceMerge(items[left..right], width);
        }
    }
}

fn dedupSorted(entries: []XrefEntry) usize {
    if (entries.len <= 1) return entries.len;
    var write: usize = 1;
    for (entries[1..]) |e| {
        if (e.obj_num != entries[write - 1].obj_num) {
            entries[write] = e;
            write += 1;
        }
    }
    return write;
}
