//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Tests for page tree, boxes, outlines, metadata, content-stream operators,
//! fonts (SFNT, Type1/CFF, CIDFont, ToUnicode & CJK CMaps), grayscale band
//! rasterizer, margin auto-crop, 2-column article zoom, and text reflow.

const std = @import("std");
const testing = std.testing;
const pdf = @import("fw_pdf");
const builder = @import("pdf_builder.zig");
const helpers = @import("test_helpers.zig");

test "page tree inheritance, CropBox/Rotate, outlines, and Info/XMP metadata" {
    var pdf_buf: [4096]u8 = undefined;
    const raw = try builder.buildSampleMultiPagePdf(&pdf_buf);

    var entries: [64]pdf.XrefEntry = undefined;
    var scratch: [4096]u8 = undefined;
    const doc = try pdf.Document.open(raw, &entries, &scratch);

    var pages_buf: [8]pdf.PageInfo = undefined;
    const page_list = try pdf.pages.collectPages(&doc, &pages_buf, &scratch);
    try testing.expectEqual(@as(usize, 2), page_list.len);

    // Page 0 inherits MediaBox [0 0 200 200]
    try testing.expectApproxEqAbs(@as(f32, 200.0), page_list[0].media_box.width(), 0.01);
    try testing.expectEqual(@as(i32, 0), page_list[0].rotate);

    // Page 1 overrides CropBox [10 10 190 190] and Rotate 90
    try testing.expectApproxEqAbs(@as(f32, 180.0), page_list[1].crop_box.width(), 0.01);
    try testing.expectEqual(@as(i32, 90), page_list[1].rotate);

    // Outlines resolve both ASCII & UTF-16BE titles and GoTo destinations
    var outlines_buf: [8]pdf.OutlineItem = undefined;
    const outlines = try pdf.pages.extractOutlines(&doc, page_list, &outlines_buf, &scratch);
    try testing.expectEqual(@as(usize, 2), outlines.len);
    try testing.expectEqualStrings("Chapter 1", outlines[0].title.slice());
    try testing.expectEqual(@as(?u32, 0), outlines[0].page_index);
    try testing.expectEqualStrings("Chap 2", outlines[1].title.slice());
    try testing.expectEqual(@as(?u32, 1), outlines[1].page_index);

    // Info metadata
    const meta = try pdf.pages.extractMetadata(&doc, &scratch);
    try testing.expectEqualStrings("Sample Book", meta.title.slice());
    try testing.expectEqualStrings("fw_pdf", meta.author.slice());
    try testing.expectEqualStrings("fw_pdf", meta.producer.slice());

    // XMP tag extraction helper
    const xmp = "<x:xmpmeta><dc:title><rdf:Alt><rdf:li xml:lang=\"x-default\">XMP Book</rdf:li></rdf:Alt></dc:title></x:xmpmeta>";
    try testing.expectEqualStrings("XMP Book", pdf.pages.extractXmpTag(xmp, "dc:title").?);
}

test "content-stream interpreter graphics stack, CTM, clip, text, inline image" {
    const Counter = struct {
        fills: u32 = 0,
        strokes: u32 = 0,
        texts: u32 = 0,
        inlines: u32 = 0,
        last_gray: u8 = 255,

        fn onFill(ptr: *anyopaque, st: *const pdf.content.GraphicsState, _: *const pdf.content.Path, _: bool) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.fills += 1;
            self.last_gray = st.fill_color.toGray();
        }
        fn onStroke(ptr: *anyopaque, _: *const pdf.content.GraphicsState, _: *const pdf.content.Path) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.strokes += 1;
        }
        fn onText(ptr: *anyopaque, _: *const pdf.content.GraphicsState, _: pdf.Matrix, _: []const u8) f32 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.texts += 1;
            return 10.0;
        }
        fn onInline(ptr: *anyopaque, _: *const pdf.content.GraphicsState, _: []const u8, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.inlines += 1;
        }
    };

    var cnt = Counter{};
    var interp = pdf.content.Interpreter.init(pdf.Matrix.identity);
    const stream =
        "q 0.5 g 10 10 50 50 re W n 0 0 100 100 re f Q " ++
        "0 0 m 20 20 l 30 10 40 20 50 30 c S " ++
        "BT /F1 12 Tf 1 0 0 1 10 50 Tm [(Hi) -100 (There)] TJ ET " ++
        "BI /W 1 /H 1 /BPC 8 /CS /G ID \x80 EI";
    try interp.execute(stream, .{
        .ctx = &cnt,
        .onFillPath = Counter.onFill,
        .onStrokePath = Counter.onStroke,
        .onTextRun = Counter.onText,
        .onInlineImage = Counter.onInline,
    });

    try testing.expectEqual(@as(u32, 1), cnt.fills);
    try testing.expectEqual(@as(u32, 1), cnt.strokes);
    try testing.expectEqual(@as(u32, 2), cnt.texts);
    try testing.expectEqual(@as(u32, 1), cnt.inlines);
    try testing.expectApproxEqAbs(@as(f32, 128.0), @as(f32, @floatFromInt(cnt.last_gray)), 2.0);
    // Graphics state restored after Q (fill_color back to black)
    try testing.expectEqual(@as(u8, 0), interp.state().fill_color.toGray());
}

