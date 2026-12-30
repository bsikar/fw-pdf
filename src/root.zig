//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public surface of `fw_pdf` -- pure-Zig, zero-heap, freestanding PDF 1.7/2.0
//! and DjVu parser, filter chain, Standard Security Handler, content-stream
//! interpreter, font/CMap subsystem, bounded-RAM grayscale band rasterizer,
//! smart reading tools, and DjVu container/decoder.

pub const types = @import("types.zig");
pub const lexer = @import("lexer.zig");
pub const xref = @import("xref.zig");
pub const flate = @import("flate.zig");
pub const dct = @import("dct.zig");
pub const ccitt = @import("ccitt.zig");
pub const filters = @import("filters.zig");
pub const security = @import("security.zig");
pub const pages = @import("pages.zig");
pub const content = @import("content.zig");
pub const font = @import("font.zig");
pub const raster = @import("raster.zig");
pub const reading = @import("reading.zig");
pub const djvu = @import("djvu.zig");

pub const PdfError = types.PdfError;
pub const Matrix = types.Matrix;
pub const Point = types.Point;
pub const Rect = types.Rect;
pub const Color = types.Color;
pub const BandCanvas = types.BandCanvas;
pub const FixedBuf = types.FixedBuf;
pub const SeekReader = types.SeekReader;
pub const SliceReader = types.SliceReader;
pub const CachedSeekReader = types.CachedSeekReader;
pub const recommended_scratch_bytes = types.recommended_scratch_bytes;
pub const min_lzw_scratch_bytes = types.min_lzw_scratch_bytes;

pub const Document = xref.Document;
pub const XrefEntry = xref.XrefEntry;
pub const DefaultXrefStorage = xref.DefaultXrefStorage;
pub const scanXrefCount = xref.scanXrefCount;
pub const PageInfo = pages.PageInfo;
pub const PageTable = pages.PageTable;
pub const PageLink = pages.PageLink;
pub const OutlineItem = pages.OutlineItem;
pub const Metadata = pages.Metadata;
pub const PdfFont = font.PdfFont;
pub const SfntMetrics = font.SfntMetrics;
pub const ToUnicodeCMap = font.ToUnicodeCMap;
pub const RenderWorkspace = raster.RenderWorkspace;
pub const RenderOptions = raster.RenderOptions;
pub const RenderStats = raster.RenderStats;
pub const FitMode = raster.FitMode;
pub const PreparedPage = raster.PreparedPage;
pub const GlyphRenderRequest = raster.GlyphRenderRequest;
pub const GlyphRasterizerHook = raster.GlyphRasterizerHook;
pub const PageLayoutScanner = reading.PageLayoutScanner;
pub const ArticleLayout = reading.ArticleLayout;
pub const CropResult = reading.CropResult;
pub const ReflowWorkspace = reading.ReflowWorkspace;
pub const DjVuDocument = djvu.DjVuDocument;

pub const preparePage = raster.preparePage;
pub const renderPageBand = raster.renderPageBand;
pub const renderPageBandWithWorkspace = raster.renderPageBandWithWorkspace;
pub const renderPreparedBandWithWorkspace = raster.renderPreparedBandWithWorkspace;
pub const extractReflowText = reading.extractReflowText;
pub const extractReflowTextWithWorkspace = reading.extractReflowTextWithWorkspace;

comptime {
    _ = types;
    _ = lexer;
    _ = xref;
    _ = flate;
    _ = dct;
    _ = ccitt;
    _ = filters;
    _ = security;
    _ = pages;
    _ = content;
    _ = font;
    _ = raster;
    _ = reading;
    _ = djvu;
}

test {
    const testing = @import("std").testing;
    testing.refAllDecls(@This());
}
