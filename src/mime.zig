//! Filename hints from one shared-mime-info globs2 file, without magic sniffing,
//! alias resolution or cross-directory overrides. Supports literals and a single
//! `*` with ASCII case folding. Skips malformed records, __NOGLOBS__, escapes,
//! `?`, bracket expressions and multiple stars. Unknown flags and fields are ignored.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;
const testing = std.testing;

pub const max_bytes = 1024 * 1024;
pub const max_name = 255;
pub const max_rules = 8192;

pub const Result = union(enum) {
    unknown,
    ambiguous,
    matched: []const u8,
};

pub const Database = struct {
    rules: []const Rule,

    /// Borrow both buffers unchanged for the database lifetime. Scratch contents
    /// are unspecified on error; never use a truncated table to decide a tie.
    pub fn parse(bytes: []const u8, scratch: []Rule) error{ TooLarge, TooManyRules }!Database {
        if (bytes.len > max_bytes) return error.TooLarge;
        var rules: std.ArrayList(Rule) = .initBuffer(scratch[0..@min(scratch.len, max_rules)]);
        var lines = mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const rule = Rule.parse(mem.trimEnd(u8, line, "\r")) orelse continue;
            // The database repeats a case-sensitive rule without its flag for
            // readers that would reject flags. Only the first one counts.
            if (rules.last()) |*last| {
                if (last.case_sensitive and !rule.case_sensitive and
                    mem.eql(
                        u8,
                        last.mime,
                        rule.mime,
                    ) and mem.eql(u8, last.pattern, rule.pattern)) continue;
            }
            rules.appendBounded(rule) catch return error.TooManyRules;
        }
        return .{ .rules = rules.items };
    }

    /// Takes a basename, not a path. A matched MIME type borrows the input bytes.
    pub fn lookup(self: Database, name: []const u8) Result {
        if (name.len == 0 or name.len > max_name or mem.findAny(u8, name, "/\x00") != null)
            return .unknown;
        var best: ?*const Rule = null;
        var ambiguous = false;
        for (self.rules) |*rule| {
            if (!rule.matches(name)) continue;
            if (best) |previous| {
                switch (rule.order(previous)) {
                    .lt => continue,
                    .eq => {
                        if (!ascii.eqlIgnoreCase(rule.mime, previous.mime)) ambiguous = true;
                        continue;
                    },
                    .gt => {},
                }
            }
            best = rule;
            ambiguous = false;
        }
        if (ambiguous) return .ambiguous;
        const winner = best orelse return .unknown;
        return .{ .matched = winner.mime };
    }
};

pub const Rule = struct {
    mime: []const u8,
    pattern: []const u8,
    star: ?u8,
    weight: u8,
    case_sensitive: bool,

    fn parse(line: []const u8) ?Rule {
        if (line.len == 0 or line[0] == '#') return null;
        var fields = mem.splitScalar(u8, line, ':');
        const digits = fields.first();
        if (digits.len == 0 or digits.len > 3) return null;
        for (digits) |digit| if (!ascii.isDigit(digit)) return null;
        const weight = std.fmt.parseInt(u8, digits, 10) catch return null;
        if (weight > 100) return null;
        const mime = fields.next() orelse return null;
        _ = separator(mime) orelse return null;
        const pattern = fields.next() orelse return null;
        if (pattern.len == 0 or pattern.len > max_name + 1) return null;
        if (mem.eql(u8, pattern, "__NOGLOBS__")) return null;
        if (mem.findAny(u8, pattern, "?[/\\\x00") != null) return null;
        const star = mem.findScalar(u8, pattern, '*');
        if (star) |index| {
            if (mem.findScalar(u8, pattern[index + 1 ..], '*') != null) return null;
        }
        var flags = mem.splitScalar(u8, fields.next() orelse "", ',');
        const case_sensitive = while (flags.next()) |flag| {
            if (mem.eql(u8, flag, "cs")) break true;
        } else false;
        return .{
            .mime = mime,
            .pattern = pattern,
            .star = if (star) |index| @intCast(index) else null,
            .weight = weight,
            .case_sensitive = case_sensitive,
        };
    }

    fn matches(self: *const Rule, name: []const u8) bool {
        const index: usize = self.star orelse return self.equal(self.pattern, name);
        if (name.len < self.pattern.len - 1) return false;
        const suffix = self.pattern[index + 1 ..];
        return self.equal(suffix, name[name.len - suffix.len ..]) and
            self.equal(self.pattern[0..index], name[0..index]);
    }

    fn equal(self: *const Rule, a: []const u8, b: []const u8) bool {
        return if (self.case_sensitive) mem.eql(u8, a, b) else ascii.eqlIgnoreCase(a, b);
    }

    fn order(self: *const Rule, other: *const Rule) std.math.Order {
        // Literal filenames take precedence over wildcard rules, even heavier ones.
        if (self.star == null and other.star != null) return .gt;
        if (self.star != null and other.star == null) return .lt;
        if (self.weight != other.weight) return std.math.order(self.weight, other.weight);
        return std.math.order(self.pattern.len, other.pattern.len);
    }
};

