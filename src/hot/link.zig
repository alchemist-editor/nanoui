//! Links a relocatable object into the running program (arm64 Mach-O).
//!
//! The object is the program's own code, compiled again after an edit. Its
//! code and constants are loaded beside the program's; its variables are
//! not: each one is the program's variable of the same name, so new code
//! reads and writes the state the program already has. What the object does
//! not define (libc, frameworks, C libraries linked into the program) is the
//! program's too. Nothing of the program is overwritten or unloaded: code
//! already running, on any thread, runs on.
const std = @import("std");
const object = @import("object.zig");
const host_mod = @import("host.zig");
const mem = @import("mem.zig");
const fixup = @import("fixup.zig");
const relocate = @import("relocate.zig");

const Host = host_mod.Host;
const Object = object.Object;
const Section = object.Section;
const none = host_mod.none;
const loaded = relocate.loaded;

/// What a link did, or why it could not.
pub const Diag = struct {
    buf: [600]u8 = undefined,
    len: usize = 0,
    /// Variables shared with the program, and those the object brought.
    shared: u32 = 0,
    fresh: u32 = 0,
    /// Shared variables whose name several of the program's had: the nearest
    /// to the unit's others was taken.
    guessed: u32 = 0,
    /// Shared variables that seem larger than the program's: a changed type.
    resized: u32 = 0,
    /// The first one's name, kept here: the object's own bytes are gone
    /// by the time this is read.
    resized_name: [80]u8 = undefined,
    resized_len: usize = 0,
    /// The object lists relocations of earlier writes of it, and the object
    /// before it was not seen: which are its own was a guess, and this many
    /// that did not fit were left out.
    inexact: bool = false,
    stale: u32 = 0,

    pub fn message(d: *const Diag) []const u8 {
        return d.buf[0..d.len];
    }

    pub fn firstResized(d: *const Diag) []const u8 {
        return d.resized_name[0..d.resized_len];
    }

    fn resizedAt(d: *Diag, name: []const u8) void {
        if (d.resized == 0) {
            d.resized_len = @min(name.len, d.resized_name.len);
            @memcpy(d.resized_name[0..d.resized_len], name[0..d.resized_len]);
        }
        d.resized += 1;
    }

    pub fn fail(d: *Diag, comptime fmt: []const u8, args: anytype) error{HotLink} {
        const text: []const u8 = std.fmt.bufPrint(&d.buf, fmt, args) catch &d.buf;
        d.len = text.len;
        return error.HotLink;
    }
};

/// A name an image keeps, and where what it names is.
pub const Named = struct {
    name: []const u8,
    addr: usize,
};

pub const Options = struct {
    /// The image goes at or after this address.
    near: usize,
    /// Images linked before, oldest first.
    earlier: []const *const Image = &.{},
    /// The relocation tables of the object linked before.
    history: ?*const @import("fresh.zig").History = null,
};

/// An object linked into the program. It keeps nothing of the object's
/// bytes: the file may be written again at any time.
pub const Image = struct {
    gpa: std.mem.Allocator,
    text: []u8,
    data: []u8,
    /// Every name below.
    names: []u8,
    /// Its functions.
    funcs: []Named,
    /// The variables it brought, which the program did not have: an image
    /// linked later shares them.
    owned: []Named,

    /// The function `name`, as this image has it.
    pub fn find(img: *const Image, name: []const u8) ?usize {
        for (img.funcs) |f| if (std.mem.eql(u8, f.name, name)) return f.addr;
        return null;
    }

    /// The name of the function at `addr`, when it is one of this image's.
    pub fn nameOf(img: *const Image, addr: usize) ?[]const u8 {
        const start = @intFromPtr(img.text.ptr);
        if (addr < start or addr >= start + img.text.len) return null;
        for (img.funcs) |f| if (f.addr == addr) return f.name;
        return null;
    }

    /// Where the next image may go.
    pub fn end(img: *const Image) usize {
        return @max(@intFromPtr(img.text.ptr) + img.text.len, @intFromPtr(img.data.ptr) + img.data.len);
    }

    /// Unmaps the image: only for one nothing runs or points into.
    pub fn destroy(img: *Image) void {
        mem.unmap(img.text);
        mem.unmap(img.data);
        img.gpa.free(img.names);
        img.gpa.free(img.funcs);
        img.gpa.free(img.owned);
        img.gpa.destroy(img);
    }
};

extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
/// `RTLD_DEFAULT`: every image, in the order dyld searches them.
const rtld_default: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));

const weak_definition = 0x0080;

/// Links `obj` against `host`. The object's bytes are only read here. On `error.HotLink`, `diag.message()` says why.
pub fn link(gpa: std.mem.Allocator, host: *const Host, obj: Object, options: Options, diag: *Diag) !*Image {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const nsyms = obj.symbols.len;
    const plan: relocate.Plan = try .init(arena, obj);
    const stubs = plan.stubs;
    const slots = plan.slots;

    // Where each section goes: code between two tables of its stubs, so a
    // branch anywhere in up to 256 MB of code reaches one of them; the slots,
    // then constants and variables.
    const base = try arena.alloc(usize, obj.sections.len);
    @memset(base, 0);
    var text_len: usize = @as(usize, stubs) * fixup.stub_size;
    var data_len: usize = @as(usize, slots) * 8;
    for (obj.sections, base) |*s, *b| {
        const k = s.kind();
        if (!loaded(k)) continue;
        const cursor = if (k == .code) &text_len else &data_len;
        cursor.* = std.mem.alignForward(usize, cursor.*, @as(usize, 1) << @intCast(@min(s.alignment, 14)));
        b.* = cursor.*;
        cursor.* += s.size;
    }
    const stubs_at = std.mem.alignForward(usize, text_len, 16);
    text_len = stubs_at + @as(usize, stubs) * fixup.stub_size;

    // Near the program while there is room there: its variables are then in
    // reach of an `adrp`. Further on, their addresses are read from slots.
    const text = mem.map(text_len, .code, options.near) catch return diag.fail("no memory for {d} bytes of code", .{text_len});
    errdefer mem.unmap(text);
    const data = mem.mapBeside(data_len, text) catch |e| return diag.fail("no room for {d} bytes of data in reach of the code at 0x{x} ({s})", .{ data_len, @intFromPtr(text.ptr), @errorName(e) });
    errdefer mem.unmap(data);
    for (obj.sections, base) |*s, *b| {
        const k = s.kind();
        if (loaded(k)) b.* += @intFromPtr(if (k == .code) text.ptr else data.ptr);
    }

    const addrs = try arena.alloc(usize, nsyms);
    @memset(addrs, 0);
    // The variables this object brings, by symbol.
    var brought: std.ArrayList(u32) = .empty;
    try resolve(arena, host, obj, options.earlier, base, addrs, &brought, diag);

    diag.inexact = @import("fresh.zig").guesses(obj, options.history) != 0;

    // Contents, then every reference in them.
    mem.writable(true);
    defer {
        mem.writable(false);
        mem.flush(text);
    }
    for (obj.sections, base) |*s, b| {
        const k = s.kind();
        if (!loaded(k) or k == .zero) continue;
        @memcpy(@as([*]u8, @ptrFromInt(b))[0..s.size], obj.contents(s));
    }
    var ctx: relocate.Relocator = .{
        .obj = obj,
        .base = base,
        .addrs = addrs,
        .plan = &plan,
        .text = text,
        .stubs = .{ @intFromPtr(text.ptr), @intFromPtr(text.ptr) + stubs_at },
        .slots = @intFromPtr(data.ptr),
        .diag = diag,
        .history = options.history,
        .lenient = diag.inexact,
    };
    // Every slot holds its symbol's address, asked for or not.
    for (plan.slot_of, addrs) |slot, addr| {
        if (slot != none) @as(*align(1) u64, @ptrFromInt(ctx.slots + @as(usize, slot) * 8)).* = addr;
    }
    for (obj.sections, 0..) |*s, i| {
        if (loaded(s.kind())) try ctx.section(s, i);
    }
    if (ctx.missing != 0) return diag.fail("{d} symbols the program does not have, the first: {s}", .{ ctx.missing, ctx.first_missing });

    return keep(gpa, obj, addrs, brought.items, text, data);
}

