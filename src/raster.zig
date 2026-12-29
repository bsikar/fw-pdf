//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap PDF vector path, text glyph, and XObject image rasterizer
//! targeting bounded-RAM grayscale `BandCanvas` strips.

const std = @import("std");
const types = @import("types.zig");
const lexer = @import("lexer.zig");
const xref = @import("xref.zig");
const pages = @import("pages.zig");
const content = @import("content.zig");
const font_mod = @import("font.zig");
const filters = @import("filters.zig");

const PdfError = types.PdfError;
const Matrix = types.Matrix;
const Point = types.Point;
const Rect = types.Rect;
const BandCanvas = types.BandCanvas;

const Edge = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    dir: i8,
};

const max_edges = 512;

/// Computes the initial PDF user-space -> device-pixel transform for a page.
pub fn pageToDeviceMatrix(crop_box: Rect, rotate: i32, out_w: u32, out_h: u32) Matrix {
    const raw = if (crop_box.isEmpty()) pages.default_media_box else crop_box;
    const cb = raw.normalize();
    const pw = @max(1.0, cb.width());
    const ph = @max(1.0, cb.height());
    const dw: f32 = @floatFromInt(out_w);
    const dh: f32 = @floatFromInt(out_h);

    const shift = Matrix.translate(-cb.x0, -cb.y0);
    const rot = @mod(rotate, 360);
    return switch (rot) {
        90 => shift.multiply(.{ .a = 0, .b = dh / pw, .c = dw / ph, .d = 0, .e = 0, .f = 0 }),
        180 => shift.multiply(.{ .a = -dw / pw, .b = 0, .c = 0, .d = dh / ph, .e = dw, .f = 0 }),
        270 => shift.multiply(.{ .a = 0, .b = -dh / pw, .c = -dw / ph, .d = 0, .e = dw, .f = dh }),
        else => shift.multiply(.{ .a = dw / pw, .b = 0, .c = 0, .d = -dh / ph, .e = 0, .f = dh }),
    };
}

