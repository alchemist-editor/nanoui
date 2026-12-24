//! A texture's LUTs (`ui.lut`, `Texture.lut`, `Texture.source_lut`): a
//! .cube's grid as a 3D texture, sampled by Metal as the CPU's trilinear
//! reference (`color.applyLut`) samples it, within one 8-bit step.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const gpu = @import("gpu.zig");
const color = @import("color.zig");
const raster = @import("raster.zig");

const w = 64;
const h = 48;

/// A .cube of `size` a side mapping each grid point by `f`.
fn cubeText(gpa: std.mem.Allocator, size: usize, comptime f: fn ([3]f32) [3]f32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "TITLE \"test\"\n# a comment\nLUT_3D_SIZE {d}\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n", .{size});
    const k: f32 = @floatFromInt(size - 1);
    for (0..size) |b| for (0..size) |g| for (0..size) |r| {
        const v = f(.{ @as(f32, @floatFromInt(r)) / k, @as(f32, @floatFromInt(g)) / k, @as(f32, @floatFromInt(b)) / k });
        try out.print(gpa, "{d:.6} {d:.6} {d:.6}\n", .{ v[0], v[1], v[2] });
    };
    return out.toOwnedSlice(gpa);
}

/// A .cube's size and its grid as RGBA half floats (what `ui.lut` takes).
fn parseCube(gpa: std.mem.Allocator, src: []const u8) !struct { size: u16, data: []f16 } {
    var size: u16 = 0;
    var data: std.ArrayList(f16) = .empty;
    errdefer data.deinit(gpa);
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or std.mem.startsWith(u8, line, "TITLE") or std.mem.startsWith(u8, line, "DOMAIN")) continue;
        if (std.mem.startsWith(u8, line, "LUT_3D_SIZE")) {
            size = try std.fmt.parseInt(u16, std.mem.trim(u8, line["LUT_3D_SIZE".len..], " \t"), 10);
            continue;
        }
        var it = std.mem.tokenizeAny(u8, line, " \t");
        for (0..3) |_| try data.append(gpa, @floatCast(try std.fmt.parseFloat(f32, it.next() orelse return error.Short)));
        try data.append(gpa, 1);
    }
    if (data.items.len != @as(usize, size) * size * size * 4) return error.Short;
    return .{ .size = size, .data = try data.toOwnedSlice(gpa) };
}

fn identity(v: [3]f32) [3]f32 {
    return v;
}

fn invert(v: [3]f32) [3]f32 {
    return .{ 1 - v[0], 1 - v[1], 1 - v[2] };
}

fn card() [w * h * 4]u8 {
    var px: [w * h * 4]u8 = undefined;
    for (0..h) |y| for (0..w) |x| {
        const i = (y * w + x) * 4;
        px[i..][0..4].* = .{ @intCast(x * 4), @intCast(y * 5), @intCast((x * 3 + y * 2) % 256), 255 };
    };
    return px;
}

const Scene = struct {
    source: ui.Texture,
    fn view(s: *Scene, c: *ui.Context) void {
        const root = ui.div(c).column().sizeFull();
        defer root.end();
        ui.texture(c, .{ .width = .{ .px = w }, .height = .{ .px = h } }, s.source, .{ 0, 0, 1, 1 }, 1);
    }
};

