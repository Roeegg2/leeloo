const std = @import("std");
const arch = @import("kernel").arch;
const mem = @import("kernel").mem;
const acpi = @import("kernel").acpi;
const idt = @import("idt.zig");

const x2apic_msr: u32 = 0x800;

const ia32_apic_base_msr: u32 = 0x1b;

const spurious_interrupt_reg: u32 = 0xf0;
const task_priority_reg: u32 = 0x80;
const local_apic_id_reg: u32 = 0x20;
const local_apic_version_reg: u32 = 0x30;
const timer_divide_config_reg: u32 = 0x3e0;
const timer_initial_count_reg: u32 = 0x380;
const lvt_cmci_reg: u32 = 0x2f0;
const lvt_timer_reg: u32 = 0x320;
const lvt_thermal_sensor_reg: u32 = 0x330;
const lvt_perf_monitors_reg: u32 = 0x340;
const lvt_lint0_reg: u32 = 0x350;
const lvt_lint1_reg: u32 = 0x360;
const lvt_error_reg: u32 = 0x370;
const error_status_reg: u32 = 0x280;
const eoi_reg: u32 = 0xb0;

const spurious_interrupt_vector: u8 = 0xff;
const apic_error_vector: u8 = 0xfe;
const pic_master_spurious_interrupt_vector: u8 = 0xe7;
const pic_slave_spurious_interrupt_vector: u8 = 0xef;
const pic_master_vector_range_start: u8 = 0xe0;
const pic_slave_vector_range_start: u8 = 0xe8;
const apic_timer_vector: u8 = 0xf0;

const LvtRegister = packed struct(u32) {
    vector: u8 = 0,
    delivery_mode: enum(u3) {
        fixed = 0b000,
        lowest_priority = 0b001,
        smi = 0b010,
        nmi = 0b100,
        init = 0b101,
        ext_int = 0b111,
    } = .fixed,
    reserved0: u1 = 0,
    delivery_status: u1 = 0,
    polarity: enum(u1) {
        active_high = 0,
        active_low = 1,
    } = .active_high,
    remote_irr: u1 = 0,
    trigger_mode: enum(u1) {
        edge = 0,
        level = 1,
    } = .edge,
    mask: bool = false,
    timer_mode: enum(u2) {
        one_shot = 0b00,
        periodic = 0b01,
        tsc_deadline = 0b10,
    } = .one_shot,
    reserved1: u13 = 0,
};

const global_apic_enable_flag: u32 = (1 << 11);
const x2apic_enable_flag: u32 = (1 << 10);

var mode: LocalApic.Mode = undefined;

pub var local_apics: std.ArrayList(LocalApic) = .empty;

pub var ioapics: std.ArrayList(IoApic) = .empty;

