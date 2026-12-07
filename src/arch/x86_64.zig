const std = @import("std");
const builtin = @import("builtin");
const gdt = @import("x86_64/gdt.zig");
const idt = @import("x86_64/idt.zig");
const paging = @import("x86_64/paging.zig");

pub fn init() void {
    vendor = findVendor();
    gdt.load();
    idt.init();

    paging.initFromLimine();
}

pub const CpuVendor = enum {
    amd,
    intel,
    unknown,
};

pub var vendor: CpuVendor = .unknown;

fn findVendor() CpuVendor {
    // leaf 0, subleaf doesn't matter
    const result = cpuid(0, 0);

    var magic: [12]u8 = undefined;
    std.mem.writeInt(u32, magic[0..4], result.ebx, .little);
    std.mem.writeInt(u32, magic[4..8], result.edx, .little);
    std.mem.writeInt(u32, magic[8..12], result.ecx, .little);

    if (std.mem.eql(u8, &magic, "GenuineIntel")) return .intel;
    if (std.mem.eql(u8, &magic, "AuthenticAMD")) return .amd;
    return .unknown;
}

// halt forever
pub fn hcf() noreturn {
    while (true) {
        asm volatile ("hlt");
    }
}

pub inline fn rdmsr(msr: u32) u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;

    asm volatile ("rdmsr"
        : [low] "={eax}" (low),
          [high] "={edx}" (high),
        : [msr] "{ecx}" (msr),
    );

    return (@as(u64, high) << 32) | low;
}

pub inline fn wrmsr(msr: u32, value: u64) void {
    const low: u32 = @truncate(value);
    const high: u32 = @truncate(value >> 32);

    asm volatile ("wrmsr"
        :
        : [msr] "{ecx}" (msr),
          [low] "{eax}" (low),
          [high] "{edx}" (high),
        : .{ .memory = true });
}

pub inline fn outb(port: u16, value: u8) void {
    asm volatile ("out %[value], %[port]"
        :
        : [value] "{al}" (value),
          [port] "{dx}" (port),
    );
}

pub inline fn inb(port: u16) u8 {
    return asm volatile ("in %[port], %[ret]"
        : [ret] "={al}" (-> u8),
        : [port] "{dx}" (port),
    );
}

// write to POST port (which is supposed to be slow) in between to make sure the hardware has
// time to read back from the port
pub inline fn ioWait() void {
    outb(0x80, 0x0);
}

pub const CpuidResult = struct {
    eax: u32,
    ebx: u32,
    ecx: u32,
    edx: u32,
};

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