fn separator(mime: []const u8) ?usize {
    if (mime.len > max_name) return null;
    const slash = mem.findScalar(u8, mime, '/') orelse return null;
    for ([_][]const u8{ mime[0..slash], mime[slash + 1 ..] }) |part| {
        if (part.len == 0 or part.len > 127 or !ascii.isAlphanumeric(part[0])) return null;
        for (part) |c| {
            if (!ascii.isAlphanumeric(c) and mem.findScalar(
                u8,
                "!#$&^_.+-",
                c,
            ) == null) return null;
        }
    }
    return slash;
}

/// Default theme name only. Does not consult mime/icons or mime/generic-icons.
pub fn iconName(mime: []const u8, out: []u8) ?[]const u8 {
    const slash = separator(mime) orelse return null;
    if (out.len < mime.len) return null;
    for (mime, 0..) |c, i| out[i] = ascii.toLower(c);
    out[slash] = '-';
    return out[0..mime.len];
}

test "literal first, then weight, then longest matching extension" {
    var rules: [4]Rule = undefined;
    const db: Database = try .parse(
        \\50:application/x-tar:*.tar.gz
        \\50:application/gzip:*.gz
        \\40:application/x-log:*.log.gz
        \\10:text/plain:notes.gz
    , &rules);
    try testing.expectEqualStrings("application/x-tar", db.lookup("archive.Tar.GZ").matched);
    try testing.expectEqualStrings("application/gzip", db.lookup("app.log.gz").matched);
    try testing.expectEqualStrings("text/plain", db.lookup("NOTES.GZ").matched);
    try testing.expect(db.lookup("archive.tar.gz.old") == .unknown);
}

test "cs applies only to its rule and unknown flags and fields are ignored" {
    var rules: [3]Rule = undefined;
    const db: Database = try .parse(
        \\60:text/x-c++src:*.C:new,cs:future
        \\50:text/x-csrc:*.c:cs2
        \\50:text/plain:Read* me :cs
    , &rules);
    try testing.expectEqualStrings("text/x-c++src", db.lookup("main.C").matched);
    try testing.expectEqualStrings("text/x-csrc", db.lookup("main.c").matched);
    try testing.expectEqualStrings("text/plain", db.lookup("Read me ").matched);
    try testing.expect(db.lookup("read me ") == .unknown);
    try testing.expect(db.lookup("Read me") == .unknown);
}

test "the copies of case-sensitive rules for older readers match nothing more" {
    var rules: [4]Rule = undefined;
    // As shared-mime-info 2.4 installs them.
    const db: Database = try .parse(
        \\50:text/x-c++src:*.C:cs
        \\50:text/x-c++src:*.C
        \\50:text/x-csrc:*.c:cs
        \\50:text/x-csrc:*.c
    , &rules);
    try testing.expectEqualStrings("text/x-csrc", db.lookup("main.c").matched);
    try testing.expectEqualStrings("text/x-c++src", db.lookup("main.C").matched);
}

test "only distinct types tied at the winning rank are ambiguous" {
    var rules: [4]Rule = undefined;
    const db: Database = try .parse(
        \\50:audio/ogg:*.ogg
        \\50:video/ogg:*.ogg
        \\50:audio/ogg:*.ogg
        \\50:audio/ogg:*.audio.ogg
    , &rules);
    try testing.expect(db.lookup("clip.ogg") == .ambiguous);
    try testing.expectEqualStrings("audio/ogg", db.lookup("clip.audio.ogg").matched);
    const duplicates: Database = try .parse("50:image/png:*.png\r\n50:image/png:*.png", &rules);
    try testing.expectEqualStrings("image/png", duplicates.lookup("a.png").matched);
}

test "skip unsupported and malformed rules without consuming capacity" {
    var rules: [1]Rule = undefined;
    const db: Database = try .parse(
        \\# comment
        \\101:text/plain:*
        \\50:text/plain:
        \\50:text/../plain:*
        \\0:text/plain:__NOGLOBS__
        \\50:text/plain:*.so.[0-9]*
        \\50:text/plain:?.txt
        \\50:text/plain:*a*
        \\50:text/plain:*.txt
    , &rules);
    try testing.expectEqualStrings("text/plain", db.lookup("a.txt").matched);
    try testing.expect(db.lookup("dir/a.txt") == .unknown);
    try testing.expect(db.lookup("__NOGLOBS__") == .unknown);
}

test "reject oversized input and incomplete tables, bound basename length" {
    var rules: [1]Rule = undefined;
    const large = try testing.allocator.alloc(u8, max_bytes + 1);
    defer testing.allocator.free(large);
    try testing.expectError(error.TooLarge, Database.parse(large, &rules));
    try testing.expectError(
        error.TooManyRules,
        Database.parse("0:text/plain:*\n100:image/png:*.png", &rules),
    );
    const db: Database = try .parse("0:text/plain:*", &rules);
    const name: [max_name + 1]u8 = @splat('x');
    try testing.expect(db.lookup(name[0..max_name]) == .matched);
    try testing.expect(db.lookup(&name) == .unknown);
    try testing.expect(db.lookup("") == .unknown);
}

test "theme names preserve subtype punctuation and never contain paths" {
    var out: [13]u8 = undefined;
    try testing.expectEqualStrings("image-svg+xml", iconName("Image/SVG+xml", &out).?);
    try testing.expect(iconName("image/png", out[0..8]) == null);
    try testing.expect(iconName("text/../a", &out) == null);
    try testing.expectEqualStrings("image-svg+xml", &out);
}