const IoApic = struct {
    ioapic_id: u8,
    mmio: mem.Mmio,
    gsi_base: u32,

    const RedirectionEntry = packed struct(u64) {
        vector: u8,
        delivery_mode: enum(u3) {
            fixed = 0b000,
            lowest_priority = 0b001,
            smi = 0b010,
            nmi = 0b100,
            init = 0b101,
            ext_int = 0b111,
        } = .fixed,
        dest_mode: enum(u1) {
            physical = 0,
            logical = 1,
        } = .physical,
        // read only
        delivery_status: u1 = 0,
        polarity: enum(u1) {
            active_high = 0,
            active_low = 1,
        } = .active_high,
        // read only
        remote_irr: u1 = 0,
        trigger_mode: enum(u1) {
            edge = 0,
            level = 1,
        } = .edge,
        mask: bool = true,
        _reserved: u39 = 0,
        // local APIC ID
        destination: u8,
    };

    const Self = @This();

    fn isOverridden(n: u8, overrides: []const acpi.MadtEntryType2) bool {
        for (overrides) |override| {
            // NOTE checks both sides, since if there's an override GSI n -> IRQ m, then we ought not map both GSI n -> IRQ n, AS WELL AS GSI m -> m (which isn't marked as override!)
            if (override.irq_source == n or override.gsi == n) return true;
        }
        return false;
    }

    fn init(self: *Self, ioapic_source_overrides: []const acpi.MadtEntryType2, ioapic_nmi_source_overrides: []const acpi.MadtEntryType3) void {
        const max_index = (self.read(0x1) >> 16) & 0xff;
        std.log.debug("max redirects: {}", .{max_index});

        // mask every pin
        for (0..max_index + 1) |pin| {
            self.write(@intCast(0x10 + pin * 2), 1 << 16);
        }

        // identity map the reserved IRQs that no override touches
        for (0..16) |i| {
            const irq: u8 = @intCast(i);
            if (IoApic.isOverridden(irq, ioapic_source_overrides)) continue;
            self.setRedirectionEntry(irq, 0, max_index, 0x20 + irq, false);
        }

        // override the needed fixed IRQs
        for (ioapic_source_overrides) |override| {
            self.setRedirectionEntry(override.gsi, override.flags, max_index, 0x20 + override.irq_source, false);
        }

        // override the needed NMI IRQs
        for (ioapic_nmi_source_overrides) |override| {
            // NOTE NMI vector doesn't matter since it gets forwarded as NMI to the CPU meaning we'll run the ISR of vector 2
            self.setRedirectionEntry(override.gsi, override.flags, max_index, 0, true);
        }

        // TODO make sure the APIC ID read from the reg matches the one stored here (which is provided by MADT)
    }

    fn write(self: *Self, reg: u32, value: u32) void {
        self.mmio.write(0, reg);
        self.mmio.write(0x10, value);
    }

    fn read(self: *Self, reg: u32) u32 {
        self.mmio.write(0, reg);
        return self.mmio.read(0x10);
    }

    fn setRedirectionEntry(self: *Self, gsi: u32, flags: u16, max_redirection_index: u32, vector: u8, comptime is_nmi: bool) void {
        if (!(self.gsi_base <= gsi and gsi <= self.gsi_base + max_redirection_index))
            return;

        const pin = gsi - self.gsi_base;
        const raw: u64 = @bitCast(RedirectionEntry{
            .vector = vector,
            .delivery_mode = if (is_nmi) .nmi else .fixed,
            .polarity = if (flags & 0b11 == 0b11) .active_low else .active_high,
            .trigger_mode = if ((flags >> 2) & 0b11 == 0b11) .level else .edge,
            // mask them all by default, unmask later if wanted
            .mask = !is_nmi,
            .destination = std.math.cast(u8, getLocalApicId()) orelse @panic("APIC ID exceeds 8 bits"),
        });

        self.write(0x10 + (pin * 2) + 1, @truncate(raw >> 32));
        self.write(0x10 + (pin * 2), @truncate(raw));
    }
};

pub const LocalApic = struct {
    acpi_id: u32,
    apic_id: u32,
    flags: u32,

    const Mode = union(enum) {
        // on legacy APIC, we use MMIO
        xapic: mem.Mmio,
        // on x2APIC, we use use MSR 0x800
        x2apic,
    };
};

// TODO special ICR (interrupt command reg) read/write

fn localApicRead(offset: u32) u32 {
    return switch (mode) {
        .xapic => |mmio| mmio.read(offset),
        .x2apic => @truncate(arch.rdmsr(x2apic_msr + (offset >> 4))),
    };
}

fn localApicWrite(offset: u32, val: u32) void {
    switch (mode) {
        .xapic => |mmio| mmio.write(offset, val),
        .x2apic => {
            // NOTE need this because these MSRs aren't serializing
            // NOTE seetting .memory clobber since we don't want LLVM to reorder these
            asm volatile (
                \\mfence
                \\lfence
                ::: .{ .memory = true });
            arch.wrmsr(x2apic_msr + (offset >> 4), val);
        },
    }
}

