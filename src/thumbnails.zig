//! Freedesktop global thumbnail cache. The host checks source readability,
//! reads the candidate and decodes its pixels only after checking freshness.

const std = @import("std");
const Md5 = std.crypto.hash.Md5;
const Crc32 = std.hash.Crc32;
const Dir = std.Io.Dir;
const mem = std.mem;
const testing = std.testing;

pub const max_encoded_bytes = 16 * 1024 * 1024;
const signature = "\x89PNG\r\n\x1a\n";

pub const Size = enum(u32) {
    normal = 128,
    large = 256,
    @"x-large" = 512,
    @"xx-large" = 1024,
};

pub const Lookup = struct {
    uri: []const u8,
    cache_path: []const u8,
    size: Size,

    /// Check the PNG envelope and tEXt metadata, not the compressed pixels.
    /// Compare source stat values exactly, including older replacements.
    pub fn fresh(self: Lookup, png: []const u8, mtime_seconds: i64, size_bytes: u64) bool {
        if (png.len > max_encoded_bytes or !mem.startsWith(u8, png, signature)) return false;
        var remaining = png[signature.len..];
        const header = nextChunk(&remaining) orelse return false;
        if (!mem.eql(u8, header.kind, "IHDR") or header.data.len != 13) return false;
        for ([_]usize{ 0, 4 }) |offset| {
            const edge = mem.readInt(u32, header.data[offset..][0..4], .big);
            if (edge == 0 or edge > @backingInt(self.size)) return false;
        }

        var uri = false;
        var mtime = false;
        var size = false;
        var pixels = false;
        // Text can follow IDAT. Read through IEND to catch conflicting keys.
        while (nextChunk(&remaining)) |chunk| {
            if (mem.eql(u8, chunk.kind, "IEND")) {
                return remaining.len == 0 and chunk.data.len == 0 and pixels and uri and mtime;
            }
            if (mem.eql(u8, chunk.kind, "IHDR")) return false;
            if (mem.eql(u8, chunk.kind, "IDAT")) pixels = pixels or chunk.data.len != 0;
            const plain = mem.eql(u8, chunk.kind, "tEXt");
            if (!plain and !mem.eql(
                u8,
                chunk.kind,
                "zTXt",
            ) and !mem.eql(u8, chunk.kind, "iTXt")) continue;
            const end = mem.findScalar(u8, chunk.data, 0) orelse return false;
            const key = chunk.data[0..end];
            const value = chunk.data[end + 1 ..];
            if (mem.eql(u8, key, "Thumb::URI")) {
                if (!plain or uri or !mem.eql(u8, value, self.uri)) return false;
                uri = true;
            } else if (mem.eql(u8, key, "Thumb::MTime")) {
                if (!plain or mtime or !decimalEquals(value, mtime_seconds)) return false;
                mtime = true;
            } else if (mem.eql(u8, key, "Thumb::Size")) {
                if (!plain or size or !decimalEquals(value, size_bytes)) return false;
                size = true;
            }
        }
        return false;
    }
};

