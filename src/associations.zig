//! MIME Applications Associations 1.0.1, without file or environment access.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

pub const Handler = struct {
    id: []const u8,
    mime_types: []const []const u8 = &.{},
    /// Include masked entries so a lower directory cannot revive the same ID.
    available: bool = true,
};

pub const Directory = struct {
    /// Contents of $desktop-mimeapps.list files in XDG_CURRENT_DESKTOP order.
    desktop_specific: []const []const u8 = &.{},
    mimeapps: []const u8 = "",
    /// Desktop entries in fallback order. Leave empty for config directories.
    handlers: []const Handler = &.{},
};

const Candidate = struct {
    handler: *const Handler,
    association: enum { undecided, included, excluded } = .undecided,
};
const Candidates = std.StringHashMapUnmanaged(Candidate);

/// Pass canonical MIME types from most to least specific, and directories in
/// XDG search order (config home, config dirs, data home, data dirs). Returns
/// a borrowed Handler.id or null. Temporary space scales with distinct IDs.
pub fn resolve(
    allocator: mem.Allocator,
    mime_types: []const []const u8,
    directories: []const Directory,
) mem.Allocator.Error!?[]const u8 {
    var candidates: Candidates = .empty;
    defer candidates.deinit(allocator);
    for (directories) |directory| {
        for (directory.handlers) |*handler| {
            if (handler.id.len == 0) continue;
            const entry = try candidates.getOrPut(allocator, handler.id);
            if (!entry.found_existing) entry.value_ptr.* = .{ .handler = handler };
        }
    }

    for (mime_types) |mime_type| {
        if (mime_type.len == 0) continue;
        var values = candidates.valueIterator();
        while (values.next()) |candidate| candidate.association = .undecided;
        const fallback = associate(&candidates, mime_type, directories) orelse continue;

        // Defaults can name higher-precedence entries and rely on associations
        // established by lower-precedence files. Only now can we validate them.
        for (directories) |directory| {
            for (directory.desktop_specific) |contents| {
                if (preferred(&candidates, contents, mime_type)) |id| return id;
            }
            if (preferred(&candidates, directory.mimeapps, mime_type)) |id| return id;
        }
        return fallback;
    }
    return null;
}

fn associate(
    candidates: *Candidates,
    mime_type: []const u8,
    directories: []const Directory,
) ?[]const u8 {
    var fallback: ?[]const u8 = null;
    for (directories) |directory| {
        const lists = parse(directory.mimeapps, mime_type);
        var added = mem.tokenizeScalar(u8, lists.added, ';');
        while (added.next()) |item| {
            const candidate = candidates.getPtr(mem.trim(u8, item, " \t")) orelse continue;
            if (candidate.association != .undecided or !candidate.handler.available) continue;
            candidate.association = .included;
            if (fallback == null) fallback = candidate.handler.id;
        }
        var removed = mem.tokenizeScalar(u8, lists.removed, ';');
        while (removed.next()) |item| {
            const candidate = candidates.getPtr(mem.trim(u8, item, " \t")) orelse continue;
            if (candidate.association == .undecided) candidate.association = .excluded;
        }

        // Encountering an entry closes its ID to all lower edits, even when
        // it does not advertise this type.
        for (directory.handlers) |handler| {
            const candidate = candidates.getPtr(handler.id) orelse continue;
            if (candidate.association != .undecided) continue;
            candidate.association = .excluded;
            if (!handler.available) continue;
            for (handler.mime_types) |declared| {
                if (!mem.eql(u8, declared, mime_type)) continue;
                candidate.association = .included;
                if (fallback == null) fallback = handler.id;
                break;
            }
        }
    }
    return fallback;
}

fn preferred(
    candidates: *const Candidates,
    contents: []const u8,
    mime_type: []const u8,
) ?[]const u8 {
    var defaults = mem.tokenizeScalar(u8, parse(contents, mime_type).defaults, ';');
    while (defaults.next()) |item| {
        const candidate = candidates.get(mem.trim(u8, item, " \t")) orelse continue;
        if (candidate.association == .included) return candidate.handler.id;
    }
    return null;
}

const Lists = struct {
    defaults: []const u8 = "",
    added: []const u8 = "",
    removed: []const u8 = "",
};

fn parse(contents: []const u8, mime_type: []const u8) Lists {
    var lists: Lists = .{};
    var group: ?*[]const u8 = null;
    var lines = mem.tokenizeScalar(u8, contents, '\n');
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            group = null;
            if (mem.eql(u8, line, "[Default Applications]")) group = &lists.defaults;
            if (mem.eql(u8, line, "[Added Associations]")) group = &lists.added;
            if (mem.eql(u8, line, "[Removed Associations]")) group = &lists.removed;
            continue;
        }
        const target = group orelse continue;
        const equals = mem.findScalar(u8, line, '=') orelse continue;
        if (mem.eql(u8, mem.trimEnd(u8, line[0..equals], " \t"), mime_type)) {
            target.* = line[equals + 1 ..];
        }
    }
    return lists;
}