const PageRenderCtx = struct {
    doc: *const xref.Document,
    page: pages.PageInfo,
    canvas: *BandCanvas,
    scratch: []u8,
    interp: *content.Interpreter,
    resources_dict: ?[]const u8 = null,
    depth: u8 = 0,
    active_forms: [8]lexer.ObjRef = undefined,
    active_form_len: u8 = 0,
    form_calls: u32 = 0,
    ops_budget: usize = 200_000,
    cached_font_name: types.FixedBuf(32) = .{},
    cached_font: font_mod.PdfFont = .{},
    has_cached_font: bool = false,
    form_err: ?PdfError = null,

    fn sink(self: *PageRenderCtx) content.RenderSink {
        return .{
            .ctx = self,
            .onFillPath = onFillPath,
            .onStrokePath = onStrokePath,
            .onTextRun = onTextRun,
            .onXObject = onXObject,
            .onInlineImage = onInlineImage,
        };
    }

    fn resolveFont(self: *PageRenderCtx, name: []const u8) *const font_mod.PdfFont {
        if (self.has_cached_font and std.mem.eql(u8, self.cached_font_name.slice(), name)) {
            return &self.cached_font;
        }
        self.cached_font = .{};
        self.cached_font_name.clear();
        self.cached_font_name.appendSlice(name[0..@min(name.len, 32)]) catch {};
        self.has_cached_font = true;

        const res_d = self.resources_dict orelse return &self.cached_font;
        const font_entry = (lexer.dictLookup(res_d, "Font") catch null) orelse return &self.cached_font;
        const font_tbl_val = self.doc.resolve(font_entry, self.scratch) catch return &self.cached_font;
        const font_tbl = font_tbl_val.asDict() orelse return &self.cached_font;
        const tbl_work = types.scratchAfter(self.scratch, font_tbl);
        const fval = (lexer.dictLookup(font_tbl, name) catch null) orelse return &self.cached_font;
        const fobj = self.doc.resolve(fval, tbl_work) catch return &self.cached_font;
        const fdict = fobj.asDict() orelse return &self.cached_font;
        self.cached_font = font_mod.PdfFont.parse(self.doc, fdict, tbl_work) catch .{};
        return &self.cached_font;
    }

    fn onFillPath(ptr: *anyopaque, st: *const content.GraphicsState, path: *const content.Path, even_odd: bool) void {
        const self: *PageRenderCtx = @ptrCast(@alignCast(ptr));
        fillPath(self.canvas, path, st.ctm, st.clip_rect, st.fill_color.toGray(), even_odd);
    }

    fn onStrokePath(ptr: *anyopaque, st: *const content.GraphicsState, path: *const content.Path) void {
        const self: *PageRenderCtx = @ptrCast(@alignCast(ptr));
        const scale = @sqrt(@abs(st.ctm.determinant()));
        const raw_w = st.line_width * scale;
        const dev_w = if (std.math.isFinite(raw_w)) @max(1.0, raw_w) else 1.0;
        strokePath(self.canvas, path, st.ctm, st.clip_rect, st.stroke_color.toGray(), dev_w);
    }

    fn onTextRun(ptr: *anyopaque, st: *const content.GraphicsState, tm: Matrix, raw: []const u8) f32 {
        const self: *PageRenderCtx = @ptrCast(@alignCast(ptr));
        const pdf_font = self.resolveFont(st.font_name.slice());

        const gray = st.fill_color.toGray();
        const combined = tm.multiply(st.ctm);
        const hscale = st.horiz_scale / 100.0;
        var adv_user: f32 = 0.0;

        var i: usize = 0;
        while (pdf_font.nextGlyph(raw, &i)) |g| {
            const cp = g.cp;
            const gw = pdf_font.glyphWidth(g.code) / 1000.0;
            const glyph_w = gw * st.font_size * hscale;
            const glyph_h = @abs(st.font_size);

            if (st.render_mode != 3 and cp > 0x20) {
                const origin = combined.transformPoint(.{ .x = adv_user, .y = st.rise });
                const top_pt = combined.transformPoint(.{ .x = adv_user + glyph_w, .y = st.rise + glyph_h });
                drawBitmapGlyph(self.canvas, cp, origin, top_pt, st.clip_rect, gray);
            }
            adv_user += glyph_w + st.char_space * hscale;
            if (g.code == ' ' or cp == ' ') adv_user += st.word_space * hscale;
        }
        return adv_user;
    }

    fn onXObject(ptr: *anyopaque, st: *const content.GraphicsState, name: []const u8) void {
        const self: *PageRenderCtx = @ptrCast(@alignCast(ptr));
        if (self.form_err != null) return;
        const res_d = self.resources_dict orelse return;
        const xobj_entry = (lexer.dictLookup(res_d, "XObject") catch null) orelse return;
        const xobj_tbl_val = self.doc.resolve(xobj_entry, self.scratch) catch return;
        const xobj_tbl = xobj_tbl_val.asDict() orelse return;
        const tbl_work = types.scratchAfter(self.scratch, xobj_tbl);
        const ref_val = (lexer.dictLookup(xobj_tbl, name) catch null) orelse return;
        const ref = ref_val.asRef() orelse return;
        const obj = self.doc.resolveObjNoDecrypt(ref, tbl_work) catch return;
        const stm = switch (obj) {
            .stream => |s| s,
            else => return,
        };
        const sub_val = (lexer.dictLookup(stm.dict_bytes, "Subtype") catch null) orelse return;
        const sub = sub_val.asName() orelse return;

        if (lexer.nameEql(sub, "Image")) {
            self.renderImageXObject(st, stm, ref);
        } else if (lexer.nameEql(sub, "Form")) {
            self.renderFormXObject(st, stm, ref);
        }
    }

    fn renderImageXObject(
        self: *PageRenderCtx,
        st: *const content.GraphicsState,
        stm: lexer.StreamVal,
        ref: lexer.ObjRef,
    ) void {
        const w_raw = (lexer.dictLookup(stm.dict_bytes, "Width") catch return) orelse return;
        const h_raw = (lexer.dictLookup(stm.dict_bytes, "Height") catch return) orelse return;
        const w_val = self.doc.resolve(w_raw, self.scratch) catch return;
        const h_val = self.doc.resolve(h_raw, self.scratch) catch return;
        const w = w_val.asU32() orelse return;
        const h = h_val.asU32() orelse return;
        const is_mask: bool = if (lexer.dictLookup(stm.dict_bytes, "ImageMask") catch null) |mv| blk: {
            const mres = self.doc.resolve(mv, self.scratch) catch lexer.Value.null_val;
            break :blk mres.asBool() orelse false;
        } else false;
        const bpc: u32 = if (is_mask) 1 else if (lexer.dictLookup(stm.dict_bytes, "BitsPerComponent") catch null) |v| blk: {
            const bres = self.doc.resolve(v, self.scratch) catch lexer.Value.null_val;
            break :blk bres.asU32() orelse 8;
        } else 8;
        const comps: u8 = if (is_mask) 1 else detectImageComponentsResolved(self.doc, stm.dict_bytes, self.scratch);
        const invert = detectInvertDecode(self.doc, stm.dict_bytes, self.scratch);
        if (self.scratch.len < 256) return;
        const half = self.scratch.len / 2;
        const decoded = self.doc.decodeStreamBytes(stm, ref.num, ref.gen, self.scratch[0..half], self.scratch[half..]) catch return;
        if (is_mask) {
            blitImageMask(self.canvas, decoded, w, h, st.ctm, st.clip_rect, st.fill_color.toGray(), invert);
        } else {
            blitImageEx(self.canvas, decoded, w, h, bpc, comps, st.ctm, st.clip_rect, invert);
        }
    }

    fn renderFormXObject(
        self: *PageRenderCtx,
        st: *const content.GraphicsState,
        stm: lexer.StreamVal,
        ref: lexer.ObjRef,
    ) void {
        for (self.active_forms[0..self.active_form_len]) |active| {
            if (active.eql(ref)) {
                if (self.form_err == null) self.form_err = PdfError.CycleDetected;
                return;
            }
        }
        if (self.depth >= self.active_forms.len) {
            if (self.form_err == null) self.form_err = PdfError.DepthExceeded;
            return;
        }
        if (self.form_calls >= 256) {
            if (self.form_err == null) self.form_err = PdfError.LimitExceeded;
            return;
        }
        self.form_calls += 1;

        var form_m = Matrix.identity;
        if (lexer.dictLookup(stm.dict_bytes, "Matrix") catch null) |mv| {
            const mres = self.doc.resolve(mv, self.scratch) catch .null_val;
            if (mres.asArray()) |arr| {
                var it = lexer.ArrayIter.init(arr);
                var vals: [6]f32 = .{ 1, 0, 0, 1, 0, 0 };
                for (0..6) |i| {
                    if (it.next() catch null) |v| vals[i] = v.asF32() orelse vals[i];
                }
                const cand = Matrix{ .a = vals[0], .b = vals[1], .c = vals[2], .d = vals[3], .e = vals[4], .f = vals[5] };
                if (cand.isFinite()) form_m = cand;
            }
        }

        var form_bbox: ?Rect = null;
        if (lexer.dictLookup(stm.dict_bytes, "BBox") catch null) |bv| {
            const bres = self.doc.resolve(bv, self.scratch) catch .null_val;
            if (bres.asArray()) |arr| {
                form_bbox = pages.parseRectArray(arr) catch null;
            }
        }

        const has_filter = (lexer.dictLookup(stm.dict_bytes, "Filter") catch null) != null;
        var content_bytes: []const u8 = stm.raw_data;
        var child_scratch = self.scratch;
        if (self.doc.sec != null or has_filter) {
            if (self.scratch.len < 256) {
                if (self.form_err == null) self.form_err = PdfError.BufferTooSmall;
                return;
            }
            const half = self.scratch.len / 2;
            content_bytes = self.doc.decodeStreamBytes(
                stm,
                ref.num,
                ref.gen,
                self.scratch[0..half],
                self.scratch[half..],
            ) catch |err| {
                if (self.form_err == null) self.form_err = err;
                return;
            };
            child_scratch = self.scratch[content_bytes.len..];
        }

        const saved_scratch = self.scratch;
        const saved_res = self.resources_dict;
        const saved_depth = self.depth;
        const saved_active_len = self.active_form_len;
        var changed_res = false;

        // Reuse the single Interpreter via gstack save/restore (zero nested Interpreter stack frame!).
        const saved_gtop = self.interp.gtop;
        const saved_goverflow = self.interp.gstack_overflow;
        const saved_in_text = self.interp.in_text;
        const saved_tm = self.interp.text_matrix;
        const saved_tlm = self.interp.text_line_matrix;
        const saved_pending_clip = self.interp.pending_clip;
        const saved_op_len = self.interp.op_len;
        const saved_state = st.*;
        const pushed_gstack = self.interp.gtop + 1 < content.max_gstack;
        if (pushed_gstack) {
            self.interp.gtop += 1;
        }

        defer {
            self.scratch = saved_scratch;
            self.resources_dict = saved_res;
            self.depth = saved_depth;
            self.active_form_len = saved_active_len;
            if (changed_res) self.has_cached_font = false;
            self.interp.gtop = saved_gtop;
            self.interp.gstack[saved_gtop] = saved_state;
            self.interp.gstack_overflow = saved_goverflow;
            self.interp.in_text = saved_in_text;
            self.interp.text_matrix = saved_tm;
            self.interp.text_line_matrix = saved_tlm;
            self.interp.pending_clip = saved_pending_clip;
            self.interp.op_len = saved_op_len;
            self.interp.path.clear();
        }

        self.active_forms[self.active_form_len] = ref;
        self.active_form_len += 1;
        self.scratch = child_scratch;
        self.depth = saved_depth + 1;
        if (lexer.dictLookup(stm.dict_bytes, "Resources") catch null) |rv| {
            if (self.doc.resolve(rv, self.scratch)) |resolved| {
                if (resolved.asDict()) |d| {
                    self.resources_dict = d;
                    self.has_cached_font = false;
                    changed_res = true;
                    self.scratch = types.scratchAfter(self.scratch, d);
                }
            } else |_| {}
        }

        var child_state = saved_state;
        const next_ctm = form_m.multiply(saved_state.ctm);
        if (next_ctm.isFinite()) child_state.ctm = next_ctm;
        if (form_bbox) |bbox| {
            child_state.clip_rect = child_state.clip_rect.intersect(bbox.transform(child_state.ctm));
        }
        self.interp.gstack[self.interp.gtop] = child_state;
        self.interp.gstack_overflow = 0;
        self.interp.in_text = false;
        self.interp.text_matrix = Matrix.identity;
        self.interp.text_line_matrix = Matrix.identity;
        self.interp.pending_clip = false;
        self.interp.op_len = 0;
        self.interp.path.clear();

        self.interp.executeWithBudget(content_bytes, self.sink(), &self.ops_budget) catch |err| {
            if (self.form_err == null) self.form_err = err;
        };
    }

    fn onInlineImage(ptr: *anyopaque, st: *const content.GraphicsState, dict: []const u8, data: []const u8) void {
        const self: *PageRenderCtx = @ptrCast(@alignCast(ptr));
        const w_opt = (lexer.dictLookup(dict, "W") catch null) orelse (lexer.dictLookup(dict, "Width") catch null);
        const h_opt = (lexer.dictLookup(dict, "H") catch null) orelse (lexer.dictLookup(dict, "Height") catch null);
        const w = (w_opt orelse return).asU32() orelse return;
        const h = (h_opt orelse return).asU32() orelse return;
        const is_mask = if ((lexer.dictLookup(dict, "IM") catch null) orelse (lexer.dictLookup(dict, "ImageMask") catch null)) |mv|
            mv.asBool() orelse false
        else
            false;
        const bpc_opt = (lexer.dictLookup(dict, "BPC") catch null) orelse (lexer.dictLookup(dict, "BitsPerComponent") catch null);
        const bpc: u32 = if (is_mask) 1 else if (bpc_opt) |v| v.asU32() orelse 8 else 8;
        const comps: u8 = if (is_mask) 1 else detectImageComponents(dict);
        const invert = detectInvertDecode(null, dict, &.{});
        var img_bytes = data;
        if ((lexer.dictLookup(dict, "F") catch null) orelse (lexer.dictLookup(dict, "Filter") catch null)) |fv| {
            if (fv.asName()) |fname| {
                if (self.scratch.len >= 256) {
                    const half = self.scratch.len / 2;
                    if (filters.decodeSingleFilter(fname, data, null, self.scratch[0..half], self.scratch[half..])) |dec| {
                        img_bytes = dec;
                    } else |_| return;
                } else return;
            }
        }
        if (is_mask) {
            blitImageMask(self.canvas, img_bytes, w, h, st.ctm, st.clip_rect, st.fill_color.toGray(), invert);
        } else {
            blitImageEx(self.canvas, img_bytes, w, h, bpc, comps, st.ctm, st.clip_rect, invert);
        }
    }
};

