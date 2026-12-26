//! Freedesktop icon theme lookup. The host supplies the first index.theme
//! for each theme and a snapshot of available paths across all search roots.

const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const names = struct {
    pub const back = "go-previous";
    pub const forward = "go-next";
    pub const up = "go-up";
    pub const home = "user-home";
    pub const drive = "drive-harddisk";
    pub const downloads = "folder-download";
    pub const documents = "folder-documents";
    pub const desktop = "user-desktop";
    pub const pictures = "folder-pictures";
    pub const folder = "folder";
    pub const document = "text-x-generic";
    pub const warning = "dialog-warning";
    pub const clock = "appointment-soon";
    pub const trash = "user-trash";
    pub const missing = "image-missing";
};

pub const Query = struct {
    theme: []const u8,
    name: []const u8,
    size: u16,
    scale: u16 = 1,
};

pub const Files = std.hash_map.StringHashMapUnmanaged(void);

pub const Catalog = struct {
    /// In search order, including any unthemed pixmap directories.
    roots: []const []const u8,
    themes: []const Theme,
    files: *const Files,

    /// Returns a path borrowed from files, or null for an unavailable name.
    /// Search at most 64 supplied themes, visiting each once even with cycles.
    pub fn lookup(self: *const Catalog, query: Query) !?[]const u8 {
        if (query.size == 0 or query.scale == 0) return error.InvalidSize;
        if (!component(query.name)) return error.InvalidName;
        const limit = 64;
        if (self.themes.len > limit) return error.TooManyThemes;
        var visited = std.bit_set.Integer(limit).empty;
        var stack: [limit]mem.TokenIterator(u8, .scalar) = undefined;
        for ([_][]const u8{ query.theme, "hicolor" }) |start| {
            var depth: usize = 0;
            var next: ?[]const u8 = start;
            while (next) |name| {
                for (self.themes, 0..) |*theme, i| {
                    if (visited.isSet(i) or !equal(theme.name, name)) continue;
                    if (self.findIn(theme, query)) |path| return path;
                    visited.set(i);
                    stack[depth] = mem.tokenizeScalar(u8, theme.inherits, ',');
                    depth += 1;
                    break;
                }
                next = null;
                while (depth > 0) {
                    if (stack[depth - 1].next()) |parent| {
                        next = trim(parent);
                        break;
                    }
                    depth -= 1;
                }
            }
        }
        return self.findPath("", "", query.name);
    }

    fn findIn(self: *const Catalog, theme: *const Theme, query: Query) ?[]const u8 {
        var best: ?[]const u8 = null;
        var distance: u64 = std.math.maxInt(u64);
        const pixels = @as(u64, query.size) * query.scale;
        for (theme.directories) |dir| {
            const low = @as(u64, dir.min) * dir.scale;
            const high = @as(u64, dir.max) * dir.scale;
            const delta = (low -| pixels) + (pixels -| high);
            // Equal pixel counts at different scales are only fallback matches.
            const exact = delta == 0 and dir.scale == query.scale;
            if (!exact and delta >= distance) continue;
            const path = self.findPath(theme.name, dir.path, query.name) orelse continue;
            if (exact) return path;
            best = path;
            distance = delta;
        }
        return best;
    }

    fn findPath(
        self: *const Catalog,
        theme: []const u8,
        dir: []const u8,
        name: []const u8,
    ) ?[]const u8 {
        var buffer: [4096]u8 = undefined;
        for (self.roots) |root| {
            if (root.len == 0) continue;
            const base = mem.trimEnd(u8, root, "/");
            for ([_][]const u8{ "png", "svg" }) |ext| {
                const path = if (theme.len == 0)
                    mem.print(&buffer, "{s}/{s}.{s}", .{ base, name, ext }) catch continue
                else
                    mem.print(
                        &buffer,
                        "{s}/{s}/{s}/{s}.{s}",
                        .{ base, theme, dir, name, ext },
                    ) catch continue;
                if (self.files.getKey(path)) |key| return key;
            }
        }
        return null;
    }
};

