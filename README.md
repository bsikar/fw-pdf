# fw_pdf

[![CI](https://img.shields.io/github/actions/workflow/status/bsikar/fw-pdf/ci.yml?branch=main&label=CI)](https://github.com/bsikar/fw-pdf/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Standalone, freestanding, zero-heap Zig `0.17.0` PDF 1.7/2.0 and DjVu engine with
zero C/libc dependencies and bounded-RAM grayscale band rendering targeting
embedded Cortex-M85 (`thumb-freestanding-eabihf`) and host builds.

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

### Bounded-RAM PDF Band Rendering (Cortex-M85 Safe)

Place large buffers and `RenderWorkspace` in static `.bss`/SDRAM (never on an
8–16 KiB RTOS thread stack), size `scratch` to at least `32 KiB` (`>= 48–64 KiB`
recommended for multi-filter LZW streams and image XObjects), and derive
`page_h` from `page.crop_box` so aspect ratio is preserved:

```zig
const pdf = @import("fw_pdf");

// Caller-owned static / SDRAM buffers (keeps Cortex-M85 thread stack well below 8 KiB).
var g_entries: [4096]pdf.XrefEntry = undefined;
var g_content_buf: [32 * 1024]u8 = undefined;
var g_scratch: [pdf.recommended_scratch_bytes]u8 = undefined; // 64 KiB
var g_render_ws: pdf.RenderWorkspace = .{};
var g_band_px: [480 * 32]u8 = undefined;

pub fn renderFirstPage(pdf_bytes: []const u8) pdf.PdfError!void {
    // Optional pre-scan for large manuals/textbooks (>1,024 indirect objects):
    // const needed = try pdf.scanXrefCount(pdf_bytes);
    const doc = try pdf.Document.open(pdf_bytes, &g_entries, &g_scratch);
    const page = try pdf.pages.getPage(&doc, 0, &g_scratch);

    const width: u32 = 480;
    const swapped = (@mod(page.rotate, 360) == 90 or @mod(page.rotate, 360) == 270);
    const pw = if (swapped) page.crop_box.height() else page.crop_box.width();
    const ph = if (swapped) page.crop_box.width() else page.crop_box.height();
    const page_h: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(width)) * (ph / @max(1.0, pw))))));
    const band_h: u32 = 32;

    // Decode page content stream & resources once across all horizontal bands.
    const prepared = try pdf.preparePage(&doc, page, &g_content_buf, &g_scratch);
    var stats = pdf.RenderStats{};

    var band_y: u32 = 0;
    while (band_y < page_h) : (band_y += band_h) {
        const h = @min(band_h, page_h - band_y);
        var canvas = try pdf.BandCanvas.init(&g_band_px, width, band_y, h, page_h);
        try pdf.renderPreparedBandWithWorkspace(&doc, prepared, &canvas, &g_scratch, &g_render_ws, .{
            .fit_mode = .contain,
            .stats = &stats,
        });
        // Flush `canvas.pixels` (width * h 8-bit grayscale bytes, 0 = black, 255 = white).
    }
}
```

For large files that do not fit in contiguous RAM, wrap storage I/O in
`pdf.SeekReader` + `pdf.CachedSeekReader` and call `pdf.Document.openReader(...)`.

### DjVu Band Rendering

```zig
const pdf = @import("fw_pdf");

var g_djvu_pages: [256]pdf.djvu.PageInfo = undefined;
var g_djvu_scratch: [64 * 1024]u8 = undefined;
var g_djvu_band: [480 * 32]u8 = undefined;

pub fn renderDjVuPage(djvu_bytes: []const u8, page_index: usize) pdf.PdfError!void {
    const doc = try pdf.DjVuDocument.openWithPages(djvu_bytes, &g_djvu_pages);
    const pg = try doc.getPage(page_index);
    const width: u32 = 480;
    const page_h: u32 = @max(1, (@as(u32, width) * pg.height) / @max(@as(u32, 1), pg.width));
    var canvas = try pdf.BandCanvas.init(&g_djvu_band, width, 0, 32, page_h);
    try doc.renderPageBand(page_index, &canvas, &g_djvu_scratch);
}
```

### Host CLI Renderer Example

Render any PDF or DjVu page directly to an 8-bit grayscale PGM (`P5`) file:

```bash
zig build run -- document.pdf 0 out.pgm 600
```

## Memory & Buffer Sizing Guidelines

- **Workspaces (`.bss`/SDRAM):** Keep `RenderWorkspace`, `ReflowWorkspace`, `XrefEntry` tables, `content_buf`, `scratch`, and `band_px` off small MCU stacks. `renderPageBandWithWorkspace` and `extractReflowTextWithWorkspace` initialize `PdfFont` and `ToUnicodeCMap` in-place via out-pointers (`parseInto`).
- **`scratch` buffer:** Single-filter LZW requires `filters.lzw_scratch_min` (`11,521` B) of table scratch alone. Use `>= 32 KiB` for basic PDFs and `>= 48–64 KiB` (`pdf.recommended_scratch_bytes`) for multi-filter LZW streams and embedded images.
- **XRef sizing:** `DefaultXrefStorage` (`[1024]XrefEntry`) suits small documents; call `pdf.scanXrefCount(data)` to size caller-supplied `XrefEntry` slices for large manuals and textbooks.

## Scope & Current Capabilities

- **PDF Parsing & Security (`src/lexer.zig`, `src/xref.zig`, `src/security.zig`):** PDF 1.7/2.0 tokenizer, classic xref tables, PDF 1.5 XRef streams, `ObjStm`, incremental updates, random-access `SeekReader`/`CachedSeekReader`, Standard Security Handler (RC4-40/128, AES-128/256 CBC, R2–R6) failing closed on malformed `/Encrypt` entries.
- **Stream Filters (`src/filters.zig`, `src/flate.zig`, `src/dct.zig`, `src/ccitt.zig`):** `FlateDecode` (+ TIFF/PNG predictors), `LZWDecode`, `ASCII85Decode`, `ASCIIHexDecode`, `RunLengthDecode`, `DCTDecode` (baseline `SOF0` + DC-progressive `SOF2`), and `CCITTFaxDecode` (G3/G4). `JBIG2Decode` and `JPXDecode` are not implemented and return `UnsupportedFilter`.
- **Graphics, Clipping & Color (`src/content.zig`, `src/raster.zig`):** Cycle-safe Form XObjects with `gstack_floor` isolation, paths (`f`/`f*`/`S`/`B`), dash patterns (`d`), adaptive cubic Beziers, axis-aligned rectangular `W`/`W*` clip intersection (arbitrary non-rectangular clip paths collapse to their bounding box), `DeviceGray`/`DeviceRGB`/`DeviceCMYK`/`CalRGB`/`Lab`/`ICCBased`/`Indexed` image color spaces, inline images with filter arrays and `/DP`, and cancellation + diagnostic `RenderStats`. `J`/`j`/`M`/`cs`/`CS`/`gs` extended graphics states are currently ignored.
- **Fonts & Text Rasterization (`src/font.zig`, `src/raster.zig`, `src/reading.zig`):** Accurate Standard-14 AFM width tables, WinAnsi/full MacRoman/PDFDoc + expanded Adobe Glyph List + Shift-JIS/GBK + `ToUnicodeCMap` (`1024` bfchar / `128` bfrange), SFNT metrics & Type1/CFF header parsers, built-in **95-character printable ASCII 5×7 bitmap fallback** (preserving case, digits, punctuation, and text-matrix rotation), and `GlyphRasterizerHook` for wiring external outline/TTF/CJK rasterizers (e.g. `fw_ttf`). Smart reading includes margin auto-crop, 2-column article detection (with header detection and pane overlap), RTL/vertical-CJK-aware text reflow, `/Names -> /Dests` outlines, and `/Annots` link extraction.
- **DjVu (`src/djvu.zig`):** Standard `AT&TFORM`/`DJVU`/`DJVM` container parsing (`INFO`, `DIRM`, `NAVM`, `TXTa`, `BGjp` JPEG background) with caller-supplied page storage (`openWithPages`, lifting the 64-page default). `decodeJb2ToBand` and `decodeIw44ToBand` currently decode the compact `JB2Z` and `IW4Z` stream formats (standard DjVu ZP-coded `Sjbz`/`BG44` streams return `PdfError.UnsupportedFilter`).

## Build & Test

Requires Zig `0.17.0`:

```bash
zig build
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
zig build check-freestanding
zig build check-example
```

## RA8 Ecosystem

| Repository | Description |
| :--- | :--- |
| [`bsikar/ra8-firmware`](https://github.com/bsikar/ra8-firmware) | Pure-Zig bare-metal firmware for Renesas RA MCUs (`EK-RA8D2`, `FPB-RA8E1`, `FPB-RA4T1`, `RA8P1`): register-level HAL, first-party RTOS/USB/TCP-IP/BLE/TLS stacks, EIL & HIL |
| [`bsikar/ra8-emulator`](https://github.com/bsikar/ra8-emulator) | Cortex-M85/M55/M33 emulator & time-travel debugger in Zig (Ethos-U55 NPU, GDB/DAP, WebSocket RPC, MCP) |
| [`bsikar/ra8-hardware`](https://github.com/bsikar/ra8-hardware) | Rev 1.1 RA8P1 6" E-Ink e-reader, audiophile DAP & 12 MP camera open-hardware design (23 KiCad sheets, 16-layer PCB, `ngspice` sims, CNC enclosure) |
| [`bsikar/ra8-dap-ereader`](https://github.com/bsikar/ra8-dap-ereader) | Dual-core RA8P1 e-reader & audiophile DAP product firmware, board BSP, first-party `fw_os` apps, and 25-IC `ra8-emulator` virtual twin |
| [`bsikar/ra8-ci`](https://github.com/bsikar/ra8-ci) | Self-hosted multi-tier GitHub Actions scale-set plane (Azure, GCP Spot, Proxmox, Hyper-V), shared Zig cache, telemetry dashboard & leased HIL bench |
| [`bsikar/ra8-vscode`](https://github.com/bsikar/ra8-vscode) | Lean VS Code companion extension for `ra8-emulator` (DAP debugger, live GLCDC/e-paper board panel, target UART) |
| [`bsikar/ra8-target-model`](https://github.com/bsikar/ra8-target-model) | Pure-Zig zero-dependency Renesas RA (RA8/RA4) target memory map, bus, device & seam symbol model |
| [`bsikar/fw-rpc`](https://github.com/bsikar/fw-rpc) | Freestanding zero-heap Zig RPC core shared by `ra8-firmware`, `ra8-emulator`, and `ra8-dap-ereader` |
| [`bsikar/zig-mcp`](https://github.com/bsikar/zig-mcp) | Zero-dependency pure-Zig Model Context Protocol (MCP 2025-11-25) server SDK (stdio & Streamable HTTP/SSE) |
| [`bsikar/fw-pdf`](https://github.com/bsikar/fw-pdf) | Standalone freestanding zero-heap Zig PDF 1.7/2.0 & DjVu rendering engine |
| [`bsikar/fw-translate`](https://github.com/bsikar/fw-translate) | Standalone freestanding zero-heap Zig offline manga/comic translation runtime (Cortex-M85 / Ethos-U55) & model/eval tools |

## License

MIT. See [`LICENSE`](LICENSE).
