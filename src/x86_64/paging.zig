const std = @import("std");
const mem = @import("../mem/root.zig");
const pmm = @import("../mem/pmm.zig");
const serial = @import("serial.zig");

pub var hhdm_offset: u64 = undefined;

pub const Error = error {
    not_aligned,
    already_mapped,
    already_unmapped,
    wrong_size_of_mapping,
};

pub const PageSize = enum(u64) {
     base = 0x1000,
     huge = 0x20_0000,
     gigantic = 0x4000_0000,

     fn finalLevel(self: PageSize) u8 {
         return switch(self) {
             .base => 1,
             .huge => 2,
             .gigantic => 3,
         };
     }
};

pub const Flags = packed struct {
    writable: bool = false,
    user: bool = false,
    write_through: bool = false,
    cache_disable: bool = false,
    global: bool = false,
    no_execute: bool = false,
};

const Table = [512]Entry;

const Entry = packed struct(u64) {
    present: bool = false,
    writable: bool = false,
    user: bool = false,
    write_through: bool = false,
    cache_disable: bool = false,
    accessed: bool = false,
    dirty: bool = false,
    huge: bool = false,
    global: bool = false,
    _available1: u3 = 0,
    addr: u40 = 0,
    _available2: u11 = 0,
    no_execute: bool = false,

    const Self = @This();

    fn init(addr: mem.PhysAddr, flags: Flags) Entry {
        return .{
            .present = true,
            .writable = flags.writable,
            .user = flags.user,
            .write_through = flags.write_through,
            .cache_disable = flags.cache_disable,
            .global = flags.global,
            .no_execute = flags.no_execute,
            .addr = @truncate(addr >> 12),
        };
    }

    fn getAddr(self: Self) u64 {
        return @as(u64, self.addr) << 12;
    }

};

fn getIndexOfLevel(addr: mem.VirtAddr, level: usize) u9 {
    const shift: u6 = @intCast(12 + (level - 1) * 9);
    return @truncate(addr >> shift);
}

fn walkPageTable(addr: mem.VirtAddr, size: PageSize) !*Entry {
    var table = getPml4();
    var level: usize = 4;
    while (level > size.finalLevel()) : (level -= 1) {
        const index = getIndexOfLevel(addr, level);
        const entry = &table[index];
        if (!entry.present)
            return Error.already_unmapped;
        // when a page is marked as `huge`, it means it's the last page. but if we're still in the
        // the loop, it means we have yet to reach what SHOULD'VE been the last level...
        if (entry.huge)
            return Error.wrong_size_of_mapping;

        table = @ptrFromInt(entry.getAddr() + hhdm_offset);
    }

    return &table[getIndexOfLevel(addr, level)];
}

fn trudgePageTable(addr: mem.VirtAddr, size: PageSize) !*Entry {
    var table = getPml4();
    var level: usize = 4;
    while (level > size.finalLevel()) : (level -= 1) {
        const index = getIndexOfLevel(addr, level);
        const entry = &table[index];
        if (!entry.present) {
            const table_addr = try createTable();
            entry.* = Entry.init(table_addr, .{
                .writable = true,
                .no_execute = false,
            });
        } 
        // when a page is marked as `huge`, it means it's the last page. but if we're still in the
        // the loop, it means we have yet to reach what SHOULD'VE been the last level...
        if (entry.huge)
            return Error.wrong_size_of_mapping;

        table = @ptrFromInt(entry.getAddr() + hhdm_offset);
    }

    return &table[getIndexOfLevel(addr, level)];
}

fn createTable() !mem.PhysAddr {
    const addr = try pmm.allocator.alloc();
    const table: *Table = @ptrFromInt(addr + hhdm_offset);
    @memset(table, Entry{});

    return addr;
}

