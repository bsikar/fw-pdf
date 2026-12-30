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
    reader: ?types.SeekReader = null,
    file_len: u64 = 0,
    header_offset: usize = 0,
    version: PdfVersion = .{},
    entries: []XrefEntry,
    entry_count: usize = 0,
    root_ref: ?lexer.ObjRef = null,
    info_ref: ?lexer.ObjRef = null,
    encrypt_ref: ?lexer.ObjRef = null,
    encrypt_dict: ?[]const u8 = null,
    encrypt_dict_storage: [512]u8 = @splat(0),
    encrypt_dict_storage_len: usize = 0,
    has_encrypt_entry: bool = false,
    file_id: [64]u8 = @splat(0),
    file_id_len: usize = 0,
    update_count: u8 = 0,
    sec: ?security.SecurityHandler = null,

    pub fn open(data: []const u8, entries_buf: []XrefEntry, scratch: []u8) PdfError!Document {
        const hdr = try parseHeaderWithOffset(data);
        var doc = Document{
            .data = data,
            .file_len = data.len,
            .header_offset = hdr.offset,
            .version = hdr.version,
            .entries = entries_buf,
        };
        try doc.loadAllXrefs(try findStartXref(data), scratch);
        try doc.initSecurity(scratch);
        return doc;
    }

    /// Opens a PDF from a seekable random-access `SeekReader` without loading
    /// the whole file into RAM. Uses caller `scratch` for bounded window reads.
    pub fn openReader(reader: types.SeekReader, entries_buf: []XrefEntry, scratch: []u8) PdfError!Document {
        var hdr_buf: [1024]u8 = undefined;
        const hdr_n = try reader.readAt(0, &hdr_buf);
        const hdr = try parseHeaderWithOffset(hdr_buf[0..hdr_n]);

        const tail_len: usize = @intCast(@min(reader.size, @as(u64, 2048)));
        var tail_buf: [2048]u8 = undefined;
        const tail_off = reader.size - tail_len;
        const tail_n = try reader.readAt(tail_off, tail_buf[0..tail_len]);
        const start_xref = try findStartXref(tail_buf[0..tail_n]);

        var doc = Document{
            .data = &.{},
            .reader = reader,
            .file_len = reader.size,
            .header_offset = hdr.offset,
            .version = hdr.version,
            .entries = entries_buf,
        };
        try doc.loadAllXrefs(start_xref, scratch);
        try doc.initSecurity(scratch);
        return doc;
    }

    /// Opens a PDF and authenticates with `password` (returns `PdfError.PasswordRequired`
    /// if the PDF requires a non-empty password and `password` is empty, or
    /// `PdfError.InvalidPassword` on wrong password).
    pub fn openWithPassword(
        data: []const u8,
        entries_buf: []XrefEntry,
        scratch: []u8,
        password: []const u8,
    ) PdfError!Document {
        var doc = try open(data, entries_buf, scratch);
        if (doc.requiresPassword()) {
            if (password.len == 0) return PdfError.PasswordRequired;
            try doc.authenticate(password);
        }
        return doc;
    }

    fn loadAllXrefs(doc: *Document, start_xref: u64, scratch: []u8) PdfError!void {
        var visited: [32]u64 = undefined;
        var visited_cnt: usize = 0;

        var loader = XrefLoader{ .doc = doc };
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
    }

    fn initSecurity(doc: *Document, scratch: []u8) PdfError!void {
        // Initialize security handler if /Encrypt is present (try empty user password).
        // Per ISO 32000 §7.5.7, /Encrypt shall not be stored in an ObjStm, and any
        // malformed, free, or non-dictionary /Encrypt entry must fail closed.
        if (doc.encrypt_ref) |eref| {
            const e_entry = doc.findEntry(eref.num) orelse return PdfError.UnsupportedEncryption;
            if (e_entry.kind != .in_use) return PdfError.UnsupportedEncryption;
            const eval = try doc.resolveObjNoDecrypt(eref, scratch);
            const ed = eval.asDict() orelse return PdfError.UnsupportedEncryption;
            if (doc.reader != null) {
                if (ed.len > doc.encrypt_dict_storage.len) return PdfError.BufferTooSmall;
                @memcpy(doc.encrypt_dict_storage[0..ed.len], ed);
                doc.encrypt_dict_storage_len = ed.len;
                doc.encrypt_dict = doc.encrypt_dict_storage[0..ed.len];
            } else {
                doc.encrypt_dict = ed;
            }
        } else if (doc.encrypt_dict_storage_len > 0) {
            doc.encrypt_dict = doc.encrypt_dict_storage[0..doc.encrypt_dict_storage_len];
        }
        if (doc.has_encrypt_entry and doc.encrypt_dict == null) {
            return PdfError.UnsupportedEncryption;
        }
        if (doc.encrypt_dict) |ed| {
            var handler = try security.SecurityHandler.parseEncryptDict(ed, doc.file_id[0..doc.file_id_len]);
            handler.authenticateUser("") catch |err| if (err != PdfError.InvalidPassword) return err;
            doc.sec = handler;
        }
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

    pub fn requiresPassword(self: *const Document) bool {
        return self.isEncrypted() and !self.isAuthenticated();
    }

    pub fn findEntry(self: *const Document, obj_num: u32) ?XrefEntry {
        return findInSorted(self.entries[0..self.entry_count], obj_num);
    }

    fn fileOffsetU64(self: *const Document, raw_off: u64) PdfError!u64 {
        const abs = std.math.add(u64, @as(u64, self.header_offset), raw_off) catch return PdfError.InvalidXref;
        if (abs >= self.file_len) return PdfError.InvalidXref;
        return abs;
    }

    fn fileOffset(self: *const Document, raw_off: u64) PdfError!usize {
        const rel = std.math.cast(usize, raw_off) orelse return PdfError.InvalidXref;
        const abs = std.math.add(usize, self.header_offset, rel) catch return PdfError.InvalidXref;
        if (abs >= self.data.len) return PdfError.InvalidXref;
        return abs;
    }

    fn loadXrefAt(self: *Document, loader: *XrefLoader, offset: u64, scratch: []u8) PdfError!?u64 {
        if (self.reader) |rdr| {
            const abs_off = try self.fileOffsetU64(offset);
            if (scratch.len < 512) return PdfError.BufferTooSmall;
            const win_cap = scratch.len / 2;
            const read_n = try rdr.readAt(abs_off, scratch[0..win_cap]);
            if (read_n == 0) return PdfError.InvalidXref;
            const win = scratch[0..read_n];
            const sub_scratch = scratch[win_cap..];
            var lex = lexer.Lexer.init(win);
            lex.skipWhitespaceAndComments();
            if (lex.pos >= win.len) return PdfError.InvalidXref;
            if (lex.pos + 4 <= win.len and std.mem.eql(u8, win[lex.pos .. lex.pos + 4], "xref")) {
                return self.loadClassicXrefInSlice(win, loader, &lex, sub_scratch);
            }
            return self.loadXrefStreamFromSlice(win, 0, loader, sub_scratch);
        }

        const abs_off = try self.fileOffset(offset);
        var lex = lexer.Lexer.initAt(self.data, abs_off);
        lex.skipWhitespaceAndComments();
        if (lex.pos >= self.data.len) return PdfError.InvalidXref;

        if (lex.pos + 4 <= self.data.len and std.mem.eql(u8, self.data[lex.pos .. lex.pos + 4], "xref")) {
            return self.loadClassicXrefInSlice(self.data, loader, &lex, scratch);
        }
        return self.loadXrefStreamFromSlice(self.data, abs_off, loader, scratch);
    }

    fn loadClassicXrefInSlice(
        self: *Document,
        buf: []const u8,
        loader: *XrefLoader,
        lex: *lexer.Lexer,
        scratch: []u8,
    ) PdfError!?u64 {
        const kw = try lex.nextToken();
        if (kw != .keyword or !std.mem.eql(u8, kw.keyword, "xref")) return PdfError.InvalidXref;

        // First scan past subsections to locate `trailer` so that in PDF 1.5
        // hybrid-reference files, `/XRefStm` entries are loaded first and take
        // precedence over overlapping classic xref entries (ISO 32000-1 §7.5.8.4).
        const subsections_start = lex.pos;
        while (true) {
            lex.skipWhitespaceAndComments();
            if (lex.pos >= buf.len) return PdfError.InvalidXref;
            if (lex.pos + 7 <= buf.len and std.mem.eql(u8, buf[lex.pos .. lex.pos + 7], "trailer")) {
                break;
            }
            const first_tok = try lex.nextToken();
            const cnt_tok = try lex.nextToken();
            _ = switch (first_tok) {
                .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) n else return PdfError.InvalidXref,
                else => return PdfError.InvalidXref,
            };
            const count: u32 = switch (cnt_tok) {
                .integer => |n| if (n >= 0 and n <= 1_000_000) @intCast(n) else return PdfError.InvalidXref,
                else => return PdfError.InvalidXref,
            };
            // Each classic xref entry requires at least 3 tokens separated by whitespace
            // (minimum ~6 bytes like "0 0 f\n"). Reject inflated counts immediately to
            // prevent O(count) CPU amplification on tiny truncated files.
            const rem_bytes = buf.len - lex.pos;
            if (@as(u64, count) * 6 > rem_bytes) return PdfError.InvalidXref;
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                const t1 = try lex.nextToken();
                if (t1 != .integer) return PdfError.InvalidXref;
                const t2 = try lex.nextToken();
                if (t2 != .integer) return PdfError.InvalidXref;
                const t3 = try lex.nextToken();
                if (t3 != .keyword) return PdfError.InvalidXref;
            }
        }

        const tr_kw = try lex.nextToken();
        if (tr_kw != .keyword or !std.mem.eql(u8, tr_kw.keyword, "trailer")) return PdfError.InvalidXref;
        const tr_val = try lex.parseValue(0);
        const tr_dict = tr_val.asDict() orelse return PdfError.InvalidXref;
        try self.applyTrailerDict(tr_dict);

        // Hybrid-reference file: load /XRefStm BEFORE classic xref entries so it takes precedence.
        if (try lexer.dictLookup(tr_dict, "XRefStm")) |xsv| {
            if (xsv.asInt()) |xoff| {
                if (xoff < 0) return PdfError.InvalidXref;
                if (self.reader) |rdr| {
                    const xabs = try self.fileOffsetU64(@intCast(xoff));
                    if (scratch.len < 512) return PdfError.BufferTooSmall;
                    const half = scratch.len / 2;
                    const xn = try rdr.readAt(xabs, scratch[0..half]);
                    if (xn == 0) return PdfError.InvalidXref;
                    _ = try self.loadXrefStreamFromSlice(scratch[0..xn], 0, loader, scratch[half..]);
                } else {
                    const xabs = try self.fileOffset(@intCast(xoff));
                    _ = try self.loadXrefStreamFromSlice(self.data, xabs, loader, scratch);
                }
            } else {
                return PdfError.InvalidXref;
            }
        }

        // Now rewind and insert classic xref subsections.
        lex.pos = subsections_start;
        while (true) {
            lex.skipWhitespaceAndComments();
            if (lex.pos >= buf.len) return PdfError.InvalidXref;
            if (lex.pos + 7 <= buf.len and std.mem.eql(u8, buf[lex.pos .. lex.pos + 7], "trailer")) {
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
            const rem_bytes = buf.len - lex.pos;
            if (@as(u64, count) * 6 > rem_bytes) return PdfError.InvalidXref;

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

        if (try lexer.dictLookup(tr_dict, "Prev")) |pv| {
            if (pv.asInt()) |poff| {
                if (poff >= 0) return @intCast(poff);
            }
        }
        return null;
    }

    fn loadXrefStreamFromSlice(
        self: *Document,
        buf: []const u8,
        offset: usize,
        loader: *XrefLoader,
        scratch: []u8,
    ) PdfError!?u64 {
        const obj = try lexer.parseIndirectObject(buf, offset);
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
        if ((try w_it.next()) != null) return PdfError.InvalidXref;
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
                const obj_num = std.math.add(u32, first, i) catch return PdfError.InvalidXref;
                const entry: XrefEntry = switch (f1) {
                    0 => blk: {
                        if (f3 > std.math.maxInt(u16)) return PdfError.InvalidXref;
                        break :blk .{ .obj_num = obj_num, .kind = .free, .offset_or_stm = f2, .gen_or_index = @intCast(f3) };
                    },
                    1 => blk: {
                        if (f3 > std.math.maxInt(u16)) return PdfError.InvalidXref;
                        break :blk .{ .obj_num = obj_num, .kind = .in_use, .offset_or_stm = f2, .gen_or_index = @intCast(f3) };
                    },
                    2 => blk: {
                        if (f3 > std.math.maxInt(u16)) return PdfError.InvalidXref;
                        break :blk .{ .obj_num = obj_num, .kind = .compressed, .offset_or_stm = f2, .gen_or_index = @intCast(f3) };
                    },
                    // ISO 32000-1 §7.5.8.3 Table 18: unknown type treated as null (free)
                    // so older /Prev entries are shadowed rather than leaking through.
                    else => .{ .obj_num = obj_num, .kind = .free, .offset_or_stm = 0, .gen_or_index = 0 },
                };
                try loader.insert(entry);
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
        if (try lexer.dictLookup(dict, "Encrypt")) |v| {
            if (v != .null_val) {
                self.has_encrypt_entry = true;
                if (self.encrypt_ref == null and self.encrypt_dict == null and self.encrypt_dict_storage_len == 0) {
                    if (v.asRef()) |r| {
                        self.encrypt_ref = r;
                    } else if (v.asDict()) |d| {
                        if (self.reader != null) {
                            if (d.len > self.encrypt_dict_storage.len) return PdfError.BufferTooSmall;
                            @memcpy(self.encrypt_dict_storage[0..d.len], d);
                            self.encrypt_dict_storage_len = d.len;
                        } else {
                            self.encrypt_dict = d;
                        }
                    } else {
                        return PdfError.UnsupportedEncryption;
                    }
                }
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
        return self.resolveInner(val, scratch, 0);
    }

    fn resolveInner(self: *const Document, val: lexer.Value, scratch: []u8, depth: u8) PdfError!lexer.Value {
        return switch (val) {
            .ref => |r| self.resolveObjInner(r, scratch, depth),
            else => val,
        };
    }

    fn resolveObjInner(self: *const Document, ref: lexer.ObjRef, scratch: []u8, depth: u8) PdfError!lexer.Value {
        if (depth >= 12) return PdfError.CycleDetected;
        const entry = self.findEntry(ref.num) orelse return PdfError.ObjectNotFound;
        switch (entry.kind) {
            .free => return .null_val,
            .in_use => {
                if (entry.gen_or_index != ref.gen) return .null_val;
                if (self.reader) |rdr| {
                    const abs_off = try self.fileOffsetU64(entry.offset_or_stm);
                    if (scratch.len < 64) return PdfError.BufferTooSmall;
                    const read_n = try rdr.readAt(abs_off, scratch);
                    if (read_n == 0) return PdfError.InvalidXref;
                    const win = scratch[0..read_n];
                    var obj = try lexer.parseIndirectObject(win, 0);
                    if (obj.num != ref.num or obj.gen != entry.gen_or_index) return PdfError.InvalidXref;
                    if (obj.value == .stream) {
                        if (try lexer.dictLookup(obj.value.stream.dict_bytes, "Length")) |len_v| {
                            if (len_v.asRef()) |len_ref| {
                                if (!len_ref.eql(ref)) {
                                    const len_work = types.scratchAfter(scratch, obj.value.stream.dict_bytes);
                                    const resolved_len = try self.resolveObjInner(len_ref, len_work, depth + 1);
                                    if (resolved_len.asU32()) |decl_len| {
                                        obj = try lexer.parseIndirectObjectWithLength(win, 0, decl_len);
                                    }
                                }
                            }
                        }
                    }
                    return obj.value;
                }
                const abs_off = try self.fileOffset(entry.offset_or_stm);
                var obj = try lexer.parseIndirectObject(self.data, abs_off);
                if (obj.num != ref.num or obj.gen != entry.gen_or_index) return PdfError.InvalidXref;
                if (obj.value == .stream) {
                    if (try lexer.dictLookup(obj.value.stream.dict_bytes, "Length")) |len_v| {
                        if (len_v.asRef()) |len_ref| {
                            if (!len_ref.eql(ref)) {
                                const resolved_len = try self.resolveObjInner(len_ref, scratch, depth + 1);
                                if (resolved_len.asU32()) |decl_len| {
                                    obj = try lexer.parseIndirectObjectWithLength(self.data, abs_off, decl_len);
                                }
                            }
                        }
                    }
                }
                return obj.value;
            },
            .compressed => {
                if (ref.gen != 0) return .null_val;
                const stm_num = std.math.cast(u32, entry.offset_or_stm) orelse return PdfError.InvalidXref;
                if (stm_num == ref.num) return PdfError.CycleDetected;
                // ISO 32000 §7.5.7: an ObjStm itself cannot be stored inside another ObjStm.
                const stm_entry = self.findEntry(stm_num) orelse return PdfError.ObjectNotFound;
                if (stm_entry.kind != .in_use) return PdfError.InvalidXref;
                const stm_val = try self.resolveObjInner(.{ .num = stm_num, .gen = 0 }, scratch, depth + 1);
                const stm = switch (stm_val) {
                    .stream => |s| s,
                    else => return PdfError.InvalidXref,
                };
                const stm_work = types.scratchAfter(scratch, stm.raw_data);
                return self.extractFromObjStm(stm, stm_num, ref.num, entry.gen_or_index, stm_work, depth + 1);
            },
        }
    }

    fn extractFromObjStm(
        self: *const Document,
        stm: lexer.StreamVal,
        stm_num: u32,
        expected_obj_num: u32,
        index: u16,
        scratch: []u8,
        depth: u8,
    ) PdfError!lexer.Value {
        if (depth >= 12) return PdfError.CycleDetected;
        if (try lexer.dictLookup(stm.dict_bytes, "Type")) |tv| {
            const tname = tv.asName() orelse return PdfError.InvalidXref;
            if (!lexer.nameEql(tname, "ObjStm")) return PdfError.InvalidXref;
        }
        const n_val = (try lexer.dictLookup(stm.dict_bytes, "N")) orelse return PdfError.InvalidXref;
        const first_val = (try lexer.dictLookup(stm.dict_bytes, "First")) orelse return PdfError.InvalidXref;
        const n_objs = n_val.asU32() orelse return PdfError.InvalidXref;
        const first_off = first_val.asU32() orelse return PdfError.InvalidXref;
        if (index >= n_objs) return PdfError.ObjectNotFound;

        if (scratch.len < 256) return PdfError.BufferTooSmall;
        const half = scratch.len / 2;
        const raw_bytes = try self.decodeStreamBytesInner(stm, stm_num, 0, scratch[0..half], scratch[half..], depth);
        if (first_off > raw_bytes.len) return PdfError.CorruptStream;

        var hdr_lex = lexer.Lexer.init(raw_bytes[0..first_off]);
        var target_obj_num: u32 = 0;
        var target_rel: usize = 0;
        var i: u32 = 0;
        while (i <= index) : (i += 1) {
            const num_tok = try hdr_lex.nextToken();
            target_obj_num = switch (num_tok) {
                .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else return PdfError.CorruptStream,
                else => return PdfError.CorruptStream,
            };
            const off_tok = try hdr_lex.nextToken();
            target_rel = switch (off_tok) {
                .integer => |o| if (o >= 0 and o < raw_bytes.len) @intCast(o) else return PdfError.CorruptStream,
                else => return PdfError.CorruptStream,
            };
        }
        if (target_obj_num != expected_obj_num) return PdfError.InvalidXref;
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
        return self.decodeStreamBytesInner(stm, obj_num, gen, out, scratch, 0);
    }

    fn decodeStreamBytesInner(
        self: *const Document,
        stm: lexer.StreamVal,
        obj_num: u32,
        gen: u16,
        out: []u8,
        scratch: []u8,
        depth: u8,
    ) PdfError![]u8 {
        if (depth >= 12) return PdfError.CycleDetected;
        var input: []const u8 = stm.raw_data;
        var work = scratch;
        if (self.sec) |*handler| {
            // Skip decryption for XRef streams or unencrypted metadata streams.
            var skip_decrypt = false;
            if (try lexer.dictLookup(stm.dict_bytes, "Type")) |tv| {
                if (tv.asName()) |n| {
                    if (lexer.nameEql(n, "XRef")) {
                        skip_decrypt = true;
                    } else if (!handler.params.encrypt_metadata and lexer.nameEql(n, "Metadata")) {
                        skip_decrypt = true;
                    }
                }
            }
            if (!skip_decrypt) {
                if (work.len < stm.raw_data.len) return PdfError.BufferTooSmall;
                const dec_cap = stm.raw_data.len;
                input = try handler.decryptStream(obj_num, gen, stm.raw_data, work[0..dec_cap]);
                work = work[dec_cap..];
            }
        }
        // Resolve indirect /Filter and /DecodeParms if present, propagating depth.
        const raw_filter_val = (try lexer.dictLookup(stm.dict_bytes, "Filter")) orelse {
            if (input.len > out.len) return PdfError.BufferTooSmall;
            @memcpy(out[0..input.len], input);
            return out[0..input.len];
        };
        const filter_val = try self.resolveInner(raw_filter_val, work, depth + 1);
        work = types.scratchAfter(work, filter_val.backingSlice());
        const parms_val: ?lexer.Value = if (try lexer.dictLookup(stm.dict_bytes, "DecodeParms")) |pv| blk: {
            const rv = try self.resolveInner(pv, work, depth + 1);
            work = types.scratchAfter(work, rv.backingSlice());
            break :blk rv;
        } else null;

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
                    const ritem = try self.resolveInner(item, work, depth + 1);
                    work = types.scratchAfter(work, ritem.backingSlice());
                    names[count] = ritem.asName() orelse return PdfError.InvalidSyntax;
                    count += 1;
                }
                if (parms_val) |pv| {
                    if (pv.asArray()) |parr| {
                        var pit = lexer.ArrayIter.init(parr);
                        var pi: usize = 0;
                        while (try pit.next()) |pitem| : (pi += 1) {
                            if (pi < count) {
                                const rp = try self.resolveInner(pitem, work, depth + 1);
                                work = types.scratchAfter(work, rp.backingSlice());
                                parms[pi] = rp.asDict();
                            }
                        }
                    } else if (pv.asDict()) |pd| {
                        if (count > 0) parms[0] = pd;
                    }
                }
            },
            else => return PdfError.InvalidSyntax,
        }
        return filters.decodeFilterList(input, names[0..count], parms[0..count], out, work);
    }

    pub fn decodeStringBytes(
        self: *const Document,
        sv: lexer.StringVal,
        obj_num: u32,
        gen: u16,
        out: []u8,
    ) PdfError![]u8 {
        const raw = try sv.decode(out);
        if (self.sec) |*handler| {
            // ISO 32000 §7.5.7 / §7.6.2: objects inside an ObjStm are already
            // decrypted as part of the ObjStm stream and must not be decrypted again.
            if (self.findEntry(obj_num)) |ent| {
                if (ent.kind == .compressed) return raw;
            }
            return handler.decryptString(obj_num, gen, raw, out);
        }
        return raw;
    }
};

