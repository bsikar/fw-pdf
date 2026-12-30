//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Core unit & conformance tests for lexer, xref, ObjStm, incremental updates,
//! all stream filters & predictors, and RC4/AES-128/AES-256 Standard Security Handler.

const std = @import("std");
const testing = std.testing;
const pdf = @import("fw_pdf");
const builder = @import("pdf_builder.zig");
const helpers = @import("test_helpers.zig");

test "lexer handles literal strings, hex strings, escaped names, dicts, refs" {
    var lex = pdf.lexer.Lexer.init("<< /Key#20Name (Hello (World)\\n\\101) /Hex <48 69 4> /Ref 12 0 R /Arr [1 -2.5 true null] >>");
    const val = try lex.parseValue(0);
    const dict = val.asDict().?;

    const s1 = (try pdf.lexer.dictLookup(dict, "Key Name")).?.asString().?;
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("Hello (World)\nA", try s1.decode(&out));

    const s2 = (try pdf.lexer.dictLookup(dict, "Hex")).?.asString().?;
    try testing.expectEqualSlices(u8, &.{ 0x48, 0x69, 0x40 }, try s2.decode(&out));

    const r = (try pdf.lexer.dictLookup(dict, "Ref")).?.asRef().?;
    try testing.expectEqual(@as(u32, 12), r.num);
    try testing.expectEqual(@as(u16, 0), r.gen);

    const arr = (try pdf.lexer.dictLookup(dict, "Arr")).?.asArray().?;
    var it = pdf.lexer.ArrayIter.init(arr);
    try testing.expectEqual(@as(i64, 1), (try it.next()).?.asInt().?);
    try testing.expectApproxEqAbs(@as(f64, -2.5), (try it.next()).?.asFloat().?, 1e-6);
    try testing.expectEqual(true, (try it.next()).?.asBool().?);
    try testing.expect((try it.next()).? == .null_val);
}

test "incremental update overrides object via /Prev chain" {
    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>");
    try b.addObject(4, "<< /Title (Old Title) >>");
    const prev_xref = try b.finishClassicXref(1, "/Info 4 0 R");

    // Incremental update: override object 4 with new title and link via /Prev
    const new_obj4_off = b.pos;
    try b.write("4 0 obj\n<< /Title (Updated Title) >>\nendobj\n");
    const new_xref = b.pos;
    try b.writeFmt("xref\n4 1\n{d:0>10} 00000 n \ntrailer\n<< /Size 5 /Root 1 0 R /Info 4 0 R /Prev {d} >>\nstartxref\n{d}\n%%EOF\n", .{
        new_obj4_off, prev_xref, new_xref,
    });

    var xref_entries: [64]pdf.XrefEntry = undefined;
    var scratch: [4096]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &xref_entries, &scratch);
    try testing.expectEqual(@as(u8, 2), doc.update_count);

    const meta = try pdf.pages.extractMetadata(&doc, &scratch);
    try testing.expectEqualStrings("Updated Title", meta.title.slice());
}

test "PDF 1.5 XRef stream with PNG Up predictor and ObjStm compressed objects" {
    var pdf_buf: [8192]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "2.0");

    // Object 1: ObjStm holding obj 2 (Catalog) and obj 3 (Pages)
    const obj2_str = "<< /Type /Catalog /Pages 3 0 R >>";
    const obj3_str = "<< /Type /Pages /Kids [4 0 R] /Count 1 /MediaBox [0 0 150 200] >>";
    var objstm_plain: [256]u8 = undefined;
    const hdr = try std.fmt.bufPrint(&objstm_plain, "2 0 3 {d} ", .{obj2_str.len + 1});
    const first_off = hdr.len;
    @memcpy(objstm_plain[first_off .. first_off + obj2_str.len], obj2_str);
    objstm_plain[first_off + obj2_str.len] = '\n';
    const obj3_pos = first_off + obj2_str.len + 1;
    @memcpy(objstm_plain[obj3_pos .. obj3_pos + obj3_str.len], obj3_str);
    const objstm_raw = objstm_plain[0 .. obj3_pos + obj3_str.len];

    var objstm_zlib: [512]u8 = undefined;
    const objstm_comp = try helpers.zlibCompressStored(objstm_raw, &objstm_zlib);
    var extra_dict: [128]u8 = undefined;
    const dstr = try std.fmt.bufPrint(&extra_dict, "/Type /ObjStm /N 2 /First {d} /Filter /FlateDecode", .{first_off});
    try b.addStreamObject(1, dstr, objstm_comp);

    // Object 4: Regular Page object
    try b.addObject(4, "<< /Type /Page /Parent 3 0 R >>");

    // Object 5: XRef stream covering objects 0..5, W=[1 2 1], PNG Up predictor (12)
    const xref_off = b.pos;
    const rows: [6][4]u8 = .{
        .{ 0, 0, 0, 255 }, // obj 0 free
        .{ 1, @truncate(b.offsets[1] >> 8), @truncate(b.offsets[1]), 0 }, // obj 1 ObjStm
        .{ 2, 0, 1, 0 }, // obj 2 compressed in ObjStm 1 idx 0
        .{ 2, 0, 1, 1 }, // obj 3 compressed in ObjStm 1 idx 1
        .{ 1, @truncate(b.offsets[4] >> 8), @truncate(b.offsets[4]), 0 }, // obj 4 Page
        .{ 1, @truncate(xref_off >> 8), @truncate(xref_off), 0 }, // obj 5 XRef
    };
    // Apply PNG Up filter (type 2) per 4-byte row
    var png_rows: [6 * 5]u8 = undefined;
    for (0..6) |r| {
        png_rows[r * 5] = 2;
        for (0..4) |c| {
            const up: u8 = if (r > 0) rows[r - 1][c] else 0;
            png_rows[r * 5 + 1 + c] = rows[r][c] -% up;
        }
    }
    var xref_zlib: [256]u8 = undefined;
    const xref_comp = try helpers.zlibCompressStored(&png_rows, &xref_zlib);
    try b.addStreamObject(
        5,
        "/Type /XRef /Size 6 /Root 2 0 R /W [1 2 1] /Filter /FlateDecode /DecodeParms << /Predictor 12 /Columns 4 >>",
        xref_comp,
    );
    try b.writeFmt("startxref\n{d}\n%%EOF\n", .{xref_off});

    var entries: [32]pdf.XrefEntry = undefined;
    var scratch: [8192]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    try testing.expectEqual(@as(u8, 2), doc.version.major);
    try testing.expectEqual(@as(u8, 0), doc.version.minor);

    const n_pages = try pdf.pages.countPages(&doc, &scratch);
    try testing.expectEqual(@as(u32, 1), n_pages);
    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    try testing.expectApproxEqAbs(@as(f32, 150.0), pg.media_box.width(), 0.01);
}

test "ASCIIHex, ASCII85, RunLength, Flate+Predictors, LZW, DCT, CCITT" {
    var out: [1024]u8 = undefined;
    var scratch: [1024]u8 = undefined;

    // ASCIIHex
    const ah = try pdf.filters.decodeAsciiHex("48 65 6C 6C 6F>", &out);
    try testing.expectEqualStrings("Hello", ah);

    // ASCII85 (standard "Man " -> "9jqo^" and "z" -> 4 NULs)
    const a85 = try pdf.filters.decodeAscii85("9jqo^ z~>", &out);
    try testing.expectEqualSlices(u8, "Man \x00\x00\x00\x00", a85);

    // RunLengthDecode: 2 literal bytes "AB", 4x 'X' (257-4=253), EOD 128
    const rle = try pdf.filters.decodeRunLength(&.{ 1, 'A', 'B', 253, 'X', 128 }, &out);
    try testing.expectEqualStrings("ABXXXX", rle);

    // FlateDecode (fixed Huffman RFC 1951 "Hello World" zlib stream)
    const zlib_hello = [_]u8{ 0x78, 0x9C, 0xF3, 0x48, 0xCD, 0xC9, 0xC9, 0x57, 0x08, 0xCF, 0x2F, 0xCA, 0x49, 0x01, 0x00, 0x18, 0x0B, 0x04, 0x1D };
    const fl = try pdf.flate.inflateZlib(&zlib_hello, &out);
    try testing.expectEqualStrings("Hello World", fl);

    // PNG Sub + Paeth predictors
    const png_pred = [_]u8{
        1, 10, 5, 5, // row 0 Sub -> [10, 15, 20]
        4, 2, 1, 1, // row 1 Paeth -> [12, 16, 21]
    };
    const unpred = try pdf.filters.applyPredictor(&png_pred, .{ .predictor = 15, .columns = 3 }, &out);
    try testing.expectEqualSlices(u8, &.{ 10, 15, 20, 12, 16, 21 }, unpred);

    // TIFF Predictor 2
    const tiff_pred = [_]u8{ 10, 5, 2, 100, 10, 5 };
    const untiff = try pdf.filters.applyPredictor(&tiff_pred, .{ .predictor = 2, .columns = 3 }, &out);
    try testing.expectEqualSlices(u8, &.{ 10, 15, 17, 100, 110, 115 }, untiff);

    // LZWDecode (9-bit MSB: Clear=256, 'A'=65, 'B'=66, 258="AB", EOD=257)
    // Bits: 100000000 001000001 001000010 100000010 100000001 (45 bits -> 6 bytes)
    const lzw_in = [_]u8{ 0x80, 0x10, 0x48, 0x50, 0x28, 0x08 };
    const lzw_out = try pdf.filters.decodeLzw(&lzw_in, true, &out);
    try testing.expectEqualStrings("ABAB", lzw_out);

    // DCTDecode baseline 8x8 grayscale JPEG
    var jpg_buf: [512]u8 = undefined;
    const jpg = try builder.buildMinimalGrayJpeg(&jpg_buf);
    const dct_res = try pdf.dct.decodeBaseline(jpg, &out);
    try testing.expectEqual(@as(u16, 8), dct_res.info.width);
    try testing.expectEqual(@as(u16, 8), dct_res.info.height);
    try testing.expectEqual(@as(usize, 64), dct_res.bytes.len);
    try testing.expectEqual(@as(u8, 128), dct_res.bytes[0]);

    // CCITTFaxDecode Group 3 1D: 8 columns, 2 white (0111) + 4 black (011) + 2 white (0111)
    // Bits: 0111_011_0 111_00000 -> 0x76, 0xE0
    const g3_in = [_]u8{ 0x76, 0xE0 };
    const g3_out = try pdf.ccitt.decode(&g3_in, .{ .k = 0, .columns = 8, .rows = 1, .black_is_1 = true }, &out);
    try testing.expectEqualSlices(u8, &.{0b00111100}, g3_out);

    // CCITTFaxDecode Group 4 (K=-1): 2 rows of 8 cols:
    // Row 0: H-mode (001) + 2 white (0111) + 4 black (011) + V0 (1) to end -> 001_0111_0 11_1_...
    // Row 1: V0 (1), V0 (1), V0 (1) copies row 0 identically!
    // Bits: 00101110 11111100 -> 0x2E, 0xFC
    const g4_in = [_]u8{ 0x2E, 0xFC };
    const g4_out = try pdf.ccitt.decode(&g4_in, .{ .k = -1, .columns = 8, .rows = 2, .black_is_1 = true }, &out);
    try testing.expectEqualSlices(u8, &.{ 0b00111100, 0b00111100 }, g4_out);

    // Multi-filter chain: ASCIIHex -> FlateDecode
    var hex_zlib: [128]u8 = undefined;
    const hz = try builder.hexEncode(&zlib_hello, &hex_zlib);
    const chained = try pdf.filters.decodeStreamChain(hz, "/Filter [/ASCIIHexDecode /FlateDecode]", &out, &scratch);
    try testing.expectEqualStrings("Hello World", chained);
}

