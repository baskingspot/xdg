//! Read Application metadata without resolving executables or interpreting commands.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

pub const max_bytes = 256 * 1024;
pub const Error = error{ TooLarge, InvalidEntry, NotApplication, NoSpaceLeft };

pub const Entry = struct {
    name: []const u8 = "",
    icon: ?[]const u8 = null,
    hidden: bool = false,
    no_display: bool = false,
    only_show_in: ?[]const u8 = null,
    not_show_in: []const u8 = "",
    mime_types: []const u8 = "",
    /// Opaque template. No quoting, field codes or shell syntax are evaluated.
    exec: ?[]const u8 = null,
    try_exec: ?[]const u8 = null,
    terminal: bool = false,
    dbus_activatable: bool = false,

    /// Menu visibility only. NoDisplay does not invalidate a MIME association.
    /// Pass XDG_CURRENT_DESKTOP verbatim; the first matching desktop wins.
    pub fn visible(self: *const Entry, desktops: []const u8) bool {
        if (self.hidden or self.no_display or desktops.len > 1024) return false;
        var names = mem.tokenizeScalar(u8, desktops, ':');
        while (names.next()) |name| {
            if (contains(self.not_show_in, name)) return false;
            if (contains(self.only_show_in orelse "", name)) return true;
        }
        return self.only_show_in == null;
    }

    /// Exact declaration only. Alias resolution and defaults belong to the caller.
    pub fn supportsMimeType(self: *const Entry, mime: []const u8) bool {
        return !self.hidden and contains(self.mime_types, mime);
    }
};

fn contains(values: []const u8, needle: []const u8) bool {
    var items = mem.tokenizeScalar(u8, values, ';');
    while (items.next()) |item| if (mem.eql(u8, item, needle)) return true;
    return false;
}

const Key = enum {
    Type,
    Name,
    Icon,
    Hidden,
    NoDisplay,
    OnlyShowIn,
    NotShowIn,
    MimeType,
    Exec,
    TryExec,
    Terminal,
    DBusActivatable,
};
const Fields = std.EnumMap(Key, []const u8);

/// Pass LC_MESSAGES in POSIX form, or "" for the base name. Results borrow
/// bytes and disjoint scratch (only escaped strings need space). Scratch is
/// unspecified on error. A Hidden tombstone masks lower-priority desktop IDs
/// even when it has no other keys.
pub fn parse(bytes: []const u8, locale: []const u8, scratch: []u8) Error!Entry {
    if (bytes.len > max_bytes or locale.len > 128) return error.TooLarge;
    if (!std.unicode.utf8ValidateSlice(bytes) or mem.findScalar(u8, bytes, 0) != null)
        return error.InvalidEntry;

    var fields: Fields = .{};
    var names: Localized = .{};
    var icons: Localized = .{};
    var group: enum { start, main, other } = .start;
    var lines = mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (mem.findScalar(u8, line, '\r') != null) return error.InvalidEntry;
        if (line[0] == '[') {
            if (line.len < 3 or line[line.len - 1] != ']') return error.InvalidEntry;
            if (mem.eql(u8, line, "[Desktop Entry]")) {
                if (group != .start) return error.InvalidEntry;
                group = .main;
            } else {
                if (group == .start) return error.InvalidEntry;
                group = .other;
            }
            continue;
        }
        if (group == .other) continue;
        if (group != .main) return error.InvalidEntry;
        const split = mem.findScalar(u8, line, '=') orelse return error.InvalidEntry;
        const key = mem.trimEnd(u8, line[0..split], " \t");
        const value = mem.trimStart(u8, line[split + 1 ..], " \t");
        if (key.len == 0) return error.InvalidEntry;
        if (mem.startsWith(u8, key, "Name[")) {
            try names.add(locale, key[5..], value);
        } else if (mem.startsWith(u8, key, "Icon[")) {
            try icons.add(locale, key[5..], value);
        } else if (std.meta.stringToEnum(Key, key)) |field| {
            if (fields.contains(field)) return error.InvalidEntry;
            fields.put(field, value);
        }
    }
    if (try boolean(fields.get(.Hidden))) return .{ .hidden = true };
    const kind = fields.get(.Type) orelse return error.InvalidEntry;
    if (!mem.eql(u8, kind, "Application")) return error.NotApplication;
    const base = fields.get(.Name) orelse return error.InvalidEntry;
    if (base.len == 0) return error.InvalidEntry;
    var storage = scratch;
    return application(&fields, names.best() orelse base, icons.best(), &storage);
}