pub const Theme = struct {
    name: []const u8,
    inherits: []const u8,
    directories: []const Directory,

    /// Borrows name and index bytes until deinit. Ignore malformed directory
    /// sections so a single bad entry does not hide the rest of the theme.
    pub fn parse(allocator: Allocator, name: []const u8, index: []const u8) !Theme {
        if (!component(name)) return error.InvalidTheme;
        var sections: std.hash_map.StringHashMapUnmanaged([]const u8) = .empty;
        defer sections.deinit(allocator);
        var lines = mem.splitScalar(u8, index, '\n');
        var section: ?[]const u8 = null;
        var start: usize = 0;
        while (lines.index) |offset| {
            const line = trim(lines.next().?);
            if (line.len < 2 or line[0] != '[' or line[line.len - 1] != ']') continue;
            if (section) |key| try sections.put(allocator, key, index[start..offset]);
            section = line[1 .. line.len - 1];
            start = lines.index orelse index.len;
        }
        if (section) |key| try sections.put(allocator, key, index[start..]);
        const header = sections.get("Icon Theme") orelse return error.InvalidTheme;
        var dirs: std.ArrayList(Directory) = .empty;
        errdefer dirs.deinit(allocator);
        for ([_][]const u8{ "Directories", "ScaledDirectories" }) |key| {
            var paths = mem.tokenizeScalar(u8, value(header, key) orelse continue, ',');
            while (paths.next()) |raw| {
                const path = trim(raw);
                const body = sections.get(path) orelse continue;
                const dir = Directory.parse(path, body) catch continue;
                try dirs.append(allocator, dir);
            }
        }
        return .{
            .name = name,
            .inherits = value(header, "Inherits") orelse "",
            .directories = try dirs.toOwnedSlice(allocator),
        };
    }

    pub fn deinit(self: *Theme, allocator: Allocator) void {
        allocator.free(self.directories);
        self.* = undefined;
    }
};

const Directory = struct {
    path: []const u8,
    scale: u16,
    min: u32,
    max: u32,

    fn parse(path: []const u8, body: []const u8) !Directory {
        var parts = mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (!component(part)) return error.InvalidDirectory;
        const size = try number(body, "Size", 0);
        const scale = try number(body, "Scale", 1);
        if (size == 0 or scale == 0) return error.InvalidDirectory;
        var dir: Directory = .{ .path = path, .scale = scale, .min = size, .max = size };
        const kind = value(body, "Type") orelse "Threshold";
        if (equal(kind, "Scalable")) {
            dir.min = try number(body, "MinSize", size);
            dir.max = try number(body, "MaxSize", size);
            if (dir.min == 0 or dir.min > dir.max) return error.InvalidDirectory;
        } else if (!equal(kind, "Fixed")) {
            // Read an unknown type as the default, as GTK does. Faenza
            // writes "fixed" for all its bitmaps.
            const threshold = try number(body, "Threshold", 2);
            dir.min -|= threshold;
            dir.max += threshold;
        }
        return dir;
    }
};

fn number(body: []const u8, key: []const u8, default: u16) !u16 {
    const digits = value(body, key) orelse return default;
    if (mem.findScalar(u8, digits, '_') != null) return error.InvalidDirectory;
    return std.fmt.parseInt(u16, digits, 10);
}

fn value(body: []const u8, key: []const u8) ?[]const u8 {
    var lines = mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const sep = mem.findScalar(u8, line, '=') orelse continue;
        if (equal(trim(line[0..sep]), key)) return trim(line[sep + 1 ..]);
    }
    return null;
}

fn trim(bytes: []const u8) []const u8 {
    return mem.trim(u8, bytes, " \t\r");
}

fn equal(a: []const u8, b: []const u8) bool {
    return mem.eql(u8, a, b);
}

fn component(name: []const u8) bool {
    return name.len != 0 and !equal(
        name,
        ".",
    ) and !equal(name, "..") and mem.findAny(u8, name, "/\x00") == null;
}

const fixture =
    \\[Icon Theme]
    \\Directories=32/places, small, scalable
    \\ScaledDirectories=16@2
    \\[small]
    \\Size=16
    \\[32/places]
    \\Type=Fixed
    \\Size=32
    \\[scalable]
    \\Type=Scalable
    \\Size=48
    \\MinSize=18
    \\MaxSize=64
    \\[16@2]
    \\Size=16
    \\Scale=2
    \\Type=Fixed
;

test "directory order, scale, ranges, root and format preference" {
    const a = testing.allocator;
    var theme: Theme = try .parse(a, "A", fixture);
    defer theme.deinit(a);
    var files: Files = .empty;
    defer files.deinit(a);
    const paths = [_][]const u8{
        "/user/A/32/places/folder.svg", "/sys/A/32/places/folder.png",
        "/sys/A/small/folder.png",      "/sys/A/small/folder.svg",
        "/sys/A/scalable/folder.svg",   "/sys/A/16@2/folder.png",
    };
    for (paths) |path| try files.put(a, path, {});
    const catalog: Catalog = .{
        .roots = &.{ "/user/", "/sys" },
        .themes = &.{theme},
        .files = &files,
    };
    const sizes = [_]u16{ 32, 18, 19, 64, 80, 16, 15 };
    const scales = [_]u16{ 1, 1, 1, 1, 1, 2, 2 };
    for (sizes, scales, [_]usize{ 0, 2, 4, 4, 4, 5, 4 }) |size, scale, expected| {
        const path = try catalog.lookup(.{
            .theme = "A",
            .name = names.folder,
            .size = size,
            .scale = scale,
        });
        try testing.expectEqualStrings(paths[expected], path.?);
    }
    try testing.expect(files.remove(paths[4]));
    const nearest = try catalog.lookup(.{
        .theme = "A",
        .name = names.folder,
        .size = 15,
        .scale = 2,
    });
    try testing.expectEqualStrings(paths[0], nearest.?);
}