test "Standard Security Handler RC4-128, AES-128, and AES-256 (R5 & R6)" {
    const file_id = "0123456789ABCDEF";
    const o_val: [32]u8 = @splat(0xAA);
    const p_val: i32 = -4;

    // 1. V=4 / R=4 AES-128 with user password "secret"
    var key16: [16]u8 = undefined;
    pdf.security.deriveFileKeyR2to4("secret", &o_val, p_val, file_id, 4, 16, true, &key16);
    var md5 = std.crypto.hash.Md5.init(.{});
    md5.update(&pdf.security.pdf_padding);
    md5.update(file_id);
    var u_val: [32]u8 = @splat(0);
    md5.final(u_val[0..16]);
    for (0..20) |round| {
        var rk: [16]u8 = undefined;
        for (0..16) |i| rk[i] = key16[i] ^ @as(u8, @intCast(round));
        var next: [16]u8 = undefined;
        pdf.security.rc4Apply(&rk, u_val[0..16], &next);
        @memcpy(u_val[0..16], &next);
    }

    var o_hex: [64]u8 = undefined;
    var u_hex: [64]u8 = undefined;
    var dict_buf: [512]u8 = undefined;
    const dict_r4 = try std.fmt.bufPrint(
        &dict_buf,
        "/Filter /Standard /V 4 /R 4 /Length 128 /P -4 /O <{s}> /U <{s}> /CF << /StdCF << /CFM /AESV2 >> >> /StmF /StdCF /StrF /StdCF",
        .{ try builder.hexEncode(&o_val, &o_hex), try builder.hexEncode(&u_val, &u_hex) },
    );

    var sec4 = try pdf.security.SecurityHandler.parseEncryptDict(dict_r4, file_id);
    try testing.expectError(pdf.PdfError.InvalidPassword, sec4.authenticateUser("wrong"));
    try sec4.authenticateUser("secret");

    // Encrypt and decrypt an object payload with AES-128-CBC
    var obj_key: [16]u8 = undefined;
    _ = pdf.security.deriveObjectKey(&key16, 7, 0, true, &obj_key);
    const iv: [16]u8 = @splat(1);
    var ct_buf: [128]u8 = undefined;
    var pt_buf: [128]u8 = undefined;
    const ct = try helpers.aes128CbcEncryptPkcs7(obj_key, iv, "Confidential PDF Text", &ct_buf);
    const pt = try sec4.decryptStream(7, 0, ct, &pt_buf);
    try testing.expectEqualStrings("Confidential PDF Text", pt);

    // 2. V=5 / R=6 AES-256 (PDF 2.0 Algorithm 2.B) with empty password
    const file_key32: [32]u8 = @splat(0x5A);
    const val_salt = [8]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const key_salt = [8]u8{ 9, 10, 11, 12, 13, 14, 15, 16 };
    const u_hash = pdf.security.hashR6("", &val_salt, &.{});
    const key_hash = pdf.security.hashR6("", &key_salt, &.{});
    var u_buf48: [48]u8 = undefined;
    @memcpy(u_buf48[0..32], &u_hash);
    @memcpy(u_buf48[32..40], &val_salt);
    @memcpy(u_buf48[40..48], &key_salt);
    var ue32: [32]u8 = undefined;
    _ = try helpers.aes256CbcEncryptRaw(key_hash, @splat(0), &file_key32, &ue32);

    var u48_hex: [96]u8 = undefined;
    var ue_hex: [64]u8 = undefined;
    const dict_r6 = try std.fmt.bufPrint(
        &dict_buf,
        "/Filter /Standard /V 5 /R 6 /Length 256 /P -4 /O <{s}> /U <{s}> /UE <{s}> /CF << /StdCF << /CFM /AESV3 >> >> /StmF /StdCF /StrF /StdCF",
        .{
            try builder.hexEncode(&o_val, &o_hex),
            try builder.hexEncode(&u_buf48, &u48_hex),
            try builder.hexEncode(&ue32, &ue_hex),
        },
    );

    var sec6 = try pdf.security.SecurityHandler.parseEncryptDict(dict_r6, file_id);
    try testing.expectError(pdf.PdfError.InvalidPassword, sec6.authenticateUser("not-empty"));
    try sec6.authenticateUser("");

    const ct256 = try helpers.aes256CbcEncryptPkcs7(file_key32, iv, "PDF 2.0 AES-256 Stream!", &ct_buf);
    const pt256 = try sec6.decryptStream(3, 0, ct256, &pt_buf);
    try testing.expectEqualStrings("PDF 2.0 AES-256 Stream!", pt256);
}

test "PDF header version validation and startxref scan" {
    const v17 = try pdf.xref.parseHeader("%PDF-1.7\n");
    try testing.expectEqual(@as(u8, 1), v17.major);
    try testing.expectEqual(@as(u8, 7), v17.minor);

    const v20 = try pdf.xref.parseHeader("junk prefix%PDF-2.0\n");
    try testing.expectEqual(@as(u8, 2), v20.major);
    try testing.expectEqual(@as(u8, 0), v20.minor);

    try testing.expectError(pdf.PdfError.UnsupportedVersion, pdf.xref.parseHeader("%PDF-2.1\n"));
    try testing.expectError(pdf.PdfError.InvalidHeader, pdf.xref.parseHeader("%PDF-9.9\n"));
}

test "lexer handles comments, octal escapes, and line continuations" {
    var lex = pdf.lexer.Lexer.init("% header comment\n(Line\\\nCont\\041\\r\\n\\t\\\\\\(\\)) % trailing\n");
    const val = try lex.parseValue(0);
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("LineCont!\r\n\t\\()", try val.asString().?.decode(&out));
}

test "FlateDecode dynamic Huffman with LZ77 overlapping run-length match" {
    const rle_zlib = [_]u8{ 0x78, 0x9C, 0x73, 0x74, 0xC4, 0x0D, 0x00, 0x67, 0x32, 0x07, 0x1D };
    var out: [512]u8 = undefined;
    const dec1 = try pdf.flate.inflateZlib(&rle_zlib, &out);
    try testing.expectEqual(@as(usize, 28), dec1.len);
    for (dec1) |b| try testing.expectEqual(@as(u8, 'A'), b);

    const dyn_zlib = [_]u8{ 0x78, 0xDA, 0xB5, 0xCE, 0xE9, 0x52, 0x83, 0x30, 0x18, 0x46, 0xE1, 0x5B, 0x79, 0x1D, 0xF7, 0x85, 0xBA, 0x56, 0x6B, 0xDD, 0x2D, 0x62, 0x5D, 0xAA, 0x55, 0xEB, 0x56, 0x47, 0x3B, 0x81, 0x7C, 0x81, 0x14, 0x48, 0x68, 0x80, 0x02, 0x55, 0xEF, 0xDD, 0xDE, 0x84, 0xBF, 0xCF, 0xCC, 0x33, 0x47, 0x14, 0x83, 0x84, 0x0B, 0x24, 0xB9, 0x21, 0xAB, 0x2F, 0x7D, 0x4C, 0xC8, 0x68, 0x2B, 0x20, 0x96, 0xC0, 0x89, 0x58, 0x46, 0x36, 0x79, 0x9A, 0x13, 0x78, 0xA5, 0x58, 0x2C, 0x3D, 0xB4, 0x73, 0x21, 0x62, 0xA6, 0x30, 0x26, 0x23, 0x85, 0xF4, 0x58, 0x26, 0xB5, 0x6A, 0x62, 0x63, 0x73, 0x6B, 0x7B, 0xA7, 0xBE, 0xBB, 0xD7, 0xD8, 0xC7, 0xD9, 0x79, 0xCB, 0xBE, 0x70, 0x2E, 0xDB, 0x57, 0xD7, 0x37, 0xB7, 0x9D, 0xBB, 0xFB, 0xEE, 0xC3, 0xE3, 0x53, 0xEF, 0xF9, 0xE5, 0xF5, 0xED, 0xBD, 0x0F, 0xE6, 0x7A, 0x9C, 0x84, 0x1F, 0xC8, 0x61, 0x18, 0xC5, 0x4A, 0x27, 0x23, 0x93, 0x66, 0xF9, 0xB8, 0x28, 0xAB, 0x09, 0x66, 0x4E, 0x67, 0xE7, 0xE6, 0xBF, 0x16, 0x56, 0x96, 0x96, 0xAD, 0xC1, 0xD1, 0xEA, 0xC7, 0xE7, 0xF7, 0xEF, 0xCF, 0x41, 0x73, 0x71, 0xAD, 0x76, 0x78, 0x7C, 0xB2, 0x8E, 0x5E, 0x40, 0x18, 0xE5, 0xD2, 0x0B, 0xE1, 0x1A, 0x5D, 0x28, 0x08, 0x5D, 0x62, 0x98, 0xC7, 0x49, 0x0A, 0x3D, 0xDD, 0x40, 0x36, 0xCD, 0x11, 0x9B, 0x54, 0xE0, 0xDA, 0x47, 0x11, 0xC8, 0x88, 0xD0, 0xD2, 0x26, 0xA3, 0xD2, 0xEA, 0x34, 0xEA, 0x30, 0xA4, 0x38, 0x99, 0x14, 0x64, 0x49, 0x15, 0xA2, 0x6B, 0x3B, 0x70, 0x99, 0xE2, 0x29, 0xD2, 0x58, 0xEB, 0x2C, 0x88, 0xAA, 0xDA, 0x3F, 0xF3, 0x7F, 0x40, 0x32, 0x78, 0x89 };
    const dec2 = try pdf.flate.inflateZlib(&dyn_zlib, &out);
    try testing.expectEqualStrings("fw_pdf pure-Zig zero-heap FlateDecode dynamic Huffman verification: 0123456789 ABCDEFGHIJKLMNOPQRSTUVWXYZ abcdefghijklmnopqrstuvwxyz !@#$%^&*()-_=+[]{}|;:',.<>?/ The quick brown fox jumps over the lazy dog while Cortex-M85 renders e-ink PDF bands smoothly. The quick brown fox jumps over the lazy dog while Cortex-M85 renders e-ink PDF bands smoothly.", dec2);
}

test "LZWDecode EarlyChange=0 vs EarlyChange=1 across 511/512 bit-width boundary" {
    // Emit 255 dictionary entries (Clear + 256 literal codes = next_code reaches 512)
    // so EarlyChange=1 switches from 9-bit to 10-bit at next_code==511 whereas
    // EarlyChange=0 switches at next_code==512.
    const BitWriter = struct {
        buf: [512]u8 = @splat(0),
        bit_pos: usize = 0,
        fn write(self: *@This(), code: u16, width: u5) void {
            var i: u5 = width;
            while (i > 0) {
                i -= 1;
                const bit: u8 = @intCast((code >> @intCast(i)) & 1);
                if (bit == 1) {
                    self.buf[self.bit_pos / 8] |= @as(u8, 1) << @intCast(7 - (self.bit_pos % 8));
                }
                self.bit_pos += 1;
            }
        }
        fn bytes(self: *const @This()) []const u8 {
            return self.buf[0 .. (self.bit_pos + 7) / 8];
        }
    };

    var bw0 = BitWriter{};
    var bw1 = BitWriter{};
    bw0.write(256, 9); // Clear
    bw1.write(256, 9); // Clear
    var expected: [260]u8 = undefined;
    var next_code: u16 = 258;
    var width0: u5 = 9;
    var width1: u5 = 9;
    for (0..260) |idx| {
        const ch: u8 = @intCast(idx % 251);
        expected[idx] = ch;
        bw0.write(ch, width0);
        bw1.write(ch, width1);
        if (idx > 0) {
            next_code += 1;
            if (next_code == 512) width0 = 10; // EarlyChange=0 switches at 512
            if (next_code == 511) width1 = 10; // EarlyChange=1 switches at 511
        }
    }
    bw0.write(257, width0); // EOD
    bw1.write(257, width1); // EOD

    var out0: [512]u8 = undefined;
    var out1: [512]u8 = undefined;
    const dec0 = try pdf.filters.decodeLzw(bw0.bytes(), false, &out0);
    const dec1 = try pdf.filters.decodeLzw(bw1.bytes(), true, &out1);
    try testing.expectEqualSlices(u8, &expected, dec0);
    try testing.expectEqualSlices(u8, &expected, dec1);
    // Cross-mode decode must diverge (proving the 511/512 transition was actually exercised!).
    const wrong = pdf.filters.decodeLzw(bw0.bytes(), true, &out1) catch &.{};
    try testing.expect(!std.mem.eql(u8, &expected, wrong));
}