/// Draws `source` with Metal and on the CPU at a pixel a texel, and checks
/// both against `color.applyLuts` of each texel, and against `expect`.
fn check(source: ui.Texture, px: []const u8, comptime expect: fn ([3]f32) [3]f32) !void {
    const gpa = testing.allocator;
    var s: Scene = .{ .source = source };
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = w, .height = h, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    const shown = try t.render(gpa);
    defer shown.deinit(gpa);
    const cpu: gpu.Pixels = .{ .bytes = try gpa.alloc(u8, shown.bytes.len), .width = shown.width, .height = shown.height };
    defer cpu.deinit(gpa);
    var pictures = t.text.images.pictures();
    pictures.textures = t.ctx.textures.items;
    raster.draw(cpu, t.instances.items, .{ .pixels = &.{}, .size = 0 }, pictures, t.scale, t.theme.background);
    for (0..h) |y| for (0..w) |x| {
        const src = px[(y * w + x) * 4 ..][0..4];
        const rgb = [3]f32{ @as(f32, @floatFromInt(src[2])) / 255, @as(f32, @floatFromInt(src[1])) / 255, @as(f32, @floatFromInt(src[0])) / 255 };
        const ref = color.applyLuts(source, rgb);
        const ideal = expect(rgb);
        for ([_]gpu.Pixels{ shown, cpu }) |out| {
            const got = out.bytes[(y * out.width + x) * 4 ..][0..4];
            for (0..3) |k| {
                const g: f32 = @floatFromInt(got[2 - k]);
                try testing.expect(@abs(g - ref[k] * 255) <= 1.01);
                try testing.expect(@abs(g - ideal[k] * 255) <= 1.51);
            }
        }
    };
}

test "an identity and an inverting .cube match the CPU's trilinear sampling" {
    const gpa = testing.allocator;
    const px = card();
    const id_text = try cubeText(gpa, 17, identity);
    defer gpa.free(id_text);
    const inv_text = try cubeText(gpa, 33, invert);
    defer gpa.free(inv_text);
    const id = try parseCube(gpa, id_text);
    defer gpa.free(id.data);
    const inv = try parseCube(gpa, inv_text);
    defer gpa.free(inv.data);
    var c: ui.Context = undefined;
    const id_lut = ui.lut(&c, "identity.cube", id.size, id.data);
    const inv_lut = ui.lut(&c, "invert.cube", inv.size, inv.data);
    try testing.expect(id_lut.key != inv_lut.key and id_lut.valid() and inv_lut.valid());
    const base: ui.Texture = .{ .width = w, .height = h, .bgra = &px };
    var t = base;
    t.lut = id_lut;
    try check(t, &px, identity);
    t.lut = inv_lut;
    try check(t, &px, invert);
    // A source look then the output LUT: inverted twice is as shot.
    t.source_lut = inv_lut;
    try check(t, &px, identity);
}

test "a LUT's domain maps what it covers onto its grid" {
    var data: [2 * 2 * 2 * 4]f16 = undefined;
    for (0..2) |b| for (0..2) |g| for (0..2) |r| {
        const i = ((b * 2 + g) * 2 + r) * 4;
        data[i..][0..4].* = .{ @floatFromInt(r), @floatFromInt(g), @floatFromInt(b), 1 };
    };
    const l: gpu.Lut = .{ .key = 7, .size = 2, .data = &data, .domain_min = .{ 0.5, 0.5, 0.5 }, .domain_max = .{ 1, 1, 1 } };
    const out = color.applyLut(l, .{ 0.75, 0.25, 1 });
    try testing.expectApproxEqAbs(@as(f32, 0.5), out[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0), out[1], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1), out[2], 0.001);
    try testing.expect(!(gpu.Lut{ .key = 0, .size = 70, .data = &data }).valid());
}

fn square(v: [3]f32) [3]f32 {
    return .{ v[0] * v[0], v[1] * v[1], v[2] * v[2] };
}

