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

const Cross = struct {
    x: f32,
    dir: i8,
};

pub const max_edges: usize = 2048;
pub const max_crosses: usize = 256;
const default_stroke_pixel_budget: usize = 4_000_000;

pub const FitMode = enum {
    /// Uniform aspect-preserving scale centered inside `(out_w, out_h)`.
    contain,
    /// Uniform aspect-preserving scale fitting page width to `out_w`, aligned at top.
    fit_width,
    /// Non-uniform per-axis scale filling `(out_w, out_h)` exactly.
    stretch,
};

/// Diagnostic counters populated during rendering so callers can detect
/// dropped images or budget hits without silent blank pages.
pub const RenderStats = struct {
    images_rendered: u32 = 0,
    images_dropped: u32 = 0,
    last_image_error: ?PdfError = null,
    stroke_budget_exhausted: bool = false,
};

/// Parameters passed to an optional external glyph rasterizer (e.g. `fw_ttf` + CJK).
pub const GlyphRenderRequest = struct {
    canvas: *BandCanvas,
    font: *const font_mod.PdfFont,
    code: u32,
    cp: u21,
    /// Full text-to-device affine matrix (`text_matrix * ctm`), preserving rotation/shear.
    combined: Matrix,
    /// Glyph origin in device pixels.
    origin: Point,
    /// Right-edge advance point on baseline in device pixels.
    advance_pt: Point,
    /// Top-of-em point above origin in device pixels.
    ascent_pt: Point,
    font_size_user: f32,
    clip: Rect,
    gray: u8,
};

/// Optional callback hook for delegating glyph rasterization to an external
/// outline/TTF/CJK font engine while preserving full PDF text-matrix rotation.
/// Return `true` if handled, or `false` to fall back to the built-in 5x7 ASCII font.
pub const GlyphRasterizerHook = struct {
    ctx: *anyopaque,
    drawGlyph: *const fn (ctx: *anyopaque, req: GlyphRenderRequest) bool,
};

/// Zoom, pan, rotation, crop, hook, cancellation, and diagnostic options for page rendering.
pub const RenderOptions = struct {
    zoom: f32 = 1.0,
    pan_x_px: f32 = 0.0,
    pan_y_px: f32 = 0.0,
    crop_box_override: ?Rect = null,
    extra_rotate: i32 = 0,
    fit_mode: FitMode = .contain,
    glyph_hook: ?GlyphRasterizerHook = null,
    cancel_fn: ?*const fn (?*anyopaque) bool = null,
    cancel_ctx: ?*anyopaque = null,
    stats: ?*RenderStats = null,
};

/// Caller-owned zero-heap workspace for `renderPageBandWithWorkspace` so
/// embedded Cortex-M85 callers keep interpreter, font, and raster edge tables
/// off the thread stack (keeping stack usage well below 8 KiB).
pub const RenderWorkspace = struct {
    interp: content.Interpreter = content.Interpreter.init(Matrix.identity),
    cached_font: font_mod.PdfFont = .{},
    edges: [max_edges]Edge = undefined,
    crosses: [max_crosses]Cross = undefined,
};

/// Pre-decoded page content stream & resources dictionary reusable across all
/// horizontal bands of a page to avoid per-band stream re-inflation.
pub const PreparedPage = struct {
    page: pages.PageInfo,
    stream_bytes: []const u8,
    resources_dict: ?[]const u8,
};

/// Computes the initial PDF user-space -> device-pixel transform for a page
/// using uniform aspect-preserving `.contain` scaling centered in `(out_w, out_h)`.
pub fn pageToDeviceMatrix(crop_box: Rect, rotate: i32, out_w: u32, out_h: u32) Matrix {
    return pageToDeviceMatrixWithOptions(crop_box, rotate, out_w, out_h, .{});
}

/// Computes the PDF user-space -> device-pixel transform honoring `fit_mode`,
/// `extra_rotate`, `zoom`, and `pan_x_px`/`pan_y_px`.
pub fn pageToDeviceMatrixWithOptions(
    crop_box: Rect,
    rotate: i32,
    out_w: u32,
    out_h: u32,
    opts: RenderOptions,
) Matrix {
    const raw = if (crop_box.isEmpty()) pages.default_media_box else crop_box;
    const cb = raw.normalize();
    const pw = @max(1.0, cb.width());
    const ph = @max(1.0, cb.height());
    const dw: f32 = @floatFromInt(out_w);
    const dh: f32 = @floatFromInt(out_h);
    const zoom = if (std.math.isFinite(opts.zoom) and opts.zoom > 0.0) opts.zoom else 1.0;
    const pan_x = if (std.math.isFinite(opts.pan_x_px)) opts.pan_x_px else 0.0;
    const pan_y = if (std.math.isFinite(opts.pan_y_px)) opts.pan_y_px else 0.0;

    const shift = Matrix.translate(-cb.x0, -cb.y0);
    const rot = @mod(rotate + opts.extra_rotate, 360);
    const swapped = (rot == 90 or rot == 270);
    const eff_w = if (swapped) ph else pw;
    const eff_h = if (swapped) pw else ph;

    var sx: f32 = undefined;
    var sy: f32 = undefined;
    var ox: f32 = 0.0;
    var oy: f32 = 0.0;
    switch (opts.fit_mode) {
        .contain => {
            const s = @min(dw / eff_w, dh / eff_h) * zoom;
            sx = s;
            sy = s;
            ox = (dw - eff_w * s) * 0.5 - pan_x;
            oy = (dh - eff_h * s) * 0.5 - pan_y;
        },
        .fit_width => {
            const s = (dw / eff_w) * zoom;
            sx = s;
            sy = s;
            ox = (dw - eff_w * s) * 0.5 - pan_x;
            oy = -pan_y;
        },
        .stretch => {
            sx = (dw / eff_w) * zoom;
            sy = (dh / eff_h) * zoom;
            ox = -pan_x;
            oy = -pan_y;
        },
    }

    const base = switch (rot) {
        90 => shift.multiply(.{ .a = 0, .b = sy, .c = sx, .d = 0, .e = ox, .f = oy }),
        180 => shift.multiply(.{ .a = -sx, .b = 0, .c = 0, .d = sy, .e = ox + pw * sx, .f = oy }),
        270 => shift.multiply(.{ .a = 0, .b = -sy, .c = -sx, .d = 0, .e = ox + ph * sx, .f = oy + pw * sy }),
        else => shift.multiply(.{ .a = sx, .b = 0, .c = 0, .d = -sy, .e = ox, .f = oy + ph * sy }),
    };
    return base;
}

