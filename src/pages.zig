//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap PDF page-tree walker (cycle-safe, inherited MediaBox/CropBox/
//! Rotate/Resources), outline bookmark tree walker, and Info/XMP metadata
//! extractor.

const std = @import("std");
const types = @import("types.zig");
const lexer = @import("lexer.zig");
const xref = @import("xref.zig");

const PdfError = types.PdfError;
const Rect = types.Rect;
const FixedBuf = types.FixedBuf;

pub const default_media_box = Rect{ .x0 = 0, .y0 = 0, .x1 = 612, .y1 = 792 };

pub const PageInfo = struct {
    ref: lexer.ObjRef,
    page_index: u32,
    media_box: Rect = default_media_box,
    crop_box: Rect = default_media_box,
    rotate: i32 = 0,
    /// Value-type reference to the `/Page` or ancestor `/Pages` node owning `/Resources`.
    /// Stored as an `ObjRef` (never a borrowed slice) so `PageInfo` stays valid across
    /// `scratch` reuse even for `ObjStm`-compressed pages.
    resources_owner_ref: ?lexer.ObjRef = null,
};

pub const PageLink = struct {
    rect: Rect = .{},
    dest_page: ?u32 = null,
    dest_ref: ?lexer.ObjRef = null,
    uri: FixedBuf(256) = .{},
};

pub const ViewerDirection = enum { l2r, r2l };

/// Cached O(1) page index built once per document to avoid O(N) page-tree walks.
pub const PageTable = struct {
    items: []PageInfo,

    pub fn build(doc: *const xref.Document, storage: []PageInfo, scratch: []u8) PdfError!PageTable {
        const list = try collectPages(doc, storage, scratch);
        return .{ .items = list };
    }

    pub fn count(self: PageTable) usize {
        return self.items.len;
    }

    pub fn get(self: PageTable, page_index: u32) PdfError!PageInfo {
        if (page_index >= self.items.len) return PdfError.PageOutOfRange;
        return self.items[page_index];
    }
};

pub const OutlineItem = struct {
    ref: lexer.ObjRef,
    title: FixedBuf(128) = .{},
    depth: u8 = 0,
    page_index: ?u32 = null,
    dest_ref: ?lexer.ObjRef = null,
};

pub const Metadata = struct {
    title: FixedBuf(128) = .{},
    author: FixedBuf(128) = .{},
    subject: FixedBuf(128) = .{},
    keywords: FixedBuf(128) = .{},
    creator: FixedBuf(128) = .{},
    producer: FixedBuf(128) = .{},
    creation_date: FixedBuf(64) = .{},
    mod_date: FixedBuf(64) = .{},
};

const Inherited = struct {
    media_box: ?Rect = null,
    crop_box: ?Rect = null,
    rotate: ?i32 = null,
    resources_owner_ref: ?lexer.ObjRef = null,
};

pub fn parseRectArray(arr_bytes: []const u8) PdfError!Rect {
    var it = lexer.ArrayIter.init(arr_bytes);
    var coords: [4]f32 = undefined;
    for (0..4) |i| {
        const v = (try it.next()) orelse return PdfError.InvalidSyntax;
        coords[i] = v.asF32() orelse return PdfError.InvalidSyntax;
    }
    return (Rect{
        .x0 = coords[0],
        .y0 = coords[1],
        .x1 = coords[2],
        .y1 = coords[3],
    }).normalize();
}

fn normalizeRotate(deg: i64) i32 {
    const m = @mod(deg, 360);
    return switch (m) {
        90 => 90,
        180 => 180,
        270 => 270,
        else => 0,
    };
}

