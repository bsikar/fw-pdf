# fw_pdf

[![CI](https://img.shields.io/github/actions/workflow/status/bsikar/fw-pdf/ci.yml?branch=main&label=CI)](https://github.com/bsikar/fw-pdf/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Standalone, freestanding, zero-heap Zig `0.17.0` PDF 1.7/2.0 and DjVu rendering engine with zero C/libc dependencies and bounded-RAM grayscale band rendering for Cortex-M85 and host builds.

## Usage

```bash
zig fetch --save https://github.com/bsikar/fw-pdf/archive/refs/tags/v0.1.2.tar.gz
```

```zig
// build.zig
exe.root_module.addImport("fw_pdf", b.dependency("fw_pdf", .{}).module("fw_pdf"));
```

Keep workspaces and buffers in static `.bss`/SDRAM off MCU stacks (`>= 32-64 KiB` scratch):

```zig
const pdf = @import("fw_pdf");
var g_entries: [4096]pdf.XrefEntry = undefined;
var g_content: [32 * 1024]u8 = undefined;
var g_scratch: [pdf.recommended_scratch_bytes]u8 = undefined; // 64 KiB
var g_ws: pdf.RenderWorkspace = .{};
var g_band: [480 * 32]u8 = undefined;

pub fn renderFirstPage(pdf_bytes: []const u8) pdf.PdfError!void {
    const doc = try pdf.Document.open(pdf_bytes, &g_entries, &g_scratch);
    const prepared = try pdf.preparePage(&doc, try pdf.pages.getPage(&doc, 0, &g_scratch), &g_content, &g_scratch);
    const page_h: u32 = 640; // or derive from page.crop_box
    var y: u32 = 0;
    while (y < page_h) : (y += 32) {
        var canvas = try pdf.BandCanvas.init(&g_band, 480, y, @min(32, page_h - y), page_h);
        try pdf.renderPreparedBandWithWorkspace(&doc, prepared, &canvas, &g_scratch, &g_ws, .{ .fit_mode = .contain });
    }
}
```

Use `pdf.SeekReader`/`pdf.CachedSeekReader` with `Document.openReader` for streaming large files, `pdf.scanXrefCount` to size `XrefEntry` slices, and `pdf.DjVuDocument.openWithPages` for DjVu. See [examples/render_pgm.zig](examples/render_pgm.zig) or run the host CLI: `zig build run -- document.pdf 0 out.pgm 600`.

## Capabilities

- **PDF Parsing & Security (`lexer`, `xref`, `security`):** PDF 1.7/2.0, classic & PDF 1.5 XRef streams, `ObjStm`, incremental updates, and RC4-40/128 + AES-128/256 CBC (R2-R6; fails closed on malformed `/Encrypt`).
- **Stream Filters (`filters`, `flate`, `dct`, `ccitt`):** `FlateDecode` (TIFF/PNG predictors), `LZWDecode`, `ASCII85Decode`, `ASCIIHexDecode`, `RunLengthDecode`, `DCTDecode` (`SOF0`/`SOF2`), and `CCITTFaxDecode` (G3/G4); `JBIG2Decode`/`JPXDecode` return `UnsupportedFilter`.
- **Graphics & Color (`content`, `raster`):** Cycle-safe Form XObjects, paths/dashes/Beziers, rectangular `W`/`W*` clipping, `DeviceGray`/`RGB`/`CMYK`/`CalRGB`/`Lab`/`ICCBased`/`Indexed` images, inline images, and `RenderStats` (extended graphics state `gs` ignored).
- **Fonts & Smart Reading (`font`, `reading`):** Standard-14 AFM widths, WinAnsi/MacRoman/PDFDoc/AGL/Shift-JIS/GBK + `ToUnicodeCMap`, built-in 5x7 ASCII bitmap fallback, `GlyphRasterizerHook` for external outline/CJK rasterizers, margin auto-crop, 2-column reflow, outlines, and link extraction.
- **DjVu (`djvu`):** `AT&TFORM`/`DJVU`/`DJVM` containers (`INFO`, `DIRM`, `NAVM`, `TXTa`, `BGjp`) and compact `JB2Z`/`IW4Z` bands (ZP-coded `Sjbz`/`BG44` return `UnsupportedFilter`).

## Build & Test (Zig 0.17.0)

```bash
zig build && zig build check-freestanding && zig build check-example
zig build test --summary all && zig build test -Doptimize=ReleaseSafe --summary all
```

Part of the [RA8 ecosystem](https://github.com/search?q=user%3Absikar+topic%3Ara8&type=repositories).

## License

MIT. See [`LICENSE`](LICENSE).
