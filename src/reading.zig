//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap smart reading modes for e-ink displays:
//! - Smart margin auto-crop across banded grayscale renders
//! - 2-column article gutter detector & reading-order zoom viewports
//! - Content-stream text extraction & reflow mode

const std = @import("std");
const types = @import("types.zig");
const lexer = @import("lexer.zig");
const xref = @import("xref.zig");
const pages = @import("pages.zig");
const content = @import("content.zig");
const font_mod = @import("font.zig");

const PdfError = types.PdfError;
const Rect = types.Rect;
const Matrix = types.Matrix;
const BandCanvas = types.BandCanvas;

pub const CropResult = struct {
    has_ink: bool = false,
    x0: u32 = 0,
    y0: u32 = 0,
    x1: u32 = 0,
    y1: u32 = 0,

    pub fn toNormalizedRect(self: CropResult, page_w: u32, page_h: u32) Rect {
        if (!self.has_ink or page_w == 0 or page_h == 0) {
            return .{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 };
        }
        return .{
            .x0 = @as(f32, @floatFromInt(self.x0)) / @as(f32, @floatFromInt(page_w)),
            .y0 = @as(f32, @floatFromInt(self.y0)) / @as(f32, @floatFromInt(page_h)),
            .x1 = @as(f32, @floatFromInt(self.x1)) / @as(f32, @floatFromInt(page_w)),
            .y1 = @as(f32, @floatFromInt(self.y1)) / @as(f32, @floatFromInt(page_h)),
        };
    }

    pub fn applyToPdfBox(self: CropResult, pdf_box: Rect, page_w: u32, page_h: u32) Rect {
        const n = self.toNormalizedRect(page_w, page_h);
        const bw = pdf_box.width();
        const bh = pdf_box.height();
        // Device Y is top-down while PDF Y is bottom-up.
        return .{
            .x0 = pdf_box.x0 + n.x0 * bw,
            .y0 = pdf_box.y0 + (1.0 - n.y1) * bh,
            .x1 = pdf_box.x0 + n.x1 * bw,
            .y1 = pdf_box.y0 + (1.0 - n.y0) * bh,
        };
    }
};

