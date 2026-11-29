const arch = @import("../x86_64/root.zig");
const serial = @import("../x86_64/serial.zig");
const paging_tests = @import("paging.zig");

pub const QemuExitCode = enum(u32) {
    success = 0x10,
    failure = 0x11,
};

pub const TestCase = struct {
    name: []const u8,
    func: *const fn () anyerror!void,
};

pub const TestSuite = struct {
    set_up_env: *const fn () void,
    tests: []const TestCase,
};

const suites = [_]*const TestSuite{
    &paging_tests.test_suite,
};

pub fn runAll() noreturn {
    var total: usize = 0;
    for (suites) |suite| {
        total += suite.tests.len;
    }

    serial.kprint("\n=== Running {d} Kernel Tests ===\n", .{total});
    for (suites) |suite| {
        suite.set_up_env();
        for (suite.tests) |t| {
            serial.kprint("[ RUN  ] {s}\n", .{t.name});
            t.func() catch |err| {
                serial.kprint("[ FAIL ] {s}: {s}\n", .{ t.name, @errorName(err) });
                exitQemu(.failure);
            };
            serial.kprint("[ PASS ] {s}\n", .{t.name});
        }
    }
    serial.kprint("=== All {d} Tests Passed ===\n\n", .{total});
    exitQemu(.success);
}

pub fn exitQemu(code: QemuExitCode) noreturn {
    asm volatile ("outl %[code], $0xf4"
        :
        : [code] "{eax}" (code),
    );
    arch.hcf();
}

pub fn expectEqual(expected: anytype, actual: anytype) !void {
    const T = @TypeOf(actual);
    const exp: T = expected;
    if (exp != actual) {
        serial.kprint("  expected {any}, got {any}\n", .{ exp, actual });
        return error.AssertionFailed;
    }
}

pub fn expectError(expected_err: anyerror, actual_union: anytype) !void {
    if (actual_union) |_| {
        serial.kprint("  expected error.{s}, but succeeded\n", .{@errorName(expected_err)});
        return error.ExpectedErrorNotReturned;
    } else |actual_err| {
        if (actual_err != expected_err) {
            serial.kprint("  expected error.{s}, got error.{s}\n", .{ @errorName(expected_err), @errorName(actual_err) });
            return error.WrongErrorReturned;
        }
    }
}
