//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Minimal host CLI example: renders a PDF or DjVu page to an 8-bit grayscale
//! PGM (`P5`) image using bounded-RAM band rendering and off-stack workspaces.
//!
//! Usage:
//!   zig build run -- <input.pdf|input.djvu> [page_index] [out.pgm] [width_px]

const std = @import("std");
const pdf = @import("fw_pdf");

var g_entries: [8192]pdf.XrefEntry = undefined;
var g_djvu_pages: [512]pdf.djvu.PageInfo = undefined;
var g_content_buf: [256 * 1024]u8 = undefined;
var g_scratch: [512 * 1024]u8 = undefined;
var g_render_ws: pdf.RenderWorkspace = .{};
var g_band_px: [2048 * 64]u8 = undefined;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("Usage: fw_pdf_render <input.pdf|input.djvu> [page_index=0] [out.pgm=out.pgm] [width=600]\n", .{});
        return;
    }

    const input_path = args[1];
    const page_idx: u32 = if (args.len >= 3) try std.fmt.parseInt(u32, args[2], 10) else 0;
    const out_path = if (args.len >= 4) args[3] else "out.pgm";
    const width: u32 = @min(2048, @max(64, if (args.len >= 5) try std.fmt.parseInt(u32, args[4], 10) else 600));

    const cwd = std.Io.Dir.cwd();
    const data = try cwd.readFileAlloc(io, input_path, allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(data);

    const is_djvu = data.len >= 8 and std.mem.eql(u8, data[0..8], "AT&TFORM");
    var page_h: u32 = (width * 4) / 3;

    var out_file = try cwd.createFile(io, out_path, .{});
    defer out_file.close(io);

    if (is_djvu) {
        const dj = try pdf.DjVuDocument.openWithPages(data, &g_djvu_pages);
        const pg = try dj.getPage(page_idx);
        const aspect = @as(f64, @floatFromInt(pg.height)) / @as(f64, @floatFromInt(@max(@as(u16, 1), pg.width)));
        page_h = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(width)) * aspect))));

        var hdr_buf: [64]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&hdr_buf, "P5\n{d} {d}\n255\n", .{ width, page_h });
        try out_file.writeStreamingAll(io, hdr);

        const band_h: u32 = 64;
        var band_y: u32 = 0;
        while (band_y < page_h) : (band_y += band_h) {
            const h = @min(band_h, page_h - band_y);
            var canvas = try pdf.BandCanvas.init(&g_band_px, width, band_y, h, page_h);
            try dj.renderPageBand(page_idx, &canvas, &g_scratch);
            try out_file.writeStreamingAll(io, canvas.pixels[0 .. @as(usize, width) * h]);
        }
        std.debug.print("Rendered DjVu page {d} ({d}x{d}) -> {s}\n", .{ page_idx, width, page_h, out_path });
        return;
    }

    const doc = try pdf.Document.open(data, &g_entries, &g_scratch);
    const page = try pdf.pages.getPage(&doc, page_idx, &g_scratch);
    const swapped = (@mod(page.rotate, 360) == 90 or @mod(page.rotate, 360) == 270);
    const pw = if (swapped) page.crop_box.height() else page.crop_box.width();
    const ph = if (swapped) page.crop_box.width() else page.crop_box.height();
    page_h = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(width)) * (@as(f64, ph) / @max(1.0, @as(f64, pw)))))));

    var hdr_buf: [64]u8 = undefined;
    const hdr = try std.fmt.bufPrint(&hdr_buf, "P5\n{d} {d}\n255\n", .{ width, page_h });
    try out_file.writeStreamingAll(io, hdr);

    const prepared = try pdf.preparePage(&doc, page, &g_content_buf, &g_scratch);
    var stats = pdf.RenderStats{};
    const band_h: u32 = 64;
    var band_y: u32 = 0;
    while (band_y < page_h) : (band_y += band_h) {
        const h = @min(band_h, page_h - band_y);
        var canvas = try pdf.BandCanvas.init(&g_band_px, width, band_y, h, page_h);
        try pdf.renderPreparedBandWithWorkspace(&doc, prepared, &canvas, &g_scratch, &g_render_ws, .{
            .fit_mode = .contain,
            .stats = &stats,
        });
        try out_file.writeStreamingAll(io, canvas.pixels[0 .. @as(usize, width) * h]);
    }
    std.debug.print("Rendered PDF page {d} ({d}x{d}, images={d}, dropped={d}) -> {s}\n", .{
        page_idx,
        width,
        page_h,
        stats.images_rendered,
        stats.images_dropped,
        out_path,
    });
}