const PageRenderCtx = struct {
    doc: *const xref.Document,
    canvas: *BandCanvas,
    scratch: []u8,
    ws: *RenderWorkspace,
    resources_dict: ?[]const u8 = null,
    depth: u8 = 0,
    active_forms: [8]lexer.ObjRef = undefined,
    active_form_len: u8 = 0,
    form_calls: u32 = 0,
    ops_budget: usize = 200_000,
    stroke_budget: usize = default_stroke_pixel_budget,
    cached_font_name: types.FixedBuf(32) = .{},
    has_cached_font: bool = false,
    glyph_hook: ?GlyphRasterizerHook = null,
    stats: ?*RenderStats = null,
    form_err: ?PdfError = null,

    fn sink(self: *PageRenderCtx) content.RenderSink {
        return .{
            .ctx = self,
            .onFillPath = onFillPath,
            .onStrokePath = onStrokePath,
            .onTextRun = onTextRun,
            .onTextTrailingIncomplete = onTextTrailingIncomplete,
            .onXObject = onXObject,
            .onInlineImage = onInlineImage,
        };
    }

    fn resolveFont(self: *PageRenderCtx, name: []const u8) *const font_mod.PdfFont {
        if (self.has_cached_font and std.mem.eql(u8, self.cached_font_name.slice(), name)) {
            return &self.ws.cached_font;
        }
        self.ws.cached_font.reset();
        self.cached_font_name.clear();
        self.cached_font_name.appendSlice(name[0..@min(name.len, 32)]) catch {};
        self.has_cached_font = true;

        const res_d = self.resources_dict orelse return &self.ws.cached_font;
        const font_entry = (lexer.dictLookup(res_d, "Font") catch null) orelse return &self.ws.cached_font;
        const font_tbl_val = self.doc.resolve(font_entry, self.scratch) catch return &self.ws.cached_font;
        const font_tbl = font_tbl_val.asDict() orelse return &self.ws.cached_font;
        const tbl_work = types.scratchAfter(self.scratch, font_tbl);
        const fval = (lexer.dictLookup(font_tbl, name) catch null) orelse return &self.ws.cached_font;
        const fobj = self.doc.resolve(fval, tbl_work) catch return &self.ws.cached_font;
        const fdict = fobj.asDict() orelse return &self.ws.cached_font;
        font_mod.PdfFont.parseInto(&self.ws.cached_font, self.doc, fdict, tbl_work) catch {
            self.ws.cached_font.reset();
        };
        return &self.ws.cached_font;
    }

    fn onFillPath(ptr: *anyopaque, st: *const content.GraphicsState, path: *const content.Path, even_odd: bool) void {
        const self: *PageRenderCtx = @ptrCast(@alignCast(ptr));
        fillPathWithBuffers(
            self.canvas,
            path,
            st.ctm,
            st.clip_rect,
            st.fill_color.toGray(),
            even_odd,
            &self.ws.edges,
            &self.ws.crosses,
        );
    }

    fn onStrokePath(ptr: *anyopaque, st: *const content.GraphicsState, path: *const content.Path) void {
        const self: *PageRenderCtx = @ptrCast(@alignCast(ptr));
        const scale = @sqrt(@abs(st.ctm.determinant()));
        const raw_w = st.line_width * scale;
        const dev_w = if (std.math.isFinite(raw_w)) @max(0.5, raw_w) else 1.0;
        const dashes = st.dash_array[0..st.dash_len];
        const dash_scale = if (std.math.isFinite(scale) and scale > 0.0) scale else 1.0;
        strokePathBudgeted(
            self.canvas,
            path,
            st.ctm,
            st.clip_rect,
            st.stroke_color.toGray(),
            dev_w,
            dashes,
            st.dash_phase,
            dash_scale,
            &self.stroke_budget,
        );
        if (self.stroke_budget == 0) {
            if (self.stats) |s| s.stroke_budget_exhausted = true;
        }
    }

    fn onTextTrailingIncomplete(ptr: *anyopaque, st: *const content.GraphicsState, chunk: []const u8) bool {
        const self: *PageRenderCtx = @ptrCast(@alignCast(ptr));
        const pdf_font = self.resolveFont(st.font_name.slice());
        return pdf_font.hasTrailingIncompleteCode(chunk);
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
                const adv_pt = combined.transformPoint(.{ .x = adv_user + glyph_w, .y = st.rise });
                const asc_pt = combined.transformPoint(.{ .x = adv_user, .y = st.rise + glyph_h });
                var handled = false;
                if (self.glyph_hook) |hook| {
                    handled = hook.drawGlyph(hook.ctx, .{
                        .canvas = self.canvas,
                        .font = pdf_font,
                        .code = g.code,
                        .cp = cp,
                        .combined = combined,
                        .origin = origin,
                        .advance_pt = adv_pt,
                        .ascent_pt = asc_pt,
                        .font_size_user = st.font_size,
                        .clip = st.clip_rect,
                        .gray = gray,
                    });
                }
                if (!handled) {
                    drawBitmapGlyphOriented(self.canvas, cp, origin, adv_pt, asc_pt, st.clip_rect, gray);
                }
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
            self.renderImageXObject(st, stm, ref, types.scratchAfter(tbl_work, stm.raw_data));
        } else if (lexer.nameEql(sub, "Form")) {
            self.renderFormXObject(st, stm, ref);
        }
    }

    fn recordImageDrop(self: *PageRenderCtx, err: PdfError) void {
        if (self.stats) |s| {
            s.images_dropped += 1;
            s.last_image_error = err;
        }
    }

    fn renderImageXObject(
        self: *PageRenderCtx,
        st: *const content.GraphicsState,
        stm: lexer.StreamVal,
        ref: lexer.ObjRef,
        img_scratch: []u8,
    ) void {
        const w_raw = (lexer.dictLookup(stm.dict_bytes, "Width") catch return) orelse return;
        const h_raw = (lexer.dictLookup(stm.dict_bytes, "Height") catch return) orelse return;
        const w_val = self.doc.resolve(w_raw, img_scratch) catch return;
        const h_val = self.doc.resolve(h_raw, img_scratch) catch return;
        const w = w_val.asU32() orelse return;
        const h = h_val.asU32() orelse return;
        if (w == 0 or h == 0) return;

        // Band culling: skip decoding image streams that do not intersect the active band/clip!
        const dst_box = (Rect{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 }).transform(st.ctm).intersect(st.clip_rect);
        if (dst_box.isEmpty()) return;

        const is_mask: bool = if (lexer.dictLookup(stm.dict_bytes, "ImageMask") catch null) |mv| blk: {
            const mres = self.doc.resolve(mv, img_scratch) catch lexer.Value.null_val;
            break :blk mres.asBool() orelse false;
        } else false;
        const bpc: u32 = if (is_mask) 1 else if (lexer.dictLookup(stm.dict_bytes, "BitsPerComponent") catch null) |v| blk: {
            const bres = self.doc.resolve(v, img_scratch) catch lexer.Value.null_val;
            break :blk bres.asU32() orelse 8;
        } else 8;
        var palette: IndexedPalette = .{};
        const comps: u8 = if (is_mask) 1 else detectImageColorSpace(self.doc, stm.dict_bytes, img_scratch, &palette);
        const invert = detectInvertDecode(self.doc, stm.dict_bytes, img_scratch);

        if (img_scratch.len < 256) {
            self.recordImageDrop(PdfError.BufferTooSmall);
            return;
        }
        const split = computeDecodeSplit(self.doc, stm, img_scratch.len);
        const decoded = self.doc.decodeStreamBytes(
            stm,
            ref.num,
            ref.gen,
            img_scratch[0..split],
            img_scratch[split..],
        ) catch |err| {
            self.recordImageDrop(err);
            return;
        };
        if (self.stats) |s| s.images_rendered += 1;
        if (is_mask) {
            blitImageMask(self.canvas, decoded, w, h, st.ctm, st.clip_rect, st.fill_color.toGray(), invert);
        } else if (palette.valid) {
            blitIndexedImage(self.canvas, decoded, w, h, bpc, &palette, st.ctm, st.clip_rect, invert);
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
        var child_scratch = types.scratchAfter(self.scratch, stm.raw_data);
        if (self.doc.sec != null or has_filter) {
            if (child_scratch.len < 256) {
                if (self.form_err == null) self.form_err = PdfError.BufferTooSmall;
                return;
            }
            const split = computeDecodeSplit(self.doc, stm, child_scratch.len);
            content_bytes = self.doc.decodeStreamBytes(
                stm,
                ref.num,
                ref.gen,
                child_scratch[0..split],
                child_scratch[split..],
            ) catch |err| {
                if (self.form_err == null) self.form_err = err;
                return;
            };
            child_scratch = child_scratch[content_bytes.len..];
        }

        const saved_scratch = self.scratch;
        const saved_res = self.resources_dict;
        const saved_depth = self.depth;
        const saved_active_len = self.active_form_len;
        var changed_res = false;

        // Reuse the single workspace Interpreter via gstack + gstack_floor isolation
        // so unbalanced `Q` inside a Form XObject can never corrupt parent frames.
        const interp = &self.ws.interp;
        const saved_gtop = interp.gtop;
        const saved_gfloor = interp.gstack_floor;
        const saved_goverflow = interp.gstack_overflow;
        const saved_in_text = interp.in_text;
        const saved_tm = interp.text_matrix;
        const saved_tlm = interp.text_line_matrix;
        const saved_pending_clip = interp.pending_clip;
        const saved_op_len = interp.op_len;
        const saved_state = st.*;
        const pushed_gstack = interp.gtop + 1 < content.max_gstack;
        if (pushed_gstack) {
            interp.gtop += 1;
        }
        interp.gstack_floor = interp.gtop;

        defer {
            self.scratch = saved_scratch;
            self.resources_dict = saved_res;
            self.depth = saved_depth;
            self.active_form_len = saved_active_len;
            if (changed_res) self.has_cached_font = false;
            interp.gtop = saved_gtop;
            interp.gstack_floor = saved_gfloor;
            interp.gstack[saved_gtop] = saved_state;
            interp.gstack_overflow = saved_goverflow;
            interp.in_text = saved_in_text;
            interp.text_matrix = saved_tm;
            interp.text_line_matrix = saved_tlm;
            interp.pending_clip = saved_pending_clip;
            interp.op_len = saved_op_len;
            interp.path.clear();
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
        interp.gstack[interp.gtop] = child_state;
        interp.gstack_overflow = 0;
        interp.in_text = false;
        interp.text_matrix = Matrix.identity;
        interp.text_line_matrix = Matrix.identity;
        interp.pending_clip = false;
        interp.op_len = 0;
        interp.path.clear();

        interp.executeWithBudget(content_bytes, self.sink(), &self.ops_budget) catch |err| {
            if (self.form_err == null) self.form_err = err;
        };
    }

    fn onInlineImage(ptr: *anyopaque, st: *const content.GraphicsState, dict: []const u8, data: []const u8) void {
        const self: *PageRenderCtx = @ptrCast(@alignCast(ptr));
        const w_opt = (lexer.dictLookup(dict, "W") catch null) orelse (lexer.dictLookup(dict, "Width") catch null);
        const h_opt = (lexer.dictLookup(dict, "H") catch null) orelse (lexer.dictLookup(dict, "Height") catch null);
        const w = (w_opt orelse return).asU32() orelse return;
        const h = (h_opt orelse return).asU32() orelse return;
        if (w == 0 or h == 0) return;

        const dst_box = (Rect{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 }).transform(st.ctm).intersect(st.clip_rect);
        if (dst_box.isEmpty()) return;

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
            const dp_opt = (lexer.dictLookup(dict, "DP") catch null) orelse (lexer.dictLookup(dict, "DecodeParms") catch null);
            var names: [8][]const u8 = undefined;
            var parms: [8]?[]const u8 = @splat(null);
            var count: usize = 0;
            if (fv.asName()) |fname| {
                names[0] = fname;
                parms[0] = if (dp_opt) |dp| dp.asDict() else null;
                count = 1;
            } else if (fv.asArray()) |arr| {
                var it = lexer.ArrayIter.init(arr);
                while (it.next() catch null) |item| {
                    if (count >= names.len) break;
                    names[count] = item.asName() orelse {
                        self.recordImageDrop(PdfError.InvalidSyntax);
                        return;
                    };
                    count += 1;
                }
                if (dp_opt) |dp| {
                    if (dp.asArray()) |parr| {
                        var pit = lexer.ArrayIter.init(parr);
                        var pi: usize = 0;
                        while (pit.next() catch null) |pitem| : (pi += 1) {
                            if (pi < count) parms[pi] = pitem.asDict();
                        }
                    } else if (dp.asDict()) |pd| {
                        if (count > 0) parms[0] = pd;
                    }
                }
            }
            if (count > 0) {
                if (self.scratch.len < 256) {
                    self.recordImageDrop(PdfError.BufferTooSmall);
                    return;
                }
                const work_need = estimateFilterWork(names[0..count], parms[0..count], self.scratch.len);
                if (work_need >= self.scratch.len) {
                    self.recordImageDrop(PdfError.BufferTooSmall);
                    return;
                }
                const out_cap = self.scratch.len - work_need;
                img_bytes = filters.decodeFilterList(
                    data,
                    names[0..count],
                    parms[0..count],
                    self.scratch[0..out_cap],
                    self.scratch[out_cap..],
                ) catch |err| {
                    self.recordImageDrop(err);
                    return;
                };
            }
        }
        if (self.stats) |s| s.images_rendered += 1;
        if (is_mask) {
            blitImageMask(self.canvas, img_bytes, w, h, st.ctm, st.clip_rect, st.fill_color.toGray(), invert);
        } else {
            blitImageEx(self.canvas, img_bytes, w, h, bpc, comps, st.ctm, st.clip_rect, invert);
        }
    }
};

