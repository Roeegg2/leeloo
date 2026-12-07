const mem = @import("kernel").mem;
const runner = @import("runner.zig");
const paging = @import("../arch/x86_64/paging.zig");
const idt = @import("../arch/x86_64/idt.zig");

pub const test_suite = runner.TestSuite{
    .setUpEnv = setUpEnv,
    .tests = &tests,
};

fn setUpEnv() void {
    idt.registerInterruptHandler(14, testingPageFaultHandler);
}

const tests = [_]runner.TestCase{
    .{ .name = "paging: alignment validation", .func = &testAlignment },
    .{ .name = "paging: 4KiB map, R/W, unmap & invlpg", .func = &testBaseMapUnmapAndTlb },
    .{ .name = "paging: multi-page mapping & PT boundary", .func = &testMultiPageAndBoundaries },
    .{ .name = "paging: double map & double unmap errors", .func = &testDoubleMapAndUnmap },
    .{ .name = "paging: wrong_size_of_mapping checks", .func = &testWrongSizeErrors },
    .{ .name = "paging: read-only write protection (#PF)", .func = &testWriteProtection },
    .{ .name = "paging: no-execute NX bit (#PF)", .func = &testNoExecute },
    .{ .name = "paging: user flag", .func = &testUserFlag },
    .{ .name = "paging: unmap isolation", .func = &testUnmapIsolation },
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
    const expected = fault_trap.expected_addr.?;
    const cr2 = readCr2();
    if (cr2 != expected) unreachable;

    fault_trap.caught_addr = cr2;
    fault_trap.caught_err = frame.error_code;
    frame.rip = fault_trap.recovery_rip;
    frame.rsp = fault_trap.recovery_rsp;
}

// 1 gib aligned base in lower half
const test_base: mem.VirtAddr = 0x0000_1000_0000_0000;

fn testAlignment() !void {
    // virt addr not aligned
    try runner.expectError(paging.Error.NotAligned, paging.map(test_base + 1, 0x1000, .base, .{}));
    try runner.expectError(paging.Error.NotAligned, paging.map(test_base + 0x1000, 0x20_0000, .huge, .{}));
    try runner.expectError(paging.Error.NotAligned, paging.map(test_base + 0x20_0000, 0x4000_0000, .gigantic, .{}));

    // phys addr not aligned
    try runner.expectError(paging.Error.NotAligned, paging.map(test_base, 0x1001, .base, .{}));
    try runner.expectError(paging.Error.NotAligned, paging.map(test_base, 0x20_1000, .huge, .{}));
    try runner.expectError(paging.Error.NotAligned, paging.map(test_base, 0x4020_0000, .gigantic, .{}));

    // bad alignment passed to `unmap`
    try runner.expectError(paging.Error.NotAligned, paging.unmap(test_base + 0x100, .base));
    try runner.expectError(paging.Error.NotAligned, paging.unmap(test_base + 0x1000, .huge));
    try runner.expectError(paging.Error.NotAligned, paging.unmap(test_base + 0x20_0000, .gigantic));
}

fn testBaseMapUnmapAndTlb() !void {
    const frames = try mem.pmm.allocator.alloc(2);
    defer mem.pmm.allocator.free(frames, 2) catch {};
    const frame_a = frames;
    const frame_b = frames + 0x1000;

    try paging.map(test_base, frame_a, .base, .{ .writable = true });
    const ptr: *volatile u64 = @ptrFromInt(test_base);
    ptr.* = 0xAAAA_BBBB_CCCC_DDDD;
    try runner.expectEqual(0xAAAA_BBBB_CCCC_DDDD, ptr.*);

    // Unmap must invalidate TLB immediately
    _ = try paging.unmap(test_base, .base);
    const err_code = try expectReadFault(test_base);
    // presnet = 0
    try runner.expectEqual(0, err_code & 0x1);

    // Remap same virtual address to a different physical frame to verify no stale TLB entry
    const hhdm_b: *volatile u64 = @ptrFromInt(frame_b + mem.hhdm_offset);
    hhdm_b.* = 0x1111_2222_3333_4444;

    try paging.map(test_base, frame_b, .base, .{ .writable = true });
    defer _ = paging.unmap(test_base, .base) catch {};
    try runner.expectEqual(0x1111_2222_3333_4444, ptr.*);
}

