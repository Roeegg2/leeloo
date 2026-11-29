const build_options = @import("build_options");
const std = @import("std");
const limine = @import("limine");
const arch = @import("x86_64/root.zig");
const paging = @import("x86_64/paging.zig");
const serial = @import("x86_64/serial.zig");
const pmm = @import("mem/pmm.zig");
const test_runner = @import("tests/runner.zig");

export var start_marker: limine.RequestsStartMarker linksection(".limine_requests_start") = .{};
export var end_marker: limine.RequestsEndMarker linksection(".limine_requests_end") = .{};

export var base_revision: limine.BaseRevision linksection(".limine_requests") = .init(3);
export var framebuffer_request: limine.FramebufferRequest linksection(".limine_requests") = .{};
export var memmap_request: limine.MemoryMapRequest linksection(".limine_requests") = .{};
export var hhdm_request: limine.HhdmRequest linksection(".limine_requests") = .{};

export fn kmain() noreturn {
    // first, init serial since it doesn't require anything from qemu
    serial.init() catch @panic("Cannot initialize serial logging driver");

    if (!base_revision.isSupported()) {
        @panic("Base revision not supported");
    }

    const hhdm = hhdm_request.response orelse @panic("limine HHDM not available");
    const memmap = memmap_request.response orelse @panic("limine memory map not available");

    pmm.allocator = .initFromLimine(memmap.getEntries());

    arch.init(hhdm.offset);

    if (build_options.test_mode) test_runner.runAll();

    serial.kprint("<<<reached kernel end>>>\n", .{});

    arch.hcf();
}

pub fn panic(msg: []const u8, error_return_trace: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    _ = error_return_trace;
    _ = ret_addr;

    // make sure we can panic without being disturbed
    asm volatile ("cli");

    serial.kprint("KERNEL PANIC: {s}\n", .{msg});

    if (build_options.test_mode) {
        serial.kprint("Recieved kernel panic in the middle of a test. stopping...\n", .{});
        test_runner.exitQemu(.failure);
    }

    // "shutdowns" are better than "meltdowns" when panicking because that way we don't damage anything!
    arch.hcf();
}