fn estimateFilterWork(names: []const []const u8, parms: []const ?[]const u8, total_scratch: usize) usize {
    if (names.len > 1) return @max(total_scratch / 2, @min(total_scratch -| 256, filters.lzw_scratch_min + 2048));
    if (names.len == 1) {
        const n = names[0];
        if (lexer.nameEql(n, "LZWDecode") or lexer.nameEql(n, "LZW")) {
            const need = if (parms[0] != null) filters.lzw_scratch_min + (total_scratch / 4) else filters.lzw_scratch_min;
            return @min(need, total_scratch / 2 + filters.lzw_scratch_min / 2);
        }
        if (parms[0] != null) return total_scratch / 2;
        return @min(@as(usize, 512), total_scratch / 8);
    }
    return @min(@as(usize, 256), total_scratch / 8);
}

fn computeDecodeSplit(doc: *const xref.Document, stm: lexer.StreamVal, scratch_len: usize) usize {
    var work_need: usize = if (doc.sec != null) stm.raw_data.len + 512 else 512;
    if (lexer.dictLookup(stm.dict_bytes, "Filter") catch null) |fv| {
        if (fv.asName()) |n| {
            if (lexer.nameEql(n, "LZWDecode") or lexer.nameEql(n, "LZW")) {
                work_need += filters.lzw_scratch_min;
                if ((lexer.dictLookup(stm.dict_bytes, "DecodeParms") catch null) != null) {
                    work_need += scratch_len / 4;
                }
            } else if ((lexer.dictLookup(stm.dict_bytes, "DecodeParms") catch null) != null) {
                work_need = @max(work_need, scratch_len / 2);
            }
        } else {
            // Array or indirect filter chain needs multi-stage work space.
            work_need = @max(work_need, scratch_len / 2);
        }
    }
    if (work_need >= scratch_len) return scratch_len / 2;
    const out_cap = scratch_len - work_need;
    return @max(@min(out_cap, scratch_len -| 256), @min(scratch_len / 2, out_cap));
}

const IndexedPalette = struct {
    valid: bool = false,
    base_comps: u8 = 3,
    hival: u8 = 0,
    gray_lut: [256]u8 = @splat(255),
};

fn detectImageComponents(dict: []const u8) u8 {
    const cs_v = (lexer.dictLookup(dict, "ColorSpace") catch null) orelse
        (lexer.dictLookup(dict, "CS") catch null) orelse return 1;
    return componentsFromColorSpace(null, cs_v, &.{}, null);
}

fn detectImageColorSpace(
    doc: *const xref.Document,
    dict: []const u8,
    scratch: []u8,
    palette: *IndexedPalette,
) u8 {
    const cs_v = (lexer.dictLookup(dict, "ColorSpace") catch null) orelse
        (lexer.dictLookup(dict, "CS") catch null) orelse return 1;
    const res = doc.resolve(cs_v, scratch) catch cs_v;
    return componentsFromColorSpace(doc, res, types.scratchAfter(scratch, res.backingSlice()), palette);
}

fn componentsFromColorSpace(
    doc_opt: ?*const xref.Document,
    cs_v: lexer.Value,
    scratch: []u8,
    palette_opt: ?*IndexedPalette,
) u8 {
    if (cs_v.asName()) |n| {
        if (lexer.nameEql(n, "DeviceRGB") or lexer.nameEql(n, "RGB")) return 3;
        if (lexer.nameEql(n, "DeviceCMYK") or lexer.nameEql(n, "CMYK")) return 4;
    } else if (cs_v.asArray()) |arr| {
        var it = lexer.ArrayIter.init(arr);
        if (it.next() catch null) |first| {
            if (first.asName()) |n| {
                if (lexer.nameEql(n, "CalRGB") or lexer.nameEql(n, "Lab") or lexer.nameEql(n, "DeviceRGB")) return 3;
                if (lexer.nameEql(n, "DeviceCMYK")) return 4;
                if (lexer.nameEql(n, "ICCBased")) {
                    if (doc_opt) |doc| {
                        if (it.next() catch null) |prof_v| {
                            if (doc.resolve(prof_v, scratch)) |prof_obj| {
                                if (prof_obj == .stream) {
                                    if (lexer.dictLookup(prof_obj.stream.dict_bytes, "N") catch null) |nv| {
                                        if (nv.asU32()) |nc| {
                                            if (nc == 1 or nc == 3 or nc == 4) return @intCast(nc);
                                        }
                                    }
                                }
                            } else |_| {}
                        }
                    }
                    return 3;
                }
                if (lexer.nameEql(n, "Indexed") or lexer.nameEql(n, "I")) {
                    if (palette_opt) |pal| {
                        parseIndexedPalette(doc_opt, &it, scratch, pal);
                    }
                    return 1;
                }
            }
        }
    }
    return 1;
}

