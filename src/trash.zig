//! Freedesktop Trash 1.0. Plans are not permission to overwrite or erase.
//! The host supplies mount facts and local wall time. It must verify private,
//! user-owned directories without following links, including files/ and info/.
//! Output buffers must be disjoint from inputs and are unchanged on error.

const std = @import("std");
const fmt = std.fmt;
const mem = std.mem;
const testing = std.testing;

pub const path_max = 4095;
pub const info_max = 16 * 1024;
pub const attempts_max = 1000;
const name_max = 255;
const extension = ".trashinfo";

/// Use mount identity, not a lexical prefix or device number alone. Resolve
/// source parents, never the final symlink. Unknown mounts cannot be planned.
pub const Mount = struct {
    topdir: []const u8,
    destination: union(enum) {
        unknown,
        /// Resolved XDG_DATA_HOME on the source mount.
        home: []const u8,
        other: struct {
            uid: u32,
            /// Only select sticky_directory for a real, writable, sticky
            /// .Trash with a usable or creatable private uid subdirectory.
            shared: enum { sticky_directory, missing, symlink, not_sticky, unavailable },
            /// A verified or securely creatable .Trash-$uid.
            private_available: bool,
        },
    },
};

pub const Placement = struct {
    root: []const u8,
    /// Path for the info record, borrowed from source.
    path: []const u8,
};

pub fn place(out: []u8, source: []const u8, mount: *const Mount) !Placement {
    try absolute(source);
    try absolute(mount.topdir);
    const top = withoutRootSlash(mount.topdir);
    if (source.len == 1 or !below(source, top)) return error.InvalidMount;

    var scratch: [path_max]u8 = undefined;
    var path = source;
    const root = switch (mount.destination) {
        .unknown => return error.UnsupportedMount,
        .home => |data| blk: {
            try absolute(data);
            const base = withoutRootSlash(data);
            if (!mem.eql(u8, base, top) and !below(base, top)) return error.InvalidMount;
            break :blk mem.print(&scratch, "{s}/Trash", .{base}) catch return error.PathTooLong;
        },
        .other => |other| blk: {
            path = source[top.len + 1 ..];
            const separator: u8 = if (other.shared == .sticky_directory)
                '/'
            else if (other.private_available)
                '-'
            else
                return error.NoSafeTrash;
            break :blk mem.print(&scratch, "{s}/.Trash{c}{d}", .{
                top, separator, other.uid,
            }) catch return error.PathTooLong;
        },
    };
    if (mem.eql(u8, source, root) or below(source, root) or below(root, source)) {
        return error.TrashOverlap;
    }
    if (root.len > out.len) return error.NoSpaceLeft;
    @memcpy(out[0..root.len], root);
    return .{ .root = out[0..root.len], .path = path };
}

fn withoutRootSlash(path: []const u8) []const u8 {
    return if (path.len == 1) "" else path;
}

fn below(path: []const u8, parent: []const u8) bool {
    return path.len > parent.len and path[parent.len] == '/' and mem.startsWith(u8, path, parent);
}

fn absolute(path: []const u8) !void {
    if (path.len == 0 or path[0] != '/') return error.InvalidPath;
    if (path.len > 1) try validatePath(path);
}