/// Both paths must be absolute POSIX paths. Resolve dots lexically, without
/// following symlinks. Both returned slices borrow output, disjoint from input.
pub fn lookup(cache_home: []const u8, path: []const u8, edge: u32, output: []u8) !Lookup {
    const size: Size = switch (edge) {
        1...128 => .normal,
        129...256 => .large,
        257...512 => .@"x-large",
        513...1024 => .@"xx-large",
        else => return error.InvalidEdge,
    };
    var scratch: [Dir.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ cache_home, path }) |input| {
        if (input.len >= scratch.len) return error.NameTooLong;
        if (!Dir.path.isAbsolutePosix(input) or mem.findScalar(
            u8,
            input,
            0,
        ) != null) return error.InvalidPath;
    }
    var normalized: std.ArrayList(u8) = .initBuffer(&scratch);
    Dir.path.resolveAppendPosix(.failing, &normalized, &.{path}) catch unreachable;
    var writer: std.Io.Writer = .fixed(output);
    writer.writeAll("file://") catch return error.OutputTooSmall;
    // Match GLib's local filename escaping, which escapes ';' even though
    // std.Uri.Component.formatPath would leave it literal.
    const hex = "0123456789ABCDEF";
    for (normalized.items) |byte| {
        if (std.ascii.isAlphanumeric(byte) or mem.findScalar(
            u8,
            "-_.!~*'()/:@&=+$,",
            byte,
        ) != null) {
            writer.writeByte(byte) catch return error.OutputTooSmall;
        } else {
            writer.writeAll(&.{
                '%',
                hex[byte >> 4],
                hex[byte & 15],
            }) catch return error.OutputTooSmall;
        }
    }
    const uri = writer.buffered();
    const digest = std.fmt.bytesToHex(Md5.hashResult(uri), .lower);
    normalized.clearRetainingCapacity();
    Dir.path.resolveAppendPosix(.failing, &normalized, &.{cache_home}) catch unreachable;
    const home = mem.trimEnd(u8, normalized.items, "/");
    const candidate = mem.print(output[uri.len..], "{s}/thumbnails/{s}/{s}.png", .{
        home, @tagName(size), &digest,
    }) catch return error.OutputTooSmall;
    if (candidate.len >= scratch.len) return error.NameTooLong;
    return .{ .uri = uri, .cache_path = candidate, .size = size };
}

fn decimalEquals(text: []const u8, expected: anytype) bool {
    var buf: [20]u8 = undefined;
    const decimal = mem.print(&buf, "{d}", .{expected}) catch unreachable;
    return mem.eql(u8, text, decimal);
}

const Chunk = struct { kind: *const [4]u8, data: []const u8 };

fn nextChunk(remaining: *[]const u8) ?Chunk {
    const bytes = remaining.*;
    if (bytes.len < 12) return null;
    const len = mem.readInt(u32, bytes[0..4], .big);
    if (len > bytes.len - 12) return null;
    const end = 8 + len;
    if (Crc32.hash(bytes[4..end]) != mem.readInt(u32, bytes[end..][0..4], .big)) return null;
    remaining.* = bytes[end + 4 ..];
    return .{ .kind = bytes[4..8], .data = bytes[8..end] };
}

test "canonical local URI and freedesktop MD5 example in each size class" {
    var output: [256]u8 = undefined;
    const escaped = try lookup("/cache", "/tmp//./a/../é #%;?+@\xff", 64, &output);
    try testing.expectEqualStrings("file:///tmp/%C3%A9%20%23%25%3B%3F+@%FF", escaped.uri);
    for ([_]u32{ 1, 128, 129, 256, 257, 512, 513, 1024 }, 0..) |edge, i| {
        const dirs = [_][]const u8{ "normal", "large", "x-large", "xx-large" };
        const home = if (i % 2 == 0) "/cache/" else "/tmp/../cache/./";
        const hit = try lookup(home, "/home/jens/photos/me.png", edge, &output);
        try testing.expectEqualStrings("file:///home/jens/photos/me.png", hit.uri);
        var expected: [100]u8 = undefined;
        try testing.expectEqualStrings(try mem.print(&expected, "/cache/thumbnails/{s}/" ++
            "c6ee772d9e49320e97ec29a7eb5b1697.png", .{dirs[i / 2]}), hit.cache_path);
    }
}

test "lookup bounds" {
    var output: [128]u8 = undefined;
    try testing.expectError(error.InvalidPath, lookup("cache", "/a", 1, &output));
    try testing.expectError(error.InvalidPath, lookup("/", "a", 1, &output));
    try testing.expectError(error.InvalidPath, lookup("/", "/a\x00b", 1, &output));
    try testing.expectError(error.InvalidEdge, lookup("/", "/a", 0, &output));
    try testing.expectError(error.InvalidEdge, lookup("/", "/a", 1025, &output));
    const hit = try lookup("/", "/a", 1, &output);
    const len = hit.uri.len + hit.cache_path.len;
    _ = try lookup("/", "/a", 1, output[0..len]);
    try testing.expectError(error.OutputTooSmall, lookup("/", "/a", 1, output[0 .. len - 1]));
    try testing.expectError(error.OutputTooSmall, lookup("/", "/a", 1, output[0..0]));
}

