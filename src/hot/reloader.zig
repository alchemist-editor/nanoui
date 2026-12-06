//! Generations of the program's code: the program as it started, then each
//! object linked into it since. The newest generation's functions are the
//! ones to call; `remap` finds them by name.
const std = @import("std");
const object = @import("object.zig");
const host_mod = @import("host.zig");
const linker = @import("link.zig");
const fresh = @import("fresh.zig");

pub const Host = host_mod.Host;
pub const Image = linker.Image;
pub const Diag = linker.Diag;

extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;

pub const Reloader = struct {
    gpa: std.mem.Allocator,
    host: Host,
    /// Oldest first. Never unloaded: their code may be running, and what
    /// they made may still be pointed at.
    images: std.ArrayList(*Image) = .empty,
    /// The last object given to the linker, by its bytes: the same file
    /// again is nothing new, whether it linked or not. One that did not is
    /// never tried twice: its tables are the history by then, and read
    /// against themselves none of its relocations would be applied.
    last: u64 = 0,
    /// That object's relocation tables: one a compiler keeps up to date is
    /// read against them (`fresh.zig`).
    history: fresh.History = .{},
    diag: Diag = .{},

    pub fn init(gpa: std.mem.Allocator) !Reloader {
        return .{ .gpa = gpa, .host = try .program(gpa) };
    }

    pub const Outcome = enum {
        /// New code is linked: `remap` gives its functions.
        loaded,
        /// The file is what was linked last, or what failed to link last.
        unchanged,
    };

    /// Links the object at `path`. A file that is not (yet) a whole object
    /// is `error.NotReady`: a compiler may still be writing it. On
    /// `error.HotLink`, `r.diag.message()` says what the object needs that
    /// the program cannot give.
    pub fn load(r: *Reloader, path: [*:0]const u8) !Outcome {
        // Read whole, not mapped: the file may be written again while its
        // code runs, and a mapping would change under the link.
        const bytes = readFile(path) orelse return error.NotReady;
        defer std.heap.page_allocator.free(bytes);
        const obj = object.Object.parse(bytes) catch return error.NotReady;
        const hash = std.hash.Wyhash.hash(bytes.len, bytes);
        if (hash == r.last) return .unchanged;
        r.diag = .{};
        r.last = hash;
        const near = if (r.images.items.len == 0) r.host.hi else r.images.items[r.images.items.len - 1].end();
        const linked = linker.link(r.gpa, &r.host, obj, .{ .near = near, .earlier = r.images.items, .history = &r.history }, &r.diag);
        // Linked or not, the next object goes on from this one's tables.
        r.history.remember(r.gpa, obj) catch {};
        const img = try linked;
        errdefer img.destroy();
        try r.images.append(r.gpa, img);
        return .loaded;
    }

    /// Takes the object at `path` as the code the program already runs:
    /// only a change to it is loaded.
    pub fn prime(r: *Reloader, path: [*:0]const u8) void {
        const bytes = readFile(path) orelse return;
        defer std.heap.page_allocator.free(bytes);
        r.last = std.hash.Wyhash.hash(bytes.len, bytes);
        if (object.Object.parse(bytes)) |obj| r.history.remember(r.gpa, obj) catch {} else |_| {}
    }

    /// How many objects have been linked since the program started.
    pub fn generation(r: *const Reloader) usize {
        return r.images.items.len;
    }

    /// The newest version of the function at `addr`, which may be the
    /// program's own or an earlier generation's. Null when nothing newer
    /// has that name (it was renamed or removed), or `addr` is no function's.
    pub fn remap(r: *const Reloader, addr: usize) ?usize {
        if (r.images.items.len == 0) return null;
        const newest = r.images.items[r.images.items.len - 1];
        for (r.host.symbolsAt(addr)) |sym| {
            if (newest.find(sym.name)) |a| return a;
        }
        for (r.images.items) |img| {
            const name = img.nameOf(addr) orelse continue;
            const found = newest.find(name) orelse return null;
            return if (found == addr) null else found;
        }
        return null;
    }

    /// Whether the function at `addr` is one an earlier object brought and
    /// the newest has none of its name: it was renamed or removed since.
    pub fn orphaned(r: *const Reloader, addr: usize) bool {
        if (r.images.items.len < 2) return false;
        const newest = r.images.items[r.images.items.len - 1];
        for (r.images.items[0 .. r.images.items.len - 1]) |img| {
            const name = img.nameOf(addr) orelse continue;
            return newest.find(name) == null;
        }
        return false;
    }
};

/// The whole file: an object can be hundreds of megabytes.
fn readFile(path: [*:0]const u8) ?[]u8 {
    const fd = open(path, 0);
    if (fd < 0) return null;
    defer _ = close(fd);
    const size = lseek(fd, 0, 2);
    if (size <= 0 or lseek(fd, 0, 0) != 0) return null;
    const bytes = std.heap.page_allocator.alloc(u8, @intCast(size)) catch return null;
    var done: usize = 0;
    while (done < bytes.len) {
        const n = read(fd, bytes.ptr + done, bytes.len - done);
        if (n <= 0) break;
        done += @intCast(n);
    }
    // Shorter or longer than it was: still being written.
    var one: [1]u8 = undefined;
    if (done != bytes.len or read(fd, &one, 1) != 0) {
        std.heap.page_allocator.free(bytes);
        return null;
    }
    return bytes;
}
