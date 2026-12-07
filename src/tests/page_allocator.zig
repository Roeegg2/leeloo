const std = @import("std");
const mem = @import("kernel").mem;
const paging = @import("../arch/x86_64/paging.zig");
const runner = @import("runner.zig");

pub const test_suite = runner.TestSuite{
    .setUpEnv = setUpEnv,
    .tests = &tests,
};

fn setUpEnv() void {}

const tests = [_]runner.TestCase{
    .{ .name = "page_allocator: allocate, map, access & free", .func = &testAllocateAndFree },
    .{ .name = "page_allocator: resize within pages & shrink", .func = &testResize },
    .{ .name = "page_allocator: remap and preserve data", .func = &testRemap },
    .{ .name = "page_allocator: backing a Zig arena allocator", .func = &testArenaBacking },
};

fn testAllocateAndFree() !void {
    const allocator = mem.page_allocator.allocator();
    const bytes = try allocator.alloc(u8, mem.frame_size + 1);
    const base = @intFromPtr(bytes.ptr);

    try runner.expectEqual(@as(usize, 0), base % mem.frame_size);

    bytes[0] = 0x12;
    bytes[mem.frame_size - 1] = 0x34;
    bytes[mem.frame_size] = 0x56;
    try runner.expectEqual(@as(u8, 0x12), bytes[0]);
    try runner.expectEqual(@as(u8, 0x34), bytes[mem.frame_size - 1]);
    try runner.expectEqual(@as(u8, 0x56), bytes[mem.frame_size]);

    const first_frame = try paging.translate(base, .base);
    const second_frame = try paging.translate(base + mem.frame_size, .base);
    try runner.expectEqual(false, first_frame == second_frame);

    allocator.free(bytes);
    try runner.expectError(paging.Error.AlreadyUnmapped, paging.translate(base, .base));
    try runner.expectError(paging.Error.AlreadyUnmapped, paging.translate(base + mem.frame_size, .base));
}

fn testResize() !void {
    const allocator = mem.page_allocator.allocator();
    var bytes = try allocator.alloc(u8, 3 * mem.frame_size);
    const base = @intFromPtr(bytes.ptr);
    bytes[0] = 0xA1;
    bytes[mem.frame_size] = 0xB2;
    bytes[2 * mem.frame_size] = 0xC3;

    const within_pages_len = 3 * mem.frame_size - 1;
    try runner.expectEqual(true, allocator.resize(bytes, within_pages_len));
    bytes = bytes.ptr[0..within_pages_len];
    try runner.expectEqual(@as(usize, base), @intFromPtr(bytes.ptr));
    try runner.expectEqual(@as(u8, 0xC3), bytes[2 * mem.frame_size]);

    const shrunk_len = mem.frame_size;
    try runner.expectEqual(true, allocator.resize(bytes, shrunk_len));
    bytes = bytes.ptr[0..shrunk_len];
    try runner.expectEqual(@as(u8, 0xA1), bytes[0]);
    try runner.expectError(paging.Error.AlreadyUnmapped, paging.translate(base + mem.frame_size, .base));
    try runner.expectError(paging.Error.AlreadyUnmapped, paging.translate(base + 2 * mem.frame_size, .base));

    allocator.free(bytes);
}

fn testRemap() !void {
    const allocator = mem.page_allocator.allocator();
    const original = try allocator.alloc(u8, mem.frame_size);
    const old_base = @intFromPtr(original.ptr);
    original[0] = 0xDE;
    original[mem.frame_size - 1] = 0xAD;

    const grown_len = 3 * mem.frame_size;
    const grown = allocator.remap(original, grown_len) orelse return error.RemapFailed;
    const new_base = @intFromPtr(grown.ptr);
    try runner.expectEqual(false, old_base == new_base);
    try runner.expectEqual(@as(u8, 0xDE), grown[0]);
    try runner.expectEqual(@as(u8, 0xAD), grown[mem.frame_size - 1]);

    grown[mem.frame_size] = 0xBE;
    grown[2 * mem.frame_size] = 0xEF;
    try runner.expectEqual(@as(u8, 0xBE), grown[mem.frame_size]);
    try runner.expectEqual(@as(u8, 0xEF), grown[2 * mem.frame_size]);
    try runner.expectError(paging.Error.AlreadyUnmapped, paging.translate(old_base, .base));

    allocator.free(grown);
    for (0..3) |i| {
        try runner.expectError(
            paging.Error.AlreadyUnmapped,
            paging.translate(new_base + i * mem.frame_size, .base),
        );
    }
}

fn testArenaBacking() !void {
    var arena = std.heap.ArenaAllocator.init(mem.page_allocator.allocator());
    const allocator = arena.allocator();
    const backing_base = mem.vma.allocator.curr;

    const bytes = try allocator.alloc(u8, 3 * mem.frame_size + 17);
    const backing_end = mem.vma.allocator.curr;
    const backing_len = backing_end - backing_base;
    const backing_page_count = backing_len / mem.frame_size;

    try runner.expectEqual(false, backing_page_count == 0);
    try runner.expectEqual(@as(usize, 0), backing_len % mem.frame_size);

    bytes[0] = 0x11;
    bytes[mem.frame_size] = 0x22;
    bytes[2 * mem.frame_size] = 0x33;
    bytes[3 * mem.frame_size + 16] = 0x44;
    try runner.expectEqual(@as(u8, 0x11), bytes[0]);
    try runner.expectEqual(@as(u8, 0x22), bytes[mem.frame_size]);
    try runner.expectEqual(@as(u8, 0x33), bytes[2 * mem.frame_size]);
    try runner.expectEqual(@as(u8, 0x44), bytes[3 * mem.frame_size + 16]);

    for (0..backing_page_count) |i| {
        _ = try paging.translate(backing_base + i * mem.frame_size, .base);
    }

    arena.deinit();
    for (0..backing_page_count) |i| {
        try runner.expectError(
            paging.Error.AlreadyUnmapped,
            paging.translate(backing_base + i * mem.frame_size, .base),
        );
    }
}