test "PNG Average and Up predictors round-trip" {
    const raw = [_]u8{
        0, 10, 20, 30, // None -> [10, 20, 30]
        2, 5, 5, 5, // Up -> [15, 25, 35]
        3, 1, 2, 3, // Avg: [1+(0+15)/2=8, 2+(8+25)/2=18, 3+(18+35)/2=29]
    };
    var out: [32]u8 = undefined;
    const dec = try pdf.filters.applyPredictor(&raw, .{ .predictor = 15, .columns = 3 }, &out);
    try testing.expectEqualSlices(u8, &.{ 10, 20, 30, 15, 25, 35, 8, 18, 29 }, dec);
}

test "CCITT Group 3 2D (K>0) mixed 1D and 2D scanlines" {
    // Row 0: EOL(000000000001) + tag=1 (1D) + 2W(0111) + 4B(011) + 2W(0111)
    // Row 1: EOL(000000000001) + tag=0 (2D) + V0(1) + V0(1) + V0(1)
    // Bits: 00000000 0001_1_011 1_011_0111 00000000 0001_0_111 -> 0x00, 0x1B, 0xB7, 0x00, 0x17
    const g3_2d = [_]u8{ 0x00, 0x1B, 0xB7, 0x00, 0x17 };
    var out: [16]u8 = undefined;
    const dec = try pdf.ccitt.decode(&g3_2d, .{ .k = 2, .columns = 8, .rows = 2, .black_is_1 = true }, &out);
    try testing.expectEqualSlices(u8, &.{ 0b00111100, 0b00111100 }, dec);
}

test "end-to-end RC4-40 R=2 encrypted PDF document decryption" {
    const file_id = "ID1234567890ABCD";
    const o_val: [32]u8 = @splat(0x42);
    const p_val: i32 = -4;
    var key5: [5]u8 = undefined;
    pdf.security.deriveFileKeyR2to4("", &o_val, p_val, file_id, 2, 5, true, &key5);
    var u32_val: [32]u8 = undefined;
    pdf.security.rc4Apply(&key5, &pdf.security.pdf_padding, &u32_val);

    // Encrypt content stream for obj 4 gen 0
    const plain_stream = "BT /F1 12 Tf 10 50 Td (Decrypted) Tj ET";
    var obj_key: [16]u8 = undefined;
    const ok_len = pdf.security.deriveObjectKey(&key5, 4, 0, false, &obj_key);
    var enc_stream: [64]u8 = undefined;
    pdf.security.rc4Apply(obj_key[0..ok_len], plain_stream, enc_stream[0..plain_stream.len]);

    var o_hex: [64]u8 = undefined;
    var u_hex: [64]u8 = undefined;
    var id_hex: [32]u8 = undefined;
    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 200 200] >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>");
    try b.addStreamObject(4, "", enc_stream[0..plain_stream.len]);
    var enc_dict: [512]u8 = undefined;
    const ed = try std.fmt.bufPrint(
        &enc_dict,
        "<< /Filter /Standard /V 1 /R 2 /Length 40 /P -4 /O <{s}> /U <{s}> >>",
        .{ try builder.hexEncode(&o_val, &o_hex), try builder.hexEncode(&u32_val, &u_hex) },
    );
    try b.addObject(5, ed);
    var tr_extra: [128]u8 = undefined;
    const te = try std.fmt.bufPrint(
        &tr_extra,
        "/Encrypt 5 0 R /ID [<{s}> <{s}>]",
        .{ try builder.hexEncode(file_id, &id_hex), try builder.hexEncode(file_id, &id_hex) },
    );
    _ = try b.finishClassicXref(1, te);

    var entries: [32]pdf.XrefEntry = undefined;
    var scratch: [4096]u8 = undefined;
    var content_buf: [1024]u8 = undefined;
    var text_out: [128]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    try testing.expect(doc.isEncrypted());
    try testing.expect(doc.isAuthenticated()); // auto-authenticated empty user password

    const pg = try pdf.pages.getPage(&doc, 0, &scratch);
    const extracted = try pdf.extractReflowText(&doc, pg, &text_out, &content_buf, &scratch);
    try testing.expectEqualStrings("Decrypted", extracted);
}

test "AES-256 R=5 PDF 1.7 Extension 3 authentication and decryption" {
    const file_key32: [32]u8 = @splat(0x3C);
    const val_salt = [8]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 };
    const key_salt = [8]u8{ 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11 };

    var u_hash: [32]u8 = undefined;
    var h1 = std.crypto.hash.sha2.Sha256.init(.{});
    h1.update("userpw");
    h1.update(&val_salt);
    h1.final(&u_hash);

    var key_hash: [32]u8 = undefined;
    var h2 = std.crypto.hash.sha2.Sha256.init(.{});
    h2.update("userpw");
    h2.update(&key_salt);
    h2.final(&key_hash);

    var u_buf: [48]u8 = undefined;
    @memcpy(u_buf[0..32], &u_hash);
    @memcpy(u_buf[32..40], &val_salt);
    @memcpy(u_buf[40..48], &key_salt);
    var ue: [32]u8 = undefined;
    _ = try helpers.aes256CbcEncryptRaw(key_hash, @splat(0), &file_key32, &ue);

    const o_val: [48]u8 = @splat(0x99);
    var o_hex: [96]u8 = undefined;
    var u_hex: [96]u8 = undefined;
    var ue_hex: [64]u8 = undefined;
    var dict_buf: [512]u8 = undefined;
    const dict_r5 = try std.fmt.bufPrint(
        &dict_buf,
        "/Filter /Standard /V 5 /R 5 /Length 256 /P -4 /O <{s}> /U <{s}> /UE <{s}> /CF << /StdCF << /CFM /AESV3 >> >> /StmF /StdCF /StrF /StdCF",
        .{
            try builder.hexEncode(&o_val, &o_hex),
            try builder.hexEncode(&u_buf, &u_hex),
            try builder.hexEncode(&ue, &ue_hex),
        },
    );

    var sec5 = try pdf.security.SecurityHandler.parseEncryptDict(dict_r5, "");
    try testing.expectError(pdf.PdfError.InvalidPassword, sec5.authenticateUser("bad"));
    try sec5.authenticateUser("userpw");

    var ct_buf: [128]u8 = undefined;
    var pt_buf: [128]u8 = undefined;
    const ct = try helpers.aes256CbcEncryptPkcs7(file_key32, @splat(7), "AES-256 R=5 OK", &ct_buf);
    const pt = try sec5.decryptString(1, 0, ct, &pt_buf);
    try testing.expectEqualStrings("AES-256 R=5 OK", pt);
}

test "hashR6 clamps passwords over 127 bytes without overflowing k1_buf" {
    const long_pw: [200]u8 = @splat('A');
    const salt = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const ukey: [64]u8 = @splat(0x42);
    const h_long = pdf.security.hashR6(&long_pw, &salt, &ukey);
    const h_clamped = pdf.security.hashR6(long_pw[0..127], &salt, ukey[0..48]);
    try testing.expectEqualSlices(u8, &h_clamped, &h_long);
}

test "hashR6 matches ISO 32000-2 Algorithm 2.B known-answer vectors" {
    const Case = struct {
        pw: []const u8,
        salt: [8]u8,
        ukey: []const u8,
        expected: [32]u8,
    };
    const ukey_17 = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const max_pw: [127]u8 = @splat('A');
    const max_uk: [48]u8 = @splat(0x42);
    const cases = [_]Case{
        .{
            .pw = "",
            .salt = .{ 1, 2, 3, 4, 5, 6, 7, 8 },
            .ukey = &.{},
            .expected = .{
                0x8d, 0x1e, 0xfb, 0x4f, 0x1b, 0xdb, 0xb6, 0x51,
                0x34, 0x17, 0x04, 0xc2, 0x13, 0x9d, 0xe4, 0xf6,
                0xbe, 0x05, 0xd6, 0xd4, 0x60, 0x9a, 0xf5, 0x69,
                0x16, 0xb2, 0x16, 0x46, 0xed, 0x74, 0x82, 0x5c,
            },
        },
        .{
            .pw = "userpass",
            .salt = .{ 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80 },
            .ukey = &.{},
            .expected = .{
                0x46, 0xf5, 0x8c, 0x92, 0x4d, 0x6f, 0x8e, 0xb5,
                0x25, 0x25, 0xdc, 0x8d, 0xa4, 0xf5, 0x1a, 0x83,
                0x46, 0x0d, 0x86, 0xfd, 0xdd, 0x9c, 0x60, 0xab,
                0xc9, 0x17, 0xdc, 0x5f, 0xfd, 0x95, 0xe6, 0x63,
            },
        },
        .{
            .pw = "abc",
            .salt = @splat(0xAA),
            .ukey = &ukey_17,
            .expected = .{
                0xb5, 0x6e, 0x3d, 0xc3, 0x7a, 0x4c, 0xe8, 0xc6,
                0x6d, 0x72, 0xd7, 0x60, 0x45, 0x42, 0x15, 0x12,
                0xb8, 0xc4, 0x02, 0x52, 0x3a, 0xf2, 0x74, 0xd0,
                0x0a, 0x69, 0x8e, 0x93, 0x97, 0xcd, 0x06, 0x9e,
            },
        },
        .{
            .pw = &max_pw,
            .salt = .{ 1, 2, 3, 4, 5, 6, 7, 8 },
            .ukey = &max_uk,
            .expected = .{
                0xff, 0xdf, 0x48, 0x77, 0xce, 0x15, 0xd3, 0x03,
                0x22, 0x51, 0x7b, 0x4a, 0x6f, 0x0d, 0xbd, 0x02,
                0x97, 0x66, 0xc2, 0xb6, 0xa9, 0xb4, 0x6e, 0xaf,
                0x14, 0xd3, 0x3f, 0x54, 0xc9, 0xf3, 0x3e, 0x7e,
            },
        },
    };
    for (cases) |c| {
        const got = pdf.security.hashR6(c.pw, &c.salt, c.ukey);
        try testing.expectEqualSlices(u8, &c.expected, &got);
    }
}