test "SFNT metrics, Type1/CFF basic, ToUnicode CMap, CIDFont, CJK CMap" {
    // 1. Minimal synthetic TrueType SFNT with head, hhea, maxp, hmtx, cmap (format 4)
    var sfnt: [256]u8 = @splat(0);
    std.mem.writeInt(u32, sfnt[0..4], 0x00010000, .big); // TrueType
    std.mem.writeInt(u16, sfnt[4..6], 5, .big); // 5 tables
    const tags = [5][4]u8{ "head".*, "hhea".*, "maxp".*, "hmtx".*, "cmap".* };
    const offs = [5]u32{ 92, 146, 182, 188, 200 };
    const lens = [5]u32{ 54, 36, 6, 12, 48 };
    for (0..5) |i| {
        const rec = sfnt[12 + i * 16 ..][0..16];
        @memcpy(rec[0..4], &tags[i]);
        std.mem.writeInt(u32, rec[8..12], offs[i], .big);
        std.mem.writeInt(u32, rec[12..16], lens[i], .big);
    }
    // head: unitsPerEm = 2000 at off+18
    std.mem.writeInt(u16, sfnt[92 + 18 ..][0..2], 2000, .big);
    // hhea: ascent=1600, descent=-400, numHMetrics=3
    std.mem.writeInt(i16, sfnt[146 + 4 ..][0..2], 1600, .big);
    std.mem.writeInt(i16, sfnt[146 + 6 ..][0..2], -400, .big);
    std.mem.writeInt(u16, sfnt[146 + 34 ..][0..2], 3, .big);
    // maxp: numGlyphs=3
    std.mem.writeInt(u16, sfnt[182 + 4 ..][0..2], 3, .big);
    // hmtx: glyph 0=1000, glyph 1=1200 (->600 in 1000-unit), glyph 2=1400 (->700)
    std.mem.writeInt(u16, sfnt[188..190], 1000, .big);
    std.mem.writeInt(u16, sfnt[192..194], 1200, .big);
    std.mem.writeInt(u16, sfnt[196..198], 1400, .big);
    // cmap: 1 subtable (pid=3, enc=1, rel_off=12) -> format 4 at 212
    std.mem.writeInt(u16, sfnt[202..204], 1, .big);
    std.mem.writeInt(u16, sfnt[204..206], 3, .big);
    std.mem.writeInt(u32, sfnt[208..212], 12, .big);
    // format 4: 2 segments: ['A'..'B' -> gid 1..2], [0xFFFF..0xFFFF -> 0]
    std.mem.writeInt(u16, sfnt[212..214], 4, .big);
    std.mem.writeInt(u16, sfnt[218..220], 4, .big); // segCountX2 = 4
    std.mem.writeInt(u16, sfnt[226..228], 'B', .big); // end[0]
    std.mem.writeInt(u16, sfnt[228..230], 0xFFFF, .big); // end[1]
    std.mem.writeInt(u16, sfnt[232..234], 'A', .big); // start[0]
    std.mem.writeInt(u16, sfnt[234..236], 0xFFFF, .big); // start[1]
    std.mem.writeInt(i16, sfnt[236..238], 1 - @as(i16, 'A'), .big); // delta[0]
    std.mem.writeInt(i16, sfnt[238..240], 1, .big); // delta[1]

    const metrics = try pdf.SfntMetrics.parse(&sfnt);
    try testing.expectEqual(@as(u16, 2000), metrics.units_per_em);
    try testing.expectEqual(@as(u16, 1), metrics.glyphForCodepoint('A'));
    try testing.expectEqual(@as(u16, 2), metrics.glyphForCodepoint('B'));
    try testing.expectEqual(@as(u16, 600), metrics.advanceWidth1000(1));
    try testing.expectEqual(@as(u16, 700), metrics.advanceWidth1000(2));

    // 2. Type1 & CFF basic header parsing
    const t1 = try pdf.font.Type1CffInfo.parse("%!PS-AdobeFont-1.0\n/FontName /NimbusSans def\n");
    try testing.expect(!t1.is_cff);
    try testing.expectEqualStrings("NimbusSans", t1.font_name.slice());

    const cff_bytes = [_]u8{ 1, 0, 4, 1, 0, 1, 1, 1, 6, 'M', 'y', 'C', 'F', 'F' };
    const cff = try pdf.font.Type1CffInfo.parse(&cff_bytes);
    try testing.expect(cff.is_cff);
    try testing.expectEqualStrings("MyCFF", cff.font_name.slice());

    // 3. ToUnicode CMap (bfchar + bfrange) & CJK UTF-16
    const cmap_src =
        "1 begincodespacerange <0000> <FFFF> endcodespacerange\n" ++
        "1 beginbfchar <0001> <3042> endbfchar\n" ++
        "1 beginbfrange <0010> <0012> <0041> endbfrange\n";
    const cmap = pdf.ToUnicodeCMap.parse(cmap_src);
    try testing.expectEqual(@as(?u21, 0x3042), cmap.lookup(0x0001)); // Hiragana U+3042
    try testing.expectEqual(@as(?u21, 'A'), cmap.lookup(0x0010));
    try testing.expectEqual(@as(?u21, 'C'), cmap.lookup(0x0012));

    // Verify CIDFont Type0 + CJK UniJIS-UTF16-V vertical mode
    var pdf_buf: [2048]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R >>");
    try b.addObject(4, "<< /Type /Font /Subtype /CIDFontType2 /DW 1000 /W [10 20 500] >>");
    try b.addObject(5, "<< /Type /Font /Subtype /Type0 /BaseFont /KozMinPro /Encoding /UniJIS-UTF16-V /DescendantFonts [4 0 R] >>");
    _ = try b.finishClassicXref(1, "");
    var entries: [32]pdf.XrefEntry = undefined;
    var scratch: [2048]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const fobj = try doc.resolveObjNoDecrypt(.{ .num = 5, .gen = 0 }, &scratch);
    const pf = try pdf.PdfFont.parse(&doc, fobj.asDict().?, &scratch);
    try testing.expectEqual(pdf.font.WritingMode.vertical, pf.writing_mode);
    try testing.expectApproxEqAbs(@as(f32, 500.0), pf.glyphWidth(15), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 1000.0), pf.glyphWidth(99), 0.01);

    var utf8_out: [32]u8 = undefined;
    const cjk = try pf.decodeText(&.{ 0x65, 0xE5, 0x67, 0x2C }, &utf8_out); // U+65E5 U+672C
    try testing.expectEqualStrings("\xE6\x97\xA5\xE6\x9C\xAC", cjk);
}

test "bounded-RAM grayscale band rasterizer renders vectors, even-odd, and XObject image" {
    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 100 100] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /XObject << /Im1 5 0 R >> >> >>");
    // Draw black rect [10..40, 60..90] (top-left in device space) + 2x2 image at [60..80, 10..30] (bottom-right)
    try b.addStreamObject(4, "", "0 g 10 60 30 30 re f q 20 0 0 20 60 10 cm /Im1 Do Q");
    try b.addStreamObject(5, "/Type /XObject /Subtype /Image /Width 2 /Height 2 /BitsPerComponent 8 /ColorSpace /DeviceGray", &.{ 0, 64, 128, 192 });
    _ = try b.finishClassicXref(1, "");

    var entries: [32]pdf.XrefEntry = undefined;
    var content_buf: [2048]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);

    // Render 100x100 page in 4 horizontal bands of height 25 (only 2500 bytes pixel RAM!)
    var band_px: [100 * 25]u8 = undefined;
    // Band 0 (y = 0..25): PDF y=[75..100], inside black rect x=[10..40], y=[10..40]
    var c0 = try pdf.BandCanvas.init(&band_px, 100, 0, 25, 100);
    try pdf.renderPageBand(&doc, pg, &c0, &content_buf, &scratch);
    try testing.expectEqual(@as(u8, 0), c0.getPixel(25, 20)); // inside black rect
    try testing.expectEqual(@as(u8, 255), c0.getPixel(5, 5)); // white margin

    // Band 3 (y = 75..100): PDF y=[0..25], inside 2x2 image at x=[60..80], dev y=[70..90]
    var c3 = try pdf.BandCanvas.init(&band_px, 100, 75, 25, 100);
    try pdf.renderPageBand(&doc, pg, &c3, &content_buf, &scratch);
    try testing.expectEqual(@as(u8, 128), c3.getPixel(65, 85)); // bottom-left texel of 2x2 image
    try testing.expectEqual(@as(u8, 192), c3.getPixel(75, 85)); // bottom-right texel
}

test "margin auto-crop, 2-column article zoom, and text-extraction reflow" {
    // 1. Margin auto-crop & 2-column gutter detection across banded renders
    var band_px: [200 * 40]u8 = undefined;
    var scanner = pdf.PageLayoutScanner.init(200, 200, 240);

    var band_y: u32 = 0;
    while (band_y < 200) : (band_y += 40) {
        var canvas = try pdf.BandCanvas.init(&band_px, 200, band_y, 40, 200);
        canvas.clear(255);
        // Wide margins: content spans x=[30..170], y=[25..175] with a clean central gutter x=[95..105]
        canvas.fillRect(30, 25, 65, 150, 20); // left column
        canvas.fillRect(105, 25, 65, 150, 20); // right column
        scanner.scanBand(canvas);
    }

    const crop = scanner.computeCrop(2);
    try testing.expect(crop.has_ink);
    try testing.expectEqual(@as(u32, 28), crop.x0);
    try testing.expectEqual(@as(u32, 23), crop.y0);
    try testing.expectEqual(@as(u32, 172), crop.x1);
    try testing.expectEqual(@as(u32, 177), crop.y1);

    const layout = scanner.detectArticleColumns(2);
    try testing.expect(layout.is_two_column);
    try testing.expect(layout.gutter_x >= 95 and layout.gutter_x <= 105);

    var viewports: [4]pdf.Rect = undefined;
    const vps = layout.readingViewports(2, &viewports);
    try testing.expectEqual(@as(usize, 4), vps.len);
    // Reading order: left-top, left-bottom, right-top, right-bottom
    try testing.expect(vps[0].y0 < vps[1].y0);
    try testing.expect(vps[0].x1 <= vps[2].x0 + 6.0);

    // 2. Text-extraction reflow (out-of-order spans -> sorted lines & paragraphs)
    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 400 400] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>");
    try b.addStreamObject(
        4,
        "",
        "BT /F1 12 Tf " ++
            "1 0 0 1 20 300 Tm (Paragraph Two) Tj " ++
            "1 0 0 1 80 360 Tm (World) Tj " ++
            "1 0 0 1 20 360 Tm (Hello) Tj " ++
            "1 0 0 1 20 345 Tm (Line Two) Tj ET",
    );
    _ = try b.finishClassicXref(1, "");

    var entries: [32]pdf.XrefEntry = undefined;
    var content_buf: [2048]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var reflow_out: [512]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    const text = try pdf.extractReflowText(&doc, pg, &reflow_out, &content_buf, &scratch);
    try testing.expectEqualStrings("Hello World\nLine Two\n\nParagraph Two", text);
}