/// Incremental zero-heap margin auto-cropper + vertical column ink profiler.
pub const PageLayoutScanner = struct {
    width: u32,
    page_height: u32,
    white_threshold: u8 = 240,
    has_ink: bool = false,
    min_x: u32 = std.math.maxInt(u32),
    min_y: u32 = std.math.maxInt(u32),
    max_x: u32 = 0,
    max_y: u32 = 0,
    bins: u32 = 0,
    col_ink: [256]u32 = @splat(0),
    total_ink: u64 = 0,

    pub fn init(width: u32, page_height: u32, white_threshold: u8) PageLayoutScanner {
        return .{
            .width = width,
            .page_height = page_height,
            .white_threshold = white_threshold,
            .bins = @min(width, 256),
        };
    }

    /// Scans one grayscale band strip and updates ink bounds and column profile.
    pub fn scanBand(self: *PageLayoutScanner, canvas: BandCanvas) void {
        const bins = @min(self.bins, @as(u32, @intCast(self.col_ink.len)));
        if (self.width == 0 or bins == 0 or canvas.width == 0) return;
        const rows = @min(canvas.band_height, canvas.page_height -| canvas.band_y);
        const scan_w = @min(canvas.width, self.width);
        for (0..rows) |ly| {
            const row_start = std.math.mul(usize, ly, canvas.width) catch break;
            const row_end = std.math.add(usize, row_start, canvas.width) catch break;
            if (row_end > canvas.pixels.len) break;
            const gy: u32 = canvas.band_y +| @as(u32, @intCast(ly));
            const row = canvas.pixels[row_start..row_end];
            for (0..scan_w) |x| {
                if (row[x] < self.white_threshold) {
                    const ux: u32 = @intCast(x);
                    if (!self.has_ink) {
                        self.has_ink = true;
                        self.min_x = ux;
                        self.max_x = ux;
                        self.min_y = gy;
                        self.max_y = gy;
                    } else {
                        if (ux < self.min_x) self.min_x = ux;
                        if (ux > self.max_x) self.max_x = ux;
                        if (gy < self.min_y) self.min_y = gy;
                        if (gy > self.max_y) self.max_y = gy;
                    }
                    const bin: usize = @intCast((@as(u64, ux) * @as(u64, bins)) / @as(u64, self.width));
                    self.col_ink[bin] +|= 1;
                    self.total_ink +|= 1;
                }
            }
        }
    }

    pub fn computeCrop(self: *const PageLayoutScanner, padding_px: u32) CropResult {
        if (!self.has_ink) return .{ .has_ink = false, .x1 = self.width, .y1 = self.page_height };
        return .{
            .has_ink = true,
            .x0 = self.min_x -| padding_px,
            .y0 = self.min_y -| padding_px,
            .x1 = @min(self.width, (self.max_x +| 1) +| padding_px),
            .y1 = @min(self.page_height, (self.max_y +| 1) +| padding_px),
        };
    }

    /// Detects a 2-column article layout by locating a low-ink central gutter
    /// valley inside the cropped ink region.
    pub fn detectArticleColumns(self: *const PageLayoutScanner, padding_px: u32) ArticleLayout {
        const crop = self.computeCrop(padding_px);
        var layout = ArticleLayout{
            .is_two_column = false,
            .gutter_x = self.width / 2,
            .left_col = .{
                .x0 = @floatFromInt(crop.x0),
                .y0 = @floatFromInt(crop.y0),
                .x1 = @floatFromInt(crop.x1),
                .y1 = @floatFromInt(crop.y1),
            },
            .right_col = .{},
        };
        const bins = @min(self.bins, @as(u32, @intCast(self.col_ink.len)));
        if (!crop.has_ink or bins < 16 or self.total_ink < 32) return layout;

        const w64: u64 = @max(@as(u64, 1), self.width);
        const lo_bin: u32 = @intCast(@min(@as(u64, bins), (@as(u64, crop.x0) * bins) / w64));
        const hi_bin: u32 = @intCast(@min(@as(u64, bins), (@as(u64, crop.x1) * bins + w64 - 1) / w64));
        if (hi_bin <= lo_bin or hi_bin - lo_bin <= 10) return layout;

        const span = hi_bin - lo_bin;
        const search_lo = lo_bin + (span * 35) / 100;
        const search_hi = lo_bin + (span * 65) / 100;
        const avg_ink = self.total_ink / @max(1, span);
        const valley_thresh = @max(@as(u64, 1), avg_ink / 12);

        // Find widest contiguous low-ink run in the central band.
        var best_start: usize = 0;
        var best_len: usize = 0;
        var cur_start: usize = 0;
        var cur_len: usize = 0;

        var b: usize = search_lo;
        while (b < search_hi) : (b += 1) {
            if (self.col_ink[b] <= valley_thresh) {
                if (cur_len == 0) cur_start = b;
                cur_len += 1;
                if (cur_len > best_len) {
                    best_len = cur_len;
                    best_start = cur_start;
                }
            } else {
                cur_len = 0;
            }
        }

        const min_gutter_bins = @max(@as(usize, 2), span / 40);
        if (best_len < min_gutter_bins) return layout;

        // Verify significant ink on both sides of the gutter.
        var left_ink: u64 = 0;
        var right_ink: u64 = 0;
        for (lo_bin..best_start) |i| left_ink += self.col_ink[i];
        for (best_start + best_len..hi_bin) |i| right_ink += self.col_ink[i];
        if (left_ink *| 10 < self.total_ink or right_ink *| 10 < self.total_ink) return layout;

        const gutter_bin = best_start + best_len / 2;
        const gutter_px: u32 = @intCast((@as(u64, gutter_bin) * @as(u64, self.width)) / @as(u64, bins));
        layout.is_two_column = true;
        layout.gutter_x = gutter_px;
        layout.left_col = .{
            .x0 = @floatFromInt(crop.x0),
            .y0 = @floatFromInt(crop.y0),
            .x1 = @floatFromInt(@min(crop.x1, gutter_px +| padding_px)),
            .y1 = @floatFromInt(crop.y1),
        };
        layout.right_col = .{
            .x0 = @floatFromInt(gutter_px -| padding_px),
            .y0 = @floatFromInt(crop.y0),
            .x1 = @floatFromInt(crop.x1),
            .y1 = @floatFromInt(crop.y1),
        };
        return layout;
    }
};

pub const ArticleLayout = struct {
    is_two_column: bool = false,
    gutter_x: u32 = 0,
    left_col: Rect = .{},
    right_col: Rect = .{},

    /// Returns zoomed reading viewports (1 or 2 columns split into `vertical_panes`
    /// top-to-bottom panes) in natural reading order.
    pub fn readingViewports(self: ArticleLayout, vertical_panes: u8, out: []Rect) []Rect {
        const panes: usize = @max(1, vertical_panes);
        var w: usize = 0;
        const cols: [2]Rect = .{ self.left_col, self.right_col };
        const col_cnt: usize = if (self.is_two_column) 2 else 1;
        for (0..col_cnt) |c| {
            const col = cols[c];
            const h = col.height();
            const step = h / @as(f32, @floatFromInt(panes));
            for (0..panes) |p| {
                if (w >= out.len) break;
                out[w] = .{
                    .x0 = col.x0,
                    .y0 = col.y0 + step * @as(f32, @floatFromInt(p)),
                    .x1 = col.x1,
                    .y1 = if (p + 1 == panes) col.y1 else col.y0 + step * @as(f32, @floatFromInt(p + 1)),
                };
                w += 1;
            }
        }
        return out[0..w];
    }
};