fn parseIndexedPalette(
    doc_opt: ?*const xref.Document,
    it: *lexer.ArrayIter,
    scratch: []u8,
    pal: *IndexedPalette,
) void {
    const base_v = (it.next() catch null) orelse return;
    const hival_v = (it.next() catch null) orelse return;
    const lookup_v = (it.next() catch null) orelse return;
    const base_comps = componentsFromColorSpace(doc_opt, base_v, scratch, null);
    const hival_u32 = hival_v.asU32() orelse return;
    const hival: u8 = @intCast(@min(hival_u32, 255));

    var raw_lut_buf: [256 * 4]u8 = undefined;
    var lut_bytes: []const u8 = &.{};
    const resolved_lookup = if (doc_opt) |doc| (doc.resolve(lookup_v, scratch) catch lookup_v) else lookup_v;
    if (resolved_lookup.asString()) |sv| {
        lut_bytes = sv.decode(&raw_lut_buf) catch return;
    } else if (resolved_lookup == .stream) {
        if (doc_opt) |doc| {
            const stm = resolved_lookup.stream;
            const ref = lookup_v.asRef() orelse lexer.ObjRef{ .num = 0, .gen = 0 };
            const work = types.scratchAfter(scratch, stm.raw_data);
            lut_bytes = doc.decodeStreamBytes(stm, ref.num, ref.gen, &raw_lut_buf, work) catch return;
        }
    } else return;

    pal.base_comps = base_comps;
    pal.hival = hival;
    var idx: usize = 0;
    while (idx <= hival) : (idx += 1) {
        const off = idx * base_comps;
        if (off + base_comps > lut_bytes.len) break;
        pal.gray_lut[idx] = switch (base_comps) {
            1 => lut_bytes[off],
            3 => (types.Color{ .r = lut_bytes[off], .g = lut_bytes[off + 1], .b = lut_bytes[off + 2] }).toGray(),
            4 => types.Color.fromCmyk(
                @as(f32, @floatFromInt(lut_bytes[off])) / 255.0,
                @as(f32, @floatFromInt(lut_bytes[off + 1])) / 255.0,
                @as(f32, @floatFromInt(lut_bytes[off + 2])) / 255.0,
                @as(f32, @floatFromInt(lut_bytes[off + 3])) / 255.0,
            ).toGray(),
            else => lut_bytes[off],
        };
    }
    pal.valid = true;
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

/// Decodes a page's content stream and resolves `/Resources` once so callers
/// rendering multiple horizontal bands do not re-inflate the content stream per band.
pub fn preparePage(
    doc: *const xref.Document,
    page: pages.PageInfo,
    content_buf: []u8,
    scratch: []u8,
) PdfError!PreparedPage {
    const stream_bytes = try pages.loadPageContents(doc, page, content_buf, scratch);
    const res_dict = try pages.resolvePageResources(doc, page, scratch);
    return .{
        .page = page,
        .stream_bytes = stream_bytes,
        .resources_dict = res_dict,
    };
}

/// Renders a `PreparedPage` into `canvas` using a caller-owned `RenderWorkspace`
/// (minimal stack usage, zero heap allocation, reusable across bands).
pub fn renderPreparedBandWithWorkspace(
    doc: *const xref.Document,
    prepared: PreparedPage,
    canvas: *BandCanvas,
    scratch: []u8,
    ws: *RenderWorkspace,
    opts: RenderOptions,
) PdfError!void {
    canvas.clear(255);
    var work = scratch;
    if (prepared.resources_dict) |rd| work = types.scratchAfter(work, rd);

    const effective_box = opts.crop_box_override orelse prepared.page.crop_box;
    const dev_ctm = pageToDeviceMatrixWithOptions(effective_box, prepared.page.rotate, canvas.width, canvas.page_height, opts);
    ws.interp.reset(dev_ctm);
    ws.interp.cancel_fn = opts.cancel_fn;
    ws.interp.cancel_ctx = opts.cancel_ctx;
    ws.interp.gstack[0].clip_rect = .{
        .x0 = 0,
        .y0 = @floatFromInt(canvas.band_y),
        .x1 = @floatFromInt(canvas.width),
        .y1 = @floatFromInt(@min(canvas.page_height, canvas.band_y +| canvas.band_height)),
    };
    var ctx = PageRenderCtx{
        .doc = doc,
        .canvas = canvas,
        .scratch = work,
        .ws = ws,
        .resources_dict = prepared.resources_dict,
        .glyph_hook = opts.glyph_hook,
        .stats = opts.stats,
    };
    try ws.interp.executeWithBudget(prepared.stream_bytes, ctx.sink(), &ctx.ops_budget);
    if (ctx.form_err) |err| return err;
}

/// Low-stack variant of `renderPageBand` using a caller-owned `RenderWorkspace`
/// and optional `RenderOptions` (recommended for Cortex-M85 embedded targets).
pub fn renderPageBandWithWorkspace(
    doc: *const xref.Document,
    page: pages.PageInfo,
    canvas: *BandCanvas,
    content_buf: []u8,
    scratch: []u8,
    ws: *RenderWorkspace,
    opts: RenderOptions,
) PdfError!void {
    const prepared = try preparePage(doc, page, content_buf, scratch);
    return renderPreparedBandWithWorkspace(doc, prepared, canvas, scratch, ws, opts);
}

/// Renders a PDF page into a single grayscale `BandCanvas` strip.
/// For stack-constrained targets (Cortex-M85), prefer `renderPageBandWithWorkspace`
/// with a static/caller-owned `RenderWorkspace`.
pub fn renderPageBand(
    doc: *const xref.Document,
    page: pages.PageInfo,
    canvas: *BandCanvas,
    content_buf: []u8,
    scratch: []u8,
) PdfError!void {
    var ws: RenderWorkspace = undefined;
    return renderPageBandWithWorkspace(doc, page, canvas, content_buf, scratch, &ws, .{});
}

fn appendEdge(edges: []Edge, len: *usize, a: Point, b: Point) void {
    if (!std.math.isFinite(a.x) or !std.math.isFinite(a.y) or
        !std.math.isFinite(b.x) or !std.math.isFinite(b.y)) return;
    if (len.* >= edges.len or @abs(a.y - b.y) < 1e-4) return;
    if (a.y < b.y) {
        edges[len.*] = .{ .x0 = a.x, .y0 = a.y, .x1 = b.x, .y1 = b.y, .dir = 1 };
    } else {
        edges[len.*] = .{ .x0 = b.x, .y0 = b.y, .x1 = a.x, .y1 = a.y, .dir = -1 };
    }
    len.* += 1;
}

fn flattenCubic(
    edges: []Edge,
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
    var edges: [512]Edge = undefined;
    var crosses: [128]Cross = undefined;
    fillPathWithBuffers(canvas, path, ctm, clip, gray, even_odd, &edges, &crosses);
}

fn fillPathWithBuffers(
    canvas: *BandCanvas,
    path: *const content.Path,
    ctm: Matrix,
    clip: Rect,
    gray: u8,
    even_odd: bool,
    edges: []Edge,
    crosses: []Cross,
) void {
    var edge_len: usize = 0;
    var cur = Point{};
    var start = Point{};
    var active = false;

    for (path.ops[0..path.len]) |op| {
        switch (op.kind) {
            .move_to => {
                if (active) appendEdge(edges, &edge_len, cur, start);
                cur = ctm.transformPoint(op.p0);
                start = cur;
                active = true;
            },
            .line_to => {
                const next = ctm.transformPoint(op.p0);
                appendEdge(edges, &edge_len, cur, next);
                cur = next;
            },
            .curve_to => {
                const c1 = ctm.transformPoint(op.p0);
                const c2 = ctm.transformPoint(op.p1);
                const c3 = ctm.transformPoint(op.p2);
                flattenCubic(edges, &edge_len, cur, c1, c2, c3, 0);
                cur = c3;
            },
            .close => {
                if (active) appendEdge(edges, &edge_len, cur, start);
                cur = start;
                active = false;
            },
        }
    }
    if (active) appendEdge(edges, &edge_len, cur, start);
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
    var budget: usize = default_stroke_pixel_budget;
    strokePathBudgeted(canvas, path, ctm, clip, gray, width, &.{}, 0.0, 1.0, &budget);
}

const DashState = struct {
    pattern: []const f32,
    scale: f32,
    idx: usize = 0,
    rem: f32 = 0.0,
    ink_on: bool = true,
    active: bool = false,

    fn init(pattern: []const f32, phase: f32, scale: f32) DashState {
        if (pattern.len == 0) return .{ .pattern = &.{}, .scale = 1.0 };
        var period: f32 = 0.0;
        for (pattern) |v| period += v * scale;
        if (!std.math.isFinite(period) or period <= 1e-3) return .{ .pattern = &.{}, .scale = 1.0 };
        var st = DashState{
            .pattern = pattern,
            .scale = scale,
            .active = true,
        };
        var p = @mod(phase * scale, period);
        var idx: usize = 0;
        var ink = true;
        var guard: usize = 0;
        while (guard < 64) : (guard += 1) {
            const seg = @max(0.5, pattern[idx] * scale);
            if (p < seg) {
                st.idx = idx;
                st.rem = seg - p;
                st.ink_on = ink;
                break;
            }
            p -= seg;
            idx = (idx + 1) % pattern.len;
            ink = !ink;
        }
        return st;
    }

    fn advance(self: *DashState) void {
        self.idx = (self.idx + 1) % self.pattern.len;
        self.ink_on = !self.ink_on;
        self.rem = @max(0.5, self.pattern[self.idx] * self.scale);
    }
};

fn strokePathBudgeted(
    canvas: *BandCanvas,
    path: *const content.Path,
    ctm: Matrix,
    clip: Rect,
    gray: u8,
    width: f32,
    dash_pattern: []const f32,
    dash_phase: f32,
    dash_scale: f32,
    budget: *usize,
) void {
    if (clip.isEmpty() or budget.* == 0) return;
    if (canvas.width == 0 or canvas.band_height == 0 or canvas.band_y >= canvas.page_height) return;
    const band_clip = clip.intersect(.{
        .x0 = 0,
        .y0 = @floatFromInt(canvas.band_y),
        .x1 = @floatFromInt(canvas.width),
        .y1 = @floatFromInt(@min(canvas.page_height, canvas.band_y +| canvas.band_height)),
    });
    if (band_clip.isEmpty()) return;

    const eff_w = if (std.math.isFinite(width)) @max(0.5, width) else 1.0;
    const max_rad: i32 = @intCast(@min(@max(canvas.width, canvas.band_height), 512));
    const rad: i32 = @min(@max(0, clampI32(@floor(eff_w * 0.5))), max_rad);

    var cur = Point{};
    var start = Point{};
    var dash = DashState.init(dash_pattern, dash_phase, dash_scale);

    for (path.ops[0..path.len]) |op| {
        if (budget.* == 0) break;
        switch (op.kind) {
            .move_to => {
                cur = ctm.transformPoint(op.p0);
                start = cur;
                dash = DashState.init(dash_pattern, dash_phase, dash_scale);
            },
            .line_to => {
                const next = ctm.transformPoint(op.p0);
                strokeDashedSegment(canvas, cur, next, eff_w, rad, band_clip, gray, &dash, budget);
                cur = next;
            },
            .curve_to => {
                const c1 = ctm.transformPoint(op.p0);
                const c2 = ctm.transformPoint(op.p1);
                const c3 = ctm.transformPoint(op.p2);
                strokeCubicAdaptive(canvas, cur, c1, c2, c3, eff_w, rad, band_clip, gray, &dash, budget, 0);
                cur = c3;
            },
            .close => {
                strokeDashedSegment(canvas, cur, start, eff_w, rad, band_clip, gray, &dash, budget);
                cur = start;
            },
        }
    }
}

fn strokeCubicAdaptive(
    canvas: *BandCanvas,
    p0: Point,
    p1: Point,
    p2: Point,
    p3: Point,
    eff_w: f32,
    rad: i32,
    clip: Rect,
    gray: u8,
    dash: *DashState,
    budget: *usize,
    depth: u8,
) void {
    if (budget.* == 0) return;
    if (!std.math.isFinite(p0.x) or !std.math.isFinite(p0.y) or
        !std.math.isFinite(p1.x) or !std.math.isFinite(p1.y) or
        !std.math.isFinite(p2.x) or !std.math.isFinite(p2.y) or
        !std.math.isFinite(p3.x) or !std.math.isFinite(p3.y)) return;

    // Expanded control-hull bbox cull against active band/clip rect.
    const pad: f32 = @as(f32, @floatFromInt(rad)) + 2.0;
    const min_x = @min(@min(p0.x, p1.x), @min(p2.x, p3.x)) - pad;
    const max_x = @max(@max(p0.x, p1.x), @max(p2.x, p3.x)) + pad;
    const min_y = @min(@min(p0.y, p1.y), @min(p2.y, p3.y)) - pad;
    const max_y = @max(@max(p0.y, p1.y), @max(p2.y, p3.y)) + pad;
    if (!dash.active and (max_x < clip.x0 or min_x > clip.x1 or max_y < clip.y0 or min_y > clip.y1)) return;

    const flat1 = @abs((p1.x - p0.x) * (p3.y - p0.y) - (p1.y - p0.y) * (p3.x - p0.x));
    const flat2 = @abs((p2.x - p0.x) * (p3.y - p0.y) - (p2.y - p0.y) * (p3.x - p0.x));
    const dx = p3.x - p0.x;
    const dy = p3.y - p0.y;
    const d2 = dx * dx + dy * dy;
    if (!std.math.isFinite(flat1) or !std.math.isFinite(flat2) or !std.math.isFinite(d2)) return;

    // Screen-space chord error <= 0.5 px (flatness^2 <= 0.25 * d^2).
    if (depth >= 5 or (flat1 + flat2) * (flat1 + flat2) <= 0.25 * d2 + 0.01) {
        strokeDashedSegment(canvas, p0, p3, eff_w, rad, clip, gray, dash, budget);
        return;
    }
    const m01 = Point{ .x = (p0.x + p1.x) * 0.5, .y = (p0.y + p1.y) * 0.5 };
    const m12 = Point{ .x = (p1.x + p2.x) * 0.5, .y = (p1.y + p2.y) * 0.5 };
    const m23 = Point{ .x = (p2.x + p3.x) * 0.5, .y = (p2.y + p3.y) * 0.5 };
    const m012 = Point{ .x = (m01.x + m12.x) * 0.5, .y = (m01.y + m12.y) * 0.5 };
    const m123 = Point{ .x = (m12.x + m23.x) * 0.5, .y = (m12.y + m23.y) * 0.5 };
    const mid = Point{ .x = (m012.x + m123.x) * 0.5, .y = (m012.y + m123.y) * 0.5 };
    strokeCubicAdaptive(canvas, p0, m01, m012, mid, eff_w, rad, clip, gray, dash, budget, depth + 1);
    strokeCubicAdaptive(canvas, mid, m123, m23, p3, eff_w, rad, clip, gray, dash, budget, depth + 1);
}

fn strokeDashedSegment(
    canvas: *BandCanvas,
    a: Point,
    b: Point,
    eff_w: f32,
    rad: i32,
    clip: Rect,
    gray: u8,
    dash: *DashState,
    budget: *usize,
) void {
    if (!dash.active) {
        drawThickSegmentBudgeted(canvas, a, b, eff_w, rad, clip, gray, budget);
        return;
    }
    if (!std.math.isFinite(a.x) or !std.math.isFinite(a.y) or
        !std.math.isFinite(b.x) or !std.math.isFinite(b.y)) return;
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len = @sqrt(dx * dx + dy * dy);
    if (!std.math.isFinite(len) or len < 1e-4) return;
    const ux = dx / len;
    const uy = dy / len;
    var dist: f32 = 0.0;
    var guard: usize = 0;
    while (dist < len and guard < 2048 and budget.* > 0) : (guard += 1) {
        const take = @min(dash.rem, len - dist);
        const p0 = Point{ .x = a.x + ux * dist, .y = a.y + uy * dist };
        const p1 = Point{ .x = a.x + ux * (dist + take), .y = a.y + uy * (dist + take) };
        if (dash.ink_on) {
            drawThickSegmentBudgeted(canvas, p0, p1, eff_w, rad, clip, gray, budget);
        }
        dist += take;
        dash.rem -= take;
        if (dash.rem <= 1e-3) dash.advance();
    }
}

fn drawThickSegmentBudgeted(
    canvas: *BandCanvas,
    a: Point,
    b: Point,
    eff_w: f32,
    rad: i32,
    clip: Rect,
    gray: u8,
    budget: *usize,
) void {
    if (clip.isEmpty() or budget.* == 0) return;
    if (!std.math.isFinite(a.x) or !std.math.isFinite(a.y) or
        !std.math.isFinite(b.x) or !std.math.isFinite(b.y)) return;

    // Expanded segment bbox culling against band/clip rect.
    const pad: f32 = @as(f32, @floatFromInt(rad)) + 1.5;
    if (@max(a.x, b.x) + pad < clip.x0 or @min(a.x, b.x) - pad > clip.x1 or
        @max(a.y, b.y) + pad < clip.y0 or @min(a.y, b.y) - pad > clip.y1) return;

    const dx = b.x - a.x;
    const dy = b.y - a.y;
    if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return;

    // Fractional AA coverage for thin lines (<= 1.5 px).
    if (rad == 0 and eff_w <= 1.5) {
        const alpha: u8 = @intCast(std.math.clamp(@as(i32, @intFromFloat(@round(@min(1.0, eff_w) * 255.0))), 64, 255));
        const max_d = @max(@abs(dx), @abs(dy));
        const steps: i32 = @max(1, @min(clampI32(@ceil(max_d)), 4096));
        var i: i32 = 0;
        while (i <= steps and budget.* > 0) : (i += 1) {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            const px = a.x + dx * t;
            const py = a.y + dy * t;
            if (px < clip.x0 or px > clip.x1 or py < clip.y0 or py > clip.y1) continue;
            const ix = clampI32(@round(px));
            const iy = clampI32(@round(py));
            if (alpha == 255) {
                canvas.setPixel(ix, iy, gray);
            } else {
                canvas.blendPixel(ix, iy, gray, alpha);
            }
            budget.* -|= 1;
        }
        return;
    }

    // Proportional step size (`max(1, rad / 2)`) + clipped rect write + per-band pixel budget
    // prevents O(steps * rad^2) CPU amplification DoS on hostile thick strokes.
    const step_px: f32 = @floatFromInt(@max(@as(i32, 1), @divTrunc(rad, 2)));
    const dist = @max(@abs(dx), @abs(dy));
    const raw_steps = clampI32(@ceil(dist / step_px));
    const capped: i32 = @max(1, @min(raw_steps, 4096));

    const clip_x0 = clampI32(@floor(clip.x0));
    const clip_x1 = clampI32(@ceil(clip.x1));
    const clip_y0 = clampI32(@floor(clip.y0));
    const clip_y1 = clampI32(@ceil(clip.y1));

    var i: i32 = 0;
    while (i <= capped and budget.* > 0) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(capped));
        const px = a.x + dx * t;
        const py = a.y + dy * t;
        if (!std.math.isFinite(px) or !std.math.isFinite(py)) continue;
        if (px + pad < clip.x0 or px - pad > clip.x1 or py + pad < clip.y0 or py - pad > clip.y1) continue;
        const ix: i32 = clampI32(@round(px));
        const iy: i32 = clampI32(@round(py));
        const rx0 = @max(clip_x0, ix -| rad);
        const rx1 = @min(clip_x1, ix +| rad);
        const ry0 = @max(clip_y0, iy -| rad);
        const ry1 = @min(clip_y1, iy +| rad);
        if (rx0 > rx1 or ry0 > ry1) continue;
        const rw: i32 = rx1 -| rx0 +| 1;
        const rh: i32 = ry1 -| ry0 +| 1;
        const area: usize = @as(usize, @intCast(rw)) * @as(usize, @intCast(rh));
        if (area > budget.*) {
            budget.* = 0;
            return;
        }
        canvas.fillRect(rx0, ry0, rw, rh, gray);
        budget.* -= area;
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

fn blitIndexedImage(
    canvas: *BandCanvas,
    pixels: []const u8,
    img_w: u32,
    img_h: u32,
    bpc: u32,
    palette: *const IndexedPalette,
    ctm: Matrix,
    clip: Rect,
    invert: bool,
) void {
    if (img_w == 0 or img_h == 0) return;
    const inv = ctm.invert() orelse return;
    const dst_box = (Rect{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 }).transform(ctm).intersect(clip);
    if (dst_box.isEmpty()) return;
    switch (bpc) {
        1, 2, 4, 8 => {},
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

    const row_bits = std.math.mul(usize, @as(usize, img_w), bpc) catch return;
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
            const sy: u32 = if (fsy >= @as(f32, @floatFromInt(img_h - 1))) img_h - 1 else @intFromFloat(fsy);
            const row_off = std.math.mul(usize, @as(usize, sy), row_bytes) catch continue;
            const raw_idx = readPackedIndex(pixels, row_off, sx, bpc) orelse continue;
            const pal_idx = @min(raw_idx, palette.hival);
            const g = palette.gray_lut[pal_idx];
            canvas.setPixel(x, y, if (invert) 255 - g else g);
        }
    }
}