fn application(
    fields: *const Fields,
    name: []const u8,
    icon: ?[]const u8,
    storage: *[]u8,
) Error!Entry {
    const dbus = try boolean(fields.get(.DBusActivatable));
    const exec = try decode(fields.get(.Exec), storage);
    if (!dbus and exec == null) return error.InvalidEntry;
    return .{
        .name = try decode(name, storage) orelse return error.InvalidEntry,
        .icon = try decode(icon orelse fields.get(.Icon), storage),
        .no_display = try boolean(fields.get(.NoDisplay)),
        .only_show_in = try list(fields.get(.OnlyShowIn)),
        .not_show_in = try list(fields.get(.NotShowIn)) orelse "",
        .mime_types = try list(fields.get(.MimeType)) orelse "",
        .exec = exec,
        .try_exec = try decode(fields.get(.TryExec), storage),
        .terminal = try boolean(fields.get(.Terminal)),
        .dbus_activatable = dbus,
    };
}

// Keep one slot per fallback so file order cannot override locale priority.
const Localized = struct {
    values: [4]?[]const u8 = @splat(null),

    fn add(self: *Localized, locale: []const u8, suffix: []const u8, value: []const u8) Error!void {
        if (suffix.len < 2 or suffix[suffix.len - 1] != ']') return error.InvalidEntry;
        const tag = suffix[0 .. suffix.len - 1];
        const rank = localeRank(locale, tag) orelse return;
        if (self.values[rank] != null) return error.InvalidEntry;
        self.values[rank] = value;
    }

    fn best(self: *const Localized) ?[]const u8 {
        for (self.values) |value| if (value) |text| return text;
        return null;
    }
};

fn localeRank(locale: []const u8, tag: []const u8) ?usize {
    var parts = mem.splitScalar(u8, locale, '@');
    const language_country = mem.sliceTo(parts.first(), '.');
    const language = mem.sliceTo(language_country, '_');
    if (mem.eql(u8, language, "C") or mem.eql(u8, language, "POSIX")) return null;
    var candidate = mem.splitScalar(u8, tag, '@');
    const base = candidate.first();
    const modifier = candidate.next();
    if (modifier) |expected| {
        if (!mem.eql(u8, parts.next() orelse return null, expected)) return null;
        if (candidate.next() != null) return null;
    }
    if (mem.eql(u8, base, language_country)) return if (modifier != null) 0 else 1;
    if (mem.eql(u8, base, language)) return if (modifier != null) 2 else 3;
    return null;
}

fn boolean(raw: ?[]const u8) Error!bool {
    const value = raw orelse return false;
    if (mem.eql(u8, value, "true")) return true;
    if (mem.eql(u8, value, "false")) return false;
    return error.InvalidEntry;
}

fn list(raw: ?[]const u8) Error!?[]const u8 {
    const value = raw orelse return null;
    // Desktop identifiers and MIME names need no escapes. Never split an
    // escaped semicolon into two apparent associations.
    if (mem.findScalar(u8, value, '\\') != null) return error.InvalidEntry;
    return value;
}

fn decode(raw: ?[]const u8, storage: *[]u8) Error!?[]const u8 {
    const value = raw orelse return null;
    if (value.len == 0) return null;
    if (mem.findScalar(u8, value, '\\') == null) return value;
    var output: std.ArrayList(u8) = .initBuffer(storage.*);
    var escaped = false;
    for (value) |byte| {
        if (!escaped and byte == '\\') {
            escaped = true;
            continue;
        }
        const decoded: u8 = if (escaped) switch (byte) {
            's' => ' ',
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '\\' => '\\',
            else => return error.InvalidEntry,
        } else byte;
        output.appendBounded(decoded) catch return error.NoSpaceLeft;
        escaped = false;
    }
    if (escaped) return error.InvalidEntry;
    storage.* = storage.*[output.items.len..];
    return output.items;
}

test "installed Vim and ImageMagick entries (excerpts)" {
    const vim = try parse(
        \\[Desktop Entry]
        \\Name[fr]=Vim
        \\Name=Vim
        \\TryExec=vim
        \\Exec=vim %F
        \\Terminal=true
        \\Type=Application
        \\Icon=gvim
        \\MimeType=text/english;text/plain;text/x-makefile;text/x-c++hdr;text/x-c++src;
    , "fr", &.{});
    try testing.expectEqualStrings("vim %F", vim.exec.?);
    try testing.expectEqualStrings("vim", vim.try_exec.?);
    try testing.expect(vim.terminal and vim.visible(""));
    try testing.expect(vim.supportsMimeType("text/plain"));
    try testing.expect(!vim.supportsMimeType("text/x-c"));
    const display = try parse(
        \\[Desktop Entry]
        \\Version=1.0
        \\Name=ImageMagick (color depth=q16)
        \\Exec=/usr/bin/display-im7.q16 -nostdin %F
        \\Terminal=false
        \\Icon=display-im7.q16
        \\Type=Application
    , "", &.{});
    try testing.expectEqualStrings("ImageMagick (color depth=q16)", display.name);
    try testing.expectEqualStrings("display-im7.q16", display.icon.?);
    try testing.expect(!display.terminal);
}