/// The image, with the names it needs copied out of the object.
fn keep(gpa: std.mem.Allocator, obj: Object, addrs: []const usize, brought: []const u32, text: []u8, data: []u8) !*Image {
    var nfuncs: usize = 0;
    var bytes: usize = 0;
    for (obj.symbols, addrs) |n, addr| {
        if (!isFunction(obj, n, addr)) continue;
        nfuncs += 1;
        bytes += obj.symbolName(n).len;
    }
    for (brought) |i| bytes += obj.symbolName(obj.symbols[i]).len;
    const names = try gpa.alloc(u8, bytes);
    errdefer gpa.free(names);
    const funcs = try gpa.alloc(Named, nfuncs);
    errdefer gpa.free(funcs);
    const owned = try gpa.alloc(Named, brought.len);
    errdefer gpa.free(owned);
    var at: usize = 0;
    var f: usize = 0;
    for (obj.symbols, addrs) |n, addr| {
        if (!isFunction(obj, n, addr)) continue;
        const name = obj.symbolName(n);
        @memcpy(names[at..][0..name.len], name);
        funcs[f] = .{ .name = names[at..][0..name.len], .addr = addr };
        f += 1;
        at += name.len;
    }
    for (brought, owned) |i, *o| {
        const name = obj.symbolName(obj.symbols[i]);
        @memcpy(names[at..][0..name.len], name);
        o.* = .{ .name = names[at..][0..name.len], .addr = addrs[i] };
        at += name.len;
    }
    const img = try gpa.create(Image);
    img.* = .{ .gpa = gpa, .text = text, .data = data, .names = names, .funcs = funcs, .owned = owned };
    return img;
}

fn isFunction(obj: Object, n: object.Nlist, addr: usize) bool {
    if (addr == 0 or n.type() != .section or n.sect == 0 or n.sect > obj.sections.len) return false;
    return obj.sections[n.sect - 1].kind() == .code;
}

/// Where every symbol of the object is: in the new image, or in the program.
fn resolve(arena: std.mem.Allocator, host: *const Host, obj: Object, earlier: []const *const Image, base: []const usize, addrs: []usize, brought: *std.ArrayList(u32), diag: *Diag) !void {
    const unit_zone: host_mod.Zone = if (host.has_unit) .unit else .data;
    // Variables whose name several of the program's have, decided once the
    // unit's others say where its variables are.
    var unsure: std.ArrayList(u32) = .empty;
    const Span = struct { lo: usize = std.math.maxInt(usize), hi: usize = 0 };
    var spans: [2]Span = .{ .{}, .{} };
    var order: std.ArrayList(u32) = .empty;
    const extents = try objectExtents(arena, obj, &order);

    for (obj.symbols, addrs, 0..) |n, *addr, i| {
        switch (n.type()) {
            .other => {},
            .absolute => addr.* = n.value,
            .undefined => {
                const name = obj.symbolName(n);
                addr.* = host.exported(name) orelse lookup(name) orelse 0;
            },
            .section => {
                if (n.sect == 0 or n.sect > obj.sections.len) continue;
                const s = &obj.sections[n.sect - 1];
                const k = s.kind();
                const name = obj.symbolName(n);
                const here = if (loaded(k)) base[n.sect - 1] + (n.value - s.addr) else 0;
                // A weak definition gives way to the program's own (`__mh_execute_header`).
                if (n.desc & weak_definition != 0) {
                    if (host.exported(name)) |a| {
                        addr.* = a;
                        continue;
                    }
                }
                const tlv = k == .tlv and s.isTlvDescriptors();
                if (!tlv and k != .data and k != .zero) {
                    addr.* = here;
                    continue;
                }
                const zone: host_mod.Zone = if (tlv) .tlv else unit_zone;
                var count: u32 = 0;
                var found: u32 = none;
                var at = host.first(name);
                while (at != none) : (at = host.syms[at].next) {
                    if (host.syms[at].zone != zone) continue;
                    count += 1;
                    found = at;
                }
                if (count == 1) {
                    addr.* = host.syms[found].addr;
                    const span = &spans[@intFromBool(tlv)];
                    span.lo = @min(span.lo, addr.*);
                    span.hi = @max(span.hi, addr.*);
                    diag.shared += 1;
                    if (!tlv and extents[i] > host.extent(found)) diag.resizedAt(name);
                } else if (count > 1) {
                    try unsure.append(arena, @intCast(i));
                } else if (broughtEarlier(earlier, name)) |a| {
                    addr.* = a;
                    diag.shared += 1;
                } else if (!tlv) {
                    // A variable the program has never had: this image's.
                    addr.* = here;
                    try brought.append(arena, @intCast(i));
                }
                // A thread-local the program has never had stays nowhere:
                // only a restart gives every thread one.
            },
        }
    }

    for (unsure.items) |i| {
        const n = obj.symbols[i];
        const s = &obj.sections[n.sect - 1];
        const tlv = s.kind() == .tlv;
        const zone: host_mod.Zone = if (tlv) .tlv else unit_zone;
        const span = spans[@intFromBool(tlv)];
        const middle = if (span.hi == 0) 0 else span.lo + (span.hi - span.lo) / 2;
        var best: usize = 0;
        var best_distance: usize = std.math.maxInt(usize);
        var at = host.first(obj.symbolName(n));
        while (at != none) : (at = host.syms[at].next) {
            if (host.syms[at].zone != zone) continue;
            const a = host.syms[at].addr;
            const distance = if (a > middle) a - middle else middle - a;
            if (distance < best_distance) {
                best_distance = distance;
                best = a;
            }
        }
        addrs[i] = best;
        diag.shared += 1;
        diag.guessed += 1;
    }

    // A second name for a shared variable (an assembler's label at a
    // section's start) is the program's variable too, not a copy of it.
    var kept: usize = 0;
    for (brought.items) |i| {
        const n = obj.symbols[i];
        const here = addrs[i];
        const twin: ?usize = for (order.items) |j| {
            const m = obj.symbols[j];
            if (j != i and m.sect == n.sect and m.value == n.value and addrs[j] != here and addrs[j] != 0) break addrs[j];
        } else null;
        if (twin) |a| {
            addrs[i] = a;
            continue;
        }
        brought.items[kept] = i;
        kept += 1;
    }
    brought.items.len = kept;
    diag.fresh = @intCast(kept);
}