const WalkCtx = struct {
    doc: *const xref.Document,
    scratch: []u8,
    ancestors: [32]lexer.ObjRef = undefined,
    ancestor_len: usize = 0,
    nodes_visited: u32 = 0,
    count: u32 = 0,
    target_index: ?u32 = null,
    found_page: ?PageInfo = null,
    out_pages: ?[]PageInfo = null,

    fn pushAncestor(self: *WalkCtx, ref: lexer.ObjRef) PdfError!void {
        for (self.ancestors[0..self.ancestor_len]) |v| {
            if (v.eql(ref)) return PdfError.CycleDetected;
        }
        if (self.ancestor_len >= self.ancestors.len) return PdfError.DepthExceeded;
        if (self.nodes_visited >= 65_536) return PdfError.LimitExceeded;
        self.nodes_visited += 1;
        self.ancestors[self.ancestor_len] = ref;
        self.ancestor_len += 1;
    }

    fn walk(self: *WalkCtx, ref: lexer.ObjRef, inh: Inherited, depth: u8) PdfError!void {
        if (depth >= 32) return PdfError.DepthExceeded;
        try self.pushAncestor(ref);
        defer self.ancestor_len -= 1;

        const saved_scratch = self.scratch;
        defer self.scratch = saved_scratch;

        const node_val = try self.doc.resolveObjNoDecrypt(ref, self.scratch);
        const dict = node_val.asDict() orelse return PdfError.InvalidPageTree;
        const dict_work = types.scratchAfter(self.scratch, dict);

        var cur = inh;
        if (try lexer.dictLookup(dict, "MediaBox")) |mv| {
            const resolved = try self.doc.resolve(mv, dict_work);
            if (resolved.asArray()) |a| cur.media_box = try parseRectArray(a);
        }
        if (try lexer.dictLookup(dict, "CropBox")) |cv| {
            const resolved = try self.doc.resolve(cv, dict_work);
            if (resolved.asArray()) |a| cur.crop_box = try parseRectArray(a);
        }
        if (try lexer.dictLookup(dict, "Rotate")) |rv| {
            const resolved = try self.doc.resolve(rv, dict_work);
            if (resolved.asInt()) |deg| cur.rotate = normalizeRotate(deg);
        }
        if (try lexer.dictLookup(dict, "Resources")) |_| {
            cur.resources_owner_ref = ref;
        }

        const type_val = (try lexer.dictLookup(dict, "Type")) orelse return PdfError.InvalidPageTree;
        const type_name = type_val.asName() orelse return PdfError.InvalidPageTree;

        if (lexer.nameEql(type_name, "Pages")) {
            const kids_val = (try lexer.dictLookup(dict, "Kids")) orelse return PdfError.InvalidPageTree;
            const kids_resolved = try self.doc.resolve(kids_val, dict_work);
            const kids_arr = kids_resolved.asArray() orelse return PdfError.InvalidPageTree;
            self.scratch = types.scratchAfter(dict_work, kids_arr);
            var it = lexer.ArrayIter.init(kids_arr);
            while (try it.next()) |kid| {
                const kid_ref = kid.asRef() orelse return PdfError.InvalidPageTree;
                try self.walk(kid_ref, cur, depth + 1);
                if (self.target_index != null and self.found_page != null) return;
            }
        } else if (lexer.nameEql(type_name, "Page")) {
            const raw_mb = cur.media_box orelse default_media_box;
            const mb = if (raw_mb.isEmpty()) default_media_box else raw_mb;
            const cb = if (cur.crop_box) |c| mb.intersect(c) else mb;
            const info = PageInfo{
                .ref = ref,
                .page_index = self.count,
                .media_box = mb,
                .crop_box = if (cb.isEmpty()) mb else cb,
                .rotate = cur.rotate orelse 0,
                .resources_owner_ref = cur.resources_owner_ref,
            };
            if (self.target_index) |ti| {
                if (ti == self.count) self.found_page = info;
            }
            if (self.out_pages) |slice| {
                if (self.count < slice.len) slice[self.count] = info;
            }
            self.count += 1;
        } else {
            return PdfError.InvalidPageTree;
        }
    }
};

fn getPagesRootRef(doc: *const xref.Document, scratch: []u8) PdfError!lexer.ObjRef {
    const root_ref = doc.root_ref orelse return PdfError.InvalidPageTree;
    const catalog = try doc.resolveObjNoDecrypt(root_ref, scratch);
    const cat_dict = catalog.asDict() orelse return PdfError.InvalidPageTree;
    const pages_val = (try lexer.dictLookup(cat_dict, "Pages")) orelse return PdfError.InvalidPageTree;
    return pages_val.asRef() orelse return PdfError.InvalidPageTree;
}

pub fn countPages(doc: *const xref.Document, scratch: []u8) PdfError!u32 {
    const pages_ref = try getPagesRootRef(doc, scratch);
    var ctx = WalkCtx{ .doc = doc, .scratch = scratch };
    try ctx.walk(pages_ref, .{}, 0);
    return ctx.count;
}