// Transparent 1x1 PNG with metadata on both sides of IDAT.
fn fixture(output: []u8, before: []const []const u8, after: []const []const u8) ![]u8 {
    var writer: std.Io.Writer = .fixed(output);
    try writer.writeAll(signature ++ "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01" ++
        "\x08\x06\x00\x00\x00\x1f\x15\xc4\x89");
    for ([_][]const []const u8{ before, after }, 0..) |fields, i| {
        if (i == 1) try writer.writeAll("\x00\x00\x00\x0bIDAT\x78\x9c\x63\x60\x00\x02\x00\x00" ++
            "\x05\x00\x01\x7a\x5e\xab\x3f");
        for (fields) |field| {
            try writer.writeInt(u32, @intCast(field.len), .big);
            const start = writer.end;
            try writer.writeAll("tEXt");
            try writer.writeAll(field);
            try writer.writeInt(u32, Crc32.hash(output[start..writer.end]), .big);
        }
    }
    try writer.writeAll("\x00\x00\x00\x00IEND\xae\x42\x60\x82");
    return writer.buffered();
}

test "require exact URI and seconds, verify size when present, reject ambiguous metadata" {
    var output: [128]u8 = undefined;
    const hit = try lookup("/cache", "/a", 128, &output);
    const uri = "Thumb::URI\x00file:///a";
    const time = "Thumb::MTime\x0042";
    var buf: [256]u8 = undefined;
    const png = try fixture(&buf, &.{uri}, &.{ time, "Thumb::Size\x003" });
    try testing.expect(hit.fresh(png, 42, 3));
    try testing.expect(!hit.fresh(png, 41, 3));
    try testing.expect(!hit.fresh(png, 43, 3));
    try testing.expect(!hit.fresh(png, 42, 4));
    try testing.expect(hit.fresh(try fixture(&buf, &.{ uri, time }, &.{}), 42, 4));
    try testing.expect(!hit.fresh(try fixture(&buf, &.{uri}, &.{}), 42, 3));
    try testing.expect(!hit.fresh(try fixture(&buf, &.{time}, &.{}), 42, 3));
    try testing.expect(!hit.fresh(
        try fixture(&buf, &.{"Thumb::URI\x00file:///b"}, &.{time}),
        42,
        3,
    ));
    for ([_][]const u8{
        uri,
        time,
        "Thumb::MTime\x0043",
        "Thumb::Size\x003_",
        "Thumb::Size",
    }) |extra| {
        try testing.expect(!hit.fresh(try fixture(&buf, &.{ uri, time }, &.{extra}), 42, 3));
    }
}

test "reject every truncated prefix, bad CRC, oversized dimensions and impossible chunk length" {
    var output: [128]u8 = undefined;
    const hit = try lookup("/cache", "/a", 128, &output);
    var buf: [256]u8 = undefined;
    const png = try fixture(&buf, &.{ "Thumb::URI\x00file:///a", "Thumb::MTime\x000" }, &.{});
    try testing.expect(hit.fresh(png, 0, 0));
    for (0..png.len) |len| try testing.expect(!hit.fresh(png[0..len], 0, 0));
    png[29] ^= 1;
    try testing.expect(!hit.fresh(png, 0, 0));
    png[19] = 129;
    mem.writeInt(u32, png[29..33], Crc32.hash(png[12..29]), .big);
    try testing.expect(!hit.fresh(png, 0, 0));
    @memset(png[8..12], 0xff);
    try testing.expect(!hit.fresh(png, 0, 0));
}