fn testMultiPageAndBoundaries() !void {
    // Allocate 16 contiguous pages (64 KiB) in one PMM call
    const num_pages = 16;
    const phys_base = try mem.pmm.allocator.alloc(num_pages);
    defer mem.pmm.allocator.free(phys_base, num_pages) catch {};

    // Place the window straddling a Page Table (PT) boundary (2 MiB mark):
    // 8 pages at the end of PT[0], 8 pages at the start of PT[1]
    const boundary = test_base + 0x20_0000;
    const virt_start = boundary - (8 * 0x1000);

    var mapped: usize = 0;
    defer {
        for (0..mapped) |i| {
            _ = paging.unmap(virt_start + i * 0x1000, .base) catch {};
        }
    }

    for (0..num_pages) |i| {
        const virt = virt_start + i * 0x1000;
        const phys = phys_base + i * 0x1000;
        try paging.map(virt, phys, .base, .{ .writable = true });
        mapped += 1;
    }

    // Write unique patterns across all 16 pages via virtual addresses
    for (0..num_pages) |i| {
        const ptr: *volatile u64 = @ptrFromInt(virt_start + i * 0x1000);
        ptr.* = 0xCAFE_0000_0000_0000 | i;
    }

    // Verify both via virtual addresses and directly via HHDM physical backing
    for (0..num_pages) |i| {
        const expected: u64 = 0xCAFE_0000_0000_0000 | i;
        const v_ptr: *const volatile u64 = @ptrFromInt(virt_start + i * 0x1000);
        const p_ptr: *const volatile u64 = @ptrFromInt(phys_base + i * 0x1000 + mem.hhdm_offset);
        try runner.expectEqual(expected, v_ptr.*);
        try runner.expectEqual(expected, p_ptr.*);
    }
}

fn testDoubleMapAndUnmap() !void {
    const virt = test_base + 0x1000;
    const frames = try mem.pmm.allocator.alloc(2);
    defer mem.pmm.allocator.free(frames, 2) catch {};

    try runner.expectError(paging.Error.AlreadyUnmapped, paging.unmap(virt, .base));

    try paging.map(virt, frames, .base, .{});
    try runner.expectError(paging.Error.AlreadyMapped, paging.map(virt, frames, .base, .{}));
    try runner.expectError(paging.Error.AlreadyMapped, paging.map(virt, frames + 0x1000, .base, .{ .writable = true }));

    _ = try paging.unmap(virt, .base);
    try runner.expectError(paging.Error.AlreadyUnmapped, paging.unmap(virt, .base));
}

fn testWrongSizeErrors() !void {
    const virt_2m = test_base + 0x60_0000;

    // 1. Huge page mapped -> cannot map/unmap 4KiB inside it or unmap as gigantic
    try paging.map(virt_2m, 0x20_0000, .huge, .{});
    try runner.expectError(paging.Error.WrongSizeOfMapping, paging.map(virt_2m, 0x1000, .base, .{}));
    try runner.expectError(paging.Error.WrongSizeOfMapping, paging.map(virt_2m + 0x1000, 0x1000, .base, .{}));
    try runner.expectError(paging.Error.WrongSizeOfMapping, paging.unmap(virt_2m, .base));
    try runner.expectError(paging.Error.WrongSizeOfMapping, paging.unmap(virt_2m + 0x1000, .base));
    _ = try paging.unmap(virt_2m, .huge);

    // 2. 4KiB page mapped -> PD entry is a table (huge=0), cannot map/unmap as 2MiB huge
    const frame = try mem.pmm.allocator.alloc(1);
    defer mem.pmm.allocator.free(frame, 1) catch {};
    try paging.map(virt_2m, frame, .base, .{});
    defer _ = paging.unmap(virt_2m, .base) catch {};

    try runner.expectError(paging.Error.WrongSizeOfMapping, paging.unmap(virt_2m, .huge));
    // Mapping .huge over an existing PT hits AlreadyMapped since PD.present=1 and PD.huge=0
    try runner.expectError(paging.Error.AlreadyMapped, paging.map(virt_2m, 0x20_0000, .huge, .{}));

    // 3. 1GiB gigantic page mapped -> cannot map/unmap 2MiB or 4KiB inside it
    const virt_1g = test_base + 0x8000_0000;
    try paging.map(virt_1g, 0x0, .gigantic, .{});
    defer _ = paging.unmap(virt_1g, .gigantic) catch {};

    try runner.expectError(paging.Error.WrongSizeOfMapping, paging.map(virt_1g + 0x20_0000, 0x20_0000, .huge, .{}));
    try runner.expectError(paging.Error.WrongSizeOfMapping, paging.map(virt_1g + 0x1000, 0x1000, .base, .{}));
    try runner.expectError(paging.Error.WrongSizeOfMapping, paging.unmap(virt_1g, .huge));
    try runner.expectError(paging.Error.WrongSizeOfMapping, paging.unmap(virt_1g, .base));
}

fn testWriteProtection() !void {
    const virt = test_base + 0x2000;
    const frame = try mem.pmm.allocator.alloc(1);
    defer mem.pmm.allocator.free(frame, 1) catch {};

    @as(*volatile u64, @ptrFromInt(frame + mem.hhdm_offset)).* = 0xDEADBEEF;

    try paging.map(virt, frame, .base, .{ .writable = false });
    defer _ = paging.unmap(virt, .base) catch {};

    const ptr: *volatile u64 = @ptrFromInt(virt);
    try runner.expectEqual(0xDEADBEEF, ptr.*);

    // #PF error code: Bit 0 (P=1, present) | Bit 1 (W/R=1, write access) = 0x3
    const err_code = try expectWriteFault(virt);
    try runner.expectEqual(0x3, err_code & 0x3);
}