pub fn getPage(doc: *const xref.Document, page_index: u32, scratch: []u8) PdfError!PageInfo {
    const pages_ref = try getPagesRootRef(doc, scratch);
    var ctx = WalkCtx{ .doc = doc, .scratch = scratch, .target_index = page_index };
    try ctx.walk(pages_ref, .{}, 0);
    return ctx.found_page orelse PdfError.PageOutOfRange;
}

pub fn collectPages(doc: *const xref.Document, out_pages: []PageInfo, scratch: []u8) PdfError![]PageInfo {
    const pages_ref = try getPagesRootRef(doc, scratch);
    var ctx = WalkCtx{ .doc = doc, .scratch = scratch, .out_pages = out_pages };
    try ctx.walk(pages_ref, .{}, 0);
    const n = @min(@as(usize, ctx.count), out_pages.len);
    return out_pages[0..n];
}

/// Lazily resolves the page's `/Resources` dictionary (either directly on the
/// page or inherited from an ancestor `/Pages` node) using `scratch`.
pub fn resolvePageResources(
    doc: *const xref.Document,
    page: PageInfo,
    scratch: []u8,
) PdfError!?[]const u8 {
    const owner_ref = page.resources_owner_ref orelse return null;
    const owner_val = try doc.resolveObjNoDecrypt(owner_ref, scratch);
    const owner_dict = owner_val.asDict() orelse return null;
    const work = types.scratchAfter(scratch, owner_dict);
    const res_val = (try lexer.dictLookup(owner_dict, "Resources")) orelse return null;
    const resolved = try doc.resolve(res_val, work);
    return resolved.asDict();
}

/// Returns the catalog `/ViewerPreferences /Direction` hint (`.r2l` or `.l2r`).
pub fn getViewerDirection(doc: *const xref.Document, scratch: []u8) ViewerDirection {
    const root_ref = doc.root_ref orelse return .l2r;
    const cat = doc.resolveObjNoDecrypt(root_ref, scratch) catch return .l2r;
    const cdict = cat.asDict() orelse return .l2r;
    const work = types.scratchAfter(scratch, cdict);
    const vpv = (lexer.dictLookup(cdict, "ViewerPreferences") catch null) orelse return .l2r;
    const vp_obj = doc.resolve(vpv, work) catch return .l2r;
    const vp_dict = vp_obj.asDict() orelse return .l2r;
    const dir_v = (lexer.dictLookup(vp_dict, "Direction") catch null) orelse return .l2r;
    const dir_name = dir_v.asName() orelse return .l2r;
    if (lexer.nameEql(dir_name, "R2L")) return .r2l;
    return .l2r;
}

/// Concatenates one or more content streams belonging to `page` into `out`.
pub fn loadPageContents(
    doc: *const xref.Document,
    page: PageInfo,
    out: []u8,
    scratch: []u8,
) PdfError![]u8 {
    const page_val = try doc.resolveObjNoDecrypt(page.ref, scratch);
    const page_dict = page_val.asDict() orelse return PdfError.InvalidPageTree;
    const cval = (try lexer.dictLookup(page_dict, "Contents")) orelse return out[0..0];
    const work = types.scratchAfter(scratch, page_dict);
    switch (cval) {
        .ref => |r| {
            const obj = try doc.resolveObjNoDecrypt(r, work);
            switch (obj) {
                .stream => |s| return doc.decodeStreamBytes(s, r.num, r.gen, out, types.scratchAfter(work, s.raw_data)),
                .array => |arr| return loadContentArray(doc, arr, out, types.scratchAfter(work, arr)),
                else => return PdfError.InvalidContentStream,
            }
        },
        .array => |arr| return loadContentArray(doc, arr, out, types.scratchAfter(work, arr)),
        .stream => |s| return doc.decodeStreamBytes(s, page.ref.num, page.ref.gen, out, types.scratchAfter(work, s.raw_data)),
        else => return PdfError.InvalidContentStream,
    }
}

fn loadContentArray(
    doc: *const xref.Document,
    arr_bytes: []const u8,
    out: []u8,
    scratch: []u8,
) PdfError![]u8 {
    var it = lexer.ArrayIter.init(arr_bytes);
    var w: usize = 0;
    while (try it.next()) |elem| {
        const ref = elem.asRef() orelse continue;
        const obj = try doc.resolveObjNoDecrypt(ref, scratch);
        const stm = switch (obj) {
            .stream => |s| s,
            else => return PdfError.InvalidContentStream,
        };
        if (w > 0) {
            if (w >= out.len) return PdfError.BufferTooSmall;
            out[w] = '\n';
            w += 1;
        }
        const piece = try doc.decodeStreamBytes(stm, ref.num, ref.gen, out[w..], types.scratchAfter(scratch, stm.raw_data));
        w += piece.len;
    }
    return out[0..w];
}

