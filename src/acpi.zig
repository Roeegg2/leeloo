const mem = @import("mem.zig");
const std = @import("std");
const apic = @import("arch/x86_64/apic.zig");

const Error = error {
    BadXsdpChecksum,
    BadRsdpChecksum,
    BadRevision,
};

const Rsdp = extern struct {
    signature: [8]u8 align(1),
    checksum: u8 align(1),
    oem_id: [6]u8 align(1),
    revision: u8 align(1),
    rsdt_addr: u32 align(1),
};

const Xsdp = extern struct {
    rsdp: Rsdp align(1),
    length: u32 align(1),
    xsdt_addr: u64 align(1),
    extended_checksum: u8 align(1),
    reserved: [3]u8 align(1),
};

const SdtHeader = extern struct {
    signature: [4]u8,
    length: u32 align(1),
    revision: u8,
    checksum: u8,
    oem_id: [6]u8,
    oem_table_id: [8]u8,
    oem_revision: u32 align(1),
    creator_id: u32 align(1),
    creator_revision: u32 align(1),

    const Self = @This();

    // NOTE align 1 because I don't think it's safe to make any guarantees on firmware
    // `AddrType` to support both RSDP and XSDP
    pub fn entries(self: *const Self, comptime AddrType: type) []align(1) const AddrType {
        const base = @intFromPtr(self) + @sizeOf(SdtHeader);
        const count = (self.length - @sizeOf(SdtHeader)) / @sizeOf(AddrType);

        const ptr: [*]align(1) const AddrType = @ptrFromInt(base);
        return ptr[0..count];
    }
};


fn acpiChecksum(bytes: []const u8) bool {
    var sum: u8 = 0;
    for (bytes) |b| {
        // NOTE using wrapping add since the checksum is mod 0x100
        sum +%= b;
    }

    return sum == 0;
}

fn parse_tables(sdt: *const SdtHeader, comptime AddrType: type) void {
   for (sdt.entries(AddrType)) |entry_phys_addr| {
       const entry: *const SdtHeader = @ptrFromInt(entry_phys_addr + mem.hhdm_offset);

       if (std.mem.eql(u8, "APIC", &entry.signature)) {
           apic.init();
       } else {
        std.log.info("unhandled table with signature: {s}", .{entry.signature});
       }
   }
}

pub fn init(rsdp_addr: mem.VirtAddr) Error!void {
    // NOTE we shouldn't add `hhdm_offset` since we're on Limine revision 6.
    // NOTE limine has already checked the XSDP but what the hell we'll check it too, why not
    // first check the RSDP legacy cehcksum
    const rsdp: *const Rsdp = @ptrFromInt(@as(usize, rsdp_addr));
    if (!acpiChecksum(std.mem.asBytes(rsdp)))
        return Error.BadRsdpChecksum;

    // just to make it work on BIOS too. honestly I don't know why I don't just let go of stupid
    // BIOS
    if (rsdp.revision >= 2) {
        const xsdp: *const Xsdp = @ptrCast(rsdp);
        const xsdp_bytes = std.mem.asBytes(xsdp)[0..xsdp.length];
        if (!acpiChecksum(xsdp_bytes))
            return Error.BadXsdpChecksum;

        const xsdt: *const SdtHeader = @ptrFromInt(xsdp.xsdt_addr + mem.hhdm_offset);
        parse_tables(xsdt, u64);
    } else if (rsdp.revision == 0) {
        const rsdt: *const SdtHeader = @ptrFromInt(rsdp.rsdt_addr + mem.hhdm_offset);
        parse_tables(rsdt, u32);
    } else {
        return Error.BadRevision;
    }
}

comptime {
    std.debug.assert(@sizeOf(Rsdp) == 20);
    std.debug.assert(@bitOffsetOf(Rsdp, "signature") == 0 * 8);
    std.debug.assert(@bitOffsetOf(Rsdp, "checksum") == 8 * 8);
    std.debug.assert(@bitOffsetOf(Rsdp, "oem_id") == 9 * 8);
    std.debug.assert(@bitOffsetOf(Rsdp, "revision") == 15 * 8);
    std.debug.assert(@bitOffsetOf(Rsdp, "rsdt_addr") == 16 * 8);

    std.debug.assert(@sizeOf(Xsdp) == 36);
    std.debug.assert(@bitOffsetOf(Xsdp, "rsdp") == 0 * 8);
    std.debug.assert(@bitOffsetOf(Xsdp, "length") == 20 * 8);
    std.debug.assert(@bitOffsetOf(Xsdp, "xsdt_addr") == 24 * 8);
    std.debug.assert(@bitOffsetOf(Xsdp, "extended_checksum") == 32 * 8);
    std.debug.assert(@bitOffsetOf(Xsdp, "reserved") == 33 * 8);

    std.debug.assert(@sizeOf(SdtHeader) == 36);
    std.debug.assert(@bitOffsetOf(SdtHeader, "signature") == 0 * 8);
    std.debug.assert(@bitOffsetOf(SdtHeader, "length") == 4 * 8);
    std.debug.assert(@bitOffsetOf(SdtHeader, "revision") == 8 * 8);
    std.debug.assert(@bitOffsetOf(SdtHeader, "checksum") == 9 * 8);
    std.debug.assert(@bitOffsetOf(SdtHeader, "oem_id") == 10 * 8);
    std.debug.assert(@bitOffsetOf(SdtHeader, "oem_table_id") == 16 * 8);
    std.debug.assert(@bitOffsetOf(SdtHeader, "oem_revision") == 24 * 8);
    std.debug.assert(@bitOffsetOf(SdtHeader, "creator_id") == 28 * 8);
    std.debug.assert(@bitOffsetOf(SdtHeader, "creator_revision") == 32 * 8);

    std.debug.assert(@sizeOf(mem.PhysAddr) == @sizeOf(u64));

    // technically it's higher (guaranteed 16 on BIOS), but we can't make any assumptions...
    std.debug.assert(@alignOf(Rsdp) == 1);
    std.debug.assert(@alignOf(Xsdp) == 1);

    // sdt (and any struct using it) doesn't have any align requirements, so we assume it's 1.
    std.debug.assert(@alignOf(SdtHeader) == 1);
}