pub fn map(virt_addr: mem.VirtAddr, phys_addr: mem.PhysAddr, size: PageSize, flags: Flags) !void {
    if (!std.mem.isAligned(virt_addr, @intFromEnum(size)) or !std.mem.isAligned(phys_addr, @intFromEnum(size)))
        return Error.not_aligned;

    const entry = try trudgePageTable(virt_addr, size);
    // to prevent double map
    if (entry.present)
        return Error.already_mapped;

    entry.* = Entry.init(phys_addr, flags);
    if (size != .base)
        entry.huge = true;
}

pub fn unmap(virt_addr: mem.VirtAddr, size: PageSize) !void {
    if (!std.mem.isAligned(virt_addr, @intFromEnum(size)))
        return Error.not_aligned;

    const entry = try walkPageTable(virt_addr, size);
    // to prevent double free
    if (!entry.present)
        return Error.already_unmapped;
    // making sure `size` and huge bit are in congruous (`walkPageTable doesn't check the returned
    // entry!!!)
    if ((size != .base) != entry.huge) 
        return Error.wrong_size_of_mapping;

    // NOTE technically we can just .present = false, but this is prone to leaks and stuff so
    // clearing everything is perhaps safer
    entry.* = .{};

    // tell the CPU to refresh the TLB entry
    invlpg(virt_addr);
    // TODO free the whole table if needed??
}

fn getPml4() *Table {
    const cr3_raw = asm volatile ("mov %%cr3, %[ret]" : [ret] "=r" (-> u64));
    // NOTE technically CR3 doesn't follow the `Entry` format, but it the address fields fit so it's
    // just safer to cast and use that way
    const entry: Entry = @bitCast(cr3_raw);
    return @ptrFromInt(entry.getAddr() + hhdm_offset);
}

fn loadPml4(addr: mem.PhysAddr) void {
    asm volatile ("mov %[pml4], %%cr3"
        :
        : [pml4] "r" (addr),
        : .{ .memory = true }
    );
}

fn invlpg(addr: mem.VirtAddr) void {
    asm volatile ("invlpg (%[addr])" : : [addr] "r" (addr) : .{ .memory = true });
}

fn enablePge() void {
    var cr4 = asm volatile ("mov %%cr4, %[cr4]"
        : [cr4] "=r" (-> u64),
    );
    cr4 |= 1 << 7; // CR4.PGE
    asm volatile ("mov %[cr4], %%cr4"
        :
        : [cr4] "r" (cr4),
    );
}

pub fn initFromLimine() !void {
    // NOTE Limine should've already set EFER.NXE bit for us, so no need to do it ourselves
    // NOTE I haven't checked whether Limine enables CR4.PGE and whether it zeroes out the entries
    // instead just ignoring the flags it doesn't care about. but tbh either way I don't care if
    // some of the pages are global right now. either way I'm setting it up because why not :)
    enablePge();

    //TODO setup IA32_EFER setup for NX bit
    //TODO make sure CR4.PGE is enabled
    const new_pml4_phys = try createTable();
    const new_pml4: *Table = @ptrFromInt(new_pml4_phys + hhdm_offset);
    const old_pml4 = getPml4();

    // simply preserve the mapping Limine has set up
    for (256..512) |i| {
        new_pml4[i] = old_pml4[i];
    }

    loadPml4(new_pml4_phys);

    serial.kprint("Paging initialized!\n", .{});

    testPaging();
}

fn testPaging() void {
    const phys_addr = pmm.allocator.alloc() catch @panic("NOOOOO");
    const virt_addr = 0x0000700000000000;
    const flags = Flags {
        .writable = true,
        .user = false,
        .no_execute = false,
    };
    map(virt_addr, phys_addr, PageSize.base, flags) catch @panic("noooooo");
    const p: *u8 = @ptrFromInt(virt_addr);
    serial.kprint("ok this is p before: {}\n", .{p.*});
    p.* = 53;
    serial.kprint("ok this is p after: {}\n", .{p.*});
    unmap(virt_addr, PageSize.base) catch @panic("noOoOoO");
    serial.kprint("lets see if we segfault!\n", .{});
    p.* = 40;
}