test "Document.authenticate validates password for R4 AES-128, R6 AES-256, and unencrypted PDFs" {
    // 1. V=4 / R=4 AES-128 password-protected PDF
    {
        const file_id = "AUTHID1234567890";
        const o_val: [32]u8 = @splat(0x55);
        const p_val: i32 = -4;
        var key16: [16]u8 = undefined;
        pdf.security.deriveFileKeyR2to4("secret-r4", &o_val, p_val, file_id, 4, 16, true, &key16);
        var md5 = std.crypto.hash.Md5.init(.{});
        md5.update(&pdf.security.pdf_padding);
        md5.update(file_id);
        var u_val: [32]u8 = @splat(0);
        md5.final(u_val[0..16]);
        for (0..20) |round| {
            var rk: [16]u8 = undefined;
            for (0..16) |i| rk[i] = key16[i] ^ @as(u8, @intCast(round));
            var next: [16]u8 = undefined;
            pdf.security.rc4Apply(&rk, u_val[0..16], &next);
            @memcpy(u_val[0..16], &next);
        }

        const plain_stream = "BT /F1 12 Tf 10 50 Td (R4 Unlocked) Tj ET";
        var obj_key: [16]u8 = undefined;
        _ = pdf.security.deriveObjectKey(&key16, 4, 0, true, &obj_key);
        var enc_buf: [128]u8 = undefined;
        const enc_stream = try helpers.aes128CbcEncryptPkcs7(obj_key, @splat(0x22), plain_stream, &enc_buf);

        var o_hex: [64]u8 = undefined;
        var u_hex: [64]u8 = undefined;
        var id_hex: [32]u8 = undefined;
        var pdf_buf: [4096]u8 = undefined;
        var b = try builder.Builder.init(&pdf_buf, "1.7");
        try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
        try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 200 200] >>");
        try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>");
        try b.addStreamObject(4, "", enc_stream);
        var enc_dict: [512]u8 = undefined;
        const ed = try std.fmt.bufPrint(
            &enc_dict,
            "<< /Filter /Standard /V 4 /R 4 /Length 128 /P -4 /O <{s}> /U <{s}> /CF << /StdCF << /CFM /AESV2 >> >> /StmF /StdCF /StrF /StdCF >>",
            .{ try builder.hexEncode(&o_val, &o_hex), try builder.hexEncode(&u_val, &u_hex) },
        );
        try b.addObject(5, ed);
        var tr_extra: [128]u8 = undefined;
        const te = try std.fmt.bufPrint(
            &tr_extra,
            "/Encrypt 5 0 R /ID [<{s}> <{s}>]",
            .{ try builder.hexEncode(file_id, &id_hex), try builder.hexEncode(file_id, &id_hex) },
        );
        _ = try b.finishClassicXref(1, te);

        var entries: [32]pdf.XrefEntry = undefined;
        var scratch: [4096]u8 = undefined;
        var content_buf: [1024]u8 = undefined;
        var text_out: [128]u8 = undefined;
        var doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
        try testing.expect(doc.isEncrypted());
        try testing.expect(!doc.isAuthenticated());

        const pg = try pdf.pages.getPage(&doc, 0, &scratch);
        try testing.expectError(pdf.PdfError.InvalidPassword, pdf.extractReflowText(&doc, pg, &text_out, &content_buf, &scratch));
        try testing.expectError(pdf.PdfError.InvalidPassword, doc.authenticate("wrong-pw"));
        try testing.expect(!doc.isAuthenticated());

        try doc.authenticate("secret-r4");
        try testing.expect(doc.isAuthenticated());
        const extracted = try pdf.extractReflowText(&doc, pg, &text_out, &content_buf, &scratch);
        try testing.expectEqualStrings("R4 Unlocked", extracted);
    }

    // 2. V=5 / R=6 AES-256 password-protected PDF
    {
        const file_key32: [32]u8 = @splat(0x7B);
        const val_salt = [8]u8{ 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8 };
        const key_salt = [8]u8{ 0xB1, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8 };
        const u_hash = pdf.security.hashR6("secret-r6", &val_salt, &.{});
        const key_hash = pdf.security.hashR6("secret-r6", &key_salt, &.{});
        var u_buf48: [48]u8 = undefined;
        @memcpy(u_buf48[0..32], &u_hash);
        @memcpy(u_buf48[32..40], &val_salt);
        @memcpy(u_buf48[40..48], &key_salt);
        var ue32: [32]u8 = undefined;
        _ = try helpers.aes256CbcEncryptRaw(key_hash, @splat(0), &file_key32, &ue32);

        const plain_stream = "BT /F1 12 Tf 10 50 Td (R6 Unlocked) Tj ET";
        var enc_buf: [128]u8 = undefined;
        const enc_stream = try helpers.aes256CbcEncryptPkcs7(file_key32, @splat(0x33), plain_stream, &enc_buf);

        const o_val: [48]u8 = @splat(0x66);
        var o_hex: [96]u8 = undefined;
        var u_hex: [96]u8 = undefined;
        var ue_hex: [64]u8 = undefined;
        var pdf_buf: [4096]u8 = undefined;
        var b = try builder.Builder.init(&pdf_buf, "2.0");
        try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
        try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 200 200] >>");
        try b.addObject(3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>");
        try b.addStreamObject(4, "", enc_stream);
        var enc_dict: [512]u8 = undefined;
        const ed = try std.fmt.bufPrint(
            &enc_dict,
            "<< /Filter /Standard /V 5 /R 6 /Length 256 /P -4 /O <{s}> /U <{s}> /UE <{s}> /CF << /StdCF << /CFM /AESV3 >> >> /StmF /StdCF /StrF /StdCF >>",
            .{
                try builder.hexEncode(&o_val, &o_hex),
                try builder.hexEncode(&u_buf48, &u_hex),
                try builder.hexEncode(&ue32, &ue_hex),
            },
        );
        try b.addObject(5, ed);
        _ = try b.finishClassicXref(1, "/Encrypt 5 0 R");

        var entries: [32]pdf.XrefEntry = undefined;
        var scratch: [4096]u8 = undefined;
        var content_buf: [1024]u8 = undefined;
        var text_out: [128]u8 = undefined;
        var doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
        try testing.expect(doc.isEncrypted());
        try testing.expect(!doc.isAuthenticated());
        try testing.expectError(pdf.PdfError.InvalidPassword, doc.authenticate("nope"));

        try doc.authenticate("secret-r6");
        try testing.expect(doc.isAuthenticated());
        const pg = try pdf.pages.getPage(&doc, 0, &scratch);
        const extracted = try pdf.extractReflowText(&doc, pg, &text_out, &content_buf, &scratch);
        try testing.expectEqualStrings("R6 Unlocked", extracted);
    }

    // 3. Unencrypted PDF treats authenticate as a no-op
    {
        var pdf_buf: [2048]u8 = undefined;
        var b = try builder.Builder.init(&pdf_buf, "1.7");
        try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
        try b.addObject(2, "<< /Type /Pages /Kids [] /Count 0 >>");
        _ = try b.finishClassicXref(1, "");
        var entries: [16]pdf.XrefEntry = undefined;
        var scratch: [1024]u8 = undefined;
        var doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
        try testing.expect(!doc.isEncrypted());
        try testing.expect(doc.isAuthenticated());
        try doc.authenticate("anything");
    }
}

test "decodeLzwWithScratch reuses caller scratch and enforces minimum size" {
    const lzw_in = [_]u8{ 0x80, 0x10, 0x48, 0x50, 0x28, 0x08 };
    var out: [32]u8 = undefined;
    var tiny: [64]u8 = undefined;
    try testing.expectError(pdf.PdfError.BufferTooSmall, pdf.filters.decodeLzwWithScratch(&lzw_in, true, &out, &tiny));

    var scratch: [pdf.filters.lzw_scratch_min + 128]u8 = undefined;
    // Deliberately pass a 1-byte-offset (unaligned) scratch slice.
    const dec = try pdf.filters.decodeLzwWithScratch(&lzw_in, true, &out, scratch[1..]);
    try testing.expectEqualStrings("ABAB", dec);

    // decodeSingleFilter takes the zero-stack LZW scratch path when scratch is large enough.
    const dec2 = try pdf.filters.decodeSingleFilter("LZWDecode", &lzw_in, null, &out, &scratch);
    try testing.expectEqualStrings("ABAB", dec2);
}