fn detectImageComponents(dict: []const u8) u8 {
    const cs_v = (lexer.dictLookup(dict, "ColorSpace") catch null) orelse
        (lexer.dictLookup(dict, "CS") catch null) orelse return 1;
    return componentsFromColorSpace(cs_v);
}

fn detectImageComponentsResolved(doc: *const xref.Document, dict: []const u8, scratch: []u8) u8 {
    const cs_v = (lexer.dictLookup(dict, "ColorSpace") catch null) orelse
        (lexer.dictLookup(dict, "CS") catch null) orelse return 1;
    const res = doc.resolve(cs_v, scratch) catch cs_v;
    return componentsFromColorSpace(res);
}

fn componentsFromColorSpace(cs_v: lexer.Value) u8 {
    if (cs_v.asName()) |n| {
        if (lexer.nameEql(n, "DeviceRGB") or lexer.nameEql(n, "RGB")) return 3;
        if (lexer.nameEql(n, "DeviceCMYK") or lexer.nameEql(n, "CMYK")) return 4;
    } else if (cs_v.asArray()) |arr| {
        var it = lexer.ArrayIter.init(arr);
        if (it.next() catch null) |first| {
            if (first.asName()) |n| {
                if (lexer.nameEql(n, "CalRGB") or lexer.nameEql(n, "Lab")) return 3;
                if (lexer.nameEql(n, "DeviceRGB")) return 3;
                if (lexer.nameEql(n, "DeviceCMYK")) return 4;
            }
        }
    }
    return 1;
}