/// Extracts clickable `/Subtype /Link` annotations from a page's `/Annots` array.
pub fn extractPageLinks(
    doc: *const xref.Document,
    page: PageInfo,
    pages_list: []const PageInfo,
    out_links: []PageLink,
    scratch: []u8,
) PdfError![]PageLink {
    const page_val = try doc.resolveObjNoDecrypt(page.ref, scratch);
    const page_dict = page_val.asDict() orelse return out_links[0..0];
    const pwork = types.scratchAfter(scratch, page_dict);
    const annots_v = (try lexer.dictLookup(page_dict, "Annots")) orelse return out_links[0..0];
    const annots_obj = try doc.resolve(annots_v, pwork);
    const annots_arr = annots_obj.asArray() orelse return out_links[0..0];
    const awork = types.scratchAfter(pwork, annots_arr);

    var it = lexer.ArrayIter.init(annots_arr);
    var count: usize = 0;
    while (try it.next()) |elem| {
        if (count >= out_links.len) break;
        const annot_ref = elem.asRef() orelse page.ref;
        const annot_obj = doc.resolve(elem, awork) catch continue;
        const adict = annot_obj.asDict() orelse continue;
        const sub_v = (lexer.dictLookup(adict, "Subtype") catch null) orelse continue;
        const sub = sub_v.asName() orelse continue;
        if (!lexer.nameEql(sub, "Link")) continue;

        const sub_work = types.scratchAfter(awork, adict);
        const rect_v = (lexer.dictLookup(adict, "Rect") catch null) orelse continue;
        const rect_obj = doc.resolve(rect_v, sub_work) catch continue;
        const rect_arr = rect_obj.asArray() orelse continue;
        const rect = parseRectArray(rect_arr) catch continue;

        var link = PageLink{ .rect = rect };
        if (resolveOutlineDest(doc, adict, sub_work) catch null) |dref| {
            link.dest_ref = dref;
            for (pages_list) |pg| {
                if (pg.ref.eql(dref)) {
                    link.dest_page = pg.page_index;
                    break;
                }
            }
        }
        if (lexer.dictLookup(adict, "A") catch null) |av| {
            if (doc.resolve(av, sub_work)) |aobj| {
                if (aobj.asDict()) |act_d| {
                    const act_work = types.scratchAfter(sub_work, act_d);
                    if (lexer.dictLookup(act_d, "URI") catch null) |uv| {
                        const str_ref = uv.asRef() orelse annot_ref;
                        if (doc.resolve(uv, act_work)) |uobj| {
                            if (uobj.asString()) |sv| {
                                var raw_uri: [256]u8 = undefined;
                                const raw = doc.decodeStringBytes(sv, str_ref.num, str_ref.gen, &raw_uri) catch &.{};
                                link.uri.len = types.copyUtf8Truncated(&link.uri.data, raw);
                            }
                        } else |_| {}
                    }
                }
            } else |_| {}
        }
        out_links[count] = link;
        count += 1;
    }
    return out_links[0..count];
}

/// Extracts outline bookmarks from `/Catalog -> /Outlines` with cycle detection.
pub fn extractOutlines(
    doc: *const xref.Document,
    pages: []const PageInfo,
    out_items: []OutlineItem,
    scratch: []u8,
) PdfError![]OutlineItem {
    const root_ref = doc.root_ref orelse return out_items[0..0];
    const catalog = try doc.resolveObjNoDecrypt(root_ref, scratch);
    const cat_dict = catalog.asDict() orelse return out_items[0..0];
    const cat_work = types.scratchAfter(scratch, cat_dict);
    const out_val = (try lexer.dictLookup(cat_dict, "Outlines")) orelse return out_items[0..0];
    const out_obj = try doc.resolve(out_val, cat_work);
    const out_dict = out_obj.asDict() orelse return out_items[0..0];
    const first_val = (try lexer.dictLookup(out_dict, "First")) orelse return out_items[0..0];
    const first_ref = first_val.asRef() orelse return out_items[0..0];

    var visited: [1024]u32 = undefined;
    var vis_len: usize = 0;
    var count: usize = 0;
    try walkOutlineSiblings(doc, pages, first_ref, 0, out_items, &count, &visited, &vis_len, scratch);
    return out_items[0..count];
}