const TextSpan = struct {
    x: f32,
    y: f32,
    end_x: f32,
    font_size: f32,
    off: u16,
    len: u16,
};

/// Caller-owned zero-heap workspace for `extractReflowTextWithWorkspace` so
/// embedded Cortex-M85 callers can keep interpreter & span tables off the stack.
pub const ReflowWorkspace = struct {
    interp: content.Interpreter = content.Interpreter.init(Matrix.identity),
    spans: [256]TextSpan = undefined,
    text_pool: [8192]u8 = undefined,
    cached_font: font_mod.PdfFont = .{},
};

const ReflowCollector = struct {
    doc: *const xref.Document,
    resources_dict: ?[]const u8,
    scratch: []u8,
    ws: *ReflowWorkspace,
    cached_font_name: types.FixedBuf(32) = .{},
    has_cached: bool = false,
    span_len: usize = 0,
    pool_len: usize = 0,
    active_forms: [8]lexer.ObjRef = undefined,
    active_form_len: u8 = 0,
    form_calls: u32 = 0,
    ops_budget: usize = 200_000,
    form_err: ?PdfError = null,

    fn sink(self: *ReflowCollector) content.RenderSink {
        return .{
            .ctx = self,
            .onTextRun = ReflowCollector.onTextRun,
            .onXObject = ReflowCollector.onXObject,
        };
    }

    fn resolveFont(self: *ReflowCollector, name: []const u8) *const font_mod.PdfFont {
        if (self.has_cached and std.mem.eql(u8, self.cached_font_name.slice(), name)) {
            return &self.ws.cached_font;
        }
        self.ws.cached_font = .{};
        self.cached_font_name.clear();
        self.cached_font_name.appendSlice(name[0..@min(name.len, 32)]) catch {};
        self.has_cached = true;

        const res_d = self.resources_dict orelse return &self.ws.cached_font;
        const f_entry = (lexer.dictLookup(res_d, "Font") catch null) orelse return &self.ws.cached_font;
        const f_tbl_v = self.doc.resolve(f_entry, self.scratch) catch return &self.ws.cached_font;
        const f_tbl = f_tbl_v.asDict() orelse return &self.ws.cached_font;
        const tbl_work = types.scratchAfter(self.scratch, f_tbl);
        const fv = (lexer.dictLookup(f_tbl, name) catch null) orelse return &self.ws.cached_font;
        const fobj = self.doc.resolve(fv, tbl_work) catch return &self.ws.cached_font;
        const fdict = fobj.asDict() orelse return &self.ws.cached_font;
        self.ws.cached_font = font_mod.PdfFont.parse(self.doc, fdict, tbl_work) catch .{};
        return &self.ws.cached_font;
    }

    fn onTextRun(ptr: *anyopaque, st: *const content.GraphicsState, tm: Matrix, raw: []const u8) f32 {
        const self: *ReflowCollector = @ptrCast(@alignCast(ptr));
        const pf = self.resolveFont(st.font_name.slice());
        var tmp: [512]u8 = undefined;
        var w_utf8: usize = 0;

        const hscale = st.horiz_scale / 100.0;
        var adv: f32 = 0.0;
        var i: usize = 0;
        while (pf.nextGlyph(raw, &i)) |g| {
            adv += (pf.glyphWidth(g.code) / 1000.0) * st.font_size * hscale;
            adv += st.char_space * hscale;
            if (g.code == ' ' or g.cp == ' ') adv += st.word_space * hscale;
            if (g.cp != 0) {
                var enc: [4]u8 = undefined;
                if (std.unicode.utf8Encode(g.cp, &enc)) |n| {
                    if (n <= tmp.len - w_utf8) {
                        @memcpy(tmp[w_utf8 .. w_utf8 + n], enc[0..n]);
                        w_utf8 += n;
                    }
                } else |_| {}
            }
        }
        const utf8 = tmp[0..w_utf8];

        if (utf8.len > 0 and self.span_len < self.ws.spans.len and utf8.len <= self.ws.text_pool.len - self.pool_len) {
            const combined = tm.multiply(st.ctm);
            const start_pt = combined.transformPoint(.{ .x = 0, .y = st.rise });
            const end_pt = combined.transformPoint(.{ .x = adv, .y = st.rise });
            if (std.math.isFinite(start_pt.x) and std.math.isFinite(start_pt.y) and std.math.isFinite(end_pt.x)) {
                const off: u16 = @intCast(self.pool_len);
                @memcpy(self.ws.text_pool[self.pool_len .. self.pool_len + utf8.len], utf8);
                self.pool_len += utf8.len;
                const raw_fs = @abs(st.font_size * @sqrt(@abs(combined.determinant())));
                const safe_fs = if (std.math.isFinite(raw_fs)) @max(1.0, raw_fs) else 1.0;
                self.ws.spans[self.span_len] = .{
                    .x = start_pt.x,
                    .y = start_pt.y,
                    .end_x = end_pt.x,
                    .font_size = safe_fs,
                    .off = off,
                    .len = @intCast(utf8.len),
                };
                self.span_len += 1;
            }
        }
        return adv;
    }

    fn onXObject(ptr: *anyopaque, st: *const content.GraphicsState, name: []const u8) void {
        const self: *ReflowCollector = @ptrCast(@alignCast(ptr));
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
        if (!lexer.nameEql(sub, "Form")) return;

        for (self.active_forms[0..self.active_form_len]) |active| {
            if (active.eql(ref)) {
                if (self.form_err == null) self.form_err = PdfError.CycleDetected;
                return;
            }
        }
        if (self.active_form_len >= self.active_forms.len) {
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
                for (0..6) |k| {
                    if (it.next() catch null) |v| vals[k] = v.asF32() orelse vals[k];
                }
                const cand = Matrix{ .a = vals[0], .b = vals[1], .c = vals[2], .d = vals[3], .e = vals[4], .f = vals[5] };
                if (cand.isFinite()) form_m = cand;
            }
        }

        const has_filter = (lexer.dictLookup(stm.dict_bytes, "Filter") catch null) != null;
        var content_bytes: []const u8 = stm.raw_data;
        var child_scratch = self.scratch;
        if (self.doc.sec != null or has_filter) {
            if (self.scratch.len < 256) return;
            const half = self.scratch.len / 2;
            content_bytes = self.doc.decodeStreamBytes(
                stm,
                ref.num,
                ref.gen,
                self.scratch[0..half],
                self.scratch[half..],
            ) catch return;
            child_scratch = self.scratch[content_bytes.len..];
        }

        const saved_scratch = self.scratch;
        const saved_res = self.resources_dict;
        const saved_active_len = self.active_form_len;
        const saved_gtop = self.ws.interp.gtop;
        const saved_goverflow = self.ws.interp.gstack_overflow;
        const saved_in_text = self.ws.interp.in_text;
        const saved_tm = self.ws.interp.text_matrix;
        const saved_tlm = self.ws.interp.text_line_matrix;
        const saved_op_len = self.ws.interp.op_len;
        const saved_state = st.*;
        var changed_res = false;
        if (self.ws.interp.gtop + 1 < content.max_gstack) self.ws.interp.gtop += 1;
        defer {
            self.scratch = saved_scratch;
            self.resources_dict = saved_res;
            self.active_form_len = saved_active_len;
            if (changed_res) self.has_cached = false;
            self.ws.interp.gtop = saved_gtop;
            self.ws.interp.gstack[saved_gtop] = saved_state;
            self.ws.interp.gstack_overflow = saved_goverflow;
            self.ws.interp.in_text = saved_in_text;
            self.ws.interp.text_matrix = saved_tm;
            self.ws.interp.text_line_matrix = saved_tlm;
            self.ws.interp.op_len = saved_op_len;
        }

        self.active_forms[self.active_form_len] = ref;
        self.active_form_len += 1;
        self.scratch = child_scratch;
        if (lexer.dictLookup(stm.dict_bytes, "Resources") catch null) |rv| {
            if (self.doc.resolve(rv, self.scratch)) |resolved| {
                if (resolved.asDict()) |d| {
                    self.resources_dict = d;
                    self.has_cached = false;
                    changed_res = true;
                    self.scratch = types.scratchAfter(self.scratch, d);
                }
            } else |_| {}
        }

        var child_state = saved_state;
        const next_ctm = form_m.multiply(saved_state.ctm);
        if (next_ctm.isFinite()) child_state.ctm = next_ctm;
        self.ws.interp.gstack[self.ws.interp.gtop] = child_state;
        self.ws.interp.gstack_overflow = 0;
        self.ws.interp.in_text = false;
        self.ws.interp.text_matrix = Matrix.identity;
        self.ws.interp.text_line_matrix = Matrix.identity;
        self.ws.interp.op_len = 0;

        self.ws.interp.executeWithBudget(content_bytes, self.sink(), &self.ops_budget) catch |err| {
            if (self.form_err == null) self.form_err = err;
        };
    }
};