fn readPackedIndex(pixels: []const u8, row_off: usize, sample_idx: usize, bpc: u32) ?u8 {
    if (bpc == 8) {
        const idx = std.math.add(usize, row_off, sample_idx) catch return null;
        if (idx >= pixels.len) return null;
        return pixels[idx];
    }
    const bit_off = std.math.mul(usize, sample_idx, bpc) catch return null;
    const idx = std.math.add(usize, row_off, bit_off / 8) catch return null;
    if (idx >= pixels.len) return null;
    const shift: u3 = @intCast(8 - bpc - (bit_off % 8));
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bpc)) - 1);
    return (pixels[idx] >> shift) & mask;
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

    // Detect significant downscaling (>1.5 source pixels per device pixel) for box averaging.
    const step_sx = @sqrt(inv.a * inv.a + inv.b * inv.b) * @as(f32, @floatFromInt(img_w));
    const step_sy = @sqrt(inv.c * inv.c + inv.d * inv.d) * @as(f32, @floatFromInt(img_h));
    const use_box = std.math.isFinite(step_sx) and std.math.isFinite(step_sy) and (step_sx > 1.5 or step_sy > 1.5);
    const box_rx: u32 = if (use_box) @intFromFloat(@min(4.0, @max(1.0, step_sx * 0.5))) else 0;
    const box_ry: u32 = if (use_box) @intFromFloat(@min(4.0, @max(1.0, step_sy * 0.5))) else 0;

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
            const g: u8 = if (!use_box)
                sampleImageGray(pixels, row_bytes, sx, sy, bpc, comps)
            else blk: {
                const sx0 = sx -| box_rx;
                const sx1 = @min(img_w - 1, sx +| box_rx);
                const sy0 = sy -| box_ry;
                const sy1 = @min(img_h - 1, sy +| box_ry);
                var sum: u32 = 0;
                var cnt: u32 = 0;
                var by = sy0;
                while (by <= sy1) : (by += 1) {
                    var bx = sx0;
                    while (bx <= sx1) : (bx += 1) {
                        sum += sampleImageGray(pixels, row_bytes, bx, by, bpc, comps);
                        cnt += 1;
                    }
                }
                break :blk if (cnt > 0) @intCast(sum / cnt) else 255;
            };
            canvas.setPixel(x, y, if (invert) 255 - g else g);
        }
    }
}

