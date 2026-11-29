const mem = @import("kernel").mem;
const runner = @import("runner.zig");
const paging = @import("../arch/x86_64/paging.zig");
const idt = @import("../arch/x86_64/idt.zig");

pub const test_suite = runner.TestSuite{
    .set_up_env = setUpEnv,
    .tests = &tests,
};

// install the page fault handler before we begin
fn setUpEnv() void {
    idt.registerInterruptHandler(14, testingPageFaultHandler);
}

// the testing struct the `runner` will run
const tests = [_]runner.TestCase{
    .{ .name = "paging: alignment validation", .func = &testAlignment },
    .{ .name = "paging: 4KiB map, R/W, unmap & invlpg", .func = &testBaseMapUnmapAndTlb },
    .{ .name = "paging: double map & double unmap errors", .func = &testDoubleMapAndUnmap },
    .{ .name = "paging: huge (2MiB) & gigantic (1GiB) pages", .func = &testHugeAndGigantic },
    .{ .name = "paging: wrong_size_of_mapping checks", .func = &testWrongSizeErrors },
    .{ .name = "paging: read-only write protection (#PF)", .func = &testWriteProtection },
    .{ .name = "paging: no-execute NX bit (#PF)", .func = &testNoExecute },
};

// shared state for tests that intentionally trigger #PF
const FaultTrap = struct {
    expected_addr: ?u64 = null,
    caught_addr: u64 = 0,
    caught_err: u64 = 0,
    recovery_rip: u64 = 0,
    recovery_rsp: u64 = 0,
};

var fault_trap: FaultTrap = .{};

fn testingPageFaultHandler(frame: *idt.InterruptFrame) void {
    const expected = fault_trap.expected_addr orelse unreachable;
    const cr2 = readCr2();
    if (cr2 != expected) unreachable;

    fault_trap.caught_addr = cr2;
    fault_trap.caught_err = frame.error_code;
    frame.rip = fault_trap.recovery_rip;
    frame.rsp = fault_trap.recovery_rsp;
}

// 1 gib aligned + lower half
const TEST_BASE: mem.VirtAddr = 0x0000_1000_0000_0000;

fn testAlignment() !void {
    try runner.expectError(paging.Error.not_aligned, paging.map(TEST_BASE + 1, 0x1000, .base, .{}));
    try runner.expectError(paging.Error.not_aligned, paging.map(TEST_BASE, 0x1001, .base, .{}));
    try runner.expectError(paging.Error.not_aligned, paging.map(TEST_BASE + 0x1000, 0x20_0000, .huge, .{}));
    try runner.expectError(paging.Error.not_aligned, paging.map(TEST_BASE + 0x20_0000, 0x4000_0000, .gigantic, .{}));
    try runner.expectError(paging.Error.not_aligned, paging.unmap(TEST_BASE + 0x1000, .huge));
}

fn testBaseMapUnmapAndTlb() !void {
    const virt = TEST_BASE;
    const frame_a = try mem.pmm.allocator.alloc();
    defer mem.pmm.allocator.free(frame_a) catch {};
    const frame_b = try mem.pmm.allocator.alloc();
    defer mem.pmm.allocator.free(frame_b) catch {};

    try paging.map(virt, frame_a, .base, .{ .writable = true });
    const ptr: *volatile u64 = @ptrFromInt(virt);
    ptr.* = 0xAAAA_BBBB_CCCC_DDDD;
    try runner.expectEqual(0xAAAA_BBBB_CCCC_DDDD, ptr.*);

    try paging.unmap(virt, .base);
    const err_code = try expectReadFault(virt);
    try runner.expectEqual(0, err_code & 0x1);

    const hhdm_b: *volatile u64 = @ptrFromInt(frame_b + paging.hhdm_offset);
    hhdm_b.* = 0x1111_2222_3333_4444;

    try paging.map(virt, frame_b, .base, .{ .writable = true });
    defer paging.unmap(virt, .base) catch {};
    try runner.expectEqual(0x1111_2222_3333_4444, ptr.*);
}

fn testDoubleMapAndUnmap() !void {
    const virt = TEST_BASE + 0x1000;
    const frame = try mem.pmm.allocator.alloc();
    defer mem.pmm.allocator.free(frame) catch {};

    try runner.expectError(paging.Error.already_unmapped, paging.unmap(virt, .base));

    try paging.map(virt, frame, .base, .{});
    try runner.expectError(paging.Error.already_mapped, paging.map(virt, frame, .base, .{}));

    try paging.unmap(virt, .base);
    try runner.expectError(paging.Error.already_unmapped, paging.unmap(virt, .base));
}

fn testHugeAndGigantic() !void {
    const virt_2m = TEST_BASE + 0x20_0000;
    try paging.map(virt_2m, 0x0, .huge, .{ .writable = false });
    defer paging.unmap(virt_2m, .huge) catch {};

    const offset_2m: u64 = 0x1A_3000;
    const via_huge: *const volatile u64 = @ptrFromInt(virt_2m + offset_2m);
    const via_hhdm: *const volatile u64 = @ptrFromInt(paging.hhdm_offset + offset_2m);
    try runner.expectEqual(via_hhdm.*, via_huge.*);

    const virt_1g = TEST_BASE + 0x4000_0000;
    try paging.map(virt_1g, 0x0, .gigantic, .{ .writable = false });
    defer paging.unmap(virt_1g, .gigantic) catch {};

    const offset_1g: u64 = 0x1234_5000;
    const via_gigantic: *const volatile u64 = @ptrFromInt(virt_1g + offset_1g);
    const via_hhdm_1g: *const volatile u64 = @ptrFromInt(paging.hhdm_offset + offset_1g);
    try runner.expectEqual(via_hhdm_1g.*, via_gigantic.*);
}