const plain = &.{"text/plain"};
const editor: Handler = .{ .id = "editor.desktop", .mime_types = plain };
const viewer: Handler = .{ .id = "viewer.desktop", .mime_types = plain };

test "defaults require installed associated entries and outrank fallback across files" {
    const dirs: []const Directory = &.{
        .{ .mimeapps =
        \\[Default Applications]
        \\text/plain=missing.desktop;unrelated.desktop;
        \\[Added Associations]
        \\text/plain=viewer.desktop;
        },
        .{
            .mimeapps = "[Default Applications]\r\n# comment\r\n text/plain = ;; " ++
                "editor.desktop ;viewer.desktop\r\n" ++
                "[Other]\ntext/plain=viewer.desktop",
            .handlers = &.{ viewer, editor, .{ .id = "unrelated.desktop" } },
        },
    };
    try testing.expectEqualStrings(editor.id, (try resolve(testing.allocator, plain, dirs)).?);
}

test "desktop-specific files only set defaults and can rely on lower additions" {
    const dirs: []const Directory = &.{
        .{
            .desktop_specific = &.{
                \\[Default Applications]
                \\text/plain=wrong.desktop;extra.desktop;
                \\[Added Associations]
                \\text/plain=wrong.desktop;
                \\[Removed Associations]
                \\text/plain=extra.desktop;
                ,
                "[Default Applications]\ntext/plain=viewer.desktop",
            },
            .mimeapps = "[Default Applications]\ntext/plain=editor.desktop",
        },
        .{
            .mimeapps = "[Added Associations]\ntext/plain=viewer.desktop;extra.desktop;",
            .handlers = &.{
                editor,
                viewer,
                .{ .id = "wrong.desktop" },
                .{ .id = "extra.desktop" },
            },
        },
    };
    try testing.expectEqualStrings(
        "extra.desktop",
        (try resolve(testing.allocator, plain, dirs)).?,
    );
}

test "first edit wins and additions retain list order before declared handlers" {
    const dirs: []const Directory = &.{
        .{ .mimeapps =
        \\[Added Associations]
        \\text/plain=missing.desktop;second.desktop;first.desktop;
        \\[Removed Associations]
        \\text/plain=viewer.desktop;
        },
        .{
            .mimeapps =
            \\[Default Applications]
            \\text/plain=viewer.desktop;
            \\[Added Associations]
            \\text/plain=viewer.desktop;
            \\[Removed Associations]
            \\text/plain=second.desktop;
            ,
            .handlers = &.{
                editor,
                viewer,
                .{ .id = "first.desktop" },
                .{ .id = "second.desktop" },
            },
        },
    };
    try testing.expectEqualStrings(
        "second.desktop",
        (try resolve(testing.allocator, plain, dirs)).?,
    );
    try testing.expectEqualStrings(viewer.id, (try resolve(testing.allocator, plain, dirs[1..])).?);
}

test "lower defaults can select higher entries but lower associations cannot change them" {
    const dirs: []const Directory = &.{
        .{ .handlers = &.{
            .{ .id = "masked.desktop", .available = false },
            .{ .id = "other.desktop" },
            editor,
            viewer,
        } },
        .{
            .mimeapps =
            \\[Default Applications]
            \\text/plain=masked.desktop;other.desktop;viewer.desktop;
            \\[Added Associations]
            \\text/plain=masked.desktop;other.desktop;
            \\[Removed Associations]
            \\text/plain=viewer.desktop;
            ,
            .handlers = &.{
                .{ .id = "masked.desktop", .mime_types = plain },
                .{ .id = "other.desktop", .mime_types = plain },
            },
        },
    };
    try testing.expectEqualStrings(viewer.id, (try resolve(testing.allocator, plain, dirs)).?);
}

test "specific fallback precedes parent defaults and removals stay local to each type" {
    const types: []const []const u8 = &.{ "text/markdown", "text/plain" };
    const dirs: []const Directory = &.{.{
        .mimeapps =
        \\[Default Applications]
        \\text/plain=viewer.desktop;
        \\[Removed Associations]
        \\text/markdown=viewer.desktop;
        \\text/html=viewer.desktop;
        \\text/plain=editor.desktop;
        ,
        .handlers = &.{ .{ .id = editor.id, .mime_types = types }, viewer },
    }};
    try testing.expectEqualStrings(editor.id, (try resolve(testing.allocator, types, dirs)).?);
    const inherited = try resolve(testing.allocator, &.{ "text/html", "text/plain" }, dirs);
    try testing.expectEqualStrings(viewer.id, inherited.?);
    try testing.expectEqual(null, try resolve(testing.allocator, &.{"text/html"}, dirs));
}

test "without preferences use caller order and distinguish allocation failure from no match" {
    const dirs: []const Directory = &.{.{ .handlers = &.{ viewer, editor } }};
    try testing.expectEqualStrings(viewer.id, (try resolve(testing.allocator, plain, dirs)).?);
    try testing.expectEqual(null, try resolve(testing.allocator, plain, &.{}));
    try testing.expectError(error.OutOfMemory, resolve(testing.failing_allocator, plain, dirs));
}