test "depth first inheritance survives cycles, then hicolor and loose files" {
    const a = testing.allocator;
    const header = "[Icon Theme]\r\nDirectories=d\r\nInherits=";
    const dir = "\r\n[d]\r\nSize=24";
    var themes: [6]Theme = undefined;
    var count: usize = 0;
    defer for (themes[0..count]) |*theme| theme.deinit(a);
    const inherits = .{ "B, C", "A, D", "", "", "E", "A" };
    inline for (.{ "A", "B", "C", "D", "hicolor", "E" }, inherits) |name, parents| {
        const section = if (comptime equal(name, "A")) "\r\n[d]\r\nSize=96" else dir;
        themes[count] = try Theme.parse(a, name, header ++ parents ++ section);
        count += 1;
    }
    var files: Files = .empty;
    defer files.deinit(a);
    const catalog: Catalog = .{ .roots = &.{"/icons"}, .themes = &themes, .files = &files };
    const query: Query = .{ .theme = "A", .name = names.back, .size = 24 };
    try files.put(a, "/icons/A/d/go-previous.xpm", {});
    try testing.expect(try catalog.lookup(query) == null);
    for ([_][]const u8{
        "/icons/go-previous.svg",           "/icons/E/d/go-previous.svg",
        "/icons/hicolor/d/go-previous.png", "/icons/C/d/go-previous.svg",
        "/icons/D/d/go-previous.svg",       "/icons/B/d/go-previous.png",
        "/icons/A/d/go-previous.png",
    }) |path| {
        try files.put(a, path, {});
        try testing.expectEqualStrings(path, (try catalog.lookup(query)).?);
    }
    // An explicit hicolor parent keeps its position ahead of B and C.
    themes[0].inherits = "hicolor, B, C";
    try testing.expect(files.remove("/icons/A/d/go-previous.png"));
    try testing.expect(files.remove("/icons/hicolor/d/go-previous.png"));
    try testing.expectEqualStrings("/icons/E/d/go-previous.svg", (try catalog.lookup(query)).?);
}

test "malformed scale cannot outrank a valid directory" {
    const a = testing.allocator;
    var files: Files = .empty;
    defer files.deinit(a);
    try files.put(a, "/A/d/x.svg", {});
    try files.put(a, "/A/fallback/x.svg", {});
    inline for (.{ "02", "0_2" }, .{ "/A/d/x.svg", "/A/fallback/x.svg" }) |scale, expected| {
        const index = "[Icon Theme]\nDirectories=d,fallback\n[d]\nSize=16\nScale=" ++ scale ++
            "\n[fallback]\nSize=32";
        var theme: Theme = try .parse(a, "A", index);
        defer theme.deinit(a);
        const catalog: Catalog = .{ .roots = &.{"/"}, .themes = &.{theme}, .files = &files };
        const path = try catalog.lookup(.{ .theme = "A", .name = "x", .size = 16, .scale = 2 });
        try testing.expectEqualStrings(expected, path.?);
    }
}

test "skip invalid sections and reject invalid requests" {
    const a = testing.allocator;
    try testing.expectError(error.InvalidTheme, Theme.parse(a, "A", "[other]"));
    var theme: Theme = try .parse(a, "A",
        \\[Icon Theme]
        \\Directories=../x,absent,bad,valid,lower
        \\[../x]
        \\Size=24
        \\[bad]
        \\Size=65536
        \\[valid]
        \\Size=65535
        \\Scale=65535
        \\[lower]
        \\Size=32
        \\Type=fixed
    );
    defer theme.deinit(a);
    try testing.expectEqual(2, theme.directories.len);
    var files: Files = .empty;
    defer files.deinit(a);
    try files.put(a, "/A/valid/folder.png", {});
    const catalog: Catalog = .{ .roots = &.{"/"}, .themes = &.{theme}, .files = &files };
    var query: Query = .{ .theme = "A", .name = names.folder, .size = 65535, .scale = 65535 };
    try testing.expectEqualStrings("/A/valid/folder.png", (try catalog.lookup(query)).?);
    try files.put(a, "/A/lower/document.png", {});
    const bitmap = try catalog.lookup(.{ .theme = "A", .name = "document", .size = 34 });
    try testing.expectEqualStrings("/A/lower/document.png", bitmap.?);
    query.name = "../x";
    try testing.expectError(error.InvalidName, catalog.lookup(query));
    query.scale = 0;
    try testing.expectError(error.InvalidSize, catalog.lookup(query));
}