fn setLvtMasking(offset: u32, comptime set: bool) void {
    var val: LvtRegister = @bitCast(localApicRead(offset));
    val.mask = set;
    localApicWrite(offset, @bitCast(val));
}

fn localApicInit(nmi_configs: []const acpi.MadtEntryType4) void {
    // hardware enable x2apic (bit 11, then bit 10 is strictly required!
    var val = arch.rdmsr(ia32_apic_base_msr);
    val |= global_apic_enable_flag;
    arch.wrmsr(ia32_apic_base_msr, val);
    if (mode == .x2apic) {
        val |= x2apic_enable_flag;
        arch.wrmsr(ia32_apic_base_msr, val);
    }

    // software disable the APIC in case it wasn't (just to make sure we mask the LVTs in case it was given to us active)
    localApicWrite(spurious_interrupt_reg, 0);

    // no priority whatsoever!
    localApicWrite(task_priority_reg, 0);

    // NOTE we're ndoing this before unmasking LINT and the error reg because they stay masked as long as the APIC is software disabled...
    // software enable + set the spurious interrupts vector
    localApicWrite(spurious_interrupt_reg, (1 << 8) | @as(u32, spurious_interrupt_vector));

    // NOTE we don't need to manually mask the LVT regs because they're all automatically masked when the lapic is software disabled

    configureLocalApicNmi(nmi_configs);

    // NOTE I don't think I need to write the error status reg? there can't be any stale data because we're fresh out of boot

    // unmask the error reg + set the error vector
    localApicWrite(lvt_error_reg, apic_error_vector);
}

fn getLocalApicId() u32 {
    return switch (mode) {
        .xapic => localApicRead(local_apic_id_reg) >> 24,
        .x2apic => localApicRead(local_apic_id_reg),
    };
}

fn configureLocalApicNmi(configs: []const acpi.MadtEntryType4) void {
    // get the acpi_id
    const apic_id = getLocalApicId();
    const acpi_id = for (local_apics.items) |*local_apic| {
        if (local_apic.apic_id == apic_id) break local_apic.acpi_id;
    } else @panic("can't find an entry with a valid APIC ID");

    for (configs) |config| {
        // NOTE 0xff means apply for all
        if (config.acpi_id != 0xff and config.acpi_id != acpi_id)
            continue;

        const lint_reg = switch (config.lint_num) {
            0 => lvt_lint0_reg,
            1 => lvt_lint1_reg,
            else => @panic("recieved bad/corrupted LINT number from a type 4 MADT entry"),
        };

        // set delivery mode to NMI
        var val = LvtRegister{
            .delivery_mode = .nmi,
            .mask = false,
        };
        // NOTE this bit is reserved MBZ on AMD CPUs
        if ((config.flags & 0b11) == 0b11 and arch.vendor != arch.CpuVendor.amd) {
            val.polarity = .active_low;
        }
        // LINT NMIs are always edge triggered on Intel
        if (((config.flags >> 2) & 0b11) == 0b11 and arch.vendor != arch.CpuVendor.intel) {
            val.trigger_mode = .level;
        }

        // unmask the pin
        localApicWrite(lint_reg, @bitCast(val));
    }
}

pub fn initTimer(count: u32, vector: u8) void {
    // before doing anything, sanity mask!
    setLvtMasking(lvt_timer_reg, true);
    // clear count reg
    localApicWrite(timer_initial_count_reg, 0);
    // NOTE technically we never change this so a rewrite every time we `init` is not needed, but eh what the hell
    // set the divider to just 1
    localApicWrite(timer_divide_config_reg, 0b1011);
    // unmask + set vector + timer mode as one shot
    localApicWrite(lvt_timer_reg, vector);
    localApicWrite(timer_initial_count_reg, count);
}

pub fn deinitTimer() void {
    setLvtMasking(lvt_timer_reg, true);
}

