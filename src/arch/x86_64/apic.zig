const std = @import("std");
const arch = @import("kernel").arch;

// const x2apic_msr: u32 = 0x800;
//
// fn lapicWrite(comptime x2apic: bool) void {
// }
//
// fn lapicRead(comptime x2apic: bool) void {
// }

// we can't just mask the interrupts, since we may get spurious interrupt (inter alia because of
fn disablePic() void {
    // ICW1 with edge-triggered, master + slave setup + ICW4 fill follow (to setup 8086 mode)
    arch.outb(0x20, 0x11);
    arch.outb(0xa0, 0x11);
    arch.ioWait();
    // ICW2 with vector base 0x20 so we skip the first reserved 32
    arch.outb(0x21, 0x20);
    // map the slave's 8 IRQs too
    arch.outb(0xa1, 0x28);
    arch.ioWait();
    // ICW3 tell the master that IRQ 2 (bitmask) is attached to the slave
    arch.outb(0x21, 0x04);
    // tell the slave that its IRQ 2 (raw num) is attached to the master
    arch.outb(0xa1, 0x02);
    arch.ioWait();
    // ICW3 set it up as 8086 mode
    arch.outb(0x21, 0x01);
    arch.outb(0xa1, 0x01);
    arch.ioWait();
    // and now finally, mask em all
    arch.outb(0x21, 0xff);
    arch.outb(0xa1, 0xff);
}

pub fn init() void {
    std.log.info("initializing APIC!", .{});
    asm volatile ("cli");
    disablePic();
    // leaf 1, subleaf ignored
    const res = arch.cpuid(1, 0);
    if (res.edx & (1 << 9) == 0)
        @panic("APIC not supported!");

    // const x2apic_supported = res.ecx & (1 << 21) == 0;

    // yada yada 
}