test "PDFDocEncoding and UTF-16BE surrogate pair text string decoding" {
    var out: [64]u8 = undefined;
    // PDFDocEncoding Euro (0xA0) + emdash (0x84)
    const s1 = try pdf.pages.decodePdfTextString(&.{ 0xA0, '5', 0x84, '9' }, &out);
    try testing.expectEqualStrings("\xE2\x82\xAC5\xE2\x80\x949", s1);

    // UTF-16BE surrogate pair U+1F4D6 (open book emoji: D83D DCD6)
    const s2 = try pdf.pages.decodePdfTextString(&.{ 0xFE, 0xFF, 0xD8, 0x3D, 0xDC, 0xD6 }, &out);
    try testing.expectEqualStrings("\xF0\x9F\x93\x96", s2);
}

test "pageToDeviceMatrix supports 0/90/180/270 rotations accurately" {
    const box = pdf.Rect{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 200 };
    const m0 = pdf.raster.pageToDeviceMatrix(box, 0, 100, 200);
    const p0 = m0.transformPoint(.{ .x = 0, .y = 200 });
    try testing.expectApproxEqAbs(@as(f32, 0.0), p0.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), p0.y, 0.01);

    const m180 = pdf.raster.pageToDeviceMatrix(box, 180, 100, 200);
    const p180 = m180.transformPoint(.{ .x = 100, .y = 0 });
    try testing.expectApproxEqAbs(@as(f32, 0.0), p180.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), p180.y, 0.01);

    const m270 = pdf.raster.pageToDeviceMatrix(box, 270, 200, 100);
    try testing.expect(@abs(m270.determinant()) > 0.1);
}

test "WinAnsi, MacRoman, and /Differences glyph override decoding" {
    try testing.expectEqual(@as(u21, 0x20AC), pdf.font.winAnsiToUnicode(0x80));
    try testing.expectEqual(@as(u21, 0x2014), pdf.font.winAnsiToUnicode(0x97));
    try testing.expectEqual(@as(u21, 0x00E9), pdf.font.macRomanToUnicode(0x8E));

    var pdf_buf: [2048]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R >>");
    try b.addObject(4, "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /FirstChar 65 /LastChar 66 /Widths [600 650] /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /Euro /uni00E9] >> >>");
    _ = try b.finishClassicXref(1, "");

    var entries: [16]pdf.XrefEntry = undefined;
    var scratch: [2048]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const fobj = try doc.resolveObjNoDecrypt(.{ .num = 4, .gen = 0 }, &scratch);
    const pf = try pdf.PdfFont.parse(&doc, fobj.asDict().?, &scratch);

    try testing.expect(pf.is_monospace);
    try testing.expectApproxEqAbs(@as(f32, 650.0), pf.glyphWidth('B'), 0.01);
    var out: [32]u8 = undefined;
    try testing.expectEqualStrings("\xE2\x82\xAC\xC3\xA9", try pf.decodeText("AB", &out));
}

test "even-odd fill (f*) leaves inner donut hole white and clipping W restricts ink" {
    var px: [64 * 64]u8 = undefined;
    var canvas = try pdf.BandCanvas.init(&px, 64, 0, 64, 64);
    canvas.clear(255);

    var path = pdf.content.Path{};
    // Outer square [8..56, 8..56] + inner hole [22..42, 22..42]
    path.appendRect(8, 8, 48, 48);
    path.appendRect(22, 22, 20, 20);
    const clip = pdf.Rect{ .x0 = 0, .y0 = 0, .x1 = 64, .y1 = 64 };
    pdf.raster.fillPath(&canvas, &path, pdf.Matrix.identity, clip, 0, true);

    try testing.expectEqual(@as(u8, 0), canvas.getPixel(12, 12)); // inside outer ring
    try testing.expectEqual(@as(u8, 255), canvas.getPixel(32, 32)); // even-odd hole stays white!
    try testing.expectEqual(@as(u8, 255), canvas.getPixel(2, 2)); // outside stays white

    // Real W n clipping test through full content-stream interpreter & renderPageBand:
    var pdf_buf: [2048]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 64 64] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>");
    // Clip strictly to [16..48, 16..48], then paint the whole 64x64 page black.
    try b.addStreamObject(4, "", "16 16 32 32 re W n 0 g 0 0 64 64 re f");
    _ = try b.finishClassicXref(1, "");

    var entries: [16]pdf.XrefEntry = undefined;
    var content_buf: [2048]u8 = undefined;
    var scratch: [2048]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    try pdf.renderPageBand(&doc, pg, &canvas, &content_buf, &scratch);
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(32, 32)); // inside W clip
    try testing.expectEqual(@as(u8, 255), canvas.getPixel(4, 4)); // outside W clip stays white!
    try testing.expectEqual(@as(u8, 255), canvas.getPixel(60, 60)); // outside W clip stays white!
}

test "cubic Bezier stroke and Form XObject rendering" {
    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 64 64] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /XObject << /Fm1 5 0 R >> >> >>");
    try b.addStreamObject(4, "", "2 w 0 G 4 32 m 20 60 44 60 60 32 c S /Fm1 Do");
    try b.addStreamObject(5, "/Type /XObject /Subtype /Form /BBox [0 0 64 64] /Matrix [1 0 0 1 0 0]", "0 g 26 26 12 12 re f");
    _ = try b.finishClassicXref(1, "");

    var entries: [32]pdf.XrefEntry = undefined;
    var content_buf: [1024]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var px: [64 * 64]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    var canvas = try pdf.BandCanvas.init(&px, 64, 0, 64, 64);
    try pdf.renderPageBand(&doc, pg, &canvas, &content_buf, &scratch);

    // Center box drawn by Form XObject is black
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(32, 32));
    // Stroke at start of Bezier curve (4, 32 in PDF -> (4, 32) in 64x64 device)
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(4, 32));
}

test "single-column page is not misclassified as 2-column article" {
    var px: [200 * 100]u8 = undefined;
    var canvas = try pdf.BandCanvas.init(&px, 200, 0, 100, 100);
    canvas.clear(255);
    canvas.fillRect(20, 10, 160, 80, 0); // continuous full-width text block

    var scanner = pdf.PageLayoutScanner.init(200, 100, 240);
    scanner.scanBand(canvas);
    const layout = scanner.detectArticleColumns(2);
    try testing.expect(!layout.is_two_column);

    const pdf_crop = scanner.computeCrop(0).applyToPdfBox(.{ .x0 = 0, .y0 = 0, .x1 = 600, .y1 = 300 }, 200, 100);
    try testing.expectApproxEqAbs(@as(f32, 60.0), pdf_crop.x0, 2.0);
    try testing.expectApproxEqAbs(@as(f32, 540.0), pdf_crop.x1, 2.0);
}

