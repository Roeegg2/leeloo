const build_options = @import("build_options");
const std = @import("std");
const limine = @import("limine");
const test_runner = @import("tests/runner.zig");

pub const arch = @import("arch/x86_64.zig");
pub const serial = @import("arch/x86_64/serial.zig");
pub const mem = @import("mem.zig");
pub const panic = std.debug.FullPanic(kernelPanic);
// pub const acpi = @import("acpi.zig");

export var start_marker: limine.RequestsStartMarker linksection(".limine_requests_start") = .{};
export var end_marker: limine.RequestsEndMarker linksection(".limine_requests_end") = .{};

export var base_revision: limine.BaseRevision linksection(".limine_requests") = .init(6);
export var framebuffer_request: limine.FramebufferRequest linksection(".limine_requests") = .{};
export var memmap_request: limine.MemoryMapRequest linksection(".limine_requests") = .{};
export var hhdm_request: limine.HhdmRequest linksection(".limine_requests") = .{};
export var rsdp_request: limine.RsdpRequest linksection(".limine_requests") = .{};

export fn kmain() noreturn {
    // IF should already be cleared afaik, but whatever
    asm volatile ("cli");

    // first, init serial since it doesn't require anything from qemu
    serial.init() catch @panic("Cannot initialize serial logging driver");

    if (!base_revision.isSupported()) {
        @panic("Base revision not supported");
    }

    const hhdm = hhdm_request.response orelse @panic("limine HHDM not available");
    mem.hhdm_offset = hhdm.offset;

    const memmap = memmap_request.response orelse @panic("limine memory map not available");
    mem.pmm.initFromLimine(memmap.getEntries()) catch @panic("couldn't initialize PMM");

    mem.vma.allocator = mem.vma.Vma.init();
    arch.init();

    // const rsdp = rsdp_request.response orelse @panic("can't get RSDP from limine");
    // acpi.init(rsdp.address) catch @panic("couldn't parse ACPI");

    const backing = mem.PageAllocator.allocator();
    // arena
    var arena = std.heap.ArenaAllocator.init(backing);
    defer arena.deinit();
    const a = arena.allocator();

    const ptr = a.create(u32) catch @panic("oh no no no");
    defer a.destroy(ptr); // free it when done

    ptr.* = 42;
    std.log.debug("value: {}", .{ptr.*});

    if (build_options.test_mode) test_runner.runAll();

    std.log.info("<<<reached kernel end>>>\n", .{});

    arch.hcf();
}

pub fn kernelPanic(msg: []const u8, _: ?usize) noreturn {
    // make sure we can panic without being disturbed
    asm volatile ("cli");

    std.log.err("KERNEL PANIC: {s}", .{msg});

    // walk RBP manually and print the stack trace
    var rbp = @frameAddress();
    var ix: usize = 0;
    std.log.err("=== Stack Trace ==============", .{});
    while (rbp != 0) : (ix += 1) {
        const frame_ptr: [*]const usize = @ptrFromInt(rbp);
        const ret_addr = frame_ptr[1];
        if (ret_addr == 0)
            break;
        std.log.err("#{d:0>2}: 0x{x:0>16}", .{ ix, ret_addr });
        rbp = frame_ptr[0];
    }

    if (build_options.test_mode) {
        std.log.err("Recieved kernel panic in the middle of a test. Stopping...", .{});
        test_runner.exitQemu(.failure);
    }

    // "shutdowns" are better than "meltdowns" when panicking because that way we don't damage anything!
    arch.hcf();
}

pub const std_options: std.Options = .{
    // for logging
    .log_level = .debug,
    .logFn = kernelLog,
    // for page allocator
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn kernelLog(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    const scope_str = if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    serial.printFmt("[" ++ comptime level.asText() ++ "] " ++ scope_str ++ format ++ "\n", args);
}
