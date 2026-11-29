const builtin = @import("builtin");
const gdt = @import("gdt.zig");
const serial = @import("serial.zig");
const idt = @import("idt.zig");
const paging = @import("paging.zig");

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