/// Extracts text from a PDF page in visual reading order (top-down, left-right)
/// with automatic word spacing, line joining, and paragraph-break detection.
pub fn extractReflowText(
    doc: *const xref.Document,
    page: pages.PageInfo,
    out_utf8: []u8,
    content_buf: []u8,
    scratch: []u8,
) PdfError![]u8 {
    var ws: ReflowWorkspace = undefined;
    return extractReflowTextWithWorkspace(doc, page, out_utf8, content_buf, scratch, &ws);
}

/// Zero-stack variant of `extractReflowText` using a caller-owned `ReflowWorkspace`.
pub fn extractReflowTextWithWorkspace(
    doc: *const xref.Document,
    page: pages.PageInfo,
    out_utf8: []u8,
    content_buf: []u8,
    scratch: []u8,
    ws: *ReflowWorkspace,
) PdfError![]u8 {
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

    ws.interp = content.Interpreter.init(Matrix.identity);
    var collector = ReflowCollector{
        .doc = doc,
        .resources_dict = res_dict,
        .scratch = work,
        .ws = ws,
    };
    try ws.interp.executeWithBudget(stream_bytes, collector.sink(), &collector.ops_budget);
    if (collector.form_err) |err| return err;

    if (collector.span_len == 0) return out_utf8[0..0];

    // Sort spans top-to-bottom (higher PDF Y first), then left-to-right (smaller X first).
    const spans = ws.spans[0..collector.span_len];
    for (1..spans.len) |i| {
        const key = spans[i];
        var j = i;
        while (j > 0 and spanBefore(key, spans[j - 1])) : (j -= 1) {
            spans[j] = spans[j - 1];
        }
        spans[j] = key;
    }

    var w: usize = 0;
    for (spans, 0..) |sp, idx| {
        const text = ws.text_pool[sp.off .. sp.off + sp.len];
        if (idx > 0) {
            const prev = spans[idx - 1];
            const dy = prev.y - sp.y;
            const line_tol = @max(prev.font_size, sp.font_size) * 0.45;
            if (dy > line_tol) {
                const para_gap = @max(prev.font_size, sp.font_size) * 1.55;
                if (dy > para_gap) {
                    if (out_utf8.len - w >= 2) {
                        out_utf8[w] = '\n';
                        out_utf8[w + 1] = '\n';
                        w += 2;
                    }
                } else {
                    if (w < out_utf8.len) {
                        out_utf8[w] = '\n';
                        w += 1;
                    }
                }
            } else {
                const gap_x = sp.x - prev.end_x;
                const need_space = gap_x > sp.font_size * 0.18 and
                    (w == 0 or out_utf8[w - 1] != ' ') and text.len > 0 and text[0] != ' ';
                if (need_space and w < out_utf8.len) {
                    out_utf8[w] = ' ';
                    w += 1;
                }
            }
        }
        w += types.copyUtf8Truncated(out_utf8[w..], text);
    }
    return out_utf8[0..w];
}

fn spanBefore(a: TextSpan, b: TextSpan) bool {
    const tol = @max(a.font_size, b.font_size) * 0.45;
    if (@abs(a.y - b.y) <= tol) {
        return a.x < b.x;
    }
    return a.y > b.y;
}

test "PageLayoutScanner guards truncated band buffers and saturates large padding" {
    var scanner = PageLayoutScanner.init(64, 64, 240);
    var short_pixels: [64]u8 = @splat(0);
    // Claims 4 rows of 64 bytes (256B), but only 64B provided: must stop safely after row 0.
    scanner.scanBand(.{
        .pixels = &short_pixels,
        .width = 64,
        .band_height = 4,
        .band_y = 0,
        .page_height = 64,
    });
    try std.testing.expect(scanner.has_ink);
    try std.testing.expectEqual(@as(u32, 0), scanner.max_y);
    const crop = scanner.computeCrop(std.math.maxInt(u32));
    try std.testing.expectEqual(@as(u32, 64), crop.x1);
    const norm = (CropResult{ .has_ink = true, .x0 = 1, .y0 = 1, .x1 = 2, .y1 = 2 }).toNormalizedRect(0, 0);
    try std.testing.expectEqual(@as(f32, 1.0), norm.x1);
}
