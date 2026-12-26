//! Parse user-dirs.dirs as data. Only a leading $HOME expands.

const std = @import("std");
const path = std.Io.Dir.path;
const mem = std.mem;
const testing = std.testing;

pub const Key = enum {
    XDG_DESKTOP_DIR,
    XDG_DOWNLOAD_DIR,
    XDG_TEMPLATES_DIR,
    XDG_PUBLICSHARE_DIR,
    XDG_DOCUMENTS_DIR,
    XDG_MUSIC_DIR,
    XDG_PICTURES_DIR,
    XDG_VIDEOS_DIR,
};

pub const Paths = std.EnumMap(Key, []const u8);

/// Paths live in arena. The last valid assignment wins. A path equal to
/// home means disabled, distinct from a missing key eligible for a fallback.
pub fn parse(arena: mem.Allocator, bytes: []const u8, home: ?[]const u8) !Paths {
    var paths: Paths = .{};
    var lines = mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const equals = mem.findScalar(u8, line, '=') orelse continue;
        const key = std.meta.stringToEnum(
            Key,
            mem.trim(u8, line[0..equals], " \t"),
        ) orelse continue;
        const value = mem.trim(u8, line[equals + 1 ..], " \t\r");
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const decoded = decode(value, home, &buffer) orelse continue;
        paths.put(key, try path.resolveAllocPosix(arena, &.{decoded}));
    }
    return paths;
}

fn decode(value: []const u8, home: ?[]const u8, buffer: []u8) ?[]const u8 {
    if (!mem.startsWith(u8, value, "\"")) return null;
    var rest = value[1..];
    var len: usize = 0;
    if (mem.startsWith(u8, rest, "$HOME")) {
        const base = home orelse return null;
        if (!path.isAbsolutePosix(base) or base.len >= buffer.len) return null;
        rest = rest["$HOME".len..];
        if (rest.len == 0 or (rest[0] != '/' and rest[0] != '"')) return null;
        @memcpy(buffer[0..base.len], base);
        len = base.len;
    } else if (!mem.startsWith(u8, rest, "/")) return null;

    while (rest.len > 0) : (rest = rest[1..]) {
        switch (rest[0]) {
            '"' => {
                const tail = mem.trimStart(u8, rest[1..], " \t");
                if (tail.len != 0 and tail[0] != '#') return null;
                return buffer[0..len];
            },
            '$', '`', 0 => return null,
            '\\' => {
                rest = rest[1..];
                if (rest.len == 0 or rest[0] == 0) return null;
            },
            else => {},
        }
        if (len == buffer.len - 1) return null;
        buffer[len] = rest[0];
        len += 1;
    }
    return null;
}

test "localized, relocated and disabled directories retain distinct assignments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const paths = try parse(arena.allocator(),
        \\# generated file
        \\XDG_DOCUMENTS_DIR="$HOME/Old"
        \\ XDG_DOCUMENTS_DIR = "$HOME/Mes documents" # updated
        \\XDG_DOWNLOAD_DIR="/mnt/下載/\"a\"/\$5\\b"
        \\XDG_PICTURES_DIR="$HOME/"
    , "/home/me");
    try testing.expectEqualStrings("/home/me/Mes documents", paths.get(.XDG_DOCUMENTS_DIR).?);
    try testing.expectEqualStrings("/mnt/下載/\"a\"/$5\\b", paths.get(.XDG_DOWNLOAD_DIR).?);
    try testing.expectEqualStrings("/home/me", paths.get(.XDG_PICTURES_DIR).?);
    try testing.expect(paths.get(.XDG_MUSIC_DIR) == null);
}

test "ignore malformed or executable syntax without losing adjacent paths" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const paths = try parse(arena.allocator(),
        \\XDG_DOWNLOAD_DIR="/safe"
        \\XDG_DOWNLOAD_DIR="$HOME/$(id)"
        \\XDG_DOWNLOAD_DIR="/`id`"
        \\XDG_DOWNLOAD_DIR="/bad"; echo bad
        \\XDG_DOWNLOAD_DIR="$HOME_OTHER/bad"
        \\XDG_DOWNLOAD_DIR="relative"
        \\XDG_DOWNLOAD_DIR="/truncated\
        \\XDG_DESKTOP_DIR="$HOME"
    , "/home/me");
    try testing.expectEqualStrings("/safe", paths.get(.XDG_DOWNLOAD_DIR).?);
    try testing.expectEqualStrings("/home/me", paths.get(.XDG_DESKTOP_DIR).?);
}

test "absolute paths do not require HOME and expansion respects the path limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const paths = try parse(arena.allocator(),
        \\XDG_MUSIC_DIR="$HOME/Music"
        \\XDG_VIDEOS_DIR="/media/videos"
    , null);
    try testing.expect(paths.get(.XDG_MUSIC_DIR) == null);
    try testing.expectEqualStrings("/media/videos", paths.get(.XDG_VIDEOS_DIR).?);

    var base: [std.Io.Dir.max_path_bytes - 2]u8 = @splat('a');
    base[0] = '/';
    const limit = try parse(arena.allocator(),
        \\XDG_MUSIC_DIR="$HOME/m"
        \\XDG_VIDEOS_DIR="$HOME/ab"
    , base[0 .. base.len - 1]);
    try testing.expectEqual(std.Io.Dir.max_path_bytes - 1, limit.get(.XDG_MUSIC_DIR).?.len);
    try testing.expect(limit.get(.XDG_VIDEOS_DIR) == null);
}