const HeaderInfo = struct { version: PdfVersion, offset: usize };

fn parseHeaderWithOffset(data: []const u8) PdfError!HeaderInfo {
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
    return .{ .version = .{ .major = major, .minor = minor }, .offset = pos };
}

pub fn parseHeader(data: []const u8) PdfError!PdfVersion {
    return (try parseHeaderWithOffset(data)).version;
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

/// Scans a PDF's xref trailer chain (without allocating an entry array) to
/// estimate the required `entries_buf.len` for `Document.open`.
pub fn scanXrefCount(data: []const u8) PdfError!usize {
    const hdr = try parseHeaderWithOffset(data);
    var cur_off: ?u64 = try findStartXref(data);
    var visited: [32]u64 = undefined;
    var visited_cnt: usize = 0;
    var max_size: usize = 0;
    var counted_entries: usize = 0;

    while (cur_off) |off| {
        if (visited_cnt >= visited.len) return PdfError.CycleDetected;
        for (visited[0..visited_cnt]) |prev| {
            if (prev == off) return PdfError.CycleDetected;
        }
        visited[visited_cnt] = off;
        visited_cnt += 1;

        const rel = std.math.cast(usize, off) orelse return PdfError.InvalidXref;
        const abs = std.math.add(usize, hdr.offset, rel) catch return PdfError.InvalidXref;
        if (abs >= data.len) return PdfError.InvalidXref;

        var lex = lexer.Lexer.initAt(data, abs);
        lex.skipWhitespaceAndComments();
        if (lex.pos >= data.len) return PdfError.InvalidXref;

        if (lex.pos + 4 <= data.len and std.mem.eql(u8, data[lex.pos .. lex.pos + 4], "xref")) {
            _ = try lex.nextToken();
            while (true) {
                lex.skipWhitespaceAndComments();
                if (lex.pos >= data.len) return PdfError.InvalidXref;
                if (lex.pos + 7 <= data.len and std.mem.eql(u8, data[lex.pos .. lex.pos + 7], "trailer")) break;
                const first_tok = try lex.nextToken();
                const cnt_tok = try lex.nextToken();
                if (first_tok != .integer) return PdfError.InvalidXref;
                const cnt: u32 = switch (cnt_tok) {
                    .integer => |n| if (n >= 0 and n <= 1_000_000) @intCast(n) else return PdfError.InvalidXref,
                    else => return PdfError.InvalidXref,
                };
                if (@as(u64, cnt) * 6 > data.len - lex.pos) return PdfError.InvalidXref;
                counted_entries +|= cnt;
                var i: u32 = 0;
                while (i < cnt) : (i += 1) {
                    if ((try lex.nextToken()) != .integer) return PdfError.InvalidXref;
                    if ((try lex.nextToken()) != .integer) return PdfError.InvalidXref;
                    if ((try lex.nextToken()) != .keyword) return PdfError.InvalidXref;
                }
            }
            _ = try lex.nextToken(); // trailer
            const tr_val = try lex.parseValue(0);
            const tr_dict = tr_val.asDict() orelse return PdfError.InvalidXref;
            if (try lexer.dictLookup(tr_dict, "Size")) |sv| {
                if (sv.asU32()) |sz| max_size = @max(max_size, sz);
            }
            cur_off = if (try lexer.dictLookup(tr_dict, "Prev")) |pv| blk: {
                if (pv.asInt()) |poff| {
                    if (poff >= 0) break :blk @as(u64, @intCast(poff));
                }
                break :blk null;
            } else null;
        } else {
            const obj = try lexer.parseIndirectObject(data, abs);
            const stm = switch (obj.value) {
                .stream => |s| s,
                else => return PdfError.InvalidXref,
            };
            if (try lexer.dictLookup(stm.dict_bytes, "Size")) |sv| {
                if (sv.asU32()) |sz| max_size = @max(max_size, sz);
            }
            cur_off = if (try lexer.dictLookup(stm.dict_bytes, "Prev")) |pv| blk: {
                if (pv.asInt()) |poff| {
                    if (poff >= 0) break :blk @as(u64, @intCast(poff));
                }
                break :blk null;
            } else null;
        }
    }
    return @max(max_size, counted_entries);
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
