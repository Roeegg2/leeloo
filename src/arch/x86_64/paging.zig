const std = @import("std");
const mem = @import("kernel").mem;

pub const Error = error{
    NotAligned,
    AlreadyMapped,
    AlreadyUnmapped,
    WrongSizeOfMapping,
    OutOfMemory,
};

pub const PageSize = enum(u64) {
    base = 0x1000,
    huge = 0x20_0000,
    gigantic = 0x4000_0000,

    fn finalLevel(self: PageSize) u8 {
        return switch (self) {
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

fn walkPageTable(addr: mem.VirtAddr, size: PageSize) Error!*Entry {
    var table = getPml4();
    var level: usize = 4;
    while (level > size.finalLevel()) : (level -= 1) {
        const index = getIndexOfLevel(addr, level);
        const entry = &table[index];
        if (!entry.present)
            return Error.AlreadyUnmapped;
        // when a page is marked as `huge`, it means it's the last page. but if we're still in the
        // the loop, it means we have yet to reach what SHOULD'VE been the last level...
        if (entry.huge)
            return Error.WrongSizeOfMapping;

        table = @ptrFromInt(entry.getAddr() + mem.hhdm_offset);
    }

    return &table[getIndexOfLevel(addr, level)];
}

fn trudgePageTable(addr: mem.VirtAddr, size: PageSize) Error!*Entry {
    var table = getPml4();
    var level: usize = 4;
    while (level > size.finalLevel()) : (level -= 1) {
        const index = getIndexOfLevel(addr, level);
        const entry = &table[index];
        if (!entry.present) {
            const table_addr = createTable() catch return Error.OutOfMemory;
            entry.* = Entry.init(table_addr, .{
                .writable = true,
                .no_execute = false,
            });
        }
        // when a page is marked as `huge`, it means it's the last page. but if we're still in the
        // the loop, it means we have yet to reach what SHOULD'VE been the last level...
        if (entry.huge)
            return Error.WrongSizeOfMapping;

        table = @ptrFromInt(entry.getAddr() + mem.hhdm_offset);
    }

    return &table[getIndexOfLevel(addr, level)];
}

fn createTable() !mem.PhysAddr {
    const addr = try mem.pmm.allocator.alloc(1);
    const table: *Table = @ptrFromInt(addr + mem.hhdm_offset);
    @memset(table, Entry{});

    return addr;
}

pub fn map(virt_addr: mem.VirtAddr, phys_addr: mem.PhysAddr, size: PageSize, flags: Flags) Error!void {
    if (!std.mem.isAligned(virt_addr, @backingInt(size)) or !std.mem.isAligned(phys_addr, @backingInt(size)))
        return Error.NotAligned;

    const entry = try trudgePageTable(virt_addr, size);
    // to prevent double map
    if (entry.present)
        return Error.AlreadyMapped;

    entry.* = Entry.init(phys_addr, flags);
    if (size != .base)
        entry.huge = true;
}

fn getEntry(virt_addr: mem.VirtAddr, size: PageSize) Error!*Entry {
    if (!std.mem.isAligned(virt_addr, @backingInt(size)))
        return Error.NotAligned;

    const entry = try walkPageTable(virt_addr, size);
    // to prevent double free
    if (!entry.present)
        return Error.AlreadyUnmapped;
    // making sure `size` and huge bit are in congruous (`walkPageTable doesn't check the returned
    // entry!!!)
    if ((size != .base) != entry.huge)
        return Error.WrongSizeOfMapping;

    return entry;
}

pub fn unmap(virt_addr: mem.VirtAddr, size: PageSize) Error!mem.PhysAddr {
    const entry = try getEntry(virt_addr, size);
    const ret_addr = entry.getAddr();

    // NOTE technically we can just .present = false, but this is prone to leaks and stuff so
    // clearing everything is perhaps safer
    entry.* = .{};

    // tell the CPU to refresh the TLB entry
    invlpg(virt_addr);
    // TODO free the whole table if needed??

    return ret_addr;
}

pub fn translate(virt_addr: mem.VirtAddr, size: PageSize) Error!mem.PhysAddr {
    const entry = try getEntry(virt_addr, size);
    return entry.getAddr();
}

fn getPml4() *Table {
    const cr3_raw = asm volatile ("mov %%cr3, %[ret]"
        : [ret] "=r" (-> u64),
    );
    // NOTE technically CR3 doesn't follow the `Entry` format, but it the address fields fit so it's
    // just safer to cast and use that way
    const entry: Entry = @bitCast(cr3_raw);
    return @ptrFromInt(entry.getAddr() + mem.hhdm_offset);
}

fn loadPml4(addr: mem.PhysAddr) void {
    asm volatile ("mov %[pml4], %%cr3"
        :
        : [pml4] "r" (addr),
        : .{ .memory = true });
}

fn invlpg(addr: mem.VirtAddr) void {
    asm volatile ("invlpg (%[addr])"
        :
        : [addr] "r" (addr),
        : .{ .memory = true });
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

pub fn initFromLimine() void {
    // NOTE Limine should've already set EFER.NXE bit for us, so no need to do it ourselves
    // NOTE I haven't checked whether Limine enables CR4.PGE and whether it zeroes out the entries
    // instead just ignoring the flags it doesn't care about. but tbh either way I don't care if
    // some of the pages are global right now. either way I'm setting it up because why not :)
    enablePge();

    const new_pml4_phys = createTable() catch @panic("can't allocate memory for the initial PML4");
    const new_pml4: *Table = @ptrFromInt(new_pml4_phys + mem.hhdm_offset);
    const old_pml4 = getPml4();

    // simply preserve the mapping Limine has set up
    for (256..512) |i| {
        new_pml4[i] = old_pml4[i];
    }

    loadPml4(new_pml4_phys);

    std.log.info("Paging initialized!", .{});
}

comptime {
    const assert = std.debug.assert;

    assert(@sizeOf(Entry) == 8);
    assert(@sizeOf(Table) == 4096);
    assert(@bitOffsetOf(Entry, "present") == 0);
    assert(@bitOffsetOf(Entry, "writable") == 1);
    assert(@bitOffsetOf(Entry, "user") == 2);
    assert(@bitOffsetOf(Entry, "huge") == 7);
    assert(@bitOffsetOf(Entry, "global") == 8);
    assert(@bitOffsetOf(Entry, "addr") == 12);
    assert(@bitOffsetOf(Entry, "no_execute") == 63);

    // test flag and addr encoding
    const max_phys: u64 = 0x000F_FFFF_FFFF_F000;
    const entry = Entry.init(max_phys, .{ .writable = true, .no_execute = true });
    const raw: u64 = @bitCast(entry);
    assert(entry.getAddr() == max_phys);
    assert(raw == (max_phys | (1 << 0) | (1 << 1) | (1 << 63)));

    // check level indexing
    const hhdm_start: u64 = 0xFFFF_8000_0000_0000;
    assert(getIndexOfLevel(hhdm_start, 4) == 256);
    assert(getIndexOfLevel(hhdm_start, 3) == 0);
    assert(getIndexOfLevel(hhdm_start, 2) == 0);
    assert(getIndexOfLevel(hhdm_start, 1) == 0);
    const last_lower_page: u64 = 0x0000_7FFF_FFFF_F000;
    assert(getIndexOfLevel(last_lower_page, 4) == 255);
    assert(getIndexOfLevel(last_lower_page, 1) == 511);

    // page size final levels (had a typo so wrote a test!)
    assert(PageSize.base.finalLevel() == 1);
    assert(PageSize.huge.finalLevel() == 2);
    assert(PageSize.gigantic.finalLevel() == 3);
}