fn walkOutlineSiblings(
    doc: *const xref.Document,
    pages: []const PageInfo,
    start_ref: lexer.ObjRef,
    depth: u8,
    out_items: []OutlineItem,
    count: *usize,
    visited: *[1024]u32,
    vis_len: *usize,
    scratch: []u8,
) PdfError!void {
    if (depth >= 16) return PdfError.DepthExceeded;
    var cur_opt: ?lexer.ObjRef = start_ref;
    while (cur_opt) |ref| {
        for (visited[0..vis_len.*]) |v| {
            if (v == ref.num) return PdfError.CycleDetected;
        }
        if (vis_len.* >= visited.len) return PdfError.LimitExceeded;
        visited[vis_len.*] = ref.num;
        vis_len.* += 1;

        const val = try doc.resolveObjNoDecrypt(ref, scratch);
        const dict = val.asDict() orelse break;
        const child_scratch = types.scratchAfter(scratch, dict);

        if (count.* < out_items.len) {
            var item = OutlineItem{ .ref = ref, .depth = depth };
            if (try lexer.dictLookup(dict, "Title")) |tv| {
                const str_ref = tv.asRef() orelse ref;
                const resolved_tv = doc.resolve(tv, child_scratch) catch .null_val;
                if (resolved_tv.asString()) |sv| {
                    var raw_buf: [256]u8 = undefined;
                    const raw = doc.decodeStringBytes(sv, str_ref.num, str_ref.gen, &raw_buf) catch &.{};
                    const utf8 = decodePdfTextString(raw, &item.title.data) catch item.title.data[0..0];
                    item.title.len = utf8.len;
                }
            }
            if (try resolveOutlineDest(doc, dict, child_scratch)) |dest_ref| {
                item.dest_ref = dest_ref;
                for (pages) |pg| {
                    if (pg.ref.eql(dest_ref)) {
                        item.page_index = pg.page_index;
                        break;
                    }
                }
            }
            out_items[count.*] = item;
            count.* += 1;
        }

        const first_child_ref = if (try lexer.dictLookup(dict, "First")) |fv| fv.asRef() else null;
        const next_ref = if (try lexer.dictLookup(dict, "Next")) |nv| nv.asRef() else null;
        if (first_child_ref) |child_ref| {
            try walkOutlineSiblings(doc, pages, child_ref, depth + 1, out_items, count, visited, vis_len, scratch);
        }
        cur_opt = next_ref;
    }
}

fn resolveDestValue(doc: *const xref.Document, dv: lexer.Value, scratch: []u8) PdfError!?lexer.ObjRef {
    const res = try doc.resolve(dv, scratch);
    if (res.asArray()) |arr| {
        var it = lexer.ArrayIter.init(arr);
        if (try it.next()) |first| return first.asRef();
        return null;
    }
    if (res.asDict()) |dd| {
        const dwork = types.scratchAfter(scratch, dd);
        if (try lexer.dictLookup(dd, "D")) |inner_d| {
            const inner_res = try doc.resolve(inner_d, dwork);
            if (inner_res.asArray()) |arr| {
                var it = lexer.ArrayIter.init(arr);
                if (try it.next()) |first| return first.asRef();
            }
        }
        return null;
    }
    var name_buf: [128]u8 = undefined;
    const dest_name: []const u8 = if (res.asString()) |sv|
        sv.decode(&name_buf) catch return null
    else if (res.asName()) |n|
        n
    else
        return null;
    return resolveNamedDest(doc, dest_name, scratch);
}