pub fn init(
    local_apic_addr: mem.PhysAddr,
    nmi_configs: []const acpi.MadtEntryType4,
    ioapic_source_overrides: []const acpi.MadtEntryType2,
    ioapic_nmi_source_overrides: []const acpi.MadtEntryType3,
) void {
    // NOTE technically this is the first thing we do on boot anyway, but we're doing it again just to be safe :)
    asm volatile ("cli" ::: .{ .memory = true });
    disablePic();

    idt.registerInterruptHandler(pic_master_spurious_interrupt_vector, spuriousInterruptHandler);
    idt.registerInterruptHandler(pic_slave_spurious_interrupt_vector, spuriousInterruptHandler);

    idt.registerInterruptHandler(spurious_interrupt_vector, spuriousInterruptHandler);
    idt.registerInterruptHandler(apic_error_vector, apicErrorInterruptHandler);
    idt.registerInterruptHandler(apic_timer_vector, timerInterruptHandler);

    // leaf 1, subleaf ignored
    const res = arch.cpuid(1, 0);
    if (res.edx & (1 << 9) == 0)
        @panic("APIC not supported!");

    const x2apic_supported = res.ecx & (1 << 21) != 0;
    if (x2apic_supported) {
        std.log.info("using APIC mode x2APIC", .{});
        mode = .x2apic;
    } else {
        std.log.info("using APIC mode xAPIC", .{});
        mode = .{ .xapic = mem.Mmio.init(local_apic_addr) catch @panic("can't map the APIC MMIO") };
    }

    // init the processor running this (ie the BSP)
    localApicInit(nmi_configs);

    for (ioapics.items) |*ioapic| {
        ioapic.init(ioapic_source_overrides, ioapic_nmi_source_overrides);
    }

    std.log.info("IO APICS and the BSP's local APIC initialized!", .{});
    asm volatile ("sti" ::: .{ .memory = true });

    initTimer(2_000_000_000, apic_timer_vector);
}

// we can't just mask the interrupts, since we may get spurious interrupt (inter alia because of
fn disablePic() void {
    // ICW1 with edge-triggered, master + slave setup + ICW4 fill follow (to setup 8086 mode)
    arch.outb(0x20, 0x11);
    arch.outb(0xa0, 0x11);
    arch.ioWait();
    // ICW2 with vector base 0xe0 so we skip the first reserved 32
    arch.outb(0x21, pic_master_vector_range_start);
    // map the slave's 8 IRQs too
    arch.outb(0xa1, pic_slave_vector_range_start);
    arch.ioWait();
    // ICW3 tell the master that IRQ 2 (bitmask) is attached to the slave
    arch.outb(0x21, 0x04);
    // tell the slave that its IRQ 2 (raw num) is attached to the master
    arch.outb(0xa1, 0x02);
    arch.ioWait();
    // ICW4 set it up as 8086 mode
    arch.outb(0x21, 0x01);
    arch.outb(0xa1, 0x01);
    arch.ioWait();
    // and now finally, mask em all
    arch.outb(0x21, 0xff);
    arch.outb(0xa1, 0xff);
}

fn timerInterruptHandler(frame: *idt.InterruptFrame) void {
    _ = frame;
    std.log.info("got apic timer interrupt!", .{});
    localApicWrite(eoi_reg, 0);
}

fn spuriousInterruptHandler(frame: *idt.InterruptFrame) void {
    // log on debug builds for fun, but otherwise just do nothing
    std.log.debug("spurious interrupt recieved. here's the frame: {any}", .{frame.*});
}

fn apicErrorInterruptHandler(frame: *idt.InterruptFrame) void {
    _ = frame;
    localApicWrite(error_status_reg, 0);
    const status = localApicRead(error_status_reg);
    std.log.err("recieved an APIC error! status: {x}", .{status});
    localApicWrite(eoi_reg, 0);
}