test "large dense xref table loads and resolves with incremental updates" {
    const alloc = testing.allocator;
    const base_count: u32 = 4096;
    const extra_count: u32 = 5;
    const total_unique: usize = base_count + extra_count;

    var pdf_buf = try alloc.alloc(u8, 512 * 1024);
    defer alloc.free(pdf_buf);
    var pos: usize = 0;

    const appendSlice = struct {
        fn run(buf: []u8, p: *usize, s: []const u8) !void {
            if (p.* + s.len > buf.len) return error.BufferTooSmall;
            @memcpy(buf[p.* .. p.* + s.len], s);
            p.* += s.len;
        }
    }.run;
    const appendFmt = struct {
        fn run(buf: []u8, p: *usize, comptime fmt: []const u8, args: anytype) !void {
            const out = try std.fmt.bufPrint(buf[p.*..], fmt, args);
            p.* += out.len;
        }
    }.run;

    var expected_offsets = try alloc.alloc(u64, total_unique);
    defer alloc.free(expected_offsets);
    @memset(expected_offsets, 0);

    try appendSlice(pdf_buf, &pos, "%PDF-1.7\n");

    expected_offsets[1] = pos;
    try appendSlice(pdf_buf, &pos, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    expected_offsets[2] = pos;
    try appendSlice(pdf_buf, &pos, "2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n");

    var i: u32 = 3;
    while (i < base_count) : (i += 1) {
        expected_offsets[i] = pos;
        try appendFmt(pdf_buf, &pos, "{d} 0 obj\n{d}\nendobj\n", .{ i, i + 10_000 });
    }

    const base_xref = pos;
    try appendFmt(pdf_buf, &pos, "xref\n0 {d}\n0000000000 65535 f \n", .{base_count});
    i = 1;
    while (i < base_count) : (i += 1) {
        try appendFmt(pdf_buf, &pos, "{d:0>10} 00000 n \n", .{expected_offsets[i]});
    }
    try appendFmt(
        pdf_buf,
        &pos,
        "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n",
        .{ base_count, base_xref },
    );

    // Incremental update overriding objects 3, 2048, 4095 and adding 4096..4100.
    const override_objs = [_]u32{ 3, 2048, 4095 };
    for (override_objs) |num| {
        expected_offsets[num] = pos;
        try appendFmt(pdf_buf, &pos, "{d} 0 obj\n{d}\nendobj\n", .{ num, num + 900_000 });
    }
    i = base_count;
    while (i < base_count + extra_count) : (i += 1) {
        expected_offsets[i] = pos;
        try appendFmt(pdf_buf, &pos, "{d} 0 obj\n{d}\nendobj\n", .{ i, i + 50_000 });
    }

    const inc_xref = pos;
    try appendFmt(
        pdf_buf,
        &pos,
        "xref\n3 1\n{d:0>10} 00000 n \n2048 1\n{d:0>10} 00000 n \n4095 6\n",
        .{ expected_offsets[3], expected_offsets[2048] },
    );
    i = 4095;
    while (i < base_count + extra_count) : (i += 1) {
        try appendFmt(pdf_buf, &pos, "{d:0>10} 00000 n \n", .{expected_offsets[i]});
    }
    try appendFmt(
        pdf_buf,
        &pos,
        "trailer\n<< /Size {d} /Root 1 0 R /Prev {d} >>\nstartxref\n{d}\n%%EOF\n",
        .{ total_unique, base_xref, inc_xref },
    );

    // Exact-size buffer must succeed even with incremental update overlap rows.
    const entries = try alloc.alloc(pdf.XrefEntry, total_unique);
    defer alloc.free(entries);
    var scratch: [4096]u8 = undefined;

    const doc = try pdf.Document.open(pdf_buf[0..pos], entries, &scratch);
    try testing.expectEqual(total_unique, doc.entry_count);
    try testing.expectEqual(@as(u8, 2), doc.update_count);

    for (0..total_unique) |idx| {
        const num: u32 = @intCast(idx);
        try testing.expectEqual(num, doc.entries[idx].obj_num);
        const found = doc.findEntry(num) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(num, found.obj_num);
        try testing.expectEqual(expected_offsets[idx], found.offset_or_stm);
        if (idx == 0) {
            try testing.expectEqual(pdf.xref.EntryKind.free, found.kind);
        } else {
            try testing.expectEqual(pdf.xref.EntryKind.in_use, found.kind);
        }
    }

    try testing.expect(doc.findEntry(@intCast(total_unique)) == null);
    try testing.expect(doc.findEntry(999_999) == null);
    try testing.expect(doc.findEntry(std.math.maxInt(u32)) == null);

    // Verify resolved values for overridden, untouched, and newly added objects.
    const v3 = try doc.resolve(.{ .ref = .{ .num = 3, .gen = 0 } }, &scratch);
    try testing.expectEqual(@as(?i64, 900_003), v3.asInt());
    const v2048 = try doc.resolve(.{ .ref = .{ .num = 2048, .gen = 0 } }, &scratch);
    try testing.expectEqual(@as(?i64, 902_048), v2048.asInt());
    const v4095 = try doc.resolve(.{ .ref = .{ .num = 4095, .gen = 0 } }, &scratch);
    try testing.expectEqual(@as(?i64, 904_095), v4095.asInt());
    const v1000 = try doc.resolve(.{ .ref = .{ .num = 1000, .gen = 0 } }, &scratch);
    try testing.expectEqual(@as(?i64, 11_000), v1000.asInt());
    const v4100 = try doc.resolve(.{ .ref = .{ .num = 4100, .gen = 0 } }, &scratch);
    try testing.expectEqual(@as(?i64, 54_100), v4100.asInt());
}

test "sparse scrambled xref subsections, duplicates, and capacity edge cases" {
    const alloc = testing.allocator;
    const sparse_count: usize = 2048;

    var pdf_buf = try alloc.alloc(u8, 512 * 1024);
    defer alloc.free(pdf_buf);
    var pos: usize = 0;

    const appendSlice = struct {
        fn run(buf: []u8, p: *usize, s: []const u8) !void {
            if (p.* + s.len > buf.len) return error.BufferTooSmall;
            @memcpy(buf[p.* .. p.* + s.len], s);
            p.* += s.len;
        }
    }.run;
    const appendFmt = struct {
        fn run(buf: []u8, p: *usize, comptime fmt: []const u8, args: anytype) !void {
            const out = try std.fmt.bufPrint(buf[p.*..], fmt, args);
            p.* += out.len;
        }
    }.run;

    // Build sparse object numbers (root = 10, pages = 20, plus 2048 sparse objects
    // at 1000 + k*3, plus high sentinel 1_000_000) so direct-index misses and
    // binary search + in-place merge/compaction are thoroughly exercised.
    const unique_count: usize = 2 + sparse_count + 1;
    var obj_nums = try alloc.alloc(u32, unique_count);
    defer alloc.free(obj_nums);
    var obj_offs = try alloc.alloc(u64, unique_count);
    defer alloc.free(obj_offs);

    try appendSlice(pdf_buf, &pos, "%PDF-1.7\n");

    obj_nums[0] = 10;
    obj_offs[0] = pos;
    try appendSlice(pdf_buf, &pos, "10 0 obj\n<< /Type /Catalog /Pages 20 0 R >>\nendobj\n");

    obj_nums[1] = 20;
    obj_offs[1] = pos;
    try appendSlice(pdf_buf, &pos, "20 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n");

    for (0..sparse_count) |k| {
        const num: u32 = 1000 + @as(u32, @intCast(k)) * 3;
        obj_nums[2 + k] = num;
        obj_offs[2 + k] = pos;
        try appendFmt(pdf_buf, &pos, "{d} 0 obj\n{d}\nendobj\n", .{ num, num });
    }

    obj_nums[unique_count - 1] = 1_000_000;
    obj_offs[unique_count - 1] = pos;
    try appendSlice(pdf_buf, &pos, "1000000 0 obj\n777\nendobj\n");

    // Older /Prev section: holds the first half of objects (plus stale offsets for 10 & 1_000_000).
    const prev_xref = pos;
    try appendSlice(pdf_buf, &pos, "xref\n");
    try appendSlice(pdf_buf, &pos, "10 1\n0000000001 00000 n \n");
    try appendSlice(pdf_buf, &pos, "1000000 1\n0000000002 00000 n \n");
    // Repeat an entry from the older section before finishing so mid-section
    // compaction runs while sorted_count > 0 and frees slots for remaining unique entries.
    var idx: usize = sparse_count / 2;
    while (idx > 0) {
        idx -= 1;
        try appendFmt(pdf_buf, &pos, "{d} 1\n{d:0>10} 00000 n \n", .{ obj_nums[2 + idx], obj_offs[2 + idx] });
        if (idx == sparse_count / 4) {
            try appendFmt(pdf_buf, &pos, "{d} 1\n0000000555 00000 n \n", .{obj_nums[2 + sparse_count / 2 - 1]});
            try appendFmt(pdf_buf, &pos, "{d} 1\n0000000666 00000 n \n", .{obj_nums[2 + sparse_count / 2 - 2]});
        }
    }
    try appendFmt(
        pdf_buf,
        &pos,
        "trailer\n<< /Size 1000001 /Root 10 0 R >>\nstartxref\n{d}\n%%EOF\n",
        .{prev_xref},
    );

    // Newer section: emits high sentinel, root/pages, second half in descending order,
    // plus intra-section duplicate entries with bogus offsets (must NOT overwrite first-seen
    // and must NOT overflow exact-size buffer).
    const main_xref = pos;
    try appendSlice(pdf_buf, &pos, "xref\n");
    try appendFmt(pdf_buf, &pos, "1000000 1\n{d:0>10} 00000 n \n", .{obj_offs[unique_count - 1]});
    try appendFmt(pdf_buf, &pos, "20 1\n{d:0>10} 00000 n \n", .{obj_offs[1]});
    try appendFmt(pdf_buf, &pos, "10 1\n{d:0>10} 00000 n \n", .{obj_offs[0]});
    // Intra-section duplicates with bogus offsets right after first definitions.
    try appendSlice(pdf_buf, &pos, "1000000 1\n0000000999 00000 n \n");
    try appendSlice(pdf_buf, &pos, "10 1\n0000000888 00000 n \n");
    idx = sparse_count;
    while (idx > sparse_count / 2) {
        idx -= 1;
        try appendFmt(pdf_buf, &pos, "{d} 1\n{d:0>10} 00000 n \n", .{ obj_nums[2 + idx], obj_offs[2 + idx] });
    }
    // Trailing duplicate after full unique set to test exact-capacity compaction.
    try appendFmt(pdf_buf, &pos, "{d} 1\n0000000777 00000 n \n", .{obj_nums[2 + sparse_count - 1]});
    try appendFmt(
        pdf_buf,
        &pos,
        "trailer\n<< /Size 1000001 /Root 10 0 R /Prev {d} >>\nstartxref\n{d}\n%%EOF\n",
        .{ prev_xref, main_xref },
    );

    const exact_entries = try alloc.alloc(pdf.XrefEntry, unique_count);
    defer alloc.free(exact_entries);
    var scratch: [4096]u8 = undefined;

    const doc = try pdf.Document.open(pdf_buf[0..pos], exact_entries, &scratch);
    try testing.expectEqual(unique_count, doc.entry_count);

    for (1..doc.entry_count) |k| {
        try testing.expect(doc.entries[k - 1].obj_num < doc.entries[k].obj_num);
    }
    for (0..unique_count) |k| {
        const found = doc.findEntry(obj_nums[k]) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(obj_offs[k], found.offset_or_stm);
    }

    // Gaps and out-of-range object numbers must return null.
    try testing.expect(doc.findEntry(0) == null);
    try testing.expect(doc.findEntry(1) == null);
    try testing.expect(doc.findEntry(1001) == null);
    try testing.expect(doc.findEntry(1002) == null);
    try testing.expect(doc.findEntry(999_999) == null);
    try testing.expect(doc.findEntry(1_000_001) == null);

    const high_val = try doc.resolve(.{ .ref = .{ .num = 1_000_000, .gen = 0 } }, &scratch);
    try testing.expectEqual(@as(?i64, 777), high_val.asInt());

    // One-too-small and zero-length buffers must fail with LimitExceeded.
    try testing.expectError(pdf.PdfError.LimitExceeded, pdf.Document.open(pdf_buf[0..pos], exact_entries[0 .. unique_count - 1], &scratch));
    try testing.expectError(pdf.PdfError.LimitExceeded, pdf.Document.open(pdf_buf[0..pos], exact_entries[0..0], &scratch));
}

test "non-ascending XRef stream Index subsections sort and keep first-seen" {
    var pdf_buf: [8192]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "2.0");

    try b.addObject(1, "<< /Type /Catalog /Pages 10 0 R >>");
    try b.addObject(10, "<< /Type /Pages /Kids [] /Count 0 >>");
    try b.addObject(11, "111");
    try b.addObject(20, "2020");
    try b.addObject(21, "2121");

    // /Index [20 2 10 2 0 2 20 1]: 7 rows total, 6 unique entries (obj 20 repeated).
    const xref_off = b.pos;
    const rows = [_][4]u8{
        .{ 1, @truncate(b.offsets[20] >> 8), @truncate(b.offsets[20]), 0 }, // obj 20 (first)
        .{ 1, @truncate(b.offsets[21] >> 8), @truncate(b.offsets[21]), 0 }, // obj 21
        .{ 1, @truncate(b.offsets[10] >> 8), @truncate(b.offsets[10]), 0 }, // obj 10
        .{ 1, @truncate(b.offsets[11] >> 8), @truncate(b.offsets[11]), 0 }, // obj 11
        .{ 0, 0, 0, 255 }, // obj 0 free
        .{ 1, @truncate(b.offsets[1] >> 8), @truncate(b.offsets[1]), 0 }, // obj 1
        .{ 1, 0, 99, 0 }, // obj 20 duplicate with bogus offset (must be ignored)
    };
    const raw_bytes = std.mem.asBytes(&rows);
    var xref_zlib: [256]u8 = undefined;
    const xref_comp = try helpers.zlibCompressStored(raw_bytes, &xref_zlib);

    try b.addStreamObject(
        30,
        "/Type /XRef /Size 31 /Root 1 0 R /W [1 2 1] /Index [20 2 10 2 0 2 20 1] /Filter /FlateDecode",
        xref_comp,
    );
    try b.writeFmt("startxref\n{d}\n%%EOF\n", .{xref_off});

    // Exact-size 6-entry buffer for 6 unique objects across 7 stream rows.
    var entries: [6]pdf.XrefEntry = undefined;
    var scratch: [4096]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    try testing.expectEqual(@as(usize, 6), doc.entry_count);

    const expected_nums = [_]u32{ 0, 1, 10, 11, 20, 21 };
    for (expected_nums, 0..) |num, k| {
        try testing.expectEqual(num, doc.entries[k].obj_num);
        try testing.expect(doc.findEntry(num) != null);
    }
    const e20 = doc.findEntry(20) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, b.offsets[20]), e20.offset_or_stm);
    const v20 = try doc.resolve(.{ .ref = .{ .num = 20, .gen = 0 } }, &scratch);
    try testing.expectEqual(@as(?i64, 2020), v20.asInt());
    try testing.expect(doc.findEntry(2) == null);
    try testing.expect(doc.findEntry(19) == null);
    try testing.expect(doc.findEntry(22) == null);
}

test "Value.asF32 rejects finite f64 overflowing f32, Matrix.invert guards NaN, streaming nameEql >128B" {
    const huge = pdf.lexer.Value{ .real = 1.0e100 };
    try testing.expectEqual(@as(?f32, null), huge.asF32());

    const nan_m = pdf.Matrix{ .a = std.math.nan(f32), .d = 1.0 };
    try testing.expect(nan_m.invert() == null);
    const inf_m = pdf.Matrix{ .a = std.math.inf(f32), .d = 1.0 };
    try testing.expect(inf_m.invert() == null);

    const nan_rect = pdf.Rect{ .x0 = std.math.nan(f32), .y0 = 0, .x1 = 10, .y1 = 10 };
    try testing.expect(nan_rect.isEmpty());

    // Escaped name longer than 128 bytes must compare accurately without buffer cap.
    const mid_b: [140]u8 = @splat('B');
    var long_raw_buf: [146]u8 = undefined;
    @memcpy(long_raw_buf[0..3], "#41");
    @memcpy(long_raw_buf[3..143], &mid_b);
    @memcpy(long_raw_buf[143..146], "#43");
    var long_exp_buf: [142]u8 = undefined;
    long_exp_buf[0] = 'A';
    @memcpy(long_exp_buf[1..141], &mid_b);
    long_exp_buf[141] = 'C';
    try testing.expect(pdf.lexer.nameEql(&long_raw_buf, &long_exp_buf));
    long_exp_buf[141] = 'D';
    try testing.expect(!pdf.lexer.nameEql(&long_raw_buf, &long_exp_buf));
}