fn resolveNamedDest(doc: *const xref.Document, dest_name: []const u8, scratch: []u8) PdfError!?lexer.ObjRef {
    const root_ref = doc.root_ref orelse return null;
    const cat = try doc.resolveObjNoDecrypt(root_ref, scratch);
    const cdict = cat.asDict() orelse return null;
    const cwork = types.scratchAfter(scratch, cdict);

    // 1. Legacy PDF 1.1 /Catalog -> /Dests dictionary
    if (try lexer.dictLookup(cdict, "Dests")) |dests_v| {
        const dobj = try doc.resolve(dests_v, cwork);
        if (dobj.asDict()) |ddict| {
            const dwork = types.scratchAfter(cwork, ddict);
            if (try lexer.dictLookup(ddict, dest_name)) |entry| {
                return resolveDestTarget(doc, entry, dwork);
            }
        }
    }

    // 2. PDF 1.2+ /Catalog -> /Names -> /Dests name tree
    const names_v = (try lexer.dictLookup(cdict, "Names")) orelse return null;
    const names_obj = try doc.resolve(names_v, cwork);
    const names_dict = names_obj.asDict() orelse return null;
    const nwork = types.scratchAfter(cwork, names_dict);
    const dests_tree_v = (try lexer.dictLookup(names_dict, "Dests")) orelse return null;
    return searchNameTree(doc, dests_tree_v, dest_name, nwork, 0);
}

fn resolveDestTarget(doc: *const xref.Document, val: lexer.Value, scratch: []u8) PdfError!?lexer.ObjRef {
    const res = try doc.resolve(val, scratch);
    if (res.asArray()) |arr| {
        var it = lexer.ArrayIter.init(arr);
        if (try it.next()) |first| return first.asRef();
    } else if (res.asDict()) |d| {
        const dwork = types.scratchAfter(scratch, d);
        if (try lexer.dictLookup(d, "D")) |inner| {
            const ires = try doc.resolve(inner, dwork);
            if (ires.asArray()) |arr| {
                var it = lexer.ArrayIter.init(arr);
                if (try it.next()) |first| return first.asRef();
            }
        }
    }
    return null;
}

fn searchNameTree(
    doc: *const xref.Document,
    node_val: lexer.Value,
    target: []const u8,
    scratch: []u8,
    depth: u8,
) PdfError!?lexer.ObjRef {
    if (depth >= 16) return null;
    const node = try doc.resolve(node_val, scratch);
    const dict = node.asDict() orelse return null;
    const work = types.scratchAfter(scratch, dict);

    // Optional /Limits [min max] pruning
    if (try lexer.dictLookup(dict, "Limits")) |lv| {
        const lres = try doc.resolve(lv, work);
        if (lres.asArray()) |larr| {
            var lit = lexer.ArrayIter.init(larr);
            var min_b: [128]u8 = undefined;
            var max_b: [128]u8 = undefined;
            const lo_v = try lit.next();
            const hi_v = try lit.next();
            if (lo_v != null and hi_v != null) {
                if (lo_v.?.asString()) |los| {
                    if (hi_v.?.asString()) |his| {
                        const lo = los.decode(&min_b) catch &.{};
                        const hi = his.decode(&max_b) catch &.{};
                        if (std.mem.order(u8, target, lo) == .lt or std.mem.order(u8, target, hi) == .gt) {
                            return null;
                        }
                    }
                }
            }
        }
    }

    if (try lexer.dictLookup(dict, "Names")) |nv| {
        const nres = try doc.resolve(nv, work);
        if (nres.asArray()) |narr| {
            const nwork = types.scratchAfter(work, narr);
            var it = lexer.ArrayIter.init(narr);
            var kbuf: [128]u8 = undefined;
            while (try it.next()) |kv| {
                const vv = (try it.next()) orelse break;
                if (kv.asString()) |sv| {
                    const k = sv.decode(&kbuf) catch continue;
                    if (std.mem.eql(u8, k, target)) {
                        return resolveDestTarget(doc, vv, nwork);
                    }
                }
            }
        }
    }

    if (try lexer.dictLookup(dict, "Kids")) |kv| {
        const kres = try doc.resolve(kv, work);
        if (kres.asArray()) |karr| {
            const kwork = types.scratchAfter(work, karr);
            var it = lexer.ArrayIter.init(karr);
            while (try it.next()) |kid| {
                if (try searchNameTree(doc, kid, target, kwork, depth + 1)) |found| {
                    return found;
                }
            }
        }
    }
    return null;
}

fn resolveOutlineDest(doc: *const xref.Document, dict: []const u8, scratch: []u8) PdfError!?lexer.ObjRef {
    if (try lexer.dictLookup(dict, "Dest")) |dv| {
        if (try resolveDestValue(doc, dv, scratch)) |r| return r;
    }
    if (try lexer.dictLookup(dict, "A")) |av| {
        const res = try doc.resolve(av, scratch);
        if (res.asDict()) |ad| {
            const ad_work = types.scratchAfter(scratch, ad);
            if (try lexer.dictLookup(ad, "D")) |dv| {
                if (try resolveDestValue(doc, dv, ad_work)) |r| return r;
            }
        }
    }
    return null;
}