fn testWrongSizeErrors() !void {
    const virt_2m = TEST_BASE + 0x40_0000;

    try paging.map(virt_2m, 0x0, .huge, .{});
    try runner.expectError(paging.Error.wrong_size_of_mapping, paging.map(virt_2m + 0x1000, 0x1000, .base, .{}));
    try runner.expectError(paging.Error.wrong_size_of_mapping, paging.unmap(virt_2m, .base));
    try paging.unmap(virt_2m, .huge);

    const frame = try mem.pmm.allocator.alloc();
    defer mem.pmm.allocator.free(frame) catch {};
    try paging.map(virt_2m, frame, .base, .{});
    defer paging.unmap(virt_2m, .base) catch {};
    try runner.expectError(paging.Error.wrong_size_of_mapping, paging.unmap(virt_2m, .huge));
}

fn testWriteProtection() !void {
    const virt = TEST_BASE + 0x2000;
    const frame = try mem.pmm.allocator.alloc();
    defer mem.pmm.allocator.free(frame) catch {};

    @as(*volatile u64, @ptrFromInt(frame + paging.hhdm_offset)).* = 0xDEADBEEF;

    try paging.map(virt, frame, .base, .{ .writable = false });
    defer paging.unmap(virt, .base) catch {};

    const ptr: *volatile u64 = @ptrFromInt(virt);
    try runner.expectEqual(0xDEADBEEF, ptr.*);

    const err_code = try expectWriteFault(virt);
    try runner.expectEqual(0x3, err_code & 0x3);
}

fn testNoExecute() !void {
    const virt = TEST_BASE + 0x3000;
    const frame = try mem.pmm.allocator.alloc();
    defer mem.pmm.allocator.free(frame) catch {};

    @as(*volatile u8, @ptrFromInt(frame + paging.hhdm_offset)).* = 0xC3; // `ret`

    try paging.map(virt, frame, .base, .{ .no_execute = false });
    const func: *const fn () callconv(.c) void = @ptrFromInt(virt);
    func();
    try paging.unmap(virt, .base);

    try paging.map(virt, frame, .base, .{ .no_execute = true });
    defer paging.unmap(virt, .base) catch {};

    const err_code = try expectExecFault(virt);
    try runner.expectEqual(0x11, err_code & 0x11);
}

// helpers

fn expectReadFault(virt: u64) !u64 {
    fault_trap = .{ .expected_addr = virt };
    defer fault_trap.expected_addr = null;

    asm volatile (
        \\leaq 1f(%%rip), %%rax
        \\movq %%rax, (%[rip_ptr])
        \\movq %%rsp, (%[rsp_ptr])
        \\movq (%[addr]), %%rax
        \\1:
        :
        : [rip_ptr] "r" (&fault_trap.recovery_rip),
          [rsp_ptr] "r" (&fault_trap.recovery_rsp),
          [addr] "r" (virt),
        : .{ .rax = true, .memory = true });

    if (fault_trap.caught_addr != virt) return error.ExpectedPageFaultNotTriggered;
    return fault_trap.caught_err;
}

fn expectWriteFault(virt: u64) !u64 {
    fault_trap = .{ .expected_addr = virt };
    defer fault_trap.expected_addr = null;

    asm volatile (
        \\leaq 1f(%%rip), %%rax
        \\movq %%rax, (%[rip_ptr])
        \\movq %%rsp, (%[rsp_ptr])
        \\movq $0x42, (%[addr])
        \\1:
        :
        : [rip_ptr] "r" (&fault_trap.recovery_rip),
          [rsp_ptr] "r" (&fault_trap.recovery_rsp),
          [addr] "r" (virt),
        : .{ .rax = true, .memory = true });

    if (fault_trap.caught_addr != virt) return error.ExpectedPageFaultNotTriggered;
    return fault_trap.caught_err;
}

fn expectExecFault(virt: u64) !u64 {
    fault_trap = .{ .expected_addr = virt };
    defer fault_trap.expected_addr = null;

    asm volatile (
        \\leaq 1f(%%rip), %%rax
        \\movq %%rax, (%[rip_ptr])
        \\movq %%rsp, (%[rsp_ptr])
        \\call *%[addr]
        \\1:
        :
        : [rip_ptr] "r" (&fault_trap.recovery_rip),
          [rsp_ptr] "r" (&fault_trap.recovery_rsp),
          [addr] "r" (virt),
        : .{ .rax = true, .rcx = true, .rdx = true, .rsi = true, .rdi = true, .r8 = true, .r9 = true, .r10 = true, .r11 = true, .memory = true });

    if (fault_trap.caught_addr != virt) return error.ExpectedPageFaultNotTriggered;
    return fault_trap.caught_err;
}

fn readCr2() u64 {
    return asm volatile ("mov %%cr2, %[ret]"
        : [ret] "=r" (-> u64),
    );
}
