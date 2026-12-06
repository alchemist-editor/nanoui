//! Memory for new code and its constants, near enough to the program that
//! an `adrp` in one reaches the other (within 4 GB, both ways).
const std = @import("std");
const builtin = @import("builtin");

/// Apple silicon's pages.
pub const page = 16384;

extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) ?*anyopaque;
extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;
extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;

const prot_read = 1;
const prot_write = 2;
const prot_exec = 4;
const map_private = 0x0002;
const map_anon = 0x1000;
const map_jit = 0x0800;

/// How far apart two addresses may be and still be reached by `adrp`, less a margin.
pub const reach = 0xf000_0000;

pub const Kind = enum {
    /// Read and written; never run.
    data,
    /// Code: written while `writable(true)`, run otherwise (`MAP_JIT`).
    code,
};

/// `len` bytes of zeros at `hint`, or wherever after it the kernel has room.
pub fn map(len: usize, kind: Kind, hint: usize) ![]u8 {
    const size = std.mem.alignForward(usize, @max(len, 1), page);
    const prot: c_int = if (kind == .code) prot_read | prot_write | prot_exec else prot_read | prot_write;
    const flags: c_int = if (kind == .code) map_private | map_anon | map_jit else map_private | map_anon;
    const got = mmap(@ptrFromInt(std.mem.alignForward(usize, hint, page)), size, prot, flags, -1, 0);
    if (got == null or @intFromPtr(got) == std.math.maxInt(usize)) return error.OutOfMemory;
    return @as([*]u8, @ptrCast(got.?))[0..size];
}

/// `len` bytes for data that all of `code` reaches: after it, or wherever
/// near it there is room.
pub fn mapBeside(len: usize, code: []const u8) ![]u8 {
    var hint = @intFromPtr(code.ptr) + code.len;
    for (0..16) |_| {
        const got = try map(len, .data, hint);
        if (reaches(code, @intFromPtr(got.ptr)) and reaches(code, @intFromPtr(got.ptr) + got.len)) return got;
        unmap(got);
        hint += 256 << 20;
    }
    return error.OutOfReach;
}

/// Whether an `adrp` anywhere in `code` reaches `to`.
pub fn reaches(code: []const u8, to: usize) bool {
    const start = @intFromPtr(code.ptr);
    const distance = if (to > start) to - start else start - to;
    return distance + code.len < reach;
}

pub fn unmap(memory: []u8) void {
    _ = munmap(memory.ptr, memory.len);
}

/// Lets this thread write code (`true`) or run it (`false`): Apple silicon
/// never allows both at once. Other threads keep running code meanwhile.
pub fn writable(on: bool) void {
    if (comptime builtin.cpu.arch == .aarch64) pthread_jit_write_protect_np(if (on) 0 else 1);
}

/// Code just written is what the processor runs from here on.
pub fn flush(code: []u8) void {
    sys_icache_invalidate(code.ptr, code.len);
}