/// Extracts document metadata from trailer `/Info` dictionary and optional XMP stream.
pub fn extractMetadata(doc: *const xref.Document, scratch: []u8) PdfError!Metadata {
    var meta = Metadata{};
    if (doc.info_ref) |iref| {
        const val = try doc.resolveObjNoDecrypt(iref, scratch);
        if (val.asDict()) |dict| {
            const info_work = types.scratchAfter(scratch, dict);
            meta.title.len = readInfoField(doc, dict, "Title", iref, &meta.title.data, info_work);
            meta.author.len = readInfoField(doc, dict, "Author", iref, &meta.author.data, info_work);
            meta.subject.len = readInfoField(doc, dict, "Subject", iref, &meta.subject.data, info_work);
            meta.keywords.len = readInfoField(doc, dict, "Keywords", iref, &meta.keywords.data, info_work);
            meta.creator.len = readInfoField(doc, dict, "Creator", iref, &meta.creator.data, info_work);
            meta.producer.len = readInfoField(doc, dict, "Producer", iref, &meta.producer.data, info_work);
            meta.creation_date.len = readInfoField(doc, dict, "CreationDate", iref, &meta.creation_date.data, info_work);
            meta.mod_date.len = readInfoField(doc, dict, "ModDate", iref, &meta.mod_date.data, info_work);
        }
    }

    // Fallback to XMP /Metadata stream in catalog if title or author empty.
    if (meta.title.len == 0 or meta.author.len == 0) {
        if (doc.root_ref) |rref| {
            if (doc.resolveObjNoDecrypt(rref, scratch)) |cat| {
                if (cat.asDict()) |cd| {
                    if ((lexer.dictLookup(cd, "Metadata") catch null)) |mv| {
                        if (mv.asRef()) |mref| {
                            if (doc.resolveObjNoDecrypt(mref, scratch)) |mobj| {
                                if (mobj == .stream) {
                                    const has_filter = (lexer.dictLookup(mobj.stream.dict_bytes, "Filter") catch null) != null;
                                    const xmp_opt: ?[]const u8 = if (doc.sec == null and !has_filter)
                                        mobj.stream.raw_data
                                    else if (scratch.len >= 64) blk: {
                                        const half = scratch.len / 2;
                                        break :blk doc.decodeStreamBytes(
                                            mobj.stream,
                                            mref.num,
                                            mref.gen,
                                            scratch[0..half],
                                            scratch[half..],
                                        ) catch null;
                                    } else null;
                                    if (xmp_opt) |xmp| {
                                        if (meta.title.len == 0) {
                                            if (extractXmpTag(xmp, "dc:title")) |t| {
                                                meta.title.len = types.copyUtf8Truncated(&meta.title.data, t);
                                            }
                                        }
                                        if (meta.author.len == 0) {
                                            if (extractXmpTag(xmp, "dc:creator")) |a| {
                                                meta.author.len = types.copyUtf8Truncated(&meta.author.data, a);
                                            }
                                        }
                                    }
                                }
                            } else |_| {}
                        }
                    }
                }
            } else |_| {}
        }
    }
    return meta;
}

fn readInfoField(
    doc: *const xref.Document,
    dict: []const u8,
    key: []const u8,
    ref: lexer.ObjRef,
    out: []u8,
    scratch: []u8,
) usize {
    const v = (lexer.dictLookup(dict, key) catch return 0) orelse return 0;
    const str_ref = v.asRef() orelse ref;
    const resolved = doc.resolve(v, scratch) catch return 0;
    const sv = resolved.asString() orelse return 0;
    var raw_buf: [256]u8 = undefined;
    const raw = doc.decodeStringBytes(sv, str_ref.num, str_ref.gen, &raw_buf) catch return 0;
    const utf8 = decodePdfTextString(raw, out) catch return 0;
    return utf8.len;
}