fn detectInvertDecode(doc_opt: ?*const xref.Document, dict: []const u8, scratch: []u8) bool {
    const dv = (lexer.dictLookup(dict, "Decode") catch null) orelse
        (lexer.dictLookup(dict, "D") catch null) orelse return false;
    const resolved = if (doc_opt) |d| (d.resolve(dv, scratch) catch dv) else dv;
    const arr = resolved.asArray() orelse return false;
    var it = lexer.ArrayIter.init(arr);
    const v0 = (it.next() catch null) orelse return false;
    const v1 = (it.next() catch null) orelse return false;
    const d0 = v0.asF32() orelse return false;
    const d1 = v1.asF32() orelse return false;
    return d0 > d1;
}

/// Renders a PDF page into a single grayscale `BandCanvas` strip.
/// Call repeatedly with increasing `canvas.band_y` to render an entire page in bounded RAM.
pub fn renderPageBand(
    doc: *const xref.Document,
    page: pages.PageInfo,
    canvas: *BandCanvas,
    content_buf: []u8,
    scratch: []u8,
) PdfError!void {
    canvas.clear(255);
    var work = scratch;
    if (page.contents_val) |cv| work = types.scratchAfter(work, cv.backingSlice());
    if (page.resources_val) |rv| work = types.scratchAfter(work, rv.backingSlice());
    const stream_bytes = try pages.loadPageContents(doc, page, content_buf, work);
    var res_dict: ?[]const u8 = null;
    if (page.resources_val) |rv| {
        const resolved = try doc.resolve(rv, work);
        res_dict = resolved.asDict();
        if (res_dict) |rd| work = types.scratchAfter(work, rd);
    }

    const dev_ctm = pageToDeviceMatrix(page.crop_box, page.rotate, canvas.width, canvas.page_height);
    var interp = content.Interpreter.init(dev_ctm);
    interp.gstack[0].clip_rect = .{
        .x0 = 0,
        .y0 = @floatFromInt(canvas.band_y),
        .x1 = @floatFromInt(canvas.width),
        .y1 = @floatFromInt(@min(canvas.page_height, canvas.band_y +| canvas.band_height)),
    };
    var ctx = PageRenderCtx{
        .doc = doc,
        .page = page,
        .canvas = canvas,
        .scratch = work,
        .interp = &interp,
        .resources_dict = res_dict,
    };
    try interp.executeWithBudget(stream_bytes, ctx.sink(), &ctx.ops_budget);
    if (ctx.form_err) |err| return err;
}

fn appendEdge(edges: *[max_edges]Edge, len: *usize, a: Point, b: Point) void {
    if (!std.math.isFinite(a.x) or !std.math.isFinite(a.y) or
        !std.math.isFinite(b.x) or !std.math.isFinite(b.y)) return;
    if (len.* >= max_edges or @abs(a.y - b.y) < 1e-4) return;
    if (a.y < b.y) {
        edges[len.*] = .{ .x0 = a.x, .y0 = a.y, .x1 = b.x, .y1 = b.y, .dir = 1 };
    } else {
        edges[len.*] = .{ .x0 = b.x, .y0 = b.y, .x1 = a.x, .y1 = a.y, .dir = -1 };
    }
    len.* += 1;
}