test "nested compressed Form XObjects carve scratch and propagate decode errors" {
    var form1_zlib: [128]u8 = undefined;
    const form1_comp = try helpers.zlibCompressStored("0 g 4 4 8 8 re f /Fm2 Do", &form1_zlib);
    var form2_zlib: [128]u8 = undefined;
    const form2_comp = try helpers.zlibCompressStored("0 g 40 40 12 12 re f", &form2_zlib);

    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 64 64] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /XObject << /Fm1 5 0 R >> >> >>");
    try b.addStreamObject(4, "", "/Fm1 Do");
    try b.addStreamObject(5, "/Type /XObject /Subtype /Form /BBox [0 0 64 64] /Resources << /XObject << /Fm2 6 0 R >> >> /Filter /FlateDecode", form1_comp);
    try b.addStreamObject(6, "/Type /XObject /Subtype /Form /BBox [0 0 64 64] /Filter /FlateDecode", form2_comp);
    _ = try b.finishClassicXref(1, "");

    var entries: [32]pdf.XrefEntry = undefined;
    var content_buf: [1024]u8 = undefined;
    var scratch: [2048]u8 = undefined;
    var px: [64 * 64]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    var canvas = try pdf.BandCanvas.init(&px, 64, 0, 64, 64);
    try pdf.renderPageBand(&doc, pg, &canvas, &content_buf, &scratch);

    // Fm1 drew PDF [4..12, 4..12] -> device y=[52..60]; Fm2 drew PDF [40..52, 40..52] -> device y=[12..24].
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(8, 56));
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(46, 18));

    // Tiny scratch must propagate BufferTooSmall instead of silently ignoring Form XObject failure.
    try testing.expectError(pdf.PdfError.BufferTooSmall, pdf.renderPageBand(&doc, pg, &canvas, &content_buf, scratch[0..128]));

    // Corrupt Flate Form XObject must propagate CorruptStream.
    var bad_buf: [4096]u8 = undefined;
    var bb = try builder.Builder.init(&bad_buf, "1.7");
    try bb.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try bb.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 64 64] >>");
    try bb.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /XObject << /Bad 5 0 R >> >> >>");
    try bb.addStreamObject(4, "", "/Bad Do");
    try bb.addStreamObject(5, "/Type /XObject /Subtype /Form /BBox [0 0 64 64] /Filter /FlateDecode", "not-valid-zlib");
    _ = try bb.finishClassicXref(1, "");
    const bad_doc = try pdf.Document.open(bb.bytes(), &entries, &scratch);
    const bad_pg = try pdf.pages.getPage(&bad_doc, 0, &scratch);
    try testing.expectError(pdf.PdfError.CorruptStream, pdf.renderPageBand(&bad_doc, bad_pg, &canvas, &content_buf, &scratch));
}

test "PdfFont.parse ToUnicode and extractMetadata XMP reuse caller scratch" {
    const cmap_src = "1 beginbfchar <01> <005A> endbfchar\n";
    var cmap_zlib: [128]u8 = undefined;
    const cmap_comp = try helpers.zlibCompressStored(cmap_src, &cmap_zlib);

    const xmp_src = "<x:xmpmeta><dc:title><rdf:Alt><rdf:li>Scratch XMP Title</rdf:li></rdf:Alt></dc:title><dc:creator><rdf:Seq><rdf:li>Scratch Author</rdf:li></rdf:Seq></dc:creator></x:xmpmeta>";
    var xmp_zlib: [256]u8 = undefined;
    const xmp_comp = try helpers.zlibCompressStored(xmp_src, &xmp_zlib);

    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R /Metadata 6 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R >>");
    try b.addObject(4, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 5 0 R >>");
    try b.addStreamObject(5, "/Filter /FlateDecode", cmap_comp);
    try b.addStreamObject(6, "/Type /Metadata /Subtype /XML /Filter /FlateDecode", xmp_comp);
    _ = try b.finishClassicXref(1, "");

    var entries: [32]pdf.XrefEntry = undefined;
    var scratch: [2048]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);

    const fobj = try doc.resolveObjNoDecrypt(.{ .num = 4, .gen = 0 }, &scratch);
    const pf = try pdf.PdfFont.parse(&doc, fobj.asDict().?, &scratch);
    try testing.expect(pf.has_to_unicode);
    try testing.expectEqual(@as(u21, 'Z'), pf.codeToUnicode(0x01));

    const meta = try pdf.pages.extractMetadata(&doc, &scratch);
    try testing.expectEqualStrings("Scratch XMP Title", meta.title.slice());
    try testing.expectEqualStrings("Scratch Author", meta.author.slice());
}

test "ObjStm page tree, outlines, and font dicts do not clobber caller scratch" {
    // Store Catalog(2), Pages(3), Page(4), Font(5), Outlines(6), OutlineItem(7) ALL inside ObjStm(1)!
    var pdf_buf: [8192]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "2.0");

    const objs = [_]struct { num: u32, body: []const u8 }{
        .{ .num = 2, .body = "<< /Type /Catalog /Pages 3 0 R /Outlines 6 0 R >>" },
        .{ .num = 3, .body = "<< /Type /Pages /Kids [4 0 R 9 0 R] /Count 2 /MediaBox [0 0 120 120] >>" },
        .{ .num = 4, .body = "<< /Type /Page /Parent 3 0 R /Contents [8 0 R] /Resources << /Font << /F1 5 0 R >> >> >>" },
        .{ .num = 5, .body = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 65 /LastChar 66 /Widths [0 700] >>" },
        .{ .num = 6, .body = "<< /Type /Outlines /First 7 0 R /Last 7 0 R >>" },
        .{ .num = 7, .body = "<< /Title (Compressed Bookmark) /Dest [4 0 R /Fit] >>" },
        .{ .num = 9, .body = "<< /Type /Page /Parent 3 0 R /Rotate 90 >>" },
    };

    var body_buf: [1024]u8 = undefined;
    var body_len: usize = 0;
    var rel_offs: [objs.len]usize = undefined;
    for (objs, 0..) |o, i| {
        rel_offs[i] = body_len;
        @memcpy(body_buf[body_len .. body_len + o.body.len], o.body);
        body_len += o.body.len;
        body_buf[body_len] = '\n';
        body_len += 1;
    }
    var objstm_buf: [1536]u8 = undefined;
    var hdr_len: usize = 0;
    for (objs, 0..) |o, i| {
        const s = try std.fmt.bufPrint(objstm_buf[hdr_len..], "{d} {d} ", .{ o.num, rel_offs[i] });
        hdr_len += s.len;
    }
    @memcpy(objstm_buf[hdr_len .. hdr_len + body_len], body_buf[0..body_len]);
    const objstm_raw = objstm_buf[0 .. hdr_len + body_len];
    var objstm_z: [2048]u8 = undefined;
    const objstm_comp = try helpers.zlibCompressStored(objstm_raw, &objstm_z);

    var d1_buf: [128]u8 = undefined;
    const d1 = try std.fmt.bufPrint(&d1_buf, "/Type /ObjStm /N {d} /First {d} /Filter /FlateDecode", .{ objs.len, hdr_len });
    try b.addStreamObject(1, d1, objstm_comp);
    try b.addStreamObject(8, "", "BT /F1 12 Tf 10 80 Td (ObjStm OK) Tj ET");

    const xref_off = b.pos;
    const rows = [_][4]u8{
        .{ 0, 0, 0, 255 }, // 0
        .{ 1, @truncate(b.offsets[1] >> 8), @truncate(b.offsets[1]), 0 }, // 1 ObjStm
        .{ 2, 0, 1, 0 }, // 2 Catalog
        .{ 2, 0, 1, 1 }, // 3 Pages
        .{ 2, 0, 1, 2 }, // 4 Page 0
        .{ 2, 0, 1, 3 }, // 5 Font
        .{ 2, 0, 1, 4 }, // 6 Outlines
        .{ 2, 0, 1, 5 }, // 7 OutlineItem
        .{ 1, @truncate(b.offsets[8] >> 8), @truncate(b.offsets[8]), 0 }, // 8 Content
        .{ 2, 0, 1, 6 }, // 9 Page 1
    };
    try b.addStreamObject(10, "/Type /XRef /Size 10 /Root 2 0 R /W [1 2 1]", std.mem.asBytes(&rows));
    try b.writeFmt("startxref\n{d}\n%%EOF\n", .{xref_off});

    var entries: [32]pdf.XrefEntry = undefined;
    var scratch: [8192]u8 = undefined;
    var content_buf: [1024]u8 = undefined;
    var text_out: [128]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);

    var pgs: [4]pdf.PageInfo = undefined;
    const plist = try pdf.pages.collectPages(&doc, &pgs, &scratch);
    try testing.expectEqual(@as(usize, 2), plist.len);
    try testing.expectEqual(@as(i32, 90), plist[1].rotate);

    var outlines: [4]pdf.OutlineItem = undefined;
    const ol = try pdf.pages.extractOutlines(&doc, plist, &outlines, &scratch);
    try testing.expectEqual(@as(usize, 1), ol.len);
    try testing.expectEqualStrings("Compressed Bookmark", ol[0].title.slice());
    try testing.expectEqual(@as(?u32, 0), ol[0].page_index);

    const pg0 = try pdf.pages.getPage(&doc, 0, &scratch);
    const extracted = try pdf.extractReflowText(&doc, pg0, &text_out, &content_buf, &scratch);
    try testing.expectEqualStrings("ObjStm OK", extracted);

    // Verify explicit 0 width for 'A' (code 65) is respected rather than falling back to Helvetica.
    const fobj = try doc.resolveObjNoDecrypt(.{ .num = 5, .gen = 0 }, &scratch);
    const pf = try pdf.PdfFont.parse(&doc, fobj.asDict().?, &scratch);
    try testing.expectApproxEqAbs(@as(f32, 0.0), pf.glyphWidth('A'), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 700.0), pf.glyphWidth('B'), 0.01);
}

