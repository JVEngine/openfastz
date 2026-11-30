const std = @import("std");
const openfastz = @import("openfastz");
const fast = openfastz.fast;
const depth = openfastz.depth;

const usage =
    \\usage: openfastz demo
    \\       openfastz decode <file>   decode a raw FAST stream of market-depth messages
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buf);
    const w = &stdout.interface;
    defer w.flush() catch {};

    var args = init.minimal.args.iterate();
    _ = args.skip();
    const cmd = args.next() orelse {
        try w.writeAll(usage);
        std.process.exit(2);
    };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var wire: []const u8 = undefined;
    var owned: ?[]u8 = null;
    defer if (owned) |o| gpa.free(o);
    var demo_wire: std.ArrayList(u8) = .empty;
    defer demo_wire.deinit(gpa);

    if (std.mem.eql(u8, cmd, "demo")) {
        var enc = fast.Encoder.init(gpa);
        defer enc.deinit();
        const m1 = try depth.incrementalRecord(arena, "EURUSD", &.{
            .{ .new, .bid, 1, 10000, 500 },
            .{ .new, .bid, 2, 9999, 300 },
            .{ .new, .offer, 1, 10002, 400 },
        });
        const m2 = try depth.incrementalRecord(arena, "EURUSD", &.{
            .{ .new, .bid, 1, 10001, 100 },
            .{ .change, .offer, 1, 10002, 250 },
        });
        try enc.encode(&demo_wire, &depth.templates[0], m1);
        try enc.encode(&demo_wire, &depth.templates[0], m2);
        try w.print("encoded {d} bytes\n", .{demo_wire.items.len});
        wire = demo_wire.items;
    } else if (std.mem.eql(u8, cmd, "decode")) {
        const path = args.next() orelse {
            try w.writeAll(usage);
            std.process.exit(2);
        };
        owned = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024 * 1024));
        wire = owned.?;
    } else {
        try w.writeAll(usage);
        std.process.exit(2);
    }

    var dec = fast.Decoder.init(gpa, &depth.templates);
    defer dec.deinit();
    var market = depth.Market.init(gpa);
    defer market.deinit();

    var pos: usize = 0;
    var count: usize = 0;
    while (pos < wire.len) {
        const d = try dec.decode(arena, wire[pos..]);
        pos += d.len;
        count += 1;
        try market.applyDecoded(d);
    }
    try w.print("{d} messages\n", .{count});

    for (market.books.keys(), market.books.values()) |sym, b| {
        try w.print("{s}\n  BID: ", .{sym});
        for (b.bids.items) |l| try w.print("{d}x{d} ", .{ l.price, l.size });
        try w.writeAll("\n  ASK: ");
        for (b.offers.items) |l| try w.print("{d}x{d} ", .{ l.price, l.size });
        try w.writeByte('\n');
    }
}