fn flattenCubic(
    edges: *[max_edges]Edge,
    len: *usize,
    p0: Point,
    p1: Point,
    p2: Point,
    p3: Point,
    depth: u8,
) void {
    const flat1 = @abs((p1.x - p0.x) * (p3.y - p0.y) - (p1.y - p0.y) * (p3.x - p0.x));
    const flat2 = @abs((p2.x - p0.x) * (p3.y - p0.y) - (p2.y - p0.y) * (p3.x - p0.x));
    const dx = p3.x - p0.x;
    const dy = p3.y - p0.y;
    const d2 = dx * dx + dy * dy;
    if (!std.math.isFinite(flat1) or !std.math.isFinite(flat2) or !std.math.isFinite(d2)) return;
    if (depth >= 5 or (flat1 + flat2) * (flat1 + flat2) <= 0.25 * d2 + 0.01) {
        appendEdge(edges, len, p0, p3);
        return;
    }
    const m01 = Point{ .x = (p0.x + p1.x) * 0.5, .y = (p0.y + p1.y) * 0.5 };
    const m12 = Point{ .x = (p1.x + p2.x) * 0.5, .y = (p1.y + p2.y) * 0.5 };
    const m23 = Point{ .x = (p2.x + p3.x) * 0.5, .y = (p2.y + p3.y) * 0.5 };
    const m012 = Point{ .x = (m01.x + m12.x) * 0.5, .y = (m01.y + m12.y) * 0.5 };
    const m123 = Point{ .x = (m12.x + m23.x) * 0.5, .y = (m12.y + m23.y) * 0.5 };
    const mid = Point{ .x = (m012.x + m123.x) * 0.5, .y = (m012.y + m123.y) * 0.5 };
    flattenCubic(edges, len, p0, m01, m012, mid, depth + 1);
    flattenCubic(edges, len, mid, m123, m23, p3, depth + 1);
}

pub fn fillPath(
    canvas: *BandCanvas,
    path: *const content.Path,
    ctm: Matrix,
    clip: Rect,
    gray: u8,
    even_odd: bool,
) void {
    var edges: [max_edges]Edge = undefined;
    var edge_len: usize = 0;
    var cur = Point{};
    var start = Point{};
    var active = false;

    for (path.ops[0..path.len]) |op| {
        switch (op.kind) {
            .move_to => {
                if (active) appendEdge(&edges, &edge_len, cur, start);
                cur = ctm.transformPoint(op.p0);
                start = cur;
                active = true;
            },
            .line_to => {
                const next = ctm.transformPoint(op.p0);
                appendEdge(&edges, &edge_len, cur, next);
                cur = next;
            },
            .curve_to => {
                const c1 = ctm.transformPoint(op.p0);
                const c2 = ctm.transformPoint(op.p1);
                const c3 = ctm.transformPoint(op.p2);
                flattenCubic(&edges, &edge_len, cur, c1, c2, c3, 0);
                cur = c3;
            },
            .close => {
                if (active) appendEdge(&edges, &edge_len, cur, start);
                cur = start;
                active = false;
            },
        }
    }
    if (active) appendEdge(&edges, &edge_len, cur, start);
    if (edge_len == 0 or clip.isEmpty()) return;
    if (canvas.width == 0 or canvas.band_height == 0 or canvas.band_y >= canvas.page_height) return;
    if (canvas.band_y >= @as(u32, std.math.maxInt(i32))) return;

    const band_top: i32 = @intCast(canvas.band_y);
    const band_bot_u32 = @min(canvas.page_height, canvas.band_y +| canvas.band_height);
    const band_bot: i32 = @intCast(@min(band_bot_u32, @as(u32, std.math.maxInt(i32))));
    if (band_bot <= band_top) return;
    const max_w: i32 = @intCast(@min(canvas.width, @as(u32, std.math.maxInt(i32))));
    const y_lo = @max(band_top, clampI32(@floor(clip.y0)));
    const y_hi = @min(band_bot - 1, clampI32(@ceil(clip.y1)));
    const x_min = @max(@as(i32, 0), clampI32(@floor(clip.x0)));
    const x_max = @min(max_w - 1, clampI32(@ceil(clip.x1)));
    if (y_lo > y_hi or x_min > x_max) return;

    const Cross = struct { x: f32, dir: i8 };
    var crosses: [128]Cross = undefined;

    var y = y_lo;
    while (y <= y_hi) : (y += 1) {
        const fy = @as(f32, @floatFromInt(y)) + 0.5;
        var c_len: usize = 0;
        for (edges[0..edge_len]) |e| {
            if (fy >= e.y0 and fy < e.y1 and c_len < crosses.len) {
                const t = (fy - e.y0) / (e.y1 - e.y0);
                const cx = e.x0 + t * (e.x1 - e.x0);
                if (!std.math.isFinite(cx)) continue;
                crosses[c_len] = .{ .x = cx, .dir = e.dir };
                c_len += 1;
            }
        }
        if (c_len < 2) continue;

        // Insertion sort intersections by x.
        for (1..c_len) |i| {
            const key = crosses[i];
            var j = i;
            while (j > 0 and crosses[j - 1].x > key.x) : (j -= 1) {
                crosses[j] = crosses[j - 1];
            }
            crosses[j] = key;
        }

        var winding: i32 = 0;
        for (0..c_len - 1) |i| {
            winding += crosses[i].dir;
            const inside = if (even_odd) (@mod(winding, 2) != 0) else (winding != 0);
            if (inside) {
                const sx0 = @max(x_min, clampI32(@floor(crosses[i].x)));
                const sx1 = @min(x_max, clampI32(@ceil(crosses[i + 1].x)) -| 1);
                if (sx0 <= sx1) canvas.drawHLine(sx0, sx1, y, gray, 255);
            }
        }
    }
}