test "pageToDeviceMatrix 90 and 270 degree uniform aspect ratio and stretch modes" {
    const box = pdf.Rect{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 200 };
    // Uniform `.contain` (default): rotated 90 deg has eff_w=200, eff_h=100 -> scale=1.0, centered vertically at y=50..150!
    const m90_contain = pdf.raster.pageToDeviceMatrix(box, 90, 200, 200);
    const c90_tl = m90_contain.transformPoint(.{ .x = 0, .y = 200 });
    const c90_br = m90_contain.transformPoint(.{ .x = 100, .y = 0 });
    try testing.expectApproxEqAbs(@as(f32, 200.0), c90_tl.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 50.0), c90_tl.y, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), c90_br.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 150.0), c90_br.y, 0.01);

    // Explicit `.stretch` mode fills 200x200 completely:
    const m90_stretch = pdf.raster.pageToDeviceMatrixWithOptions(box, 90, 200, 200, .{ .fit_mode = .stretch });
    const p90_tl = m90_stretch.transformPoint(.{ .x = 0, .y = 200 });
    const p90_br = m90_stretch.transformPoint(.{ .x = 100, .y = 0 });
    try testing.expectApproxEqAbs(@as(f32, 200.0), p90_tl.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), p90_tl.y, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), p90_br.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 200.0), p90_br.y, 0.01);

    const m270_stretch = pdf.raster.pageToDeviceMatrixWithOptions(box, 270, 200, 200, .{ .fit_mode = .stretch });
    const p270_tr = m270_stretch.transformPoint(.{ .x = 100, .y = 200 });
    const p270_bl = m270_stretch.transformPoint(.{ .x = 0, .y = 0 });
    try testing.expectApproxEqAbs(@as(f32, 0.0), p270_tr.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), p270_tr.y, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 200.0), p270_bl.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 200.0), p270_bl.y, 0.01);
}

test "ToUnicodeCMap overflow/surrogate hardening, mixed codespaces, and raw-code width lookup" {
    const cmap_src =
        "2 begincodespacerange <00> <7F> <8000> <FFFF> endcodespacerange\n" ++
        "2 beginbfchar <01> <3042> <02> <D800> endbfchar\n" ++
        "2 beginbfrange <00000010> <FFFFFFFF> <0041> <0020> <0010> <0050> endbfrange\n";
    const cmap = pdf.ToUnicodeCMap.parse(cmap_src);
    try testing.expectEqual(@as(?u21, 0x3042), cmap.lookup(0x01));
    // Lone surrogate <D800> must be rejected; u32 overflow at 0xFFFFFFFF must return null without panic!
    try testing.expectEqual(@as(?u21, null), cmap.lookup(0x02));
    try testing.expectEqual(@as(?u21, null), cmap.lookup(0xFFFF_FFFF));
    // Reversed range <0020>..<0010> must not be added.
    const cmap_rev = pdf.ToUnicodeCMap.parse("1 beginbfrange <0020> <0010> <0050> endbfrange\n");
    try testing.expectEqual(@as(?u21, null), cmap_rev.lookup(0x0015));

    // Mixed 1-byte/2-byte codespace matching:
    try testing.expectEqual(@as(usize, 1), cmap.matchCodeLen(&.{ 0x41, 0x42 }));
    try testing.expectEqual(@as(usize, 2), cmap.matchCodeLen(&.{ 0x81, 0x20 }));
}

test "Form XObject BBox clip, cycle rejection, Form text reflow, and ReflowWorkspace" {
    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 64 64] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /XObject << /Fm1 5 0 R >> >> >>");
    try b.addStreamObject(4, "", "/Fm1 Do");
    // Form BBox restricts fill to [10..30, 10..30] even though path fills entire [0..64, 0..64],
    // and emits text inside the Form XObject.
    try b.addStreamObject(
        5,
        "/Type /XObject /Subtype /Form /BBox [10 10 30 30]",
        "0 g 0 0 64 64 re f BT /F1 12 Tf 12 20 Td (FromForm) Tj ET",
    );
    _ = try b.finishClassicXref(1, "");

    var entries: [32]pdf.XrefEntry = undefined;
    var content_buf: [1024]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var px: [64 * 64]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    var canvas = try pdf.BandCanvas.init(&px, 64, 0, 64, 64);
    try pdf.renderPageBand(&doc, pg, &canvas, &content_buf, &scratch);

    // Inside Form BBox [10..30, 10..30] -> device x=[10..30], y=[34..54] is black; outside (2, 2) stays white!
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(20, 44));
    try testing.expectEqual(@as(u8, 255), canvas.getPixel(2, 2));

    // extractReflowTextWithWorkspace extracts text from inside Form XObject!
    var ws: pdf.ReflowWorkspace = undefined;
    var text_out: [128]u8 = undefined;
    const text = try pdf.extractReflowTextWithWorkspace(&doc, pg, &text_out, &content_buf, &scratch, &ws);
    try testing.expectEqualStrings("FromForm", text);
}

