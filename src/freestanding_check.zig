//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Non-lazy freestanding Cortex-M85 (`thumb-freestanding-eabihf`) verification
//! harness. Exports C-ABI entry points that instantiate and codegen every
//! public subsystem in `fw_pdf` so `zig build check-freestanding` catches any
//! OS/heap dependency, 32-bit `usize` bug, or ARMv8.1-M codegen failure.

const pdf = @import("root.zig");

var g_entries: [64]pdf.XrefEntry = undefined;
var g_pages: [16]pdf.PageInfo = undefined;
var g_djvu_pages: [16]pdf.djvu.PageInfo = undefined;
var g_outlines: [8]pdf.OutlineItem = undefined;
var g_links: [8]pdf.PageLink = undefined;
var g_content: [4096]u8 = undefined;
var g_scratch: [16384]u8 = undefined;
var g_band: [64 * 16]u8 = undefined;
var g_text: [1024]u8 = undefined;
var g_cache: [8192]u8 = undefined;
var g_render_ws: pdf.RenderWorkspace = .{};
var g_reflow_ws: pdf.ReflowWorkspace = .{};

pub export fn fw_pdf_check_document(ptr: [*]const u8, len: usize) u32 {
    const data = ptr[0..len];
    _ = pdf.scanXrefCount(data) catch 0;
    var slice_rdr = pdf.SliceReader{ .data = data };
    var cached = pdf.CachedSeekReader.init(slice_rdr.reader(), &g_cache);
    if (pdf.Document.openReader(cached.reader(), &g_entries, &g_scratch)) |_| {} else |_| {}

    var doc = pdf.Document.open(data, &g_entries, &g_scratch) catch return 0;
    if (doc.requiresPassword()) {
        doc.authenticate("") catch {};
    }
    const table = pdf.PageTable.build(&doc, &g_pages, &g_scratch) catch return 0;
    _ = pdf.pages.extractOutlines(&doc, table.items, &g_outlines, &g_scratch) catch {};
    _ = pdf.pages.extractMetadata(&doc, &g_scratch) catch {};
    if (table.count() == 0) return 0;

    const pg = table.get(0) catch return 0;
    _ = pdf.pages.extractPageLinks(&doc, pg, table.items, &g_links, &g_scratch) catch {};

    var canvas = pdf.BandCanvas.init(&g_band, 64, 0, 16, 64) catch return 0;
    var stats = pdf.RenderStats{};
    const prepared = pdf.preparePage(&doc, pg, &g_content, &g_scratch) catch return 0;
    pdf.renderPreparedBandWithWorkspace(&doc, prepared, &canvas, &g_scratch, &g_render_ws, .{
        .zoom = 1.5,
        .fit_mode = .contain,
        .stats = &stats,
    }) catch {};

    var scanner = pdf.PageLayoutScanner.init(64, 64, 240);
    scanner.scanBand(canvas);
    const crop = scanner.computeCrop(2);
    _ = crop.applyToPdfBox(pg.crop_box, 64, 64);
    const layout = scanner.detectArticleColumns(2);
    var vps: [4]pdf.Rect = undefined;
    _ = layout.readingViewports(2, &vps);

    const txt = pdf.extractReflowTextWithWorkspace(&doc, pg, &g_text, &g_content, &g_scratch, &g_reflow_ws) catch return 0;
    return @intCast(txt.len + stats.images_rendered);
}

pub export fn fw_pdf_check_codecs(ptr: [*]const u8, len: usize) u32 {
    const data = ptr[0..len];
    var sum: u32 = 0;
    if (pdf.flate.inflateZlib(data, &g_content)) |s| sum +%= @intCast(s.len) else |_| {}
    if (pdf.filters.decodeLzwWithScratch(data, true, &g_content, &g_scratch)) |s| sum +%= @intCast(s.len) else |_| {}
    if (pdf.filters.decodeAscii85(data, &g_content)) |s| sum +%= @intCast(s.len) else |_| {}
    if (pdf.filters.decodeAsciiHex(data, &g_content)) |s| sum +%= @intCast(s.len) else |_| {}
    if (pdf.filters.decodeRunLength(data, &g_content)) |s| sum +%= @intCast(s.len) else |_| {}
    if (pdf.dct.probe(data)) |info| sum +%= info.width else |_| {}
    if (pdf.dct.decodeBaseline(data, &g_content)) |res| sum +%= @intCast(res.bytes.len) else |_| {}
    if (pdf.ccitt.decode(data, .{ .k = -1, .columns = 64, .rows = 8 }, &g_content)) |s| sum +%= @intCast(s.len) else |_| {}
    if (pdf.SfntMetrics.parse(data)) |sfnt| {
        sum +%= sfnt.advanceWidth1000(sfnt.glyphForCodepoint('A'));
    } else |_| {}
    if (pdf.font.Type1CffInfo.parse(data)) |t1| {
        sum +%= @intCast(t1.font_name.len);
    } else |_| {}
    return sum;
}

pub export fn fw_pdf_check_djvu(ptr: [*]const u8, len: usize) u32 {
    const data = ptr[0..len];
    _ = pdf.DjVuDocument.countPages(data) catch 0;
    const dj = pdf.DjVuDocument.openWithPages(data, &g_djvu_pages) catch return 0;
    var canvas = pdf.BandCanvas.init(&g_band, 64, 0, 16, 64) catch return 0;
    dj.renderPageBand(0, &canvas, &g_scratch) catch return 0;
    return @intCast(dj.page_count);
}
