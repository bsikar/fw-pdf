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
    /// Column ink accumulated strictly in the central body band (`25%..85%` of page height)
    /// so full-width page-1 IEEE titles/abstracts do not hide a 2-column body gutter.
    body_col_ink: [256]u32 = @splat(0),
    body_total_ink: u64 = 0,
    /// Horizontal row-bin ink profile (256 bins across `page_height`) for speckle rejection.
    row_ink: [256]u32 = @splat(0),
    total_ink: u64 = 0,

    pub fn init(width: u32, page_height: u32, white_threshold: u8) PageLayoutScanner {
        return .{
            .width = width,
            .page_height = page_height,
            .white_threshold = white_threshold,
            .bins = @min(width, 256),
        };
    }

    /// Scans one grayscale band strip and updates ink bounds and column/row profiles.
    pub fn scanBand(self: *PageLayoutScanner, canvas: BandCanvas) void {
        const bins = @min(self.bins, @as(u32, @intCast(self.col_ink.len)));
        if (self.width == 0 or bins == 0 or canvas.width == 0) return;
        const rows = @min(canvas.band_height, canvas.page_height -| canvas.band_y);
        const scan_w = @min(canvas.width, self.width);
        const body_y_lo: u32 = (self.page_height * 25) / 100;
        const body_y_hi: u32 = (self.page_height * 85) / 100;
        const row_bins: u32 = @min(@max(self.page_height, 1), 256);

        for (0..rows) |ly| {
            const row_start = std.math.mul(usize, ly, canvas.width) catch break;
            const row_end = std.math.add(usize, row_start, canvas.width) catch break;
            if (row_end > canvas.pixels.len) break;
            const gy: u32 = canvas.band_y +| @as(u32, @intCast(ly));
            const in_body = gy >= body_y_lo and gy <= body_y_hi;
            const rbin: usize = @intCast((@as(u64, @min(gy, self.page_height -| 1)) * @as(u64, row_bins)) / @as(u64, @max(self.page_height, 1)));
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
                    self.row_ink[rbin] +|= 1;
                    self.total_ink +|= 1;
                    if (in_body) {
                        self.body_col_ink[bin] +|= 1;
                        self.body_total_ink +|= 1;
                    }
                }
            }
        }
    }

    pub fn computeCrop(self: *const PageLayoutScanner, padding_px: u32) CropResult {
        if (!self.has_ink) return .{ .has_ink = false, .x1 = self.width, .y1 = self.page_height };

        var x0 = self.min_x;
        var x1_incl = self.max_x;
        var y0 = self.min_y;
        var y1_incl = self.max_y;

        // Ignore isolated marginal noise/page-number specks (< 0.2% of page ink)
        // when scanning full-sized rendered pages with substantial body ink.
        const bins = @min(self.bins, @as(u32, @intCast(self.col_ink.len)));
        if (self.total_ink >= 1000 and bins >= 32 and self.page_height >= 64) {
            const speck_thresh: u32 = @intCast(@max(@as(u64, 2), self.total_ink / 500));
            var first_c: ?usize = null;
            var last_c: usize = 0;
            for (0..bins) |b| {
                if (self.col_ink[b] >= speck_thresh) {
                    if (first_c == null) first_c = b;
                    last_c = b;
                }
            }
            if (first_c) |fc| {
                const bx0: u32 = @intCast((@as(u64, fc) * @as(u64, self.width)) / @as(u64, bins));
                const bx1: u32 = @intCast(@min(@as(u64, self.width - 1), ((@as(u64, last_c + 1) * @as(u64, self.width)) / @as(u64, bins))));
                x0 = @max(x0, bx0);
                x1_incl = @min(x1_incl, bx1);
            }
            const rbins: usize = @min(self.page_height, 256);
            var first_r: ?usize = null;
            var last_r: usize = 0;
            for (0..rbins) |b| {
                if (self.row_ink[b] >= speck_thresh) {
                    if (first_r == null) first_r = b;
                    last_r = b;
                }
            }
            if (first_r) |fr| {
                const by0: u32 = @intCast((@as(u64, fr) * @as(u64, self.page_height)) / @as(u64, rbins));
                const by1: u32 = @intCast(@min(@as(u64, self.page_height - 1), ((@as(u64, last_r + 1) * @as(u64, self.page_height)) / @as(u64, rbins))));
                y0 = @max(y0, by0);
                y1_incl = @min(y1_incl, by1);
            }
            if (x0 > x1_incl) {
                x0 = self.min_x;
                x1_incl = self.max_x;
            }
            if (y0 > y1_incl) {
                y0 = self.min_y;
                y1_incl = self.max_y;
            }
        }

        return .{
            .has_ink = true,
            .x0 = x0 -| padding_px,
            .y0 = y0 -| padding_px,
            .x1 = @min(self.width, (x1_incl +| 1) +| padding_px),
            .y1 = @min(self.page_height, (y1_incl +| 1) +| padding_px),
        };
    }

    fn findGutterInProfile(
        self: *const PageLayoutScanner,
        profile: *const [256]u32,
        total_ink: u64,
        crop: CropResult,
    ) ?u32 {
        const bins = @min(self.bins, @as(u32, @intCast(profile.len)));
        if (!crop.has_ink or bins < 16 or total_ink < 32) return null;

        const w64: u64 = @max(@as(u64, 1), self.width);
        const lo_bin: u32 = @intCast(@min(@as(u64, bins), (@as(u64, crop.x0) * bins) / w64));
        const hi_bin: u32 = @intCast(@min(@as(u64, bins), (@as(u64, crop.x1) * bins + w64 - 1) / w64));
        if (hi_bin <= lo_bin or hi_bin - lo_bin <= 10) return null;

        const span = hi_bin - lo_bin;
        const search_lo = lo_bin + (span * 35) / 100;
        const search_hi = lo_bin + (span * 65) / 100;
        const avg_ink = total_ink / @max(1, span);
        const valley_thresh = @max(@as(u64, 1), avg_ink / 12);

        var best_start: usize = 0;
        var best_len: usize = 0;
        var cur_start: usize = 0;
        var cur_len: usize = 0;

        var b: usize = search_lo;
        while (b < search_hi) : (b += 1) {
            if (profile[b] <= valley_thresh) {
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
        if (best_len < min_gutter_bins) return null;

        var left_ink: u64 = 0;
        var right_ink: u64 = 0;
        for (lo_bin..best_start) |i| left_ink += profile[i];
        for (best_start + best_len..hi_bin) |i| right_ink += profile[i];
        if (left_ink *| 10 < total_ink or right_ink *| 10 < total_ink) return null;

        const gutter_bin = best_start + best_len / 2;
        return @intCast((@as(u64, gutter_bin) * @as(u64, self.width)) / @as(u64, bins));
    }

    /// Detects a 2-column article layout by locating a low-ink central gutter
    /// valley inside the cropped ink region (falling back to the `25%..85%` body
    /// vertical band so full-width page-1 titles/abstracts are preserved as `header_rect`).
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

        if (self.findGutterInProfile(&self.col_ink, self.total_ink, crop)) |gutter_px| {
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

        // Fallback: check the 25%..85% vertical body band for IEEE-style title + 2-col body.
        if (self.findGutterInProfile(&self.body_col_ink, self.body_total_ink, crop)) |gutter_px| {
            const body_top: u32 = @max(crop.y0, (self.page_height * 25) / 100);
            layout.is_two_column = true;
            layout.gutter_x = gutter_px;
            if (body_top > crop.y0 + 4) {
                layout.header_rect = .{
                    .x0 = @floatFromInt(crop.x0),
                    .y0 = @floatFromInt(crop.y0),
                    .x1 = @floatFromInt(crop.x1),
                    .y1 = @floatFromInt(body_top),
                };
            }
            layout.left_col = .{
                .x0 = @floatFromInt(crop.x0),
                .y0 = @floatFromInt(body_top),
                .x1 = @floatFromInt(@min(crop.x1, gutter_px +| padding_px)),
                .y1 = @floatFromInt(crop.y1),
            };
            layout.right_col = .{
                .x0 = @floatFromInt(gutter_px -| padding_px),
                .y0 = @floatFromInt(body_top),
                .x1 = @floatFromInt(crop.x1),
                .y1 = @floatFromInt(crop.y1),
            };
        }
        return layout;
    }
};

pub const ArticleLayout = struct {
    is_two_column: bool = false,
    gutter_x: u32 = 0,
    header_rect: ?Rect = null,
    left_col: Rect = .{},
    right_col: Rect = .{},

    /// Returns zoomed reading viewports in natural reading order with 12% vertical
    /// pane overlap so lines straddling a pane split are never cut in half.
    pub fn readingViewports(self: ArticleLayout, vertical_panes: u8, out: []Rect) []Rect {
        return self.readingViewportsWithOverlap(vertical_panes, 12, false, out);
    }

    /// Configurable reading-viewport generator supporting overlap percentage (`0..40`)
    /// and right-to-left column order (`rtl_columns = true`).
    pub fn readingViewportsWithOverlap(
        self: ArticleLayout,
        vertical_panes: u8,
        overlap_pct: u8,
        rtl_columns: bool,
        out: []Rect,
    ) []Rect {
        const panes: usize = @max(1, vertical_panes);
        const ov_frac: f32 = @as(f32, @floatFromInt(@min(overlap_pct, 40))) / 100.0;
        var w: usize = 0;
        if (self.header_rect) |hdr| {
            if (w < out.len and !hdr.isEmpty()) {
                out[w] = hdr;
                w += 1;
            }
        }
        const cols: [2]Rect = if (rtl_columns and self.is_two_column)
            .{ self.right_col, self.left_col }
        else
            .{ self.left_col, self.right_col };
        const col_cnt: usize = if (self.is_two_column) 2 else 1;
        for (0..col_cnt) |c| {
            const col = cols[c];
            const h = col.height();
            const step = h / @as(f32, @floatFromInt(panes));
            const overlap = step * ov_frac;
            for (0..panes) |p| {
                if (w >= out.len) break;
                const y0 = if (p == 0) col.y0 else @max(col.y0, col.y0 + step * @as(f32, @floatFromInt(p)) - overlap);
                const y1 = if (p + 1 == panes) col.y1 else @min(col.y1, col.y0 + step * @as(f32, @floatFromInt(p + 1)) + overlap * 0.5);
                out[w] = .{
                    .x0 = col.x0,
                    .y0 = y0,
                    .x1 = col.x1,
                    .y1 = y1,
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
    off: u32,
    len: u16,
    is_vertical: bool = false,
};

/// Caller-owned zero-heap workspace for `extractReflowTextWithWorkspace` so
/// embedded Cortex-M85 callers keep interpreter, font, & span tables off the stack.
pub const ReflowWorkspace = struct {
    interp: content.Interpreter = content.Interpreter.init(Matrix.identity),
    spans: [1024]TextSpan = undefined,
    text_pool: [32768]u8 = undefined,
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
    rtl_chars: u32 = 0,
    ltr_chars: u32 = 0,
    vert_spans: u32 = 0,
    active_forms: [8]lexer.ObjRef = undefined,
    active_form_len: u8 = 0,
    form_calls: u32 = 0,
    ops_budget: usize = 200_000,
    form_err: ?PdfError = null,

    fn sink(self: *ReflowCollector) content.RenderSink {
        return .{
            .ctx = self,
            .onTextRun = ReflowCollector.onTextRun,
            .onTextTrailingIncomplete = ReflowCollector.onTextTrailingIncomplete,
            .onXObject = ReflowCollector.onXObject,
        };
    }

    fn resolveFont(self: *ReflowCollector, name: []const u8) *const font_mod.PdfFont {
        if (self.has_cached and std.mem.eql(u8, self.cached_font_name.slice(), name)) {
            return &self.ws.cached_font;
        }
        self.ws.cached_font.reset();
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
        font_mod.PdfFont.parseInto(&self.ws.cached_font, self.doc, fdict, tbl_work) catch {
            self.ws.cached_font.reset();
        };
        return &self.ws.cached_font;
    }

    fn onTextTrailingIncomplete(ptr: *anyopaque, st: *const content.GraphicsState, chunk: []const u8) bool {
        const self: *ReflowCollector = @ptrCast(@alignCast(ptr));
        const pf = self.resolveFont(st.font_name.slice());
        return pf.hasTrailingIncompleteCode(chunk);
    }

    fn onTextRun(ptr: *anyopaque, st: *const content.GraphicsState, tm: Matrix, raw: []const u8) f32 {
        const self: *ReflowCollector = @ptrCast(@alignCast(ptr));
        const pf = self.resolveFont(st.font_name.slice());

        const hscale = st.horiz_scale / 100.0;
        var adv: f32 = 0.0;
        const start_pool = self.pool_len;
        var w_pool = self.pool_len;
        var pool_full = false;
        const can_store = self.span_len < self.ws.spans.len;

        // Encode directly into `ws.text_pool` (eliminating the 512B stack buffer truncation
        // and stopping cleanly on pool exhaustion instead of silently dropping multi-byte chars).
        var i: usize = 0;
        while (pf.nextGlyph(raw, &i)) |g| {
            adv += (pf.glyphWidth(g.code) / 1000.0) * st.font_size * hscale;
            adv += st.char_space * hscale;
            if (g.code == ' ' or g.cp == ' ') adv += st.word_space * hscale;
            if (g.cp != 0) {
                if (isRtlCodepoint(g.cp)) {
                    self.rtl_chars += 1;
                } else if (g.cp >= 'A' and g.cp <= 'z') {
                    self.ltr_chars += 1;
                }
                if (can_store and !pool_full) {
                    var enc: [4]u8 = undefined;
                    if (std.unicode.utf8Encode(g.cp, &enc)) |n| {
                        if (n <= self.ws.text_pool.len - w_pool and (w_pool - start_pool) + n <= std.math.maxInt(u16)) {
                            @memcpy(self.ws.text_pool[w_pool .. w_pool + n], enc[0..n]);
                            w_pool += n;
                        } else {
                            pool_full = true;
                        }
                    } else |_| {}
                }
            }
        }

        const utf8_len = w_pool - start_pool;
        if (utf8_len > 0 and can_store) {
            const combined = tm.multiply(st.ctm);
            const start_pt = combined.transformPoint(.{ .x = 0, .y = st.rise });
            const end_pt = combined.transformPoint(.{ .x = adv, .y = st.rise });
            if (std.math.isFinite(start_pt.x) and std.math.isFinite(start_pt.y) and std.math.isFinite(end_pt.x)) {
                self.pool_len = w_pool;
                const raw_fs = @abs(st.font_size * @sqrt(@abs(combined.determinant())));
                const safe_fs = if (std.math.isFinite(raw_fs)) @max(1.0, raw_fs) else 1.0;
                const is_vert = pf.writing_mode == .vertical;
                if (is_vert) self.vert_spans += 1;
                self.ws.spans[self.span_len] = .{
                    .x = start_pt.x,
                    .y = start_pt.y,
                    .end_x = end_pt.x,
                    .font_size = safe_fs,
                    .off = @intCast(start_pool),
                    .len = @intCast(utf8_len),
                    .is_vertical = is_vert,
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
        const saved_gfloor = self.ws.interp.gstack_floor;
        const saved_goverflow = self.ws.interp.gstack_overflow;
        const saved_in_text = self.ws.interp.in_text;
        const saved_tm = self.ws.interp.text_matrix;
        const saved_tlm = self.ws.interp.text_line_matrix;
        const saved_op_len = self.ws.interp.op_len;
        const saved_state = st.*;
        var changed_res = false;
        if (self.ws.interp.gtop + 1 < content.max_gstack) self.ws.interp.gtop += 1;
        self.ws.interp.gstack_floor = self.ws.interp.gtop;
        defer {
            self.scratch = saved_scratch;
            self.resources_dict = saved_res;
            self.active_form_len = saved_active_len;
            if (changed_res) self.has_cached = false;
            self.ws.interp.gtop = saved_gtop;
            self.ws.interp.gstack_floor = saved_gfloor;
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
    const stream_bytes = try pages.loadPageContents(doc, page, content_buf, scratch);
    const res_dict = try pages.resolvePageResources(doc, page, scratch);
    const work = if (res_dict) |rd| types.scratchAfter(scratch, rd) else scratch;

    ws.interp.reset(Matrix.identity);
    var collector = ReflowCollector{
        .doc = doc,
        .resources_dict = res_dict,
        .scratch = work,
        .ws = ws,
    };
    try ws.interp.executeWithBudget(stream_bytes, collector.sink(), &collector.ops_budget);
    if (collector.form_err) |err| return err;

    if (collector.span_len == 0) return out_utf8[0..0];

    const viewer_dir = pages.getViewerDirection(doc, work);
    const is_rtl = (viewer_dir == .r2l) or (collector.rtl_chars > collector.ltr_chars and collector.rtl_chars >= 2);
    const is_vert = collector.vert_spans * 2 > collector.span_len;
    const spans = ws.spans[0..collector.span_len];

    // Detect 2-column text layout from span X intervals so left & right columns
    // emit sequentially rather than interleaving line-by-line.
    const gutter_opt: ?f32 = if (!is_vert) detectSpanColumnGutter(spans, page.crop_box) else null;

    for (1..spans.len) |i| {
        const key = spans[i];
        var j = i;
        while (j > 0 and spanBeforeMode(key, spans[j - 1], gutter_opt, is_rtl, is_vert)) : (j -= 1) {
            spans[j] = spans[j - 1];
        }
        spans[j] = key;
    }

    var w: usize = 0;
    for (spans, 0..) |sp, idx| {
        const text = ws.text_pool[sp.off .. sp.off + sp.len];
        if (idx > 0) {
            const prev = spans[idx - 1];
            const prev_text = ws.text_pool[prev.off .. prev.off + prev.len];
            const col_break = if (gutter_opt) |gx| (spanCol(prev, gx, is_rtl) != spanCol(sp, gx, is_rtl)) else false;
            if (col_break) {
                if (out_utf8.len - w >= 2) {
                    out_utf8[w] = '\n';
                    out_utf8[w + 1] = '\n';
                    w += 2;
                }
            } else if (is_vert) {
                const dx = @abs(prev.x - sp.x);
                const col_tol = @max(prev.font_size, sp.font_size) * 0.6;
                if (dx > col_tol and w < out_utf8.len) {
                    out_utf8[w] = '\n';
                    w += 1;
                }
            } else {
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
                    } else if (w < out_utf8.len) {
                        out_utf8[w] = '\n';
                        w += 1;
                    }
                } else {
                    const gap_x = if (is_rtl) (prev.x - sp.end_x) else (sp.x - prev.end_x);
                    const cjk_pair = endsWithCjk(prev_text) and startsWithCjk(text);
                    const need_space = !cjk_pair and gap_x > sp.font_size * 0.18 and
                        (w == 0 or out_utf8[w - 1] != ' ') and text.len > 0 and text[0] != ' ';
                    if (need_space and w < out_utf8.len) {
                        out_utf8[w] = ' ';
                        w += 1;
                    }
                }
            }
        }
        w += types.copyUtf8Truncated(out_utf8[w..], text);
    }
    return out_utf8[0..w];
}

fn detectSpanColumnGutter(spans: []const TextSpan, page_box: Rect) ?f32 {
    if (spans.len < 4) return null;
    const mid = (page_box.x0 + page_box.x1) * 0.5;
    const half_band = page_box.width() * 0.04;
    var left_cnt: usize = 0;
    var right_cnt: usize = 0;
    var crossing: usize = 0;
    var left_lines: usize = 0;
    var right_lines: usize = 0;
    for (spans) |sp| {
        const lo = @min(sp.x, sp.end_x);
        const hi = @max(sp.x, sp.end_x);
        if (hi <= mid - half_band) {
            left_cnt += 1;
            left_lines += 1;
        } else if (lo >= mid + half_band) {
            right_cnt += 1;
            right_lines += 1;
        } else if (lo < mid - half_band and hi > mid + half_band) {
            crossing += 1;
        }
    }
    if (left_cnt >= 2 and right_cnt >= 2 and crossing == 0 and left_lines >= 2 and right_lines >= 2) {
        // Require vertical overlap between left and right columns so two words on one
        // short line are not mistaken for two columns.
        var l_min_y: f32 = 1e9;
        var l_max_y: f32 = -1e9;
        var r_min_y: f32 = 1e9;
        var r_max_y: f32 = -1e9;
        for (spans) |sp| {
            const hi = @max(sp.x, sp.end_x);
            if (hi <= mid - half_band) {
                l_min_y = @min(l_min_y, sp.y);
                l_max_y = @max(l_max_y, sp.y);
            } else {
                r_min_y = @min(r_min_y, sp.y);
                r_max_y = @max(r_max_y, sp.y);
            }
        }
        if ((l_max_y - l_min_y) > 5.0 and (r_max_y - r_min_y) > 5.0) return mid;
    }
    return null;
}

fn spanCol(sp: TextSpan, gutter_x: f32, is_rtl: bool) u8 {
    const on_right = sp.x >= gutter_x;
    if (is_rtl) return if (on_right) 0 else 1;
    return if (on_right) 1 else 0;
}

fn spanBeforeMode(a: TextSpan, b: TextSpan, gutter_opt: ?f32, is_rtl: bool, is_vert: bool) bool {
    if (is_vert) {
        // Vertical-rl CJK: rightmost column first (larger X), then top-to-bottom (larger Y).
        const tol = @max(a.font_size, b.font_size) * 0.6;
        if (@abs(a.x - b.x) <= tol) return a.y > b.y;
        return a.x > b.x;
    }
    if (gutter_opt) |gx| {
        const ca = spanCol(a, gx, is_rtl);
        const cb = spanCol(b, gx, is_rtl);
        if (ca != cb) return ca < cb;
    }
    const tol = @max(a.font_size, b.font_size) * 0.45;
    if (@abs(a.y - b.y) <= tol) {
        return if (is_rtl) a.x > b.x else a.x < b.x;
    }
    return a.y > b.y;
}

fn isRtlCodepoint(cp: u21) bool {
    return (cp >= 0x0590 and cp <= 0x05FF) or // Hebrew
        (cp >= 0x0600 and cp <= 0x06FF) or // Arabic
        (cp >= 0x0750 and cp <= 0x077F) or
        (cp >= 0xFB50 and cp <= 0xFDFF) or
        (cp >= 0xFE70 and cp <= 0xFEFF);
}

fn isCjkCodepoint(cp: u21) bool {
    return (cp >= 0x3000 and cp <= 0x30FF) or // CJK punctuation, Hiragana, Katakana
        (cp >= 0x3400 and cp <= 0x4DBF) or // CJK Ext A
        (cp >= 0x4E00 and cp <= 0x9FFF) or // CJK Unified Ideographs
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFF00 and cp <= 0xFFEF);
}

fn startsWithCjk(s: []const u8) bool {
    if (s.len == 0) return false;
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return false;
    if (len > s.len) return false;
    const cp = std.unicode.utf8Decode(s[0..len]) catch return false;
    return isCjkCodepoint(cp);
}

fn endsWithCjk(s: []const u8) bool {
    if (s.len == 0) return false;
    var i = s.len - 1;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    const len = std.unicode.utf8ByteSequenceLength(s[i]) catch return false;
    if (i + len > s.len) return false;
    const cp = std.unicode.utf8Decode(s[i .. i + len]) catch return false;
    return isCjkCodepoint(cp);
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