test "content stream q/Q overflow counter, scn pattern RGB, and >512B text string chunking" {
    const Sink = struct {
        total_bytes: usize = 0,
        last_fill: pdf.Color = pdf.Color.black,
        fn onText(ptr: *anyopaque, st: *const pdf.content.GraphicsState, _: pdf.Matrix, raw: []const u8) f32 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.total_bytes += raw.len;
            self.last_fill = st.fill_color;
            return @floatFromInt(raw.len);
        }
    };
    var s = Sink{};
    var interp = pdf.content.Interpreter.init(pdf.Matrix.identity);

    // Push 35 q's (> max_gstack=32), then pop 3 Q's: gtop must remain at max_gstack - 1!
    var stream_buf: [1024]u8 = undefined;
    var pos: usize = 0;
    for (0..35) |_| {
        @memcpy(stream_buf[pos .. pos + 2], "q ");
        pos += 2;
    }
    const mid = "1 0 0 /P1 scn BT (";
    @memcpy(stream_buf[pos .. pos + mid.len], mid);
    pos += mid.len;
    // 600-byte text string (>512B chunk size) must not be silently dropped!
    @memset(stream_buf[pos .. pos + 600], 'X');
    pos += 600;
    const tail = ") Tj ET Q Q Q Q";
    @memcpy(stream_buf[pos .. pos + tail.len], tail);
    pos += tail.len;

    try interp.execute(stream_buf[0..pos], .{ .ctx = &s, .onTextRun = Sink.onText });
    try testing.expectEqual(@as(usize, 600), s.total_bytes);
    // 1 0 0 /P1 scn must be RGB red (255, 0, 0), NOT CMYK!
    try testing.expectEqual(@as(u8, 255), s.last_fill.r);
    try testing.expectEqual(@as(u8, 0), s.last_fill.g);
    try testing.expectEqual(@as(u8, 0), s.last_fill.b);
    // 35 q (31 pushes + 4 overflow) - 4 Q -> gstack_overflow back to 0 and gtop still at max_gstack - 1!
    try testing.expectEqual(@as(u32, 0), interp.gstack_overflow);
    try testing.expectEqual(pdf.content.max_gstack - 1, interp.gtop);
}

test "image XObject supports ImageMask, Decode inversion, and 4-bpc sampling" {
    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 32 32] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /XObject << /Im4 5 0 R /Mask1 6 0 R >> >> >>");
    // Draw 2x1 4-bpc inverted gray image at [0..16, 16..32] (device top-left) and 2x1 ImageMask at [16..32, 16..32]
    try b.addStreamObject(4, "", "q 16 0 0 16 0 16 cm /Im4 Do Q q 0 g 16 0 0 16 16 16 cm /Mask1 Do Q");
    // 4-bpc nibbles 0x0F (0 -> inverted 255 white, 15 -> inverted 0 black)
    try b.addStreamObject(5, "/Type /XObject /Subtype /Image /Width 2 /Height 1 /BitsPerComponent 4 /ColorSpace /DeviceGray /Decode [1 0]", &.{0x0F});
    // 1-bpc ImageMask with default Decode [0 1]: bit 0 paints fill_color (0 black), bit 1 is transparent (255 white)
    // Byte 0b0100_0000 = 0x40 -> left pixel painted black, right pixel stays white
    try b.addStreamObject(6, "/Type /XObject /Subtype /Image /Width 2 /Height 1 /ImageMask true", &.{0x40});
    _ = try b.finishClassicXref(1, "");

    var entries: [32]pdf.XrefEntry = undefined;
    var content_buf: [1024]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var px: [32 * 32]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    var canvas = try pdf.BandCanvas.init(&px, 32, 0, 32, 32);
    try pdf.renderPageBand(&doc, pg, &canvas, &content_buf, &scratch);

    try testing.expectEqual(@as(u8, 255), canvas.getPixel(4, 8)); // Im4 left pixel (0 inverted -> 255)
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(12, 8)); // Im4 right pixel (15 inverted -> 0)
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(20, 8)); // Mask1 left pixel (0 -> painted black)
    try testing.expectEqual(@as(u8, 255), canvas.getPixel(28, 8)); // Mask1 right pixel (1 -> transparent)
}

test "DjVu IW44 extreme i16 lifting avoids overflow, truncated JB2Z fails, non-IW4Z returns UnsupportedFilter" {
    var px: [16 * 16]u8 = undefined;
    var canvas = try pdf.BandCanvas.init(&px, 16, 0, 16, 16);
    var scratch: [4096]u8 = undefined;

    // 1. Alternating +32767 / -32768 i16 IW44 grid must not trigger signed i32 overflow during multi-level inverse lifting.
    var bg_buf: [13 + 16 * 16 * 2]u8 = @splat(0);
    bg_buf[2] = 0x81;
    std.mem.writeInt(u16, bg_buf[4..6], 16, .big);
    std.mem.writeInt(u16, bg_buf[6..8], 16, .big);
    @memcpy(bg_buf[9..13], "IW4Z");
    for (0..256) |k| {
        const v: i16 = if ((k & 1) == 0) std.math.maxInt(i16) else std.math.minInt(i16);
        std.mem.writeInt(i16, bg_buf[13 + k * 2 ..][0..2], v, .big);
    }
    try pdf.djvu.decodeIw44ToBand(&bg_buf, &canvas, &scratch);

    // 2. Non-IW4Z BG44 must return UnsupportedFilter explicitly.
    var raw_bg: [16]u8 = @splat(0);
    raw_bg[2] = 0x81;
    std.mem.writeInt(u16, raw_bg[4..6], 8, .big);
    std.mem.writeInt(u16, raw_bg[6..8], 8, .big);
    @memcpy(raw_bg[9..13], "NOPE");
    try testing.expectError(pdf.PdfError.UnsupportedFilter, pdf.djvu.decodeIw44ToBand(&raw_bg, &canvas, &scratch));

    // 3. Truncated JB2Z stream must return InvalidDjVu instead of spinning 512 phantom records.
    try testing.expectError(pdf.PdfError.InvalidDjVu, pdf.djvu.decodeJb2ToBand("JB2Z", 16, 16, &canvas, &scratch));
}

test "blitImageMask handles maxInt(u32) width without 32-bit usize overflow" {
    var px: [16 * 16]u8 = undefined;
    var canvas = try pdf.BandCanvas.init(&px, 16, 0, 16, 16);
    canvas.clear(255);
    const mask = [_]u8{ 0x00, 0x00 };
    pdf.raster.blitImageMask(
        &canvas,
        &mask,
        std.math.maxInt(u32),
        1,
        pdf.Matrix.scale(16, 16),
        .{ .x0 = 0, .y0 = 0, .x1 = 16, .y1 = 16 },
        0,
        false,
    );
}