fn validatePath(path: []const u8) !void {
    if (path.len > path_max) return error.PathTooLong;
    if (path.len == 0 or mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    var parts = mem.splitScalar(u8, path[@intFromBool(path[0] == '/')..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or mem.eql(u8, part, ".") or mem.eql(u8, part, "..")) {
            return error.InvalidPath;
        }
        if (part.len > name_max) return error.NameTooLong;
    }
}

pub const Candidate = struct {
    file_name: []const u8,
    info_name: []const u8,
};

/// Start at zero. Reserve info_name exclusively in info/ before moving to
/// files/file_name without replacement. Retry on collision in either directory
/// with attempt + 1. Never infer the original name from this pair.
pub fn candidate(out: []u8, path: []const u8, attempt: usize) !Candidate {
    if (attempt >= attempts_max) return error.CollisionsExhausted;
    try validatePath(path);
    const base = std.Io.Dir.path.basenamePosix(path);
    var scratch: [name_max]u8 = undefined;
    const name = if (attempt == 0)
        mem.print(&scratch, "{s}" ++ extension, .{base}) catch return error.NameTooLong
    else
        mem.print(
            &scratch,
            "{s}.{d}" ++ extension,
            .{ base, attempt },
        ) catch return error.NameTooLong;
    if (name.len > out.len) return error.NoSpaceLeft;
    @memcpy(out[0..name.len], name);
    return .{ .file_name = out[0 .. name.len - extension.len], .info_name = out[0..name.len] };
}

pub const Info = struct {
    path: []const u8,
    deletion_date: []const u8,
};

const header = "[Trash Info]";
const prefix = header ++ "\nPath=";
const date_line = "\nDeletionDate=";

pub fn encode(out: []u8, info: *const Info) ![]const u8 {
    try validatePath(info.path);
    try validateDate(info.deletion_date);
    var size = prefix.len + date_line.len + info.deletion_date.len + 1;
    for (info.path) |byte| size += if (literal(byte)) @as(usize, 1) else 3;
    if (size > out.len) return error.NoSpaceLeft;
    @memcpy(out[0..prefix.len], prefix);
    var i: usize = prefix.len;
    for (info.path) |byte| {
        if (literal(byte)) {
            out[i] = byte;
            i += 1;
        } else {
            out[i] = '%';
            out[i + 1] = fmt.digitToChar(byte >> 4, .upper);
            out[i + 2] = fmt.digitToChar(byte & 15, .upper);
            i += 3;
        }
    }
    @memcpy(out[i..][0..date_line.len], date_line);
    @memcpy(out[i + date_line.len .. size - 1], info.deletion_date);
    out[size - 1] = '\n';
    return out[0..size];
}

fn literal(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or mem.findScalar(u8, "/-._~", byte) != null;
}

/// Relative paths are based at XDG_DATA_HOME or the mount top directory.
/// The date borrows bytes, the decoded path borrows out. The host must still
/// prevent symlink traversal when resolving an untrusted relative path.
pub fn decode(out: []u8, bytes: []const u8, location: enum { home, mount }) !Info {
    if (bytes.len > info_max) return error.InfoTooLong;
    var lines = mem.splitScalar(u8, bytes, '\n');
    if (!mem.eql(u8, mem.trimEnd(u8, lines.first(), "\r"), header)) return error.InvalidInfo;
    var encoded: ?[]const u8 = null;
    var date: ?[]const u8 = null;
    while (lines.next()) |raw| {
        const line = mem.trimEnd(u8, raw, "\r");
        if (encoded == null and mem.startsWith(u8, line, "Path=")) encoded = line[5..];
        if (date == null and mem.startsWith(u8, line, "DeletionDate=")) date = line[13..];
    }
    const timestamp = date orelse return error.InvalidInfo;
    try validateDate(timestamp);
    const input = encoded orelse return error.InvalidInfo;
    var scratch: [path_max]u8 = undefined;
    var len: usize = 0;
    var i: usize = 0;
    // std.Uri's permissive decoder retains malformed escapes verbatim.
    while (i < input.len) {
        if (len == scratch.len) return error.PathTooLong;
        if (input[i] == '%') {
            if (input.len - i < 3) return error.InvalidEscape;
            _ = fmt.hexToBytes(
                scratch[len..][0..1],
                input[i + 1 .. i + 3],
            ) catch return error.InvalidEscape;
            i += 3;
        } else {
            if (input[i] <= ' ' or input[i] >= 127) return error.InvalidEscape;
            scratch[len] = input[i];
            i += 1;
        }
        len += 1;
    }
    const path = scratch[0..len];
    try validatePath(path);
    if (location == .mount and path[0] == '/') return error.AbsoluteMountPath;
    if (len > out.len) return error.NoSpaceLeft;
    @memcpy(out[0..len], path);
    return .{ .path = out[0..len], .deletion_date = timestamp };
}

fn validateDate(date: []const u8) !void {
    const pattern = "YYYY-MM-DDThh:mm:ss";
    if (date.len != pattern.len) return error.InvalidDate;
    for (date, pattern) |byte, marker| {
        if (std.ascii.isAlphabetic(marker) and marker != 'T') {
            if (!std.ascii.isDigit(byte)) return error.InvalidDate;
        } else if (byte != marker) return error.InvalidDate;
    }
    const year = try fmt.parseInt(u16, date[0..4], 10);
    const month = try fmt.parseInt(u8, date[5..7], 10);
    const day = try fmt.parseInt(u8, date[8..10], 10);
    if (year == 0 or month == 0 or month > 12) return error.InvalidDate;
    if (day == 0 or day > std.time.epoch.getDaysInMonth(
        year,
        @fromBackingInt(@intCast(month)),
    )) return error.InvalidDate;
    if (try fmt.parseInt(u8, date[11..13], 10) > 23) return error.InvalidDate;
    if (try fmt.parseInt(u8, date[14..16], 10) > 59) return error.InvalidDate;
    if (try fmt.parseInt(u8, date[17..19], 10) > 59) return error.InvalidDate;
}

test "home placement keeps the absolute source and rejects overlap" {
    var out: [100]u8 = undefined;
    const mount: Mount = .{ .topdir = "/", .destination = .{ .home = "/home/me/data" } };
    const plan = try place(&out, "/tmp/report", &mount);
    try testing.expectEqualStrings("/home/me/data/Trash", plan.root);
    try testing.expectEqualStrings("/tmp/report", plan.path);
    try testing.expectError(error.InvalidMount, place(&out, "/", &mount));
    try testing.expectError(error.TrashOverlap, place(&out, "/home/me", &mount));
    try testing.expectError(error.TrashOverlap, place(&out, "/home/me/data/Trash/files/a", &mount));
    for ([_][]const u8{ "", "relative", "//x", "/a/", "/./x", "/a/../b", "/a\x00b" }) |path| {
        try testing.expectError(error.InvalidPath, place(&out, path, &mount));
    }
}

test "mount placement prefers sticky shared trash and falls back only to safe private trash" {
    var out: [100]u8 = undefined;
    var mount: Mount = .{ .topdir = "/mnt/d", .destination = .unknown };
    const source = "/mnt/d/docs/a";
    try testing.expectError(error.UnsupportedMount, place(&out, source, &mount));
    mount.destination = .{ .other = .{
        .uid = 1001,
        .shared = .sticky_directory,
        .private_available = true,
    } };
    const plan = try place(&out, source, &mount);
    try testing.expectEqualStrings("/mnt/d/.Trash/1001", plan.root);
    try testing.expectEqualStrings("docs/a", plan.path);
    try testing.expectError(error.InvalidMount, place(&out, "/mnt/d", &mount));
    try testing.expectError(error.InvalidMount, place(&out, "/mnt/d2/a", &mount));
    for ([_]@TypeOf(mount.destination.other.shared){
        .missing,
        .symlink,
        .not_sticky,
        .unavailable,
    }) |state| {
        mount.destination.other.shared = state;
        try testing.expectEqualStrings(
            "/mnt/d/.Trash-1001",
            (try place(&out, source, &mount)).root,
        );
    }
    mount.destination.other.private_available = false;
    try testing.expectError(error.NoSafeTrash, place(&out, source, &mount));
    mount.topdir = "/";
    mount.destination.other.shared = .sticky_directory;
    const root_plan = try place(&out, source, &mount);
    try testing.expectEqualStrings("/.Trash/1001", root_plan.root);
    try testing.expectEqualStrings("mnt/d/docs/a", root_plan.path);
}

test "collisions advance both names together and never truncate" {
    var out: [255]u8 = undefined;
    const first = try candidate(&out, "dir/a.txt", 0);
    try testing.expectEqualStrings("a.txt.trashinfo", first.info_name);
    const next = try candidate(&out, "dir/a.txt", 1);
    try testing.expectEqualStrings("a.txt.1", next.file_name);
    try testing.expectEqualStrings("a.txt.1.trashinfo", next.info_name);
    try testing.expectEqualStrings("a.999", (try candidate(&out, "/a", 999)).file_name);
    try testing.expectError(error.CollisionsExhausted, candidate(&out, "/a", 1000));
    const long: [245]u8 = @splat('x');
    try testing.expectEqual(255, (try candidate(&out, &long, 0)).info_name.len);
    try testing.expectError(error.NameTooLong, candidate(&out, &long, 1));
}

const leap_date = "2000-02-29T23:59:59";

test "trashinfo escapes filesystem bytes, not form data" {
    var out: [256]u8 = undefined;
    var path: [100]u8 = undefined;
    const info: Info = .{ .path = "/a b/+%#?=\n\xffé", .deletion_date = leap_date };
    const bytes = try encode(&out, &info);
    try testing.expectEqualStrings("[Trash Info]\nPath=/a%20b/%2B%25%23%3F%3D%0A%FF%C3%A9\n" ++
        "DeletionDate=2000-02-29T23:59:59\n", bytes);
    const parsed = try decode(&path, bytes, .home);
    try testing.expectEqualStrings(info.path, parsed.path);
    try testing.expectEqualStrings(leap_date, parsed.deletion_date);
    try testing.expectError(error.AbsoluteMountPath, decode(&path, bytes, .mount));
    const reordered = "[Trash Info]\r\nDeletionDate=" ++ leap_date ++ "\r\nExtra=1\r\n" ++
        "Path=a+b/%ff\r\nPath=other\r\nDeletionDate=bad";
    try testing.expectEqualStrings("a+b/\xff", (try decode(&path, reordered, .mount)).path);
}

test "reject malformed and unsafe records after decoding" {
    var out: [100]u8 = undefined;
    const start = header ++ date_line ++ leap_date ++ "\nPath=";
    inline for (.{ "", "a/%2e%2E/b", "a%2F..", "%00", "/", "a//b" }) |bad| {
        try testing.expectError(error.InvalidPath, decode(&out, start ++ bad, .home));
    }
    inline for (.{ "%", "%1", "%gx", "a b" }) |bad| {
        try testing.expectError(error.InvalidEscape, decode(&out, start ++ bad, .home));
    }
    try testing.expectError(error.AbsoluteMountPath, decode(&out, start ++ "%2fa", .mount));
    try testing.expectError(error.InvalidInfo, decode(&out, "X" ++ start ++ "a", .home));
    try testing.expectError(error.InvalidInfo, decode(&out, prefix ++ "a", .home));
    try testing.expectError(
        error.InvalidInfo,
        decode(&out, header ++ date_line ++ leap_date, .home),
    );
}

test "local timestamps require a real calendar date and exact second precision" {
    var out: [100]u8 = undefined;
    inline for (.{
        "1900-02-29T00:00:00", "2024-04-31T00:00:00", "2024-13-01T00:00:00",
        "2024-01-00T00:00:00", "2024-01-01T24:00:00", "2024-01-01T12:60:00",
        "2024-01-01T00:00:60", "2024-01-01 00:00:00", "2024-01-01T00:00:00Z",
        "2024-0_-01T00:00:00",
    }) |bad| {
        try testing.expectError(
            error.InvalidDate,
            decode(&out, prefix ++ "a" ++ date_line ++ bad, .home),
        );
        try testing.expectError(
            error.InvalidDate,
            encode(&out, &.{ .path = "a", .deletion_date = bad }),
        );
    }
}

test "maximum path fits even when every component byte needs escaping" {
    var path: [path_max]u8 = @splat(0xff);
    for (1..16) |i| path[i * 256 - 1] = '/';
    var bytes: [info_max]u8 = undefined;
    var out: [path_max]u8 = undefined;
    const encoded = try encode(&bytes, &.{ .path = &path, .deletion_date = leap_date });
    try testing.expectEqualStrings(&path, (try decode(&out, encoded, .mount)).path);
    try testing.expectError(error.NoSpaceLeft, encode(bytes[0 .. encoded.len - 1], &.{
        .path = &path,
        .deletion_date = leap_date,
    }));
    path[0] = '/';
    try testing.expectError(error.PathTooLong, place(&out, "/x", &.{
        .topdir = "/",
        .destination = .{ .home = &path },
    }));
}

test "capacity failures leave caller storage untouched" {
    var out: [3]u8 = @splat('!');
    try testing.expectError(error.NoSpaceLeft, place(&out, "/x", &.{
        .topdir = "/",
        .destination = .{ .home = "/data" },
    }));
    try testing.expectError(error.NoSpaceLeft, candidate(&out, "x", 0));
    try testing.expectError(
        error.NoSpaceLeft,
        encode(&out, &.{ .path = "x", .deletion_date = leap_date }),
    );
    try testing.expectError(
        error.NoSpaceLeft,
        decode(&out, prefix ++ "abcd" ++ date_line ++ leap_date, .home),
    );
    const huge: [info_max + 1]u8 = @splat('a');
    try testing.expectError(error.InfoTooLong, decode(&out, &huge, .home));
    try testing.expectError(error.PathTooLong, candidate(&out, &huge, 0));
    try testing.expectEqualStrings("!!!", &out);
}