pub fn blitImageMask(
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

    // Checked arithmetic prevents 32-bit `usize` overflow on Cortex-M85 when img_w >= 0xFFFF_FFF9.
    const row_bytes: usize = (std.math.add(usize, @as(usize, img_w), 7) catch return) / 8;

    // Dark-biased downsampling preserves 1-px lines/staffs/wires when downscaling 1-bit masks.
    const step_sx = @sqrt(inv.a * inv.a + inv.b * inv.b) * @as(f32, @floatFromInt(img_w));
    const step_sy = @sqrt(inv.c * inv.c + inv.d * inv.d) * @as(f32, @floatFromInt(img_h));
    const use_box = std.math.isFinite(step_sx) and std.math.isFinite(step_sy) and (step_sx > 1.5 or step_sy > 1.5);
    const box_rx: u32 = if (use_box) @intFromFloat(@min(3.0, @max(1.0, step_sx * 0.5))) else 0;
    const box_ry: u32 = if (use_box) @intFromFloat(@min(3.0, @max(1.0, step_sy * 0.5))) else 0;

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
            if (!use_box) {
                if (sampleMaskBit(pixels, row_bytes, sx, sy, invert)) {
                    canvas.setPixel(x, y, fill_gray);
                }
            } else {
                const sx0 = sx -| box_rx;
                const sx1 = @min(img_w - 1, sx +| box_rx);
                const sy0 = sy -| box_ry;
                const sy1 = @min(img_h - 1, sy +| box_ry);
                var painted = false;
                var by = sy0;
                while (by <= sy1 and !painted) : (by += 1) {
                    var bx = sx0;
                    while (bx <= sx1) : (bx += 1) {
                        if (sampleMaskBit(pixels, row_bytes, bx, by, invert)) {
                            painted = true;
                            break;
                        }
                    }
                }
                if (painted) canvas.setPixel(x, y, fill_gray);
            }
        }
    }
}