test "hybrid XRefStm precedence, unknown xref type shadowing, and header_offset" {
    // 1. Hybrid-reference PDF: /XRefStm entry for obj 4 takes precedence over classic xref entry.
    {
        var pdf_buf: [8192]u8 = undefined;
        var b = try builder.Builder.init(&pdf_buf, "1.7");
        try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
        try b.addObject(2, "<< /Type /Pages /Kids [] /Count 0 >>");
        try b.addObject(3, "111");
        try b.addObject(4, "222");
        const real_obj4_off = b.pos;
        try b.write("4 0 obj\n999\nendobj\n");

        const xstm_off = b.pos;
        const rows = [_][4]u8{
            .{ 1, @truncate(real_obj4_off >> 8), @truncate(real_obj4_off), 0 }, // obj 4 -> 999
        };
        try b.addStreamObject(
            5,
            "/Type /XRef /Size 6 /W [1 2 1] /Index [4 1]",
            std.mem.asBytes(&rows),
        );

        const xref_pos = b.pos;
        try b.writeFmt(
            "xref\n0 5\n0000000000 65535 f \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n",
            .{ b.offsets[1], b.offsets[2], b.offsets[3], b.offsets[4] },
        );
        try b.writeFmt(
            "trailer\n<< /Size 6 /Root 1 0 R /XRefStm {d} >>\nstartxref\n{d}\n%%EOF\n",
            .{ xstm_off, xref_pos },
        );

        var entries: [32]pdf.XrefEntry = undefined;
        var scratch: [4096]u8 = undefined;
        const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
        const v4 = try doc.resolve(.{ .ref = .{ .num = 4, .gen = 0 } }, &scratch);
        try testing.expectEqual(@as(?i64, 999), v4.asInt());
    }

    // 2. Unknown XRef stream entry type (f1=3) must shadow older /Prev entry as .free (null).
    {
        var pdf_buf: [8192]u8 = undefined;
        var b = try builder.Builder.init(&pdf_buf, "2.0");
        try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
        try b.addObject(2, "<< /Type /Pages /Kids [] /Count 0 >>");
        try b.addObject(3, "42");
        const prev_xref = try b.finishClassicXref(1, "");

        const xstm_off = b.pos;
        const rows = [_][4]u8{
            .{ 3, 0, 0, 0 }, // unknown type 3 for obj 3 -> shadows obj 3 as free/null
        };
        var extra: [128]u8 = undefined;
        const ed = try std.fmt.bufPrint(&extra, "/Type /XRef /Size 5 /Root 1 0 R /W [1 2 1] /Index [3 1] /Prev {d}", .{prev_xref});
        try b.addStreamObject(4, ed, std.mem.asBytes(&rows));
        try b.writeFmt("startxref\n{d}\n%%EOF\n", .{xstm_off});

        var entries: [32]pdf.XrefEntry = undefined;
        var scratch: [4096]u8 = undefined;
        const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
        const v3 = try doc.resolve(.{ .ref = .{ .num = 3, .gen = 0 } }, &scratch);
        try testing.expect(v3 == .null_val);
    }

    // 3. Junk prefix before %PDF-1.7: offsets relative to %PDF- resolve via header_offset.
    {
        var inner_buf: [2048]u8 = undefined;
        var b = try builder.Builder.init(&inner_buf, "1.7");
        try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
        try b.addObject(2, "<< /Type /Pages /Kids [] /Count 0 >>");
        try b.addObject(3, "777");
        _ = try b.finishClassicXref(1, "");

        var prefixed: [2100]u8 = undefined;
        const prefix = "GARBAGE-PREFIX-1234";
        @memcpy(prefixed[0..prefix.len], prefix);
        @memcpy(prefixed[prefix.len .. prefix.len + b.bytes().len], b.bytes());

        var entries: [16]pdf.XrefEntry = undefined;
        var scratch: [1024]u8 = undefined;
        const doc = try pdf.Document.open(prefixed[0 .. prefix.len + b.bytes().len], &entries, &scratch);
        try testing.expectEqual(prefix.len, doc.header_offset);
        const v3 = try doc.resolve(.{ .ref = .{ .num = 3, .gen = 0 } }, &scratch);
        try testing.expectEqual(@as(?i64, 777), v3.asInt());
    }
}

test "indirect /Length, /Filter, /DecodeParms and rejection of nested ObjStm or compressed /Encrypt" {
    // 1. Indirect /Length (stream containing literal "endstream" bytes!), indirect /Filter and /DecodeParms.
    {
        const payload = "prefix endstream suffix";
        var comp_buf: [128]u8 = undefined;
        const comp = try helpers.zlibCompressStored(payload, &comp_buf);

        var pdf_buf: [4096]u8 = undefined;
        var b = try builder.Builder.init(&pdf_buf, "1.7");
        try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
        try b.addObject(2, "<< /Type /Pages /Kids [] /Count 0 >>");
        try b.addObject(3, try std.fmt.bufPrint(&comp_buf, "{d}", .{comp.len})); // indirect /Length
        // Recompute comp since we reused comp_buf
        const comp2 = try helpers.zlibCompressStored(payload, &comp_buf);
        try b.addObject(4, "/FlateDecode");
        try b.addObject(5, "<< /Predictor 1 >>");
        b.offsets[6] = b.pos;
        if (6 > b.max_obj) b.max_obj = 6;
        try b.write("6 0 obj\n<< /Length 3 0 R /Filter 4 0 R /DecodeParms 5 0 R >>\nstream\n");
        try b.write(comp2);
        try b.write("\nendstream\nendobj\n");
        // Also test raw stream containing "endstream" with indirect /Length
        var len7_buf: [32]u8 = undefined;
        try b.addObject(7, try std.fmt.bufPrint(&len7_buf, "{d}", .{payload.len}));
        b.offsets[8] = b.pos;
        if (8 > b.max_obj) b.max_obj = 8;
        try b.write("8 0 obj\n<< /Length 7 0 R >>\nstream\n");
        try b.write(payload);
        try b.write("\nendstream\nendobj\n");
        _ = try b.finishClassicXref(1, "");

        var entries: [32]pdf.XrefEntry = undefined;
        var scratch: [4096]u8 = undefined;
        var out: [256]u8 = undefined;
        const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);

        const s6 = try doc.resolve(.{ .ref = .{ .num = 6, .gen = 0 } }, &scratch);
        const dec6 = try doc.decodeStreamBytes(s6.stream, 6, 0, &out, &scratch);
        try testing.expectEqualStrings(payload, dec6);

        const s8 = try doc.resolve(.{ .ref = .{ .num = 8, .gen = 0 } }, &scratch);
        try testing.expectEqualStrings(payload, s8.stream.raw_data);
    }

    // 2. Compressed /Encrypt must be rejected at open time (ISO 32000 §7.5.7).
    {
        var pdf_buf: [4096]u8 = undefined;
        var b = try builder.Builder.init(&pdf_buf, "2.0");
        try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
        try b.addObject(2, "<< /Type /Pages /Kids [] /Count 0 >>");
        const objstm_raw = "3 0 << /Filter /Standard /V 1 /R 2 >>";
        try b.addStreamObject(4, "/Type /ObjStm /N 1 /First 4", objstm_raw);
        const xref_off = b.pos;
        const rows = [_][4]u8{
            .{ 0, 0, 0, 255 },
            .{ 1, @truncate(b.offsets[1] >> 8), @truncate(b.offsets[1]), 0 },
            .{ 1, @truncate(b.offsets[2] >> 8), @truncate(b.offsets[2]), 0 },
            .{ 2, 0, 4, 0 }, // obj 3 (/Encrypt) compressed in ObjStm 4
            .{ 1, @truncate(b.offsets[4] >> 8), @truncate(b.offsets[4]), 0 },
        };
        try b.addStreamObject(5, "/Type /XRef /Size 5 /Root 1 0 R /Encrypt 3 0 R /W [1 2 1]", std.mem.asBytes(&rows));
        try b.writeFmt("startxref\n{d}\n%%EOF\n", .{xref_off});

        var entries: [32]pdf.XrefEntry = undefined;
        var scratch: [4096]u8 = undefined;
        try testing.expectError(pdf.PdfError.UnsupportedEncryption, pdf.Document.open(b.bytes(), &entries, &scratch));
    }

    // 3. Nested ObjStm (compressed object pointing to another compressed entry) must fail cleanly.
    {
        var pdf_buf: [4096]u8 = undefined;
        var b = try builder.Builder.init(&pdf_buf, "2.0");
        try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
        try b.addObject(2, "<< /Type /Pages /Kids [] /Count 0 >>");
        try b.addStreamObject(3, "/Type /ObjStm /N 1 /First 4", "4 0 123");
        const xref_off = b.pos;
        const rows = [_][4]u8{
            .{ 0, 0, 0, 255 },
            .{ 1, @truncate(b.offsets[1] >> 8), @truncate(b.offsets[1]), 0 },
            .{ 1, @truncate(b.offsets[2] >> 8), @truncate(b.offsets[2]), 0 },
            .{ 1, @truncate(b.offsets[3] >> 8), @truncate(b.offsets[3]), 0 },
            .{ 2, 0, 3, 0 }, // obj 4 compressed in ObjStm 3
            .{ 2, 0, 4, 0 }, // obj 5 claims compressed inside compressed obj 4!
        };
        try b.addStreamObject(6, "/Type /XRef /Size 6 /Root 1 0 R /W [1 2 1]", std.mem.asBytes(&rows));
        try b.writeFmt("startxref\n{d}\n%%EOF\n", .{xref_off});

        var entries: [32]pdf.XrefEntry = undefined;
        var scratch: [4096]u8 = undefined;
        const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
        try testing.expectError(pdf.PdfError.InvalidXref, doc.resolve(.{ .ref = .{ .num = 5, .gen = 0 } }, &scratch));
    }
}