pub fn strokePath(
    canvas: *BandCanvas,
    path: *const content.Path,
    ctm: Matrix,
    clip: Rect,
    gray: u8,
    width: f32,
) void {
    var cur = Point{};
    var start = Point{};
    const max_rad: i32 = @intCast(@min(@max(canvas.width, canvas.band_height), 4096));
    const rad: i32 = @min(@max(0, clampI32(@floor(width * 0.5))), max_rad);
    for (path.ops[0..path.len]) |op| {
        switch (op.kind) {
            .move_to => {
                cur = ctm.transformPoint(op.p0);
                start = cur;
            },
            .line_to => {
                const next = ctm.transformPoint(op.p0);
                drawThickSegment(canvas, cur, next, rad, clip, gray);
                cur = next;
            },
            .curve_to => {
                const c1 = ctm.transformPoint(op.p0);
                const c2 = ctm.transformPoint(op.p1);
                const c3 = ctm.transformPoint(op.p2);
                var prev = cur;
                var s: usize = 1;
                while (s <= 8) : (s += 1) {
                    const t = @as(f32, @floatFromInt(s)) / 8.0;
                    const u = 1.0 - t;
                    const pt = Point{
                        .x = u * u * u * cur.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * c3.x,
                        .y = u * u * u * cur.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * c3.y,
                    };
                    drawThickSegment(canvas, prev, pt, rad, clip, gray);
                    prev = pt;
                }
                cur = c3;
            },
            .close => {
                drawThickSegment(canvas, cur, start, rad, clip, gray);
                cur = start;
            },
        }
    }
}

fn drawThickSegment(canvas: *BandCanvas, a: Point, b: Point, rad: i32, clip: Rect, gray: u8) void {
    if (clip.isEmpty()) return;
    if (!std.math.isFinite(a.x) or !std.math.isFinite(a.y) or
        !std.math.isFinite(b.x) or !std.math.isFinite(b.y)) return;
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return;
    const steps: i32 = @max(1, clampI32(@ceil(@max(@abs(dx), @abs(dy)))));
    const capped = @min(steps, 4096);
    var i: i32 = 0;
    while (i <= capped) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(capped));
        const px = a.x + dx * t;
        const py = a.y + dy * t;
        if (!std.math.isFinite(px) or !std.math.isFinite(py)) continue;
        if (px < clip.x0 or px > clip.x1 or py < clip.y0 or py > clip.y1) continue;
        const ix: i32 = clampI32(@round(px));
        const iy: i32 = clampI32(@round(py));
        if (rad == 0) {
            canvas.setPixel(ix, iy, gray);
        } else {
            const span = rad *| 2 +| 1;
            canvas.fillRect(ix -| rad, iy -| rad, span, span, gray);
        }
    }
}

pub fn blitImage(
    canvas: *BandCanvas,
    pixels: []const u8,
    img_w: u32,
    img_h: u32,
    bpc: u32,
    comps: u8,
    ctm: Matrix,
    clip: Rect,
) void {
    blitImageEx(canvas, pixels, img_w, img_h, bpc, comps, ctm, clip, false);
}

fn blitImageEx(
    canvas: *BandCanvas,
    pixels: []const u8,
    img_w: u32,
    img_h: u32,
    bpc: u32,
    comps: u8,
    ctm: Matrix,
    clip: Rect,
    invert: bool,
) void {
    if (img_w == 0 or img_h == 0 or comps == 0) return;
    const inv = ctm.invert() orelse return;
    const dst_box = (Rect{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 }).transform(ctm).intersect(clip);
    if (dst_box.isEmpty()) return;

    switch (bpc) {
        1, 2, 4, 8, 16 => {},
        else => return,
    }
    if (canvas.width == 0 or canvas.band_height == 0 or canvas.band_y >= canvas.page_height) return;
    if (canvas.band_y >= @as(u32, std.math.maxInt(i32))) return;
    const band_top: i32 = @intCast(canvas.band_y);
    const band_bot_u32 = @min(canvas.page_height, canvas.band_y +| canvas.band_height);
    const band_bot: i32 = @intCast(@min(band_bot_u32, @as(u32, std.math.maxInt(i32))));
    if (band_bot <= band_top) return;
    const max_w: i32 = @intCast(@min(canvas.width, @as(u32, std.math.maxInt(i32))));
    const y0 = @max(band_top, clampI32(@floor(dst_box.y0)));
    const y1 = @min(band_bot - 1, clampI32(@ceil(dst_box.y1)));
    const x0 = @max(@as(i32, 0), clampI32(@floor(dst_box.x0)));
    const x1 = @min(max_w - 1, clampI32(@ceil(dst_box.x1)));
    if (y0 > y1 or x0 > x1) return;

    const comp_bits = std.math.mul(usize, comps, bpc) catch return;
    const row_bits = std.math.mul(usize, @as(usize, img_w), comp_bits) catch return;
    const row_bytes = (std.math.add(usize, row_bits, 7) catch return) / 8;

    var y = y0;
    while (y <= y1) : (y += 1) {
        var x = x0;
        while (x <= x1) : (x += 1) {
            const uv = inv.transformPoint(.{
                .x = @as(f32, @floatFromInt(x)) + 0.5,
                .y = @as(f32, @floatFromInt(y)) + 0.5,
            });
            if (!std.math.isFinite(uv.x) or !std.math.isFinite(uv.y)) continue;
            if (uv.x < 0 or uv.x >= 1 or uv.y < 0 or uv.y >= 1) continue;
            const fsx = uv.x * @as(f32, @floatFromInt(img_w));
            const fsy = (1.0 - uv.y) * @as(f32, @floatFromInt(img_h));
            if (!std.math.isFinite(fsx) or !std.math.isFinite(fsy) or fsx < 0 or fsy < 0) continue;
            const sx: u32 = if (fsx >= @as(f32, @floatFromInt(img_w - 1))) img_w - 1 else @intFromFloat(fsx);
            // Image row 0 is at top of unit square (v = 1) in PDF image space.
            const sy: u32 = if (fsy >= @as(f32, @floatFromInt(img_h - 1))) img_h - 1 else @intFromFloat(fsy);
            const g = sampleImageGray(pixels, row_bytes, sx, sy, bpc, comps);
            canvas.setPixel(x, y, if (invert) 255 - g else g);
        }
    }
}

