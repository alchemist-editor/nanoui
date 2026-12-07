//! The `app` module after an edit the program cannot take: it calls a
//! function that is nowhere, and `table` has grown.

extern fn hot_fixture_nowhere() u32;

pub var counter: u32 = 0;
pub var table: [64]u64 = @splat(7);
threadlocal var calls: u32 = 0;
var added: u32 = 5;

pub fn view(x: u32) u32 {
    table[63] += 1;
    return x + hot_fixture_nowhere();
}

pub fn label() []const u8 {
    return "four";
}

pub fn only() usize {
    return 0;
}