fn sampleMaskBit(pixels: []const u8, row_bytes: usize, sx: u32, sy: u32, invert: bool) bool {
    const row_off = std.math.mul(usize, @as(usize, sy), row_bytes) catch return false;
    const byte_idx = std.math.add(usize, row_off, @as(usize, sx >> 3)) catch return false;
    if (byte_idx >= pixels.len) return false;
    const bit = (pixels[byte_idx] >> @intCast(7 - (sx & 7))) & 1;
    // Default Decode [0 1] for ImageMask: 0 = painted, 1 = masked (transparent).
    // Inverted Decode [1 0]: 1 = painted, 0 = transparent.
    return if (invert) (bit == 1) else (bit == 0);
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

/// Renders a 5x7 bitmap glyph honoring arbitrary text-matrix orientation/rotation
/// (`origin` = baseline left, `adv_pt` = baseline right, `asc_pt` = cap top left).
fn drawBitmapGlyphOriented(
    canvas: *BandCanvas,
    cp: u21,
    origin: Point,
    adv_pt: Point,
    asc_pt: Point,
    clip: Rect,
    gray: u8,
) void {
    if (clip.isEmpty()) return;
    if (!std.math.isFinite(origin.x) or !std.math.isFinite(origin.y) or
        !std.math.isFinite(adv_pt.x) or !std.math.isFinite(adv_pt.y) or
        !std.math.isFinite(asc_pt.x) or !std.math.isFinite(asc_pt.y)) return;

    // Glyph basis: row 0 is at `asc_pt` (top), row 7 is at `origin` (baseline);
    // col 0 is at left, col 5 is at `adv_pt` (right).
    var ux = adv_pt.x - origin.x;
    var uy = adv_pt.y - origin.y;
    var vx = origin.x - asc_pt.x;
    var vy = origin.y - asc_pt.y;
    const u_len = @sqrt(ux * ux + uy * uy);
    const v_len = @sqrt(vx * vx + vy * vy);
    if (!std.math.isFinite(u_len) or !std.math.isFinite(v_len)) return;
    if (u_len < 2.0) {
        if (u_len > 1e-4) {
            ux = ux * (2.0 / u_len);
            uy = uy * (2.0 / u_len);
        } else {
            ux = 2.0;
            uy = 0.0;
        }
    }
    if (v_len < 3.0) {
        if (v_len > 1e-4) {
            vx = vx * (3.0 / v_len);
            vy = vy * (3.0 / v_len);
        } else {
            vx = 0.0;
            vy = 3.0;
        }
    }

    // Quick bounding-box reject against active band/clip.
    const c0 = asc_pt;
    const c1 = Point{ .x = asc_pt.x + ux, .y = asc_pt.y + uy };
    const c2 = Point{ .x = asc_pt.x + vx, .y = asc_pt.y + vy };
    const c3 = Point{ .x = asc_pt.x + ux + vx, .y = asc_pt.y + uy + vy };
    const g_min_x = @min(@min(c0.x, c1.x), @min(c2.x, c3.x));
    const g_max_x = @max(@max(c0.x, c1.x), @max(c2.x, c3.x));
    const g_min_y = @min(@min(c0.y, c1.y), @min(c2.y, c3.y));
    const g_max_y = @max(@max(c0.y, c1.y), @max(c2.y, c3.y));
    if (g_max_x < clip.x0 or g_min_x > clip.x1 or g_max_y < clip.y0 or g_min_y > clip.y1) return;

    const bits = glyph5x7(cp);
    const clip_x0 = clampI32(@floor(clip.x0));
    const clip_x1 = clampI32(@ceil(clip.x1));
    const clip_y0 = clampI32(@floor(clip.y0));
    const clip_y1 = clampI32(@ceil(clip.y1));

    for (0..7) |row| {
        const rbits = bits[row];
        if (rbits == 0) continue;
        const cv0 = @as(f32, @floatFromInt(row)) / 7.0;
        const cv1 = @as(f32, @floatFromInt(row + 1)) / 7.0;
        for (0..5) |col| {
            if (((rbits >> @intCast(4 - col)) & 1) == 0) continue;
            const cu0 = @as(f32, @floatFromInt(col)) / 5.0;
            const cu1 = @as(f32, @floatFromInt(col + 1)) / 5.0;
            const p00 = Point{ .x = asc_pt.x + ux * cu0 + vx * cv0, .y = asc_pt.y + uy * cu0 + vy * cv0 };
            const p10 = Point{ .x = asc_pt.x + ux * cu1 + vx * cv0, .y = asc_pt.y + uy * cu1 + vy * cv0 };
            const p01 = Point{ .x = asc_pt.x + ux * cu0 + vx * cv1, .y = asc_pt.y + uy * cu0 + vy * cv1 };
            const p11 = Point{ .x = asc_pt.x + ux * cu1 + vx * cv1, .y = asc_pt.y + uy * cu1 + vy * cv1 };
            const px0 = @min(@min(p00.x, p10.x), @min(p01.x, p11.x));
            const px1 = @max(@max(p00.x, p10.x), @max(p01.x, p11.x));
            const py0 = @min(@min(p00.y, p10.y), @min(p01.y, p11.y));
            const py1 = @max(@max(p00.y, p10.y), @max(p01.y, p11.y));
            if (px1 < clip.x0 or px0 > clip.x1 or py1 < clip.y0 or py0 > clip.y1) continue;
            const ix0: i32 = @max(clip_x0, clampI32(@floor(px0)));
            const iy0: i32 = @max(clip_y0, clampI32(@floor(py0)));
            const ix1: i32 = @min(clip_x1, clampI32(@ceil(px1)));
            const iy1: i32 = @min(clip_y1, clampI32(@ceil(py1)));
            if (ix1 < ix0 or iy1 < iy0) continue;
            const iw: i32 = @max(1, ix1 -| ix0);
            const ih: i32 = @max(1, iy1 -| iy0);
            canvas.fillRect(ix0, iy0, iw, ih, gray);
        }
    }
}

/// Complete 95-character printable ASCII (`0x20..0x7E`) 5x7 bitmap font table
/// preserving distinct uppercase, lowercase, digits `0-9`, and all punctuation/math symbols.
const ascii_font_5x7 = [95][7]u8{
    .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b00000 }, // ' ' (0x20)
    .{ 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00000, 0b00100 }, // '!'
    .{ 0b01010, 0b01010, 0b01010, 0b00000, 0b00000, 0b00000, 0b00000 }, // '"'
    .{ 0b01010, 0b11111, 0b01010, 0b01010, 0b11111, 0b01010, 0b00000 }, // '#'
    .{ 0b00100, 0b01111, 0b10100, 0b01110, 0b00101, 0b11110, 0b00100 }, // '$'
    .{ 0b11001, 0b11010, 0b00100, 0b01000, 0b10110, 0b00110, 0b00000 }, // '%'
    .{ 0b01100, 0b10010, 0b10100, 0b01000, 0b10101, 0b10010, 0b01101 }, // '&'
    .{ 0b00100, 0b00100, 0b01000, 0b00000, 0b00000, 0b00000, 0b00000 }, // '\''
    .{ 0b00010, 0b00100, 0b01000, 0b01000, 0b01000, 0b00100, 0b00010 }, // '('
    .{ 0b01000, 0b00100, 0b00010, 0b00010, 0b00010, 0b00100, 0b01000 }, // ')'
    .{ 0b00100, 0b10101, 0b01110, 0b11111, 0b01110, 0b10101, 0b00100 }, // '*'
    .{ 0b00000, 0b00100, 0b00100, 0b11111, 0b00100, 0b00100, 0b00000 }, // '+'
    .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00110, 0b00100, 0b01000 }, // ','
    .{ 0b00000, 0b00000, 0b00000, 0b11111, 0b00000, 0b00000, 0b00000 }, // '-'
    .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b01100, 0b01100 }, // '.'
    .{ 0b00001, 0b00010, 0b00010, 0b00100, 0b01000, 0b01000, 0b10000 }, // '/'
    .{ 0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110 }, // '0'
    .{ 0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 }, // '1'
    .{ 0b01110, 0b10001, 0b00001, 0b00110, 0b01000, 0b10000, 0b11111 }, // '2'
    .{ 0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110 }, // '3'
    .{ 0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010 }, // '4'
    .{ 0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110 }, // '5'
    .{ 0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110 }, // '6'
    .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000 }, // '7'
    .{ 0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110 }, // '8'
    .{ 0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100 }, // '9'
    .{ 0b00000, 0b01100, 0b01100, 0b00000, 0b01100, 0b01100, 0b00000 }, // ':'
    .{ 0b00000, 0b01100, 0b01100, 0b00000, 0b01100, 0b00100, 0b01000 }, // ';'
    .{ 0b00010, 0b00100, 0b01000, 0b10000, 0b01000, 0b00100, 0b00010 }, // '<'
    .{ 0b00000, 0b00000, 0b11111, 0b00000, 0b11111, 0b00000, 0b00000 }, // '='
    .{ 0b01000, 0b00100, 0b00010, 0b00001, 0b00010, 0b00100, 0b01000 }, // '>'
    .{ 0b01110, 0b10001, 0b00001, 0b00110, 0b00100, 0b00000, 0b00100 }, // '?'
    .{ 0b01110, 0b10001, 0b10111, 0b10101, 0b10111, 0b10000, 0b01110 }, // '@'
    .{ 0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 }, // 'A'
    .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10001, 0b10001, 0b11110 }, // 'B'
    .{ 0b01110, 0b10001, 0b10000, 0b10000, 0b10000, 0b10001, 0b01110 }, // 'C'
    .{ 0b11100, 0b10010, 0b10001, 0b10001, 0b10001, 0b10010, 0b11100 }, // 'D'
    .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111 }, // 'E'
    .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b10000 }, // 'F'
    .{ 0b01110, 0b10001, 0b10000, 0b10111, 0b10001, 0b10001, 0b01110 }, // 'G'
    .{ 0b10001, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 }, // 'H'
    .{ 0b01110, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 }, // 'I'
    .{ 0b00111, 0b00010, 0b00010, 0b00010, 0b10010, 0b10010, 0b01100 }, // 'J'
    .{ 0b10001, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010, 0b10001 }, // 'K'
    .{ 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b11111 }, // 'L'
    .{ 0b10001, 0b11011, 0b10101, 0b10001, 0b10001, 0b10001, 0b10001 }, // 'M'
    .{ 0b10001, 0b11001, 0b10101, 0b10011, 0b10001, 0b10001, 0b10001 }, // 'N'
    .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 }, // 'O'
    .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000, 0b10000 }, // 'P'
    .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10101, 0b10010, 0b01101 }, // 'Q'
    .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10100, 0b10010, 0b10001 }, // 'R'
    .{ 0b01111, 0b10000, 0b10000, 0b01110, 0b00001, 0b00001, 0b11110 }, // 'S'
    .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 }, // 'T'
    .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 }, // 'U'
    .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b01010, 0b01010, 0b00100 }, // 'V'
    .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10101, 0b11011, 0b10001 }, // 'W'
    .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001, 0b10001 }, // 'X'
    .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b00100, 0b00100, 0b00100 }, // 'Y'
    .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b10000, 0b11111 }, // 'Z'
    .{ 0b01110, 0b01000, 0b01000, 0b01000, 0b01000, 0b01000, 0b01110 }, // '['
    .{ 0b10000, 0b01000, 0b01000, 0b00100, 0b00010, 0b00010, 0b00001 }, // '\\'
    .{ 0b01110, 0b00010, 0b00010, 0b00010, 0b00010, 0b00010, 0b01110 }, // ']'
    .{ 0b00100, 0b01010, 0b10001, 0b00000, 0b00000, 0b00000, 0b00000 }, // '^'
    .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b11111 }, // '_'
    .{ 0b01000, 0b00100, 0b00010, 0b00000, 0b00000, 0b00000, 0b00000 }, // '`'
    .{ 0b00000, 0b00000, 0b01110, 0b00001, 0b01111, 0b10001, 0b01111 }, // 'a'
    .{ 0b10000, 0b10000, 0b11110, 0b10001, 0b10001, 0b10001, 0b11110 }, // 'b'
    .{ 0b00000, 0b00000, 0b01110, 0b10001, 0b10000, 0b10001, 0b01110 }, // 'c'
    .{ 0b00001, 0b00001, 0b01111, 0b10001, 0b10001, 0b10001, 0b01111 }, // 'd'
    .{ 0b00000, 0b00000, 0b01110, 0b10001, 0b11111, 0b10000, 0b01110 }, // 'e'
    .{ 0b00110, 0b01001, 0b01000, 0b11100, 0b01000, 0b01000, 0b01000 }, // 'f'
    .{ 0b00000, 0b01111, 0b10001, 0b10001, 0b01111, 0b00001, 0b01110 }, // 'g'
    .{ 0b10000, 0b10000, 0b10110, 0b11001, 0b10001, 0b10001, 0b10001 }, // 'h'
    .{ 0b00100, 0b00000, 0b01100, 0b00100, 0b00100, 0b00100, 0b01110 }, // 'i'
    .{ 0b00010, 0b00000, 0b00110, 0b00010, 0b00010, 0b10010, 0b01100 }, // 'j'
    .{ 0b10000, 0b10000, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010 }, // 'k'
    .{ 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 }, // 'l'
    .{ 0b00000, 0b00000, 0b11010, 0b10101, 0b10101, 0b10001, 0b10001 }, // 'm'
    .{ 0b00000, 0b00000, 0b10110, 0b11001, 0b10001, 0b10001, 0b10001 }, // 'n'
    .{ 0b00000, 0b00000, 0b01110, 0b10001, 0b10001, 0b10001, 0b01110 }, // 'o'
    .{ 0b00000, 0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000 }, // 'p'
    .{ 0b00000, 0b01111, 0b10001, 0b10001, 0b01111, 0b00001, 0b00001 }, // 'q'
    .{ 0b00000, 0b00000, 0b10110, 0b11001, 0b10000, 0b10000, 0b10000 }, // 'r'
    .{ 0b00000, 0b00000, 0b01111, 0b10000, 0b01110, 0b00001, 0b11110 }, // 's'
    .{ 0b01000, 0b01000, 0b11100, 0b01000, 0b01000, 0b01001, 0b00110 }, // 't'
    .{ 0b00000, 0b00000, 0b10001, 0b10001, 0b10001, 0b10011, 0b01101 }, // 'u'
    .{ 0b00000, 0b00000, 0b10001, 0b10001, 0b10001, 0b01010, 0b00100 }, // 'v'
    .{ 0b00000, 0b00000, 0b10001, 0b10001, 0b10101, 0b10101, 0b01010 }, // 'w'
    .{ 0b00000, 0b00000, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001 }, // 'x'
    .{ 0b00000, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100 }, // 'y'
    .{ 0b00000, 0b00000, 0b11111, 0b00010, 0b00100, 0b01000, 0b11111 }, // 'z'
    .{ 0b00010, 0b00100, 0b00100, 0b01000, 0b00100, 0b00100, 0b00010 }, // '{'
    .{ 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 }, // '|'
    .{ 0b01000, 0b00100, 0b00100, 0b00010, 0b00100, 0b00100, 0b01000 }, // '}'
    .{ 0b00000, 0b01001, 0b10110, 0b00000, 0b00000, 0b00000, 0b00000 }, // '~' (0x7E)
};

pub fn glyph5x7(cp: u21) [7]u8 {
    if (cp >= 0x20 and cp <= 0x7E) {
        return ascii_font_5x7[cp - 0x20];
    }
    return .{ 0b11111, 0b10001, 0b10001, 0b10101, 0b10001, 0b10001, 0b11111 };
}