fn blitImageMask(
    canvas: *BandCanvas,
    pixels: []const u8,
    img_w: u32,
    img_h: u32,
    ctm: Matrix,
    clip: Rect,
    fill_gray: u8,
    invert: bool,
) void {
    if (img_w == 0 or img_h == 0) return;
    const inv = ctm.invert() orelse return;
    const dst_box = (Rect{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 }).transform(ctm).intersect(clip);
    if (dst_box.isEmpty()) return;
    if (canvas.width == 0 or canvas.band_height == 0 or canvas.band_y >= canvas.page_height) return;
    if (canvas.band_y >= @as(u32, std.math.maxInt(i32))) return;
    const band_top: i32 = @intCast(canvas.band_y);
    const band_bot_u32 = @min(canvas.page_height, canvas.band_y +| canvas.band_height);
    const band_bot: i32 = @intCast(@min(band_bot_u32, @as(u32, std.math.maxInt(i32))));
    if (band_bot <= band_top) return;
    const max_w: i32 = @intCast(@min(canvas.width, @as(u32, std.math.maxInt(i32))));
    const y0 = @max(band_top, clampI32(@floor(dst_box.y0)));
    const y1 = @min(band_bot - 1, clampI32(@ceil(dst_box.y1)));
    const x0 = @max(@as(i32, 0), clampI32(@floor(dst_box.x0)));
    const x1 = @min(max_w - 1, clampI32(@ceil(dst_box.x1)));
    if (y0 > y1 or x0 > x1) return;

    const row_bytes: usize = (@as(usize, img_w) + 7) / 8;
    var y = y0;
    while (y <= y1) : (y += 1) {
        var x = x0;
        while (x <= x1) : (x += 1) {
            const uv = inv.transformPoint(.{
                .x = @as(f32, @floatFromInt(x)) + 0.5,
                .y = @as(f32, @floatFromInt(y)) + 0.5,
            });
            if (!std.math.isFinite(uv.x) or !std.math.isFinite(uv.y)) continue;
            if (uv.x < 0 or uv.x >= 1 or uv.y < 0 or uv.y >= 1) continue;
            const fsx = uv.x * @as(f32, @floatFromInt(img_w));
            const fsy = (1.0 - uv.y) * @as(f32, @floatFromInt(img_h));
            if (!std.math.isFinite(fsx) or !std.math.isFinite(fsy) or fsx < 0 or fsy < 0) continue;
            const sx: u32 = if (fsx >= @as(f32, @floatFromInt(img_w - 1))) img_w - 1 else @intFromFloat(fsx);
            const sy: u32 = if (fsy >= @as(f32, @floatFromInt(img_h - 1))) img_h - 1 else @intFromFloat(fsy);
            const row_off = std.math.mul(usize, @as(usize, sy), row_bytes) catch continue;
            const byte_idx = std.math.add(usize, row_off, @as(usize, sx >> 3)) catch continue;
            if (byte_idx >= pixels.len) continue;
            const bit = (pixels[byte_idx] >> @intCast(7 - (sx & 7))) & 1;
            // Default Decode [0 1] for ImageMask: 0 = painted, 1 = masked (transparent).
            // Inverted Decode [1 0]: 1 = painted, 0 = transparent.
            const paint = if (invert) (bit == 1) else (bit == 0);
            if (paint) canvas.setPixel(x, y, fill_gray);
        }
    }
}

fn readPackedSample(pixels: []const u8, row_off: usize, sample_idx: usize, bpc: u32) ?u8 {
    if (bpc == 8) {
        const idx = std.math.add(usize, row_off, sample_idx) catch return null;
        if (idx >= pixels.len) return null;
        return pixels[idx];
    }
    if (bpc == 16) {
        const off = std.math.mul(usize, sample_idx, 2) catch return null;
        const idx = std.math.add(usize, row_off, off) catch return null;
        if (idx >= pixels.len) return null;
        return pixels[idx]; // high byte of big-endian 16-bit sample
    }
    const bit_off = std.math.mul(usize, sample_idx, bpc) catch return null;
    const idx = std.math.add(usize, row_off, bit_off / 8) catch return null;
    if (idx >= pixels.len) return null;
    const shift: u3 = @intCast(8 - bpc - (bit_off % 8));
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bpc)) - 1);
    const raw: u32 = (pixels[idx] >> shift) & mask;
    return @intCast((raw * 255) / @as(u32, mask));
}