/// A box of two flat colours, the second half see-through over the first
/// (which covers the left half only), under one LUT; `backed` puts black
/// behind them.
const GroupScene = struct {
    lut: gpu.Lut,
    backed: bool,
    opacity: f32 = 1,

    const under: [4]u8 = .{ 60, 120, 200, 255 };
    const over: [4]u8 = .{ 220, 40, 100, 255 };

    fn view(s: *GroupScene, c: *ui.Context) void {
        _ = c.open(.{ .width = .fill, .height = .fill, .background = .white }, null);
        defer c.end();
        _ = c.open(.{
            .width = .{ .px = w },
            .height = .{ .px = h },
            .clip = true,
            .background = if (s.backed) .black else null,
            .opacity = s.opacity,
            .group = true,
            .group_lut = ui.groupLut(c, s.lut),
        }, "graded");
        defer c.end();
        const base: ui.Style = .{ .absolute = true, .height = .{ .px = h } };
        var left = base;
        left.width = .{ .px = w / 2 };
        ui.texture(c, left, .{ .width = 1, .height = 1, .bgra = &under }, .{ 0, 0, 1, 1 }, 1);
        var top = base;
        top.width = .{ .px = w };
        top.height = .{ .px = h / 2 };
        ui.texture(c, top, .{ .width = 1, .height = 1, .bgra = &over }, .{ 0, 0, 1, 1 }, 0.5);
    }

    /// The pixel each quarter should show: the layers mixed, then the LUT.
    fn expected(s: GroupScene, x: usize, y: usize) [3]f32 {
        var c: [4]f32 = if (s.backed) .{ 0, 0, 0, 1 } else .{ 0, 0, 0, 0 };
        if (x < w / 2) c = .{ 200.0 / 255.0, 120.0 / 255.0, 60.0 / 255.0, 1 };
        if (y < h / 2) {
            const o = [4]f32{ 100.0 / 255.0, 40.0 / 255.0, 220.0 / 255.0, 1 };
            for (&c, o) |*v, k| v.* = v.* * 0.5 + k * 0.5;
        }
        const g = color.applyGroupLut(s.lut, c);
        var out: [3]f32 = undefined;
        for (&out, 0..) |*v, k| v.* = (g[k] + 1 - c[3]) * s.opacity + 1 - s.opacity;
        return out;
    }
};

test "a group's LUT grades its layers once, after they are drawn over each other" {
    const gpa = testing.allocator;
    const cube = try cubeText(gpa, 33, square);
    defer gpa.free(cube);
    const grid = try parseCube(gpa, cube);
    defer gpa.free(grid.data);
    const scenes = [_]struct { backed: bool, opacity: f32 }{
        .{ .backed = true, .opacity = 1 },
        .{ .backed = false, .opacity = 1 },
        .{ .backed = true, .opacity = 0.4 },
    };
    for (scenes) |scene| {
        var c: ui.Context = undefined;
        var s: GroupScene = .{ .lut = ui.lut(&c, "square.cube", grid.size, grid.data), .backed = scene.backed, .opacity = scene.opacity };
        var t: ui.Tester = undefined;
        try t.init(gpa, .init(&s, GroupScene.view), .{ .width = w, .height = h, .scale = 1 });
        defer t.deinit();
        t.settle(0.1);
        const shown = try t.render(gpa);
        defer shown.deinit(gpa);
        const cpu: gpu.Pixels = .{ .bytes = try gpa.alloc(u8, shown.bytes.len), .width = shown.width, .height = shown.height };
        defer cpu.deinit(gpa);
        var pictures = t.text.images.pictures();
        pictures.textures = t.ctx.textures.items;
        raster.draw(cpu, t.instances.items, .{ .pixels = &.{}, .size = 0 }, pictures, t.scale, t.theme.background);
        for ([_]gpu.Pixels{ shown, cpu }) |out| for ([_]usize{ 5, w - 6 }) |x| for ([_]usize{ 5, h - 6 }) |y| {
            const got = out.bytes[(y * out.width + x) * 4 ..][0..4];
            const want = s.expected(x, y);
            for (0..3) |k| try testing.expectApproxEqAbs(want[k] * 255, @as(f32, @floatFromInt(got[2 - k])), 2.5);
        };
    }
}

