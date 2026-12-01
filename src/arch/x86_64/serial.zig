const std = @import("std");

const com1: u16 = 0x3f8;

// when DLAB = 0
const interrupt_register: u16 = 1;
const line_control_register: u16 = 3;
// when DLAB = 1
const divisor_low_register: u16 = 0;
// when DLAB = 1
const divisor_high_register: u16 = 1;
const interrupt_ident_register: u16 = 2;
const modem_control_register: u16 = 4;
// when DLAB = 0
const data_register: u16 = 0;
const line_status_register: u16 = 5;

const test_magic: u8 = 0xae;

const Error = error{
    FaultyPort,
};

pub fn init() Error!void {
    // disable all inerrupts
    outb(com1 + interrupt_register, 0x00);
    // set DLAB (to set thge baud rate)
    outb(com1 + line_control_register, 0x80);
    // set divisor to 38400 baud (we don't need higher speeds right now tbh)
    outb(com1 + divisor_low_register, 0x03);
    outb(com1 + divisor_high_register, 0x00);
    // clear DLAB, set character length to 8 bits, 1 stop bit, and no parity because it's for paranoids
    outb(com1 + line_control_register, 0x03);
    outb(com1 + interrupt_ident_register, 0xc7);
    outb(com1 + modem_control_register, 0x0b);
    outb(com1 + modem_control_register, 0x1e);
    outb(com1 + data_register, test_magic);

    if (inb(com1 + data_register) != test_magic) {
        return Error.FaultyPort;
    }

    outb(com1 + modem_control_register, 0x0f);
}

const Writer = struct {
    interface: std.Io.Writer,

    pub fn init(buf: []u8) Writer {
        return .{
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buf,
            },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        if (w.end > 0) {
            print(w.buffer[0..w.end]);
            w.end = 0;
        }
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            print(slice);
            total += slice.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            print(pattern);
            total += pattern.len;
        }
        return total;
    }
};

// CONCURRENCY lock before accessing to prevent buffer corruption
pub fn printFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    var writer = Writer.init(&buf);
    writer.interface.print(fmt, args) catch unreachable;
    writer.interface.flush() catch unreachable;
}

pub fn print(str: []const u8) void {
    for (str) |c| {
        while (!isTransmitEmpty()) {}
        outb(com1 + data_register, c);
    }
}

fn isTransmitEmpty() bool {
    return (inb(com1 + line_status_register) & 0x20) != 0;
}

fn outb(port: u16, value: u8) void {
    asm volatile ("out %[value], %[port]"
        :
        : [value] "{al}" (value),
          [port] "{dx}" (port),
    );
}

fn inb(port: u16) u8 {
    return asm volatile ("in %[port], %[ret]"
        : [ret] "={al}" (-> u8),
        : [port] "{dx}" (port),
    );
}