pub fn extractXmpTag(xmp: []const u8, tag: []const u8) ?[]const u8 {
    var open_buf: [64]u8 = undefined;
    const open = std.fmt.bufPrint(&open_buf, "<{s}", .{tag}) catch return null;
    const start_pos = std.mem.indexOf(u8, xmp, open) orelse return null;
    const gt = std.mem.indexOfScalarPos(u8, xmp, start_pos, '>') orelse return null;
    var close_buf: [64]u8 = undefined;
    const close = std.fmt.bufPrint(&close_buf, "</{s}>", .{tag}) catch return null;
    const end_pos = std.mem.indexOfPos(u8, xmp, gt + 1, close) orelse return null;
    const inner = xmp[gt + 1 .. end_pos];
    // Handle nested <rdf:li ...>text</rdf:li>
    if (std.mem.indexOf(u8, inner, "<rdf:li")) |li_start| {
        const li_gt = std.mem.indexOfScalarPos(u8, inner, li_start, '>') orelse return null;
        const li_end = std.mem.indexOfPos(u8, inner, li_gt + 1, "</rdf:li>") orelse return null;
        return std.mem.trim(u8, inner[li_gt + 1 .. li_end], " \t\r\n");
    }
    return std.mem.trim(u8, inner, " \t\r\n");
}

/// Decodes a PDF text string (UTF-16BE with BOM, UTF-8 with BOM, or PDFDocEncoding) to UTF-8.
pub fn decodePdfTextString(raw: []const u8, out: []u8) PdfError![]u8 {
    if (raw.len >= 3 and raw[0] == 0xEF and raw[1] == 0xBB and raw[2] == 0xBF) {
        const s = raw[3..];
        const take = types.copyUtf8Truncated(out, s);
        return out[0..take];
    }
    if (raw.len >= 2 and raw[0] == 0xFE and raw[1] == 0xFF) {
        var i: usize = 2;
        var w: usize = 0;
        while (i + 1 < raw.len) {
            const u16_val = std.mem.readInt(u16, raw[i..][0..2], .big);
            i += 2;
            var cp: u21 = u16_val;
            if (u16_val >= 0xD800 and u16_val <= 0xDBFF and i + 1 < raw.len) {
                const lo = std.mem.readInt(u16, raw[i..][0..2], .big);
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    cp = 0x10000 + (@as(u21, u16_val - 0xD800) << 10) + (lo - 0xDC00);
                    i += 2;
                }
            }
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &enc) catch continue;
            if (n > out.len - w) break;
            @memcpy(out[w .. w + n], enc[0..n]);
            w += n;
        }
        return out[0..w];
    }
    var w: usize = 0;
    for (raw) |b| {
        const cp = pdfDocToUnicode(b);
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc) catch continue;
        if (n > out.len - w) break;
        @memcpy(out[w .. w + n], enc[0..n]);
        w += n;
    }
    return out[0..w];
}

pub fn pdfDocToUnicode(b: u8) u21 {
    if (b < 0x80 or b >= 0xA1) return b;
    return switch (b) {
        0x80 => 0x2022, // bullet
        0x81 => 0x2020, // dagger
        0x82 => 0x2021, // daggerdbl
        0x83 => 0x2026, // ellipsis
        0x84 => 0x2014, // emdash
        0x85 => 0x2013, // endash
        0x86 => 0x0192, // florin
        0x87 => 0x2044, // fraction
        0x88 => 0x2039, // guilsinglleft
        0x89 => 0x203A, // guilsinglright
        0x8A => 0x2212, // minus
        0x8B => 0x2030, // perthousand
        0x8C => 0x201E, // quotedblbase
        0x8D => 0x201C, // quotedblleft
        0x8E => 0x201D, // quotedblright
        0x8F => 0x2018, // quoteleft
        0x90 => 0x2019, // quoteright
        0x91 => 0x201A, // quotesinglbase
        0x92 => 0x2122, // trademark
        0x93 => 0xFB01, // fi
        0x94 => 0xFB02, // fl
        0x95 => 0x0141, // Lslash
        0x96 => 0x0152, // OE
        0x97 => 0x0160, // Scaron
        0x98 => 0x0178, // Ydieresis
        0x99 => 0x017D, // Zcaron
        0x9A => 0x0131, // dotlessi
        0x9B => 0x0142, // lslash
        0x9C => 0x0153, // oe
        0x9D => 0x0161, // scaron
        0x9E => 0x017E, // zcaron
        0xA0 => 0x20AC, // Euro
        else => b,
    };
}