test "a changed group LUT is a changed instance, and no LUT leaves an opaque box ungrouped" {
    const data: [2 * 2 * 2 * 4]f16 = @splat(0);
    var s: GroupScene = .{ .lut = .{ .key = 7, .size = 2, .data = &data }, .backed = true };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, GroupScene.view), .{ .width = w, .height = h, .scale = 1 });
    defer t.deinit();
    const uvOf = struct {
        fn f(items: []const gpu.Instance) ?[4]f32 {
            for (items) |i| if (i.kind == gpu.Kind.layer_end) return i.uv;
            return null;
        }
    }.f;
    t.settle(0.1);
    try testing.expectEqual([4]f32{ 1, 7, 0, 0 }, uvOf(t.instances.items).?);
    s.lut.key = 8;
    t.settle(0.1);
    try testing.expectEqual([4]f32{ 1, 8, 0, 0 }, uvOf(t.instances.items).?);
    s.lut.size = 0;
    t.settle(0.1);
    try testing.expectEqual(null, uvOf(t.instances.items));
}

/// The same half-float linear texture twice: in a box with a LUT, and beside it.
const LinearScene = struct {
    lut: gpu.Lut,

    // Linear 0.25, premultiplied, opaque; the encoded value is 0.537.
    const px: [4]f16 = .{ 0.25, 0.25, 0.25, 1 };

    fn view(s: *LinearScene, c: *ui.Context) void {
        const tex: ui.Texture = .{ .width = 1, .height = 1, .stride = 8, .format = .rgba16f, .encoding = .surface_linear, .bgra = std.mem.asBytes(&px) };
        const size: ui.Style = .{ .width = .{ .px = w }, .height = .{ .px = h } };
        var graded = size;
        graded.group_lut = ui.groupLut(c, s.lut);
        _ = c.open(graded, "graded");
        ui.texture(c, size, tex, .{ 0, 0, 1, 1 }, 1);
        c.end();
        ui.texture(c, size, tex, .{ 0, 0, 1, 1 }, 1);
    }
};

test "linear light in a graded group stays out of an extended surface's plane, so the LUT reaches it" {
    const gpa = testing.allocator;
    const cube = try cubeText(gpa, 9, square);
    defer gpa.free(cube);
    const grid = try parseCube(gpa, cube);
    defer gpa.free(grid.data);
    var c: ui.Context = undefined;
    var s: LinearScene = .{ .lut = ui.lut(&c, "square.cube", grid.size, grid.data) };
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, LinearScene.view), .{ .width = w * 2, .height = h * 2, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    var in_plane: usize = 0;
    var graded: usize = 0;
    for (t.ctx.textures.items) |tex| {
        if (tex.effectiveEncoding() != .surface_linear) continue;
        if (tex.inPlane()) in_plane += 1 else graded += 1;
        try testing.expectEqual(tex.in_graded_group, tex.needsPostOn(.extended_linear));
    }
    try testing.expectEqual(@as(usize, 1), in_plane);
    try testing.expectEqual(@as(usize, 1), graded);
}

/// Two overlapping squares in a half-opaque group, and a pane of glass, in a
/// box with a LUT.
const NestedScene = struct {
    lut: gpu.Lut,
    glass: bool,

    fn view(s: *NestedScene, c: *ui.Context) void {
        const fill: ui.Style = .{ .absolute = true, .width = .{ .px = w }, .height = .{ .px = h } };
        var graded = fill;
        graded.background = .black;
        graded.group_lut = ui.groupLut(c, s.lut);
        _ = c.open(graded, "graded");
        defer c.end();
        if (s.glass) {
            var pane = fill;
            pane.glass = .{ .style = .regular };
            _ = c.open(pane, "pane");
            return c.end();
        }
        var half = fill;
        half.group = true;
        half.opacity = 0.5;
        _ = c.open(half, "half");
        defer c.end();
        var square_style = fill;
        square_style.background = .white;
        for ([_][]const u8{ "one", "two" }) |key| {
            _ = c.open(square_style, key);
            c.end();
        }
    }
};

