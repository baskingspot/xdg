# xdg

Freedesktop conventions in Zig: base directories, desktop entries, icons, MIME types, trash, and thumbnails, with no I/O.

Pass environment values and file contents in, and get paths and answers out. The caller reads directories, checks permissions and writes files, so tests can describe a whole desktop with small fixtures. [Framezero](https://tangled.org/rockorager.dev/framezero) finds fonts, icons and applications with it.

```zig
const xdg = @import("xdg");

const config = try xdg.directories.configHome(arena, environ);
var scratch: [4096]u8 = undefined;
const entry = try xdg.desktop_entry.parse(bytes, "de_DE.UTF-8", &scratch);
```

This project is incubating. It is unstable and its API will change, so pin a commit.

## What is in it

- `directories` applies the base directory defaults to an environment map.
- `user_dirs` reads `user-dirs.dirs` and expands a leading `$HOME`, without running shell code.
- `desktop_entry` reads localized application metadata and leaves `Exec` as it is.
- `associations` picks a handler from `mimeapps.list` files in order.
- `mime` matches names against one `globs2` file, by literals and patterns with one star.
- `icons` looks through theme indexes and paths that you supply, with inherited themes and hicolor.
- `thumbnails` derives cache paths and checks the metadata of a PNG against its source.
- `trash` plans where a file goes and what to call it, and reads and writes `.trashinfo` files.

Not implemented:

- File access: reserving names, moving files and checking permissions are the caller's.
- Guessing a type from a file's content.
- Launching: `Exec` is returned, never split or run.
- Decoding icons. `icons` returns a path.

## Install

```sh
zig fetch --save git+https://github.com/baskingspot/xdg
```

```zig
const xdg = b.dependency("xdg", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("xdg", xdg.module("xdg"));
```

xdg builds with Zig 0.17.

## Work on it

Direnv loads the dev shell, and `just ci` runs what CI runs.

## License

MIT. See `LICENSE`.