test "ObjStm multi-page collectPages does not clobber PageInfo across scratch reuse" {
    var pdf_buf: [8192]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.5");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 64 64] >>");
    try b.addStreamObject(5, "", "0 g 4 4 12 12 re f");
    try b.addStreamObject(6, "", "0 g 40 40 12 12 re f");

    // Store BOTH page dicts (obj 3 & obj 4) inside compressed ObjStm 7!
    const p3 = "<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>";
    const p4 = "<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>";
    var objstm_raw_buf: [512]u8 = undefined;
    const hdr = try std.fmt.bufPrint(&objstm_raw_buf, "3 0 4 {d} ", .{p3.len});
    const first_off = hdr.len;
    @memcpy(objstm_raw_buf[first_off .. first_off + p3.len], p3);
    @memcpy(objstm_raw_buf[first_off + p3.len .. first_off + p3.len + p4.len], p4);
    const raw_len = first_off + p3.len + p4.len;
    var objstm_z: [512]u8 = undefined;
    const comp = try helpers.zlibCompressStored(objstm_raw_buf[0..raw_len], &objstm_z);
    var dict7: [128]u8 = undefined;
    const d7 = try std.fmt.bufPrint(&dict7, "/Type /ObjStm /N 2 /First {d} /Filter /FlateDecode", .{first_off});
    try b.addStreamObject(7, d7, comp);

    const xref_off = b.pos;
    var xrows: [8 * 6]u8 = @splat(0);
    for ([_]usize{ 1, 2, 5, 6, 7 }) |n| {
        xrows[n * 6] = 1;
        std.mem.writeInt(u32, xrows[n * 6 + 1 ..][0..4], @intCast(b.offsets[n]), .big);
    }
    // Obj 3 = compressed in 7 idx 0; Obj 4 = compressed in 7 idx 1
    xrows[3 * 6] = 2;
    std.mem.writeInt(u32, xrows[3 * 6 + 1 ..][0..4], 7, .big);
    xrows[3 * 6 + 5] = 0;
    xrows[4 * 6] = 2;
    std.mem.writeInt(u32, xrows[4 * 6 + 1 ..][0..4], 7, .big);
    xrows[4 * 6 + 5] = 1;

    try b.addStreamObject(8, "/Type /XRef /Size 8 /W [1 4 1] /Root 1 0 R", &xrows);
    try b.writeFmt("startxref\n{d}\n%%EOF\n", .{xref_off});

    var entries: [16]pdf.XrefEntry = undefined;
    var scratch: [4096]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    var pgs: [4]pdf.PageInfo = undefined;
    const plist = try pdf.pages.collectPages(&doc, &pgs, &scratch);
    try testing.expectEqual(@as(usize, 2), plist.len);

    // Overwrite scratch completely before rendering page 0 and page 1!
    @memset(&scratch, 0xAA);
    var content_buf: [512]u8 = undefined;
    var px: [64 * 64]u8 = undefined;
    var canvas = try pdf.BandCanvas.init(&px, 64, 0, 64, 64);
    var ws = pdf.RenderWorkspace{};
    try pdf.renderPageBandWithWorkspace(&doc, plist[0], &canvas, &content_buf, &scratch, &ws, .{});
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(10, 54)); // page 0 box at (4..16, y=4..16 PDF -> y=48..60 dev)
    try testing.expectEqual(@as(u8, 255), canvas.getPixel(46, 18));

    try pdf.renderPageBandWithWorkspace(&doc, plist[1], &canvas, &content_buf, &scratch, &ws, .{});
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(46, 18)); // page 1 box
}

test "unbalanced Q inside Form XObject does not corrupt parent gstack frames" {
    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 64 64] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /XObject << /Fm1 5 0 R >> >> >>");
    // Outer q sets fill color = 0 (black), nested q sets fill = 0.5, Form does Q Q Q 1 g (tries to smash parent),
    // then parent pops inner q and draws a box which MUST still be black (0)!
    try b.addStreamObject(4, "", "q 0 g q 0.5 g /Fm1 Do Q 10 10 20 20 re f Q");
    try b.addStreamObject(5, "/Type /XObject /Subtype /Form /BBox [0 0 64 64]", "Q Q Q Q 1 g");
    _ = try b.finishClassicXref(1, "");

    var entries: [16]pdf.XrefEntry = undefined;
    var content_buf: [512]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var px: [64 * 64]u8 = undefined;
    var ws = pdf.RenderWorkspace{};
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    var canvas = try pdf.BandCanvas.init(&px, 64, 0, 64, 64);
    try pdf.renderPageBandWithWorkspace(&doc, pg, &canvas, &content_buf, &scratch, &ws, .{});
    // Pixel inside (10..30, PDF y 10..30 -> dev y 34..54) must be black (0), not clobbered to white (255)!
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(20, 44));
}

test "strokePath DoS guard (10000 w + Beziers) and dash pattern (d) rendering" {
    var px: [64 * 64]u8 = undefined;
    var canvas = try pdf.BandCanvas.init(&px, 64, 0, 64, 64);
    canvas.clear(255);

    var path = pdf.content.Path{};
    path.moveTo(0, 32);
    for (0..40) |_| {
        path.curveTo(16, 0, 48, 64, 64, 32);
        path.moveTo(0, 32);
    }
    // Hostile 10000-px stroke width must complete quickly and boundedly.
    pdf.raster.strokePath(&canvas, &path, pdf.Matrix.identity, .{ .x0 = 0, .y0 = 0, .x1 = 64, .y1 = 64 }, 0, 10000.0);
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(32, 32));

    // Dash pattern `[8 8] 0 d` leaves gaps along a horizontal stroke.
    var pdf_buf: [2048]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 64 64] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>");
    try b.addStreamObject(4, "", "2 w [8 8] 0 d 0 G 0 32 m 64 32 l S");
    _ = try b.finishClassicXref(1, "");
    var entries: [16]pdf.XrefEntry = undefined;
    var content_buf: [2048]u8 = undefined;
    var scratch: [2048]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    try pdf.renderPageBand(&doc, pg, &canvas, &content_buf, &scratch);
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(4, 32)); // dash ON [0..8]
    try testing.expectEqual(@as(u8, 255), canvas.getPixel(12, 32)); // dash OFF [8..16]
    try testing.expectEqual(@as(u8, 0), canvas.getPixel(20, 32)); // dash ON [16..24]
}

test "full 95 printable ASCII 5x7 glyphs, lowercase distinction, GlyphRasterizerHook, and cancel_fn" {
    // Verify distinct upper vs lower bitmaps ('M' != 'm', 'G' != fallback, '9' != fallback)
    try testing.expect(!std.mem.eql(u8, &pdf.raster.glyph5x7('M'), &pdf.raster.glyph5x7('m')));
    try testing.expect(!std.mem.eql(u8, &pdf.raster.glyph5x7('G'), &pdf.raster.glyph5x7(0x9999)));
    try testing.expect(!std.mem.eql(u8, &pdf.raster.glyph5x7('9'), &pdf.raster.glyph5x7(0x9999)));
    try testing.expect(!std.mem.eql(u8, &pdf.raster.glyph5x7('k'), &pdf.raster.glyph5x7('K')));

    // Standard-14 width tables distinguish narrow vs wide & Times vs Helvetica
    try testing.expectEqual(@as(u16, 222), pdf.font.standardHelveticaWidth('i'));
    try testing.expectEqual(@as(u16, 944), pdf.font.standardHelveticaWidth('W'));
    try testing.expectEqual(@as(u16, 250), pdf.font.standardFamilyWidth(.times_roman, ' '));

    // GlyphRasterizerHook receives rotated text matrix & cancels cleanly via cancel_fn
    var pdf_buf: [2048]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 64 64] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>");
    try b.addStreamObject(4, "", "BT /F1 12 Tf 0 1 -1 0 32 10 Tm (mV) Tj ET");
    _ = try b.finishClassicXref(1, "");

    var entries: [16]pdf.XrefEntry = undefined;
    var content_buf: [2048]u8 = undefined;
    var scratch: [2048]u8 = undefined;
    var px: [64 * 64]u8 = undefined;
    var ws = pdf.RenderWorkspace{};
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    var canvas = try pdf.BandCanvas.init(&px, 64, 0, 64, 64);

    const HookCtx = struct {
        count: u32 = 0,
        saw_rotated: bool = false,
        fn draw(ptr: *anyopaque, req: pdf.GlyphRenderRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.count += 1;
            if (@abs(req.combined.b) > 0.5) self.saw_rotated = true;
            return false; // fall back to built-in 5x7 rotated rasterizer
        }
    };
    var hctx = HookCtx{};
    try pdf.renderPageBandWithWorkspace(&doc, pg, &canvas, &content_buf, &scratch, &ws, .{
        .glyph_hook = .{ .ctx = &hctx, .drawGlyph = HookCtx.draw },
    });
    try testing.expectEqual(@as(u32, 2), hctx.count);
    try testing.expect(hctx.saw_rotated);

    // Mid-render cancellation check
    const Cancel = struct {
        fn check(_: ?*anyopaque) bool {
            return true;
        }
    };
    // Build a stream > 256 tokens so the 256-op cancel poll fires.
    var long_stm: [2048]u8 = undefined;
    var lpos: usize = 0;
    for (0..300) |_| {
        @memcpy(long_stm[lpos .. lpos + 4], "q Q ");
        lpos += 4;
    }
    var b2 = try builder.Builder.init(&pdf_buf, "1.7");
    try b2.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b2.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 64 64] >>");
    try b2.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>");
    try b2.addStreamObject(4, "", long_stm[0..lpos]);
    _ = try b2.finishClassicXref(1, "");
    const doc2 = try pdf.Document.open(b2.bytes(), &entries, &scratch);
    const pg2 = try pdf.pages.getPage(&doc2, 0, &scratch);
    try testing.expectError(pdf.PdfError.Cancelled, pdf.renderPageBandWithWorkspace(&doc2, pg2, &canvas, &content_buf, &scratch, &ws, .{
        .cancel_fn = Cancel.check,
    }));
}