fn testNoExecute() !void {
    const virt = test_base + 0x3000;
    const frame = try mem.pmm.allocator.alloc(1);
    defer mem.pmm.allocator.free(frame, 1) catch {};

    @as(*volatile u8, @ptrFromInt(frame + mem.hhdm_offset)).* = 0xC3; // `ret`

    try paging.map(virt, frame, .base, .{ .no_execute = false });
    const func: *const fn () callconv(.c) void = @ptrFromInt(virt);
    func();
    _ = try paging.unmap(virt, .base);

    try paging.map(virt, frame, .base, .{ .no_execute = true });
    defer _ = paging.unmap(virt, .base) catch {};

    // #PF error code: Bit 0 (P=1) | Bit 4 (I/D=1, instruction fetch) = 0x11
    const err_code = try expectExecFault(virt);
    try runner.expectEqual(0x11, err_code & 0x11);
}

fn testUserFlag() !void {
    const virt = test_base + 0x4000;
    const frame = try mem.pmm.allocator.alloc(1);
    defer mem.pmm.allocator.free(frame, 1) catch {};

    try paging.map(virt, frame, .base, .{ .writable = true, .user = true });
    defer _ = paging.unmap(virt, .base) catch {};

    const ptr: *volatile u64 = @ptrFromInt(virt);
    ptr.* = 0x1234_5678_9ABC_DEF0;
    try runner.expectEqual(0x1234_5678_9ABC_DEF0, ptr.*);
}

fn testUnmapIsolation() !void {
    const frames = try mem.pmm.allocator.alloc(4);
    defer mem.pmm.allocator.free(frames, 4) catch {};

    const base = test_base + 0x1_0000;
    for (0..4) |i| {
        const virt = base + i * 0x1000;
        try paging.map(virt, frames + i * 0x1000, .base, .{ .writable = true });
        @as(*volatile u64, @ptrFromInt(virt)).* = 0xAA00 + i;
    }
    defer {
        _ = paging.unmap(base, .base) catch {};
        _ = paging.unmap(base + 0x3000, .base) catch {};
    }

    _ = try paging.unmap(base + 0x1000, .base);
    _ = try paging.unmap(base + 0x2000, .base);

    // Outer pages must still work
    try runner.expectEqual(0xAA00, @as(*volatile u64, @ptrFromInt(base)).*);
    try runner.expectEqual(0xAA03, @as(*volatile u64, @ptrFromInt(base + 0x3000)).*);

    // Inner pages must fault
    _ = try expectReadFault(base + 0x1000);
    _ = try expectReadFault(base + 0x2000);
}

// --- Fault Trapping Helpers ---

fn expectReadFault(virt: u64) !u64 {
    fault_trap = .{ .expected_addr = virt };
    defer fault_trap.expected_addr = null;

    var scratch: u64 = undefined;
    asm volatile (
        \\leaq 1f(%%rip), %[scratch]
        \\movq %[scratch], (%[rip_ptr])
        \\movq %%rsp, (%[rsp_ptr])
        \\movq (%[addr]), %[scratch]
        \\1:
        : [scratch] "=&r" (scratch),
        : [rip_ptr] "r" (&fault_trap.recovery_rip),
          [rsp_ptr] "r" (&fault_trap.recovery_rsp),
          [addr] "r" (virt),
        : .{ .memory = true });

    if (fault_trap.caught_addr != virt) return error.ExpectedPageFaultNotTriggered;
    return fault_trap.caught_err;
}

fn expectWriteFault(virt: u64) !u64 {
    fault_trap = .{ .expected_addr = virt };
    defer fault_trap.expected_addr = null;

    var scratch: u64 = undefined;
    asm volatile (
        \\leaq 1f(%%rip), %[scratch]
        \\movq %[scratch], (%[rip_ptr])
        \\movq %%rsp, (%[rsp_ptr])
        \\movq $0x42, (%[addr])
        \\1:
        : [scratch] "=&r" (scratch),
        : [rip_ptr] "r" (&fault_trap.recovery_rip),
          [rsp_ptr] "r" (&fault_trap.recovery_rsp),
          [addr] "r" (virt),
        : .{ .memory = true });

    if (fault_trap.caught_addr != virt) return error.ExpectedPageFaultNotTriggered;
    return fault_trap.caught_err;
}

fn expectExecFault(virt: u64) !u64 {
    fault_trap = .{ .expected_addr = virt };
    defer fault_trap.expected_addr = null;

    var scratch: u64 = undefined;
    asm volatile (
        \\leaq 1f(%%rip), %[scratch]
        \\movq %[scratch], (%[rip_ptr])
        \\movq %%rsp, (%[rsp_ptr])
        \\call *%[addr]
        \\1:
        : [scratch] "=&r" (scratch),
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