fn clampI32(v: f32) i32 {
    if (!std.math.isFinite(v)) return 0;
    if (v <= @as(f32, @floatFromInt(std.math.minInt(i32)))) return std.math.minInt(i32);
    if (v >= 2147483520.0) return 2147483520;
    return @intFromFloat(v);
}

fn sampleImageGray(pixels: []const u8, row_bytes: usize, x: u32, y: u32, bpc: u32, comps: u8) u8 {
    const row_off = std.math.mul(usize, @as(usize, y), row_bytes) catch return 255;
    const base_sample = std.math.mul(usize, @as(usize, x), comps) catch return 255;
    if (comps == 1) {
        return readPackedSample(pixels, row_off, base_sample, bpc) orelse 255;
    }
    if (comps == 3) {
        const r = readPackedSample(pixels, row_off, base_sample, bpc) orelse return 255;
        const g = readPackedSample(pixels, row_off, base_sample + 1, bpc) orelse return 255;
        const b = readPackedSample(pixels, row_off, base_sample + 2, bpc) orelse return 255;
        return (types.Color{ .r = r, .g = g, .b = b }).toGray();
    }
    if (comps == 4) {
        const c_b = readPackedSample(pixels, row_off, base_sample, bpc) orelse return 255;
        const m_b = readPackedSample(pixels, row_off, base_sample + 1, bpc) orelse return 255;
        const y_b = readPackedSample(pixels, row_off, base_sample + 2, bpc) orelse return 255;
        const k_b = readPackedSample(pixels, row_off, base_sample + 3, bpc) orelse return 255;
        const c = @as(f32, @floatFromInt(c_b)) / 255.0;
        const m = @as(f32, @floatFromInt(m_b)) / 255.0;
        const yy = @as(f32, @floatFromInt(y_b)) / 255.0;
        const k = @as(f32, @floatFromInt(k_b)) / 255.0;
        return types.Color.fromCmyk(c, m, yy, k).toGray();
    }
    return 128;
}

/// Renders a crisp minimal glyph box/stroke into the band canvas for readable text.
fn drawBitmapGlyph(canvas: *BandCanvas, cp: u21, origin: Point, top_pt: Point, clip: Rect, gray: u8) void {
    if (clip.isEmpty()) return;
    if (!std.math.isFinite(origin.x) or !std.math.isFinite(origin.y) or
        !std.math.isFinite(top_pt.x) or !std.math.isFinite(top_pt.y)) return;
    const bx0 = @min(origin.x, top_pt.x);
    const bx1 = @max(origin.x, top_pt.x);
    const by0 = @min(origin.y, top_pt.y);
    const by1 = @max(origin.y, top_pt.y);
    const bw = @max(2.0, bx1 - bx0);
    const bh = @max(3.0, by1 - by0);
    const bits = glyph5x7(cp);

    for (0..7) |row| {
        const rbits = bits[row];
        if (rbits == 0) continue;
        const py0 = by0 + (@as(f32, @floatFromInt(row)) / 7.0) * bh;
        const py1 = by0 + (@as(f32, @floatFromInt(row + 1)) / 7.0) * bh;
        for (0..5) |col| {
            if (((rbits >> @intCast(4 - col)) & 1) == 0) continue;
            const px0 = bx0 + (@as(f32, @floatFromInt(col)) / 5.0) * bw;
            const px1 = bx0 + (@as(f32, @floatFromInt(col + 1)) / 5.0) * bw;
            if (!std.math.isFinite(px0) or !std.math.isFinite(px1) or !std.math.isFinite(py0) or !std.math.isFinite(py1)) continue;
            if (px1 < clip.x0 or px0 > clip.x1 or py1 < clip.y0 or py0 > clip.y1) continue;
            const ix0: i32 = clampI32(@floor(px0));
            const iy0: i32 = clampI32(@floor(py0));
            const iw: i32 = @max(1, clampI32(@ceil(px1)) -| ix0);
            const ih: i32 = @max(1, clampI32(@ceil(py1)) -| iy0);
            canvas.fillRect(ix0, iy0, iw, ih, gray);
        }
    }
}

fn glyph5x7(cp: u21) [7]u8 {
    return switch (cp) {
        'A', 'a' => .{ 0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'B', 'b' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10001, 0b10001, 0b11110 },
        'C', 'c' => .{ 0b01110, 0b10001, 0b10000, 0b10000, 0b10000, 0b10001, 0b01110 },
        'D', 'd' => .{ 0b11100, 0b10010, 0b10001, 0b10001, 0b10001, 0b10010, 0b11100 },
        'E', 'e' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111 },
        'F', 'f' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b10000 },
        'H', 'h' => .{ 0b10001, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'I', 'i' => .{ 0b01110, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        'L', 'l' => .{ 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b11111 },
        'M', 'm' => .{ 0b10001, 0b11011, 0b10101, 0b10001, 0b10001, 0b10001, 0b10001 },
        'N', 'n' => .{ 0b10001, 0b11001, 0b10101, 0b10011, 0b10001, 0b10001, 0b10001 },
        'O', 'o', '0' => .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 },
        'P', 'p' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000, 0b10000 },
        'R', 'r' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10100, 0b10010, 0b10001 },
        'S', 's' => .{ 0b01111, 0b10000, 0b10000, 0b01110, 0b00001, 0b00001, 0b11110 },
        'T', 't' => .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 },
        'W', 'w' => .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10101, 0b11011, 0b10001 },
        '.' => .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b01100, 0b01100 },
        else => .{ 0b11111, 0b10001, 0b10001, 0b10101, 0b10001, 0b10001, 0b11111 },
    };
}
