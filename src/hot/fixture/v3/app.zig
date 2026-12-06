//! The `app` module after a second edit: it goes on with the variable the
//! first edit added.

pub var counter: u32 = 0;
pub var table: [4]u64 = .{ 1, 2, 3, 4 };
threadlocal var calls: u32 = 0;
var added: u32 = 5;

pub fn view(x: u32) u32 {
    added += 1;
    return x + added * 1_000_000;
}

pub fn label() []const u8 {
    return "three";
}

/// No function only this version has.
pub fn only() usize {
    return 0;
}
