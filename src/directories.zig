//! XDG Base Directory 0.8 on POSIX. Keep env unchanged and arena alive while
//! using results. Only the host can check runtime directory ownership and mode.

const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;
const Environment = std.process.Environ.Map;
const testing = std.testing;

// Reserve the terminating NUL in a Linux path. Bound the entire search list
// separately so even a list of single-byte roots has bounded storage.
const max_path_bytes = 4095;
const max_list_bytes = 128 * 1024;

pub fn dataHome(arena: Allocator, env: *const Environment) !?[]const u8 {
    return home(arena, env, "XDG_DATA_HOME", ".local/share");
}

pub fn configHome(arena: Allocator, env: *const Environment) !?[]const u8 {
    return home(arena, env, "XDG_CONFIG_HOME", ".config");
}

pub fn stateHome(arena: Allocator, env: *const Environment) !?[]const u8 {
    return home(arena, env, "XDG_STATE_HOME", ".local/state");
}

pub fn cacheHome(arena: Allocator, env: *const Environment) !?[]const u8 {
    return home(arena, env, "XDG_CACHE_HOME", ".cache");
}

pub fn runtimeDir(env: *const Environment) ?[]const u8 {
    return absolute(env.get("XDG_RUNTIME_DIR") orelse return null);
}

pub fn dataDirs(arena: Allocator, env: *const Environment) ![]const []const u8 {
    return shared(
        arena,
        env.get("XDG_DATA_DIRS") orelse "",
        &.{ "/usr/local/share", "/usr/share" },
    );
}

pub fn configDirs(arena: Allocator, env: *const Environment) ![]const []const u8 {
    return shared(arena, env.get("XDG_CONFIG_DIRS") orelse "", &.{"/etc/xdg"});
}

fn absolute(path: []const u8) ?[]const u8 {
    if (path.len > max_path_bytes or !std.Io.Dir.path.isAbsolutePosix(path)) return null;
    if (mem.findScalar(u8, path, 0) != null) return null;
    return path;
}

fn home(
    arena: Allocator,
    env: *const Environment,
    key: []const u8,
    suffix: []const u8,
) !?[]const u8 {
    if (absolute(env.get(key) orelse "")) |path| return path;
    const base = absolute(env.get("HOME") orelse return null) orelse return null;
    const separator = if (base[base.len - 1] == '/') "" else "/";
    if (base.len + separator.len + suffix.len > max_path_bytes) return null;
    const result = try mem.concat(arena, u8, &.{ base, separator, suffix });
    return result;
}

fn shared(arena: Allocator, value: []const u8, defaults: []const []const u8) ![]const []const u8 {
    if (value.len == 0) return defaults;
    if (value.len > max_list_bytes) return error.SearchPathTooLong;

    var roots: std.ArrayList([]const u8) = .empty;
    var paths = mem.tokenizeScalar(u8, value, ':');
    while (paths.next()) |path| {
        try roots.append(arena, absolute(path) orelse continue);
    }
    return roots.items;
}

test "user roots fall back only to absolute HOME and runtime has no fallback" {
    var env: Environment = .init(testing.allocator);
    defer env.deinit();
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();

    try testing.expect(try dataHome(arena, &env) == null);
    try testing.expect(runtimeDir(&env) == null);
    try env.put("HOME", "relative");
    try testing.expect(try configHome(arena, &env) == null);
    try env.put("HOME", "/home/me/");
    try env.put("XDG_DATA_HOME", "");
    try env.put("XDG_CONFIG_HOME", "./config");
    try env.put("XDG_RUNTIME_DIR", "run");
    try testing.expect(runtimeDir(&env) == null);
    try testing.expectEqualStrings("/home/me/.local/share", (try dataHome(arena, &env)).?);
    try testing.expectEqualStrings("/home/me/.config", (try configHome(arena, &env)).?);
    try env.put("HOME", "/home/me");
    try testing.expectEqualStrings("/home/me/.local/state", (try stateHome(arena, &env)).?);
    try env.put("HOME", "/");
    try testing.expectEqualStrings("/.cache", (try cacheHome(arena, &env)).?);

    try env.put("XDG_DATA_HOME", "/data");
    try env.put("XDG_CONFIG_HOME", "/config");
    try env.put("XDG_STATE_HOME", "/state");
    try env.put("XDG_CACHE_HOME", "/cache");
    try env.put("XDG_RUNTIME_DIR", "/run/user/1");
    try testing.expectEqualStrings("/data", (try dataHome(arena, &env)).?);
    try testing.expectEqualStrings("/config", (try configHome(arena, &env)).?);
    try testing.expectEqualStrings("/state", (try stateHome(arena, &env)).?);
    try testing.expectEqualStrings("/cache", (try cacheHome(arena, &env)).?);
    try testing.expectEqualStrings("/run/user/1", runtimeDir(&env).?);
}

test "shared roots preserve order and default only for unset or empty lists" {
    var env: Environment = .init(testing.allocator);
    defer env.deinit();
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();

    try env.put("HOME", "/home/me");
    try env.put("XDG_CONFIG_DIRS", "");
    const defaults: []const []const u8 = &.{ "/usr/local/share", "/usr/share" };
    try testing.expectEqualDeep(defaults, try dataDirs(arena, &env));
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{"/etc/xdg"}),
        try configDirs(arena, &env),
    );
    try env.put("XDG_DATA_DIRS", ":/z z::relative:/a:/z z:");
    try env.put("XDG_CONFIG_DIRS", "relative::.");
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "/z z", "/a", "/z z" }),
        try dataDirs(arena, &env),
    );
    try testing.expectEqual(0, (try configDirs(arena, &env)).len);
    try env.put("XDG_CONFIG_DIRS", "/custom");
    try testing.expectError(error.OutOfMemory, configDirs(testing.failing_allocator, &env));
    try testing.expectError(error.OutOfMemory, dataHome(testing.failing_allocator, &env));
}

test "path limits include the HOME suffix and never truncate a list" {
    var env: Environment = .init(testing.allocator);
    defer env.deinit();
    var bytes: [max_list_bytes + 1]u8 = @splat('x');
    bytes[0] = '/';
    try env.put("XDG_RUNTIME_DIR", bytes[0..max_path_bytes]);
    try testing.expectEqual(max_path_bytes, runtimeDir(&env).?.len);
    try env.put("XDG_RUNTIME_DIR", bytes[0 .. max_path_bytes + 1]);
    try testing.expect(runtimeDir(&env) == null);
    const limit = max_path_bytes - "/.cache".len;
    try env.put("HOME", bytes[0..limit]);
    const cache = (try cacheHome(testing.allocator, &env)).?;
    defer testing.allocator.free(cache);
    try testing.expectEqual(max_path_bytes, cache.len);
    try env.put("HOME", bytes[0 .. limit + 1]);
    try testing.expect(try cacheHome(testing.allocator, &env) == null);
    try env.put("XDG_DATA_DIRS", bytes[0..max_list_bytes]);
    try testing.expectEqual(0, (try dataDirs(testing.allocator, &env)).len);
    try env.put("XDG_DATA_DIRS", &bytes);
    try testing.expectError(error.SearchPathTooLong, dataDirs(testing.allocator, &env));
}
