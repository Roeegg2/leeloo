const gdt = @import("x86_64/gdt.zig");
const idt = @import("x86_64/idt.zig");
const paging = @import("x86_64/paging.zig");

pub fn init() void {
    gdt.load();
    idt.init();

    paging.initFromLimine();
}

// halt forever
pub fn hcf() noreturn {
    while (true) {
        asm volatile ("hlt");
    }
}
