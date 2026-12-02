const builtin = @import("builtin");
const gdt = @import("x86_64/gdt.zig");
const idt = @import("x86_64/idt.zig");
const paging = @import("x86_64/paging.zig");

const CpuidResult = struct {
    eax: u32,
    ebx: u32,
    ecx: u32,
    edx: u32,
};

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

pub fn outb(port: u16, value: u8) void {
    asm volatile ("out %[value], %[port]"
        :
        : [value] "{al}" (value),
          [port] "{dx}" (port),
    );
}

pub fn inb(port: u16) u8 {
    return asm volatile ("in %[port], %[ret]"
        : [ret] "={al}" (-> u8),
        : [port] "{dx}" (port),
    );
}

// write to POST port (which is supposed to be slow) in between to make sure the hardware has
// time to read back from the port
pub fn ioWait() void {
    outb(0x80, 0x0);
}

// eax = leaf, ecx = subleaf
pub inline fn cpuid(leaf: u32, subleaf: u32) CpuidResult {
    comptime {
        if (!(builtin.cpu.arch == .x86 or builtin.cpu.arch == .x86_64)) {
            @compileError("CPUID is supported only on x86 and x86_64");
        }
    }

    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;

    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (leaf),
          [subleaf] "{ecx}" (subleaf),
    );

    return .{
        .eax = eax,
        .ebx = ebx,
        .ecx = ecx,
        .edx = edx,
    };
}