/// How far each variable of the object reaches: to the next symbol of its
/// section, or the section's end. 0 for what is not a variable. `order` is
/// left holding the variables by address.
fn objectExtents(arena: std.mem.Allocator, obj: Object, order: *std.ArrayList(u32)) ![]usize {
    const extents = try arena.alloc(usize, obj.symbols.len);
    @memset(extents, 0);
    for (obj.symbols, 0..) |n, i| {
        if (n.type() != .section or n.sect == 0 or n.sect > obj.sections.len) continue;
        const k = obj.sections[n.sect - 1].kind();
        if (k == .data or k == .zero) try order.append(arena, @intCast(i));
    }
    const Ctx = struct {
        symbols: []align(1) const object.Nlist,
        fn less(c: @This(), a: u32, b: u32) bool {
            return c.symbols[a].value < c.symbols[b].value;
        }
    };
    std.mem.sort(u32, order.items, Ctx{ .symbols = obj.symbols }, Ctx.less);
    for (order.items, 0..) |i, at| {
        const n = obj.symbols[i];
        const s = &obj.sections[n.sect - 1];
        var limit = s.addr + s.size;
        var next = at + 1;
        while (next < order.items.len and obj.symbols[order.items[next]].value == n.value) next += 1;
        if (next < order.items.len and obj.symbols[order.items[next]].value < limit) limit = obj.symbols[order.items[next]].value;
        extents[i] = limit - n.value;
    }
    return extents;
}

fn broughtEarlier(earlier: []const *const Image, name: []const u8) ?usize {
    var i = earlier.len;
    while (i > 0) {
        i -= 1;
        for (earlier[i].owned) |o| if (std.mem.eql(u8, o.name, name)) return o.addr;
    }
    return null;
}

/// A symbol of a library the program loaded: libc's, a framework's.
fn lookup(name: []const u8) ?usize {
    // C's names have an underscore before them; a name ends at its zero in
    // the string table it came from.
    if (name.len < 2 or name[0] != '_') return null;
    const z: [*:0]const u8 = @ptrCast(name.ptr + 1);
    return if (dlsym(rtld_default, z)) |p| @intFromPtr(p) else null;
}
