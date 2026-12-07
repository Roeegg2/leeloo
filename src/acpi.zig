const mem = @import("mem.zig");
const std = @import("std");
const apic = @import("arch/x86_64/apic.zig");

const Error = error{
    BadXsdpChecksum,
    BadRsdpChecksum,
    BadXsdtRsdtChecksum,
    BadMadtChecksum,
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

const MadtEntryHeader = extern struct {
    type: u8 align(1),
    record_length: u8 align(1),
};

const MadtEntryType0 = extern struct {
    header: MadtEntryHeader align(1),
    acpi_id: u8 align(1),
    apic_id: u8 align(1),
    flags: u32 align(1),
};

const MadtEntryType1 = extern struct {
    header: MadtEntryHeader align(1),
    ioapic_id: u8 align(1),
    reserved: u8 align(1),
    ioapic_addr: u32 align(1),
    gsi_base: u32 align(1),
};

pub const MadtEntryType2 = extern struct {
    header: MadtEntryHeader align(1),
    bus_source: u8 align(1),
    irq_source: u8 align(1),
    gsi: u32 align(1),
    flags: u16 align(1),
};

pub const MadtEntryType3 = extern struct {
    header: MadtEntryHeader align(1),
    flags: u16 align(1),
    gsi: u32 align(1),
};

pub const MadtEntryType4 = extern struct {
    header: MadtEntryHeader align(1),
    // 0xff means all processors
    acpi_id: u8 align(1),
    flags: u16 align(1),
    // only 0 or 1
    lint_num: u8 align(1),
};

const MadtEntryType5 = extern struct {
    header: MadtEntryHeader align(1),
    reserved: u16 align(1),
    local_apic_addr: u64 align(1),
};

const MadtEntryType9 = extern struct {
    header: MadtEntryHeader align(1),
    reserved: u16 align(1),
    x2apic_id: u32 align(1),
    flags: u32 align(1),
    acpi_id: u32 align(1),
};

const Madt = extern struct {
    header: SdtHeader,
    local_apic_addr: u32 align(1),
    flags: u32 align(1),

    const Self = @This();

    fn parse(self: *const Self, allocator: std.mem.Allocator) !void {
        // calculate checksum before we continue
        const raw: [*]const u8 = @ptrCast(self);
        const bytes = raw[0..self.header.length];
        if (!acpiChecksum(bytes))
            return Error.BadMadtChecksum;

        // the stuff to push over to the APIC init function
        var local_apic_addr: mem.PhysAddr = self.local_apic_addr;

        var nmi_configs: std.ArrayList(MadtEntryType4) = .empty;
        defer nmi_configs.deinit(allocator);

        var ioapic_source_overrides: std.ArrayList(MadtEntryType2) = .empty;
        defer ioapic_source_overrides.deinit(allocator);

        var ioapic_nmi_source_overrides: std.ArrayList(MadtEntryType3) = .empty;
        defer ioapic_nmi_source_overrides.deinit(allocator);

        // parse and handle each of the entries
        var offset: usize = @sizeOf(Self);
        while (offset < self.header.length) {
            const header: *const MadtEntryHeader = @ptrCast(raw + offset);
            switch (header.type) {
                5 => {
                    const entry: *const MadtEntryType5 = @ptrCast(header);
                    local_apic_addr = entry.local_apic_addr;
                },
                0 => {
                    const entry: *const MadtEntryType0 = @ptrCast(header);
                    try apic.local_apics.append(allocator, .{
                        .acpi_id = entry.acpi_id,
                        .apic_id = entry.apic_id,
                        .flags = entry.flags,
                    });
                },
                1 => {
                    const entry: *const MadtEntryType1 = @ptrCast(header);
                    try apic.ioapics.append(allocator, .{
                        .ioapic_id = entry.ioapic_id,
                        .mmio = try mem.Mmio.init(entry.ioapic_addr),
                        .gsi_base = entry.gsi_base,
                    });
                },
                2 => {
                    const entry: *const MadtEntryType2 = @ptrCast(header);
                    try ioapic_source_overrides.append(allocator, entry.*);
                },
                3 => {
                    const entry: *const MadtEntryType3 = @ptrCast(header);
                    try ioapic_nmi_source_overrides.append(allocator, entry.*);
                },
                4 => {
                    const entry: *const MadtEntryType4 = @ptrCast(header);
                    try nmi_configs.append(allocator, entry.*);
                },
                9 => {
                    const entry: *const MadtEntryType9 = @ptrCast(header);
                    try apic.local_apics.append(allocator, .{
                        .acpi_id = entry.acpi_id,
                        .apic_id = entry.x2apic_id,
                        .flags = entry.flags,
                    });
                },
                else => std.log.err("unrecognized ACPI entry. this probably points to some internal error...", .{}),
            }

            offset += header.record_length;
        }

        apic.init(local_apic_addr, nmi_configs.items, ioapic_source_overrides.items, ioapic_nmi_source_overrides.items);
    }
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
    fn entries(self: *const Self, comptime AddrType: type) []align(1) const AddrType {
        const base = @intFromPtr(self) + @sizeOf(SdtHeader);
        const count = (self.length - @sizeOf(SdtHeader)) / @sizeOf(AddrType);

        const ptr: [*]align(1) const AddrType = @ptrFromInt(base);
        return ptr[0..count];
    }

    fn parseTables(self: *const Self, allocator: std.mem.Allocator, comptime AddrType: type) !void {
        // calculate checksum before we continue
        const raw: [*]const u8 = @ptrCast(self);
        const bytes = raw[0..self.length];
        if (!acpiChecksum(bytes))
            return Error.BadXsdtRsdtChecksum;

        for (self.entries(AddrType)) |entry_phys_addr| {
            const entry: *const Self = @ptrFromInt(entry_phys_addr + mem.hhdm_offset);

            if (std.mem.eql(u8, "APIC", &entry.signature)) {
                std.log.info("parsing MADT", .{});
                const madt: *const Madt = @fieldParentPtr("header", entry);

                madt.parse(allocator) catch @panic("MADT table parsing failed");
            } else {
                std.log.info("unhandled table with signature: {s}", .{entry.signature});
            }
        }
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

pub fn init(rsdp_addr: mem.VirtAddr, allocator: std.mem.Allocator) Error!void {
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
        try xsdt.parseTables(allocator, u64);
    } else if (rsdp.revision == 0) {
        const rsdt: *const SdtHeader = @ptrFromInt(rsdp.rsdt_addr + mem.hhdm_offset);
        try rsdt.parseTables(allocator, u32);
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

    std.debug.assert(@sizeOf(MadtEntryHeader) == 2);
    std.debug.assert(@bitOffsetOf(MadtEntryHeader, "type") == 0);
    std.debug.assert(@bitOffsetOf(MadtEntryHeader, "record_length") == 8);

    std.debug.assert(@sizeOf(MadtEntryType0) == 8);
    std.debug.assert(@bitOffsetOf(MadtEntryType0, "header") == 0);
    std.debug.assert(@bitOffsetOf(MadtEntryType0, "acpi_id") == 16);
    std.debug.assert(@bitOffsetOf(MadtEntryType0, "apic_id") == 24);
    std.debug.assert(@bitOffsetOf(MadtEntryType0, "flags") == 32);

    std.debug.assert(@sizeOf(MadtEntryType1) == 12);
    std.debug.assert(@bitOffsetOf(MadtEntryType1, "header") == 0);
    std.debug.assert(@bitOffsetOf(MadtEntryType1, "ioapic_id") == 16);
    std.debug.assert(@bitOffsetOf(MadtEntryType1, "reserved") == 24);
    std.debug.assert(@bitOffsetOf(MadtEntryType1, "ioapic_addr") == 32);
    std.debug.assert(@bitOffsetOf(MadtEntryType1, "gsi_base") == 64);

    std.debug.assert(@sizeOf(MadtEntryType2) == 10);
    std.debug.assert(@bitOffsetOf(MadtEntryType2, "header") == 0);
    std.debug.assert(@bitOffsetOf(MadtEntryType2, "bus_source") == 16);
    std.debug.assert(@bitOffsetOf(MadtEntryType2, "irq_source") == 24);
    std.debug.assert(@bitOffsetOf(MadtEntryType2, "gsi") == 32);
    std.debug.assert(@bitOffsetOf(MadtEntryType2, "flags") == 64);

    std.debug.assert(@sizeOf(MadtEntryType3) == 8);
    std.debug.assert(@bitOffsetOf(MadtEntryType3, "header") == 0);
    std.debug.assert(@bitOffsetOf(MadtEntryType3, "flags") == 16);
    std.debug.assert(@bitOffsetOf(MadtEntryType3, "gsi") == 32);

    std.debug.assert(@sizeOf(MadtEntryType4) == 6);
    std.debug.assert(@bitOffsetOf(MadtEntryType4, "header") == 0);
    std.debug.assert(@bitOffsetOf(MadtEntryType4, "acpi_id") == 16);
    std.debug.assert(@bitOffsetOf(MadtEntryType4, "flags") == 24);
    std.debug.assert(@bitOffsetOf(MadtEntryType4, "lint_num") == 40);

    std.debug.assert(@sizeOf(MadtEntryType5) == 12);
    std.debug.assert(@bitOffsetOf(MadtEntryType5, "header") == 0);
    std.debug.assert(@bitOffsetOf(MadtEntryType5, "reserved") == 16);
    std.debug.assert(@bitOffsetOf(MadtEntryType5, "local_apic_addr") == 32);

    std.debug.assert(@sizeOf(MadtEntryType9) == 16);
    std.debug.assert(@bitOffsetOf(MadtEntryType9, "header") == 0);
    std.debug.assert(@bitOffsetOf(MadtEntryType9, "reserved") == 16);
    std.debug.assert(@bitOffsetOf(MadtEntryType9, "x2apic_id") == 32);
    std.debug.assert(@bitOffsetOf(MadtEntryType9, "flags") == 64);
    std.debug.assert(@bitOffsetOf(MadtEntryType9, "acpi_id") == 96);

    std.debug.assert(@sizeOf(Madt) == 44);
    std.debug.assert(@bitOffsetOf(Madt, "header") == 0);
    std.debug.assert(@bitOffsetOf(Madt, "local_apic_addr") == 36 * 8);
    std.debug.assert(@bitOffsetOf(Madt, "flags") == 40 * 8);

    std.debug.assert(@sizeOf(mem.PhysAddr) == @sizeOf(u64));

    // technically it's higher (guaranteed 16 on BIOS), but we can't make any assumptions...
    std.debug.assert(@alignOf(Rsdp) == 1);
    std.debug.assert(@alignOf(Xsdp) == 1);

    // sdt (and any struct using it) doesn't have any align requirements, so we assume it's 1.
    std.debug.assert(@alignOf(SdtHeader) == 1);
    std.debug.assert(@alignOf(Madt) == 1);
    std.debug.assert(@alignOf(MadtEntryHeader) == 1);
    std.debug.assert(@alignOf(MadtEntryType0) == 1);
    std.debug.assert(@alignOf(MadtEntryType1) == 1);
    std.debug.assert(@alignOf(MadtEntryType2) == 1);
    std.debug.assert(@alignOf(MadtEntryType3) == 1);
    std.debug.assert(@alignOf(MadtEntryType4) == 1);
    std.debug.assert(@alignOf(MadtEntryType5) == 1);
    std.debug.assert(@alignOf(MadtEntryType9) == 1);
}