const header = "[Desktop Entry]\nType=Application\n";
const app = header ++ "Name=Files\nExec=files %U\n";

test "locale fallback ignores encoding and ranks territory ahead of modifier" {
    const text = app ++
        \\Name[sr_RS]=RS
        \\Name[sr@latin]=Latin
        \\Name[sr]=Датотеке
        \\Icon=folder
        \\Icon[sr]=local
    ;
    const exact = try parse(text ++ "\nName[sr_RS@latin]=Exact", "sr_RS.UTF-8@latin", &.{});
    try testing.expectEqualStrings("Exact", exact.name);
    try testing.expectEqualStrings("local", exact.icon.?);
    try testing.expectEqualStrings("RS", (try parse(text, "sr_RS.UTF-8@latin", &.{})).name);
    try testing.expectEqualStrings("Latin", (try parse(text, "sr_ME@latin", &.{})).name);
    try testing.expectEqualStrings("Датотеке", (try parse(text, "sr_ME", &.{})).name);
    try testing.expectEqualStrings("Files", (try parse(text, "C.UTF-8", &.{})).name);
}

test "menu filters are ordered, NoDisplay preserves associations, Hidden masks them" {
    const filtered = try parse(app ++ "OnlyShowIn=GNOME;KDE;\nNotShowIn=XFCE;", "", &.{});
    try testing.expect(filtered.visible("other:KDE:XFCE"));
    try testing.expect(!filtered.visible("XFCE:GNOME"));
    try testing.expect(!filtered.visible("GNOME-Classic"));
    try testing.expect(!filtered.visible(""));
    const handler = try parse(
        header ++ "Name=A\nDBusActivatable=true\nNoDisplay=true\nMimeType=image/png",
        "",
        &.{},
    );
    try testing.expect(handler.dbus_activatable and handler.exec == null);
    try testing.expect(!handler.visible("KDE"));
    try testing.expect(handler.supportsMimeType("image/png"));
    const deleted = try parse("[Desktop Entry]\nHidden=true", "", &.{});
    try testing.expect(deleted.hidden and !deleted.visible(""));
    try testing.expect(!(try parse(
        app ++ "Hidden=true\nMimeType=image/png",
        "",
        &.{},
    )).supportsMimeType("image/png"));
}

test "decode once into exact scratch, ignoring action keys" {
    const text = "# comment\r\n" ++ header ++ "Name = A\\sB\r\nIcon=/a\\\\b\nExec=x --arg=y %u\n" ++
        "[Desktop Action New]\nName=New\nExec=other\nHidden=true";
    var buf: [7]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, parse(text, "", buf[0..6]));
    const parsed = try parse(text, "", &buf);
    try testing.expectEqualStrings("A B", parsed.name);
    try testing.expectEqualStrings("/a\\b", parsed.icon.?);
    try testing.expectEqualStrings("x --arg=y %u", parsed.exec.?);
}

test "malformed, ambiguous and oversized files" {
    var buf: [32]u8 = undefined;
    for ([_][]const u8{
        "",
        "Name=A",
        "[Desktop Entry",
        header ++ "Name=A",
        header ++ "Name[de]=A\nExec=x",
        app ++ "Name=B",
        app ++ "Hidden=yes",
        app ++ "Terminal=1",
        app ++ "[Desktop Entry]",
        app ++ "Name[de]=A\nName[de]=B",
        app ++ "Icon=\\q",
        app ++ "Icon=x\\",
        app ++ "broken",
        app ++ "MimeType=image/png\\;text/plain",
        app ++ "Icon=\xff",
        app ++ "Icon=\x00",
    }) |text| try testing.expectError(error.InvalidEntry, parse(text, "de", &buf));
    try testing.expectError(error.NotApplication, parse("[Desktop Entry]\nType=Link", "", &buf));
    var bytes: [max_bytes + 1]u8 = @splat(' ');
    @memcpy(bytes[0..app.len], app);
    _ = try parse(bytes[0..max_bytes], "", &buf);
    try testing.expectError(error.TooLarge, parse(&bytes, "", &buf));
}
