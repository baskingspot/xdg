//! Freedesktop conventions in Zig: base directories, desktop entries, icons, MIME types, trash,
//! and thumbnails, with no I/O. Callers supply environment values and file contents.

pub const associations = @import("associations.zig");
pub const desktop_entry = @import("desktop_entry.zig");
pub const directories = @import("directories.zig");
pub const icons = @import("icons.zig");
pub const mime = @import("mime.zig");
pub const thumbnails = @import("thumbnails.zig");
pub const trash = @import("trash.zig");
pub const user_dirs = @import("user_dirs.zig");

test {
    _ = directories;
    _ = user_dirs;
    _ = desktop_entry;
    _ = icons;
    _ = mime;
    _ = associations;
    _ = trash;
    _ = thumbnails;
}