test "security: EncryptMetadata=false, default Identity StmF/StrF, 0B AES, >512B strings, and ObjStm strings" {
    const file_id = "METAID0123456789";
    const o_val: [32]u8 = @splat(0x77);
    const p_val: i32 = -4;

    // 1. V=4/R=4 with EncryptMetadata=false and omitted StmF/StrF (defaults to Identity/none).
    var key16: [16]u8 = undefined;
    pdf.security.deriveFileKeyR2to4("", &o_val, p_val, file_id, 4, 16, false, &key16);
    var md5 = std.crypto.hash.Md5.init(.{});
    md5.update(&pdf.security.pdf_padding);
    md5.update(file_id);
    var u_val: [32]u8 = @splat(0);
    md5.final(u_val[0..16]);
    for (0..20) |round| {
        var rk: [16]u8 = undefined;
        for (0..16) |i| rk[i] = key16[i] ^ @as(u8, @intCast(round));
        var next: [16]u8 = undefined;
        pdf.security.rc4Apply(&rk, u_val[0..16], &next);
        @memcpy(u_val[0..16], &next);
    }

    var o_hex: [64]u8 = undefined;
    var u_hex: [64]u8 = undefined;
    var dict_buf: [512]u8 = undefined;
    const dict_default_id = try std.fmt.bufPrint(
        &dict_buf,
        "/Filter /Standard /V 4 /R 4 /Length 128 /P -4 /EncryptMetadata false /O <{s}> /U <{s}>",
        .{ try builder.hexEncode(&o_val, &o_hex), try builder.hexEncode(&u_val, &u_hex) },
    );
    var sec_id = try pdf.security.SecurityHandler.parseEncryptDict(dict_default_id, file_id);
    try testing.expectEqual(pdf.security.Cipher.none, sec_id.params.stm_cipher);
    try testing.expectEqual(pdf.security.Cipher.none, sec_id.params.str_cipher);
    try sec_id.authenticateUser("");

    // 2. End-to-end AES-128 with EncryptMetadata=false leaves XMP /Metadata stream plaintext,
    //    decrypts >512B strings, and handles 0-byte AES payloads.
    var pdf_buf: [8192]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R /Metadata 4 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
    try b.addObject(3, "<< /Type /Page /Parent 2 0 R >>");
    const plain_xmp = "<x:xmpmeta><dc:title><rdf:Alt><rdf:li>Plaintext XMP</rdf:li></rdf:Alt></dc:title></x:xmpmeta>";
    try b.addStreamObject(4, "/Type /Metadata /Subtype /XML", plain_xmp);

    const enc_dict = try std.fmt.bufPrint(
        &dict_buf,
        "<< /Filter /Standard /V 4 /R 4 /Length 128 /P -4 /EncryptMetadata false /O <{s}> /U <{s}> /CF << /StdCF << /CFM /AESV2 >> >> /StmF /StdCF /StrF /StdCF >>",
        .{ try builder.hexEncode(&o_val, &o_hex), try builder.hexEncode(&u_val, &u_hex) },
    );
    try b.addObject(5, enc_dict);
    var id_hex: [32]u8 = undefined;
    var tr_extra: [128]u8 = undefined;
    const te = try std.fmt.bufPrint(
        &tr_extra,
        "/Encrypt 5 0 R /ID [<{s}> <{s}>]",
        .{ try builder.hexEncode(file_id, &id_hex), try builder.hexEncode(file_id, &id_hex) },
    );
    _ = try b.finishClassicXref(1, te);

    var entries: [32]pdf.XrefEntry = undefined;
    var scratch: [4096]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    try testing.expect(doc.isAuthenticated());
    const meta = try pdf.pages.extractMetadata(&doc, &scratch);
    try testing.expectEqualStrings("Plaintext XMP", meta.title.slice());

    // 0-byte AES stream/string returns empty slice cleanly.
    var empty_out: [16]u8 = undefined;
    const dec_empty = try doc.sec.?.decryptString(7, 0, &.{}, &empty_out);
    try testing.expectEqual(@as(usize, 0), dec_empty.len);

    // >512B encrypted string decrypts cleanly in-place via decodeStringBytes.
    const long_plain: [600]u8 = @splat('Q');
    var obj_key: [16]u8 = undefined;
    _ = pdf.security.deriveObjectKey(&key16, 9, 0, true, &obj_key);
    var ct_long: [700]u8 = undefined;
    const ct = try helpers.aes128CbcEncryptPkcs7(obj_key, @splat(9), &long_plain, &ct_long);
    var hex_ct: [1400]u8 = undefined;
    const hex_s = try builder.hexEncode(ct, &hex_ct);
    var out_long: [700]u8 = undefined;
    const dec_long = try doc.decodeStringBytes(.{ .kind = .hex, .raw = hex_s }, 9, 0, &out_long);
    try testing.expectEqualSlices(u8, &long_plain, dec_long);
}

test "flate rejects FDICT, bad zlib headers, and corrupted Adler-32 trailers" {
    var out: [64]u8 = undefined;
    // Valid stored zlib then corrupt Adler-32 trailer byte
    var zbuf: [64]u8 = undefined;
    const valid_z = try helpers.zlibCompressStored("checksum test", &zbuf);
    var bad_z: [64]u8 = undefined;
    @memcpy(bad_z[0..valid_z.len], valid_z);
    bad_z[valid_z.len - 1] ^= 0x01;
    try testing.expectError(pdf.PdfError.CorruptStream, pdf.flate.inflateZlib(bad_z[0..valid_z.len], &out));

    // Preset dictionary flag (FDICT = 0x20): CMF=0x78, FLG=0xBB ((0x78*256 + 0xBB) % 31 == 0)
    const fdict_z = [_]u8{ 0x78, 0xBB, 0x00, 0x00, 0x00, 0x01, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01 };
    try testing.expectError(pdf.PdfError.UnsupportedFilter, pdf.flate.inflateZlib(&fdict_z, &out));

    // Bad zlib header must not blindly fall back to raw deflate.
    const raw_deflate_only = [_]u8{ 0x01, 0x02, 0x00, 0xFD, 0xFF, 'O', 'K' };
    try testing.expectError(pdf.PdfError.CorruptStream, pdf.flate.inflateZlib(&raw_deflate_only, &out));
    try testing.expectEqualStrings("OK", try pdf.flate.inflateRaw(&raw_deflate_only, &out));
}

test "LZWDecode enforces scratch bound in decodeSingleFilter and TIFF Predictor 2 supports 16/4 bpc" {
    const lzw_in = [_]u8{ 0x80, 0x10, 0x48, 0x50, 0x28, 0x08 };
    var out: [32]u8 = undefined;
    var tiny_scratch: [64]u8 = undefined;
    try testing.expectError(
        pdf.PdfError.BufferTooSmall,
        pdf.filters.decodeSingleFilter("LZWDecode", &lzw_in, null, &out, &tiny_scratch),
    );

    // TIFF Predictor 2, 16-bpc, 1 color, 3 columns: diffs [0x0100, 0x0010, 0x0020] -> [0x0100, 0x0110, 0x0130]
    const tiff16 = [_]u8{ 0x01, 0x00, 0x00, 0x10, 0x00, 0x20 };
    const dec16 = try pdf.filters.applyPredictor(&tiff16, .{ .predictor = 2, .colors = 1, .bits_per_component = 16, .columns = 3 }, &out);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x00, 0x01, 0x10, 0x01, 0x30 }, dec16);

    // TIFF Predictor 2, 4-bpc, 1 color, 4 columns: nibbles [2, 3, 4, 5] -> [2, 5, 9, 14] = 0x25, 0x9E
    const tiff4 = [_]u8{ 0x23, 0x45 };
    const dec4 = try pdf.filters.applyPredictor(&tiff4, .{ .predictor = 2, .colors = 1, .bits_per_component = 4, .columns = 4 }, &out);
    try testing.expectEqualSlices(u8, &.{ 0x25, 0x9E }, dec4);

    // Invalid PNG filter byte at trailing single-byte row must be rejected.
    try testing.expectError(
        pdf.PdfError.CorruptStream,
        pdf.filters.applyPredictor(&.{9}, .{ .predictor = 15, .columns = 3 }, &out),
    );
}

test "CCITT non-destructive skipEol, backward 2D rejection, 24-bit EOFB, and tiny buffer check" {
    var out: [32]u8 = undefined;

    // rows==0 with out.len < stride returns BufferTooSmall.
    var zero_out: [0]u8 = .{};
    try testing.expectError(
        pdf.PdfError.BufferTooSmall,
        pdf.ccitt.decode(&.{ 0x76, 0xE0 }, .{ .k = 0, .columns = 8, .rows = 0 }, &zero_out),
    );

    // Group 3 1D with end_of_line=true but no leading EOL must NOT consume leading zero bits of white run!
    // 2 white (0111) + 4 black (011) + 2 white (0111) -> 0x76, 0xE0
    const g3_no_eol = try pdf.ccitt.decode(
        &.{ 0x76, 0xE0 },
        .{ .k = 0, .end_of_line = true, .columns = 8, .rows = 1, .black_is_1 = true },
        &out,
    );
    try testing.expectEqualSlices(u8, &.{0b00111100}, g3_no_eol);

    // Group 4 with explicit 24-bit EOFB (0x001001) after 1 row stops cleanly when rows==0.
    // Row 0: H(001) + 2W(0111) + 4B(011) + V0(1) = 00101110 111 (11 bits)
    // Followed by 24-bit EOFB: 000000000001 000000000001
    // Bits: 00101110 11100000 00000010 00000000 00100000 -> 0x2E, 0xE0, 0x02, 0x00, 0x20
    const g4_eofb = [_]u8{ 0x2E, 0xE0, 0x02, 0x00, 0x20 };
    const dec_eofb = try pdf.ccitt.decode(&g4_eofb, .{ .k = -1, .columns = 8, .rows = 0, .black_is_1 = true }, &out);
    try testing.expectEqualSlices(u8, &.{0b00111100}, dec_eofb);

    // Group 4 backward vertical mode: row 0 = 2W+4B+2W; row 1 puts a0 at 2 via V0 (1), then VL3 (0000010)
    // where b1=6 -> target=3 (>2 ok), wait: make ref have black at col 2..3 (1px), a0=2 -> b1=3, VL3 -> target=0 <= a0=2!
    // Row 0: H(001) + 2W(0111) + 1B(010) + V0(1) -> 001_0111_0 10_1_...
    // Row 1: V0(1 -> a0=2, cur=black, b1=3), then VL3(0000010 -> target=3-3=0 <= a0=2 -> CorruptStream!)
    // Bits: 00101110 101_1_0000 010_00000 -> 0x2E, 0xB0, 0x40
    const g4_back = [_]u8{ 0x2E, 0xB0, 0x40 };
    try testing.expectError(
        pdf.PdfError.CorruptStream,
        pdf.ccitt.decode(&g4_back, .{ .k = -1, .columns = 8, .rows = 2, .black_is_1 = true }, &out),
    );
}

test "DCT rejects truncated scan, duplicate component IDs, and handles Adobe APP14 RGB transform" {
    var out: [512]u8 = undefined;

    // 1. Truncated entropy scan (0 bytes after SOS) must fail with CorruptStream instead of silently zero-filling.
    var jpg_buf: [512]u8 = undefined;
    const valid_jpg = try builder.buildMinimalGrayJpeg(&jpg_buf);
    // Strip the final 3 bytes (scan byte 0x00 + EOI 0xFF 0xD9)
    try testing.expectError(pdf.PdfError.CorruptStream, pdf.dct.decodeBaseline(valid_jpg[0 .. valid_jpg.len - 3], &out));

    // 2. Duplicate component IDs in SOF0 must be rejected.
    const q: [64]u8 = @splat(16);
    const dup_sof0 = [_]u8{
        0xFF, 0xD8,
        0xFF, 0xDB,
        0x00, 0x43,
        0x00,
    } ++ q ++ [_]u8{
        // SOF0 8x8 3 comps all with id=1!
        0xFF, 0xC0, 0x00, 0x11, 0x08, 0x00, 0x08, 0x00, 0x08, 0x03,
        0x01, 0x11, 0x00, 0x01, 0x11, 0x00, 0x01, 0x11, 0x00, 0xFF,
        0xD9,
    };
    try testing.expectError(pdf.PdfError.InvalidImage, pdf.dct.decodeBaseline(&dup_sof0, &out));

    // 3. 3-component JPEG with Adobe APP14 ColorTransform=0 (direct RGB) and reversed SOS order (3,2,1).
    const rgb_jpg = [_]u8{
        0xFF, 0xD8,
        // APP14 "Adobe" + version/flags + transform=0 (RGB)
        0xFF, 0xEE,
        0x00, 0x0E,
        'A',  'd',
        'o',  'b',
        'e',  0x00,
        0x64, 0x00,
        0x00, 0x00,
        0x00, 0x00,
        0xFF, 0xDB,
        0x00, 0x43,
        0x00,
    } ++ q ++ [_]u8{
        // SOF0 8x8 3 comps: ids 1, 2, 3
        0xFF, 0xC0, 0x00, 0x11, 0x08, 0x00, 0x08, 0x00, 0x08, 0x03,
        0x01, 0x11, 0x00, 0x02, 0x11, 0x00, 0x03, 0x11, 0x00,
        // DHT DC0: 1-bit '0' -> cat 0, 2-bit '10' -> cat 1
        0xFF,
        0xC4, 0x00, 0x15, 0x00, 1,    1,    0,    0,    0,    0,
        0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
        0x00, 0x01,
        // DHT AC0: 1-bit '0' -> EOB
        0xFF, 0xC4, 0x00, 0x14, 0x10, 1,    0,    0,
        0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
        0,    0,    0,    0x00,
        // SOS in reverse order: comp 3, comp 2, comp 1
        0xFF, 0xDA, 0x00, 0x0C, 0x03, 0x03,
        0x00, 0x02, 0x00, 0x01, 0x00, 0x00, 0x3F, 0x00,
        // Comp 3 (B): DC cat=0 ('0'), AC EOB ('0') -> 128
        // Comp 2 (G): DC cat=0 ('0'), AC EOB ('0') -> 128
        // Comp 1 (R): DC cat=1 ('10') + bit '1' (+1 * 16 -> +2 in IDCT -> 130), AC EOB ('0')
        // Bits: 0 0 0 0 10 1 0 = 0x0A
        0x0A, 0xFF,
        0xD9,
    };
    const res = try pdf.dct.decodeBaseline(&rgb_jpg, &out);
    try testing.expectEqual(@as(u8, 3), res.info.components);
    // Direct RGB: R=130 (from comp 1 decoded 3rd in SOS!), G=128, B=128
    try testing.expectEqual(@as(u8, 130), res.bytes[0]);
    try testing.expectEqual(@as(u8, 128), res.bytes[1]);
    try testing.expectEqual(@as(u8, 128), res.bytes[2]);
}