test "Shift-JIS/GBK decoding, full MacRoman/AGL, >512B UTF-8 reflow, and mixed-codespace carry" {
    // Shift-JIS 0x82A0 -> Hiragana 'あ' (U+3042), NOT raw U+82A0!
    try testing.expectEqual(@as(u21, 0x3042), pdf.font.shiftJisToUnicode(0x82A0));
    try testing.expectEqual(@as(u21, 0xFF71), pdf.font.shiftJisToUnicode(0xB1)); // halfwidth ｱ
    // Full MacRoman + AGL Western European & Cyrillic
    try testing.expectEqual(@as(u21, 0x00A9), pdf.font.macRomanToUnicode(0xA9)); // copyright
    try testing.expectEqual(@as(u21, 0x00E9), pdf.font.glyphNameToUnicode("eacute"));
    try testing.expectEqual(@as(u21, 0x00F1), pdf.font.glyphNameToUnicode("ntilde"));
    try testing.expectEqual(@as(u21, 0x0410), pdf.font.glyphNameToUnicode("afii10017"));

    // 400 Euro signs (0x80 in WinAnsi -> 3 bytes UTF-8 each = 1,200 bytes > 512B!) must not truncate!
    var raw_str: [410]u8 = undefined;
    raw_str[0] = '(';
    @memset(raw_str[1..401], 0x80);
    raw_str[401] = ')';
    var stm_buf: [512]u8 = undefined;
    const stm = try std.fmt.bufPrint(&stm_buf, "BT /F1 12 Tf 10 100 Tm {s} Tj ET", .{raw_str[0..402]});

    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 400 400] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>");
    try b.addStreamObject(4, "", stm);
    _ = try b.finishClassicXref(1, "");

    var entries: [16]pdf.XrefEntry = undefined;
    var content_buf: [1024]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var out_utf8: [2048]u8 = undefined;
    var rws = pdf.ReflowWorkspace{};
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    const extracted = try pdf.extractReflowTextWithWorkspace(&doc, pg, &out_utf8, &content_buf, &scratch, &rws);
    // All 400 Euro symbols (1200 UTF-8 bytes) preserved!
    try testing.expectEqual(@as(usize, 400 * 3), extracted.len);
}

test "2-column reflow column grouping, named destinations in outlines, and /Annots links" {
    var pdf_buf: [8192]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R /Names << /Dests << /Names [(sec1) [3 0 R /Fit]] >> >> >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 400 400] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Annots [7 0 R] >>");
    // Left column (x=20) and Right column (x=240) at the same Y coordinates!
    try b.addStreamObject(
        4,
        "",
        "BT /F1 12 Tf " ++
            "1 0 0 1 20 350 Tm (Left1) Tj " ++
            "1 0 0 1 240 350 Tm (Right1) Tj " ++
            "1 0 0 1 20 336 Tm (Left2) Tj " ++
            "1 0 0 1 240 336 Tm (Right2) Tj ET",
    );
    try b.addObject(5, "<< /Type /Outlines /First 6 0 R >>");
    try b.addObject(6, "<< /Title (Named Sec 1) /Dest (sec1) >>");
    try b.addObject(7, "<< /Type /Annot /Subtype /Link /Rect [10 10 100 30] /A << /S /URI /URI (https://example.org) >> >>");
    _ = try b.finishClassicXref(1, "");

    var entries: [32]pdf.XrefEntry = undefined;
    var scratch: [4096]u8 = undefined;
    var content_buf: [1024]u8 = undefined;
    var out_utf8: [512]u8 = undefined;
    var rws = pdf.ReflowWorkspace{};
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    var pgs: [4]pdf.PageInfo = undefined;
    const plist = try pdf.pages.collectPages(&doc, &pgs, &scratch);

    // 1. Named destination resolves outline to page 0
    var outlines: [4]pdf.OutlineItem = undefined;
    const ol = try pdf.pages.extractOutlines(&doc, plist, &outlines, &scratch);
    try testing.expectEqual(@as(usize, 1), ol.len);
    try testing.expectEqual(@as(?u32, 0), ol[0].page_index);

    // 2. /Annots URI link extracted
    var links: [4]pdf.PageLink = undefined;
    const llist = try pdf.pages.extractPageLinks(&doc, plist[0], plist, &links, &scratch);
    try testing.expectEqual(@as(usize, 1), llist.len);
    try testing.expectEqualStrings("https://example.org", llist[0].uri.slice());

    // 3. 2-column reflow reads Left1\nLeft2\n\nRight1\nRight2 (not interleaved!)
    const text = try pdf.extractReflowTextWithWorkspace(&doc, plist[0], &out_utf8, &content_buf, &scratch, &rws);
    try testing.expectEqualStrings("Left1\nLeft2\n\nRight1\nRight2", text);
}

test "DjVu openWithPages lifts 64-page cap and Type1CffInfo parses FontBBox/FontMatrix" {
    const t1 = "%!PS-AdobeFont-1.0\n/FontName /DemoSerif def\n/FontMatrix [0.0005 0 0 0.0005 0 0] readonly def\n/FontBBox [-100 -250 1100 900] readonly def\n";
    const info = try pdf.font.Type1CffInfo.parse(t1);
    try testing.expectEqualStrings("DemoSerif", info.font_name.slice());
    try testing.expectApproxEqAbs(@as(f32, 2000.0), info.units_per_em, 0.1);
    try testing.expectApproxEqAbs(@as(f32, 1100.0), info.bbox.x1, 0.1);

    // Build a 70-page DJVM (exceeding legacy 64-page inline array) and open via openWithPages!
    var djvm: [8192]u8 = undefined;
    @memcpy(djvm[0..8], "AT&TFORM");
    @memcpy(djvm[12..16], "DJVM");
    var pos: usize = 16;
    const page_chunk = [_]u8{
        'F', 'O', 'R',  'M',  0,   0,   0,   22,
        'D', 'J', 'V',  'U',  'I', 'N', 'F', 'O',
        0,   0,   0,    10,   0,   16,  0,   16,
        24,  0,   0x2C, 0x01, 22,  1,
    };
    for (0..70) |_| {
        @memcpy(djvm[pos .. pos + page_chunk.len], &page_chunk);
        pos += page_chunk.len;
    }
    std.mem.writeInt(u32, djvm[8..12], @intCast(pos - 12), .big);

    try testing.expectEqual(@as(usize, 70), try pdf.DjVuDocument.countPages(djvm[0..pos]));
    try testing.expectError(pdf.PdfError.LimitExceeded, pdf.DjVuDocument.open(djvm[0..pos]));
    var ext_pages: [80]pdf.djvu.PageInfo = undefined;
    const doc = try pdf.DjVuDocument.openWithPages(djvm[0..pos], &ext_pages);
    try testing.expectEqual(@as(usize, 70), doc.page_count);
    try testing.expectEqual(@as(u16, 16), (try doc.getPage(69)).width);
}