test "a graded group keeps the opacity groups in it whole, and grades its glass" {
    const gpa = testing.allocator;
    const cube = try cubeText(gpa, 33, square);
    defer gpa.free(cube);
    const grid = try parseCube(gpa, cube);
    defer gpa.free(grid.data);
    const blank = try cubeText(gpa, 2, struct {
        fn black(_: [3]f32) [3]f32 {
            return .{ 0, 0, 0 };
        }
    }.black);
    defer gpa.free(blank);
    const none = try parseCube(gpa, blank);
    defer gpa.free(none.data);
    for ([_]bool{ false, true }) |glass| {
        var c: ui.Context = undefined;
        // All black: any pixel the LUT misses shows.
        var s: NestedScene = .{ .lut = if (glass) ui.lut(&c, "none.cube", none.size, none.data) else ui.lut(&c, "square.cube", grid.size, grid.data), .glass = glass };
        var t: ui.Tester = undefined;
        try t.init(gpa, .init(&s, NestedScene.view), .{ .width = w, .height = h, .scale = 1 });
        defer t.deinit();
        t.settle(0.1);
        const px = try t.render(gpa);
        defer px.deinit(gpa);
        const at = ((h / 2) * px.width + w / 2) * 4;
        // Half white over black is 0.5 however many squares overlap: 0.25.
        const want: f32 = if (glass) 0 else 0.25;
        for (0..3) |k| try testing.expectApproxEqAbs(want, @as(f32, @floatFromInt(px.bytes[at + k])) / 255, 0.015);
    }
}

/// A graded box moved farther than its group's own margin: by a transform
/// around it, by its own, by its own scale, and by a turn around it.
const MovedScene = struct {
    lut: gpu.Lut,
    how: How,
    const How = enum { around, own, scale, turned };
    const away = 150;

    fn view(s: *MovedScene, c: *ui.Context) void {
        const moved: ui.Affine = .{ .e = away };
        _ = c.open(.{
            .absolute = true,
            .width = .{ .px = w },
            .height = .{ .px = h },
            .transform = if (s.how == .around) moved else null,
            // Half a turn about a point beside the box.
            .rotation = if (s.how == .turned) std.math.pi else 0,
            .rotation_anchor = .{ .x = @as(f32, away + w) / 2 / w, .y = 0.5 },
        }, "moved");
        defer c.end();
        _ = c.open(.{
            .width = .{ .px = w },
            .height = .{ .px = h },
            .background = .hex(0x808080),
            .group_lut = ui.groupLut(c, s.lut),
            .transform = if (s.how == .own) moved else null,
            .scale = if (s.how == .scale) 2 * @as(f32, away + w) / w else 1,
            .scale_anchor = .{ .x = 0, .y = 0 },
        }, "graded");
        c.end();
    }
};

test "a graded group is graded wherever it is moved to" {
    const gpa = testing.allocator;
    const cube = try cubeText(gpa, 33, square);
    defer gpa.free(cube);
    const grid = try parseCube(gpa, cube);
    defer gpa.free(grid.data);
    for (std.enums.values(MovedScene.How)) |how| {
        errdefer std.debug.print("moved: {t}\n", .{how});
        var c: ui.Context = undefined;
        var s: MovedScene = .{ .lut = ui.lut(&c, "square.cube", grid.size, grid.data), .how = how };
        var t: ui.Tester = undefined;
        try t.init(gpa, .init(&s, MovedScene.view), .{ .width = MovedScene.away + w, .height = h, .scale = 1 });
        defer t.deinit();
        t.settle(0.1);
        const px = try t.render(gpa);
        defer px.deinit(gpa);
        const at = ((h / 2) * px.width + MovedScene.away + w / 2) * 4;
        const code: f32 = 128.0 / 255.0;
        for (0..3) |k| try testing.expectApproxEqAbs(code * code, @as(f32, @floatFromInt(px.bytes[at + k])) / 255, 0.01);
    }
}