test "loadClassicXref rejects truncated 1M count immediately without CPU amplification" {
    const hostile = "%PDF-1.7\nxref\n0 1000000\nstartxref\n9\n%%EOF\n";
    var entries: [16]pdf.XrefEntry = undefined;
    var scratch: [1024]u8 = undefined;
    try testing.expectError(pdf.PdfError.InvalidXref, pdf.Document.open(hostile, &entries, &scratch));
}

test "ObjStm self-referential /Filter propagates recursion depth and returns CycleDetected" {
    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.7");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [] /Count 0 >>");
    // ObjStm (obj 3) declares /Filter 4 0 R, while obj 4 is compressed inside ObjStm 3!
    try b.addStreamObject(3, "/Type /ObjStm /N 1 /First 4 /Filter 4 0 R", "4 0 /FlateDecode");

    // Build XRef stream marking obj 4 as compressed inside obj 3 index 0.
    const xref_off = b.pos;
    var xrows: [5 * 6]u8 = @splat(0);
    // Entry 0: free
    xrows[0] = 0;
    // Entries 1..3: in-use
    for (1..4) |num| {
        xrows[num * 6 + 0] = 1;
        std.mem.writeInt(u32, xrows[num * 6 + 1 ..][0..4], @intCast(b.offsets[num]), .big);
    }
    // Entry 4: compressed in obj 3, index 0
    xrows[4 * 6 + 0] = 2;
    std.mem.writeInt(u32, xrows[4 * 6 + 1 ..][0..4], 3, .big);
    xrows[4 * 6 + 5] = 0;

    try b.addStreamObject(5, "/Type /XRef /Size 5 /W [1 4 1] /Root 1 0 R", &xrows);
    try b.writeFmt("startxref\n{d}\n%%EOF\n", .{xref_off});

    var entries: [16]pdf.XrefEntry = undefined;
    var scratch: [8192]u8 = undefined;
    const doc = try pdf.Document.open(b.bytes(), &entries, &scratch);
    try testing.expectError(pdf.PdfError.CycleDetected, doc.resolveObjNoDecrypt(.{ .num = 4, .gen = 0 }, &scratch));
}

test "malformed or free /Encrypt trailer entry fails closed with UnsupportedEncryption" {
    // 1. /Encrypt points to a .free entry
    {
        var pdf_buf: [2048]u8 = undefined;
        var b = try builder.Builder.init(&pdf_buf, "1.7");
        try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
        try b.addObject(2, "<< /Type /Pages /Kids [] /Count 0 >>");
        const xref_pos = b.pos;
        try b.writeFmt("xref\n0 4\n0000000000 65535 f \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n0000000000 00000 f \n", .{
            b.offsets[1], b.offsets[2],
        });
        try b.writeFmt("trailer\n<< /Size 4 /Root 1 0 R /Encrypt 3 0 R >>\nstartxref\n{d}\n%%EOF\n", .{xref_pos});

        var entries: [16]pdf.XrefEntry = undefined;
        var scratch: [2048]u8 = undefined;
        try testing.expectError(pdf.PdfError.UnsupportedEncryption, pdf.Document.open(b.bytes(), &entries, &scratch));
    }
    // 2. /Encrypt is a malformed integer token
    {
        var pdf_buf: [2048]u8 = undefined;
        var b = try builder.Builder.init(&pdf_buf, "1.7");
        try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
        try b.addObject(2, "<< /Type /Pages /Kids [] /Count 0 >>");
        _ = try b.finishClassicXref(1, "/Encrypt 42");
        var entries: [16]pdf.XrefEntry = undefined;
        var scratch: [2048]u8 = undefined;
        try testing.expectError(pdf.PdfError.UnsupportedEncryption, pdf.Document.open(b.bytes(), &entries, &scratch));
    }
}

test "SeekReader, CachedSeekReader, Document.openReader, and scanXrefCount" {
    var pdf_buf: [4096]u8 = undefined;
    const raw = try builder.buildSampleMultiPagePdf(&pdf_buf);

    const est = try pdf.scanXrefCount(raw);
    try testing.expect(est >= 5);

    var sr = pdf.SliceReader{ .data = raw };
    var cache_buf: [8192]u8 = undefined;
    var cached = pdf.CachedSeekReader.init(sr.reader(), &cache_buf);

    var entries: [64]pdf.XrefEntry = undefined;
    var scratch: [8192]u8 = undefined;
    const doc = try pdf.Document.openReader(cached.reader(), &entries, &scratch);
    var pgs: [8]pdf.PageInfo = undefined;
    const plist = try pdf.pages.collectPages(&doc, &pgs, &scratch);
    try testing.expectEqual(@as(usize, 2), plist.len);

    var content_buf: [2048]u8 = undefined;
    const strm = try pdf.pages.loadPageContents(&doc, plist[0], &content_buf, &scratch);
    try testing.expect(strm.len > 0);
}

test "R=3 RC4-128 encrypted PDF authentication and openWithPassword" {
    const file_id = "ID_RC4_128_TEST!";
    const o_val: [32]u8 = @splat(0x55);
    const p_val: i32 = -4;
    var file_key: [16]u8 = undefined;
    pdf.security.deriveFileKeyR2to4("secret", &o_val, p_val, file_id, 3, 16, true, &file_key);

    // Compute R=3 U value: MD5(padding || file_id) encrypted 20 rounds with key ^ round.
    var md5 = std.crypto.hash.Md5.init(.{});
    md5.update(&pdf.security.pdf_padding);
    md5.update(file_id);
    var cur: [16]u8 = undefined;
    md5.final(&cur);
    var tmp_key: [16]u8 = undefined;
    for (0..20) |round| {
        for (0..16) |i| tmp_key[i] = file_key[i] ^ @as(u8, @intCast(round));
        var next: [16]u8 = undefined;
        pdf.security.rc4Apply(&tmp_key, &cur, &next);
        cur = next;
    }
    var u_val: [32]u8 = @splat(0);
    @memcpy(u_val[0..16], &cur);

    var dict_buf: [512]u8 = undefined;
    var pos: usize = 0;
    const pfx = "<< /Filter /Standard /V 2 /R 3 /Length 128 /P -4 /O <";
    @memcpy(dict_buf[pos .. pos + pfx.len], pfx);
    pos += pfx.len;
    for (o_val) |b| {
        const s = std.fmt.bufPrint(dict_buf[pos..], "{X:0>2}", .{b}) catch unreachable;
        pos += s.len;
    }
    const mid = "> /U <";
    @memcpy(dict_buf[pos .. pos + mid.len], mid);
    pos += mid.len;
    for (u_val) |b| {
        const s = std.fmt.bufPrint(dict_buf[pos..], "{X:0>2}", .{b}) catch unreachable;
        pos += s.len;
    }
    const sfx = "> >>";
    @memcpy(dict_buf[pos .. pos + sfx.len], sfx);
    pos += sfx.len;

    var pdf_buf: [4096]u8 = undefined;
    var b = try builder.Builder.init(&pdf_buf, "1.4");
    try b.addObject(1, "<< /Type /Catalog /Pages 2 0 R >>");
    try b.addObject(2, "<< /Type /Pages /Kids [] /Count 0 >>");
    try b.addObject(3, dict_buf[0..pos]);
    _ = try b.finishClassicXref(1, "/Encrypt 3 0 R /ID [(ID_RC4_128_TEST!) (ID_RC4_128_TEST!)]");

    var entries: [16]pdf.XrefEntry = undefined;
    var scratch: [2048]u8 = undefined;
    try testing.expectError(pdf.PdfError.PasswordRequired, pdf.Document.openWithPassword(b.bytes(), &entries, &scratch, ""));
    try testing.expectError(pdf.PdfError.InvalidPassword, pdf.Document.openWithPassword(b.bytes(), &entries, &scratch, "wrong"));
    const doc = try pdf.Document.openWithPassword(b.bytes(), &entries, &scratch, "secret");
    try testing.expect(doc.isEncrypted() and doc.isAuthenticated() and !doc.requiresPassword());
}

test "dct.probe, progressive SOF2 JPEG DC scan, and DRI/AC baseline decode" {
    const q: [64]u8 = @splat(16);
    const prog_jpg = [_]u8{
        0xFF, 0xD8,
        0xFF, 0xDB,
        0x00, 0x43,
        0x00,
    } ++ q ++ [_]u8{
        // SOF2 (Progressive) 8x8 1-comp grayscale
        0xFF, 0xC2, 0x00, 0x0B, 0x08, 0x00, 0x08, 0x00, 0x08, 0x01, 0x01, 0x11, 0x00,
        // DHT DC0: '0' -> cat 0, '10' -> cat 2
        0xFF, 0xC4, 0x00, 0x15, 0x00, 1,    1,    0,    0,    0,    0,    0,    0,
        0,    0,    0,    0,    0,    0,    0,    0,    0x00, 0x02,
        // SOS: 1 comp, Ss=0, Se=0, Ah=0, Al=0
        0xFF, 0xDA, 0x00,
        0x08, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00,
        // DC cat=2 ('10') + bits '11' (+3 * 16 = 48 -> * 0.125 + 128 = 134)
        0xB0, 0xFF, 0xD9,
    };
    const info = try pdf.dct.probe(&prog_jpg);
    try testing.expectEqual(@as(u16, 8), info.width);
    try testing.expectEqual(@as(u16, 8), info.height);
    try testing.expectEqual(@as(u8, 1), info.components);

    var out: [64]u8 = undefined;
    const res = try pdf.dct.decodeBaseline(&prog_jpg, &out);
    try testing.expectEqual(@as(u8, 134), res.bytes[0]);
    try testing.expectEqual(@as(u8, 134), res.bytes[63]);
}

test "types helpers: Matrix.rotateDegrees, Rect.unionWith, BandCanvas.blendPixel, FixedBuf, drawHLine" {
    const r90 = pdf.Matrix.rotateDegrees(90);
    const pt = r90.transformPoint(.{ .x = 10, .y = 0 });
    try testing.expectApproxEqAbs(@as(f32, 0.0), pt.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 10.0), pt.y, 0.01);

    const u = (pdf.Rect{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 }).unionWith(.{ .x0 = 5, .y0 = 5, .x1 = 20, .y1 = 15 });
    try testing.expectApproxEqAbs(@as(f32, 20.0), u.x1, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 15.0), u.y1, 0.01);

    var fb = pdf.FixedBuf(8){};
    try fb.append('A');
    try fb.append('B');
    fb.sliceMut()[1] = 'Z';
    try testing.expectEqualStrings("AZ", fb.slice());

    var px: [16 * 4]u8 = undefined;
    var canvas = try pdf.BandCanvas.init(&px, 16, 0, 4, 4);
    canvas.clear(200);
    canvas.blendPixel(2, 1, 0, 128);
    try testing.expect(canvas.getPixel(2, 1) < 120 and canvas.getPixel(2, 1) > 80);
    canvas.drawHLine(0, std.math.maxInt(i32), 2, 0, 128);
    try testing.expect(canvas.getPixel(15, 2) < 120);
}
