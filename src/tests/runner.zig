const std = @import("std");
const arch = @import("kernel").arch;
const paging_tests = @import("paging.zig");
const page_allocator_tests = @import("page_allocator.zig");

pub const QemuExitCode = enum(u32) {
    success = 0x10,
    failure = 0x11,
};

pub const TestCase = struct {
    name: []const u8,
    func: *const fn () anyerror!void,
};

pub const TestSuite = struct {
    setUpEnv: *const fn () void,
    tests: []const TestCase,
};

const suites = [_]*const TestSuite{
    &paging_tests.test_suite,
    &page_allocator_tests.test_suite,
};

pub fn runAll() noreturn {
    var total: usize = 0;
    for (suites) |suite| {
        total += suite.tests.len;
    }

    std.log.info("=== Running {d} Kernel Tests ===", .{total});
    for (suites) |suite| {
        suite.setUpEnv();
        for (suite.tests) |t| {
            std.log.info("[ RUN  ] {s}", .{t.name});
            t.func() catch |err| {
                std.log.err("[ FAIL ] {s}: {s}", .{ t.name, @errorName(err) });
                exitQemu(.failure);
            };
            std.log.info("[ PASS ] {s}", .{t.name});
        }
    }
    std.log.info("=== All {d} Tests Passed ===\n", .{total});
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
    const ActualType = @TypeOf(actual);
    const exp: ActualType = expected;
    if (exp != actual) {
        std.log.err("  expected {any}, got {any}", .{ exp, actual });
        return error.AssertionFailed;
    }
}

pub fn expectError(expected_err: anyerror, actual_union: anytype) !void {
    if (actual_union) |_| {
        std.log.err("  expected error.{s}, but succeeded", .{@errorName(expected_err)});
        return error.ExpectedErrorNotReturned;
    } else |actual_err| {
        if (actual_err != expected_err) {
            std.log.err("  expected error.{s}, got error.{s}", .{ @errorName(expected_err), @errorName(actual_err) });
            return error.WrongErrorReturned;
        }
    }
}
