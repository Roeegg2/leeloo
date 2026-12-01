pub const mem = @import("mem.zig");

test {
    // zig only runs tests from files that actually get referenced.
    _ = @import("mem/vma.zig");
}
