const builtin = @import("builtin");
const gdt = @import("x86_64/gdt.zig");
const serial = @import("x86_64/serial.zig");
const idt = @import("x86_64/idt.zig");
const paging = @import("x86_64/paging.zig");

pub fn init(hhdm_offset: u64) void {
    gdt.load();
    idt.init();

    paging.hhdm_offset = hhdm_offset;

    paging.initFromLimine() catch @panic("failed to initialize paging");
}

// halt forever
pub fn hcf() noreturn {
    while (true) {
        asm volatile ("hlt");
    }
}
