# fw_pdf

Standalone, freestanding, zero-heap Zig 0.17.0 PDF 1.7/2.0 and DjVu engine with
zero C/libc dependencies and bounded-RAM grayscale band rendering targeting
embedded Cortex-M85 and host builds.

## Usage

Fetch in `build.zig.zon`:

```bash
zig fetch --save https://github.com/bsikar/fw-pdf/archive/refs/tags/v0.1.1.tar.gz
```

Wire the module in `build.zig`:

```zig
const fw_pdf = b.dependency("fw_pdf", .{}).module("fw_pdf");
exe.root_module.addImport("fw_pdf", fw_pdf);
```

Render a PDF page in bounded-RAM grayscale bands (zero heap allocation):

```zig
const pdf = @import("fw_pdf");

pub fn renderFirstPage(pdf_bytes: []const u8) pdf.PdfError!void {
    var entries: pdf.DefaultXrefStorage = undefined;
    var content_buf: [16 * 1024]u8 = undefined;
    var scratch: [16 * 1024]u8 = undefined;

    const doc = try pdf.Document.open(pdf_bytes, &entries, &scratch);
    const page = try pdf.pages.getPage(&doc, 0, &scratch);

    const width: u32 = 480;
    const page_h: u32 = 640;
    const band_h: u32 = 32;
    var band_px: [width * band_h]u8 = undefined;

    var band_y: u32 = 0;
    while (band_y < page_h) : (band_y += band_h) {
        const h = @min(band_h, page_h - band_y);
        var canvas = try pdf.BandCanvas.init(&band_px, width, band_y, h, page_h);
        try pdf.renderPageBand(&doc, page, &canvas, &content_buf, &scratch);
        // Flush `canvas.pixels` (width * h 8-bit grayscale bytes, 0 = black, 255 = white).
    }
}
```

## Modules

- `src/types.zig` -- Shared errors, affine `Matrix`, `Rect`, `Color`, `BandCanvas`, fixed buffers.
- `src/lexer.zig`, `src/xref.zig` -- PDF 1.7/2.0 tokenizer, indirect objects, classic xref, XRef streams, `ObjStm`, incremental updates.
- `src/filters.zig`, `src/flate.zig`, `src/dct.zig`, `src/ccitt.zig` -- Flate (+ TIFF/PNG predictors), LZW, ASCII85/Hex, RunLength, baseline DCT/JPEG, CCITT G3/G4.
- `src/security.zig` -- Standard Security Handler (RC4-40/128, AES-128/256 CBC, R2..R6).
- `src/pages.zig`, `src/content.zig` -- Cycle-safe page tree, inherited boxes/rotate, outlines, graphics state stack, paths, clipping, XObjects.
- `src/font.zig`, `src/raster.zig`, `src/reading.zig` -- SFNT/Standard-14/CIDFont/CMaps, bounded-RAM grayscale `BandCanvas` rasterizer, auto-crop, 2-column zoom, text reflow.
- `src/djvu.zig` -- `AT&TFORM`/`DJVU`/`DJVM` parser, ZP-coder/BZZ, JB2 bilevel, and IW44 wavelet decoders.

## Build & Test

```bash
zig build test --summary all
zig build check-freestanding
```

## License

MIT. See [LICENSE](LICENSE).
