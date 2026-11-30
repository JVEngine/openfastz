const std = @import("std");
const openfastz = @import("openfastz");
const fast = openfastz.fast;
const depth = openfastz.depth;

const usage =
    \\usage: openfastz demo
    \\       openfastz decode <file>   decode a raw FAST stream of market-depth messages
    \\       openfastz dump <templates.xml> <file> [template-id]   decode a raw FAST stream with XML templates, print messages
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

    if (std.mem.eql(u8, cmd, "dump")) {
        const tpath = args.next() orelse {
            try w.writeAll(usage);
            std.process.exit(2);
        };
        const dpath = args.next() orelse {
            try w.writeAll(usage);
            std.process.exit(2);
        };
        const prime: ?u64 = if (args.next()) |t| try std.fmt.parseInt(u64, t, 10) else null;
        const xml = try std.Io.Dir.cwd().readFileAlloc(io, tpath, gpa, .limited(16 * 1024 * 1024));
        defer gpa.free(xml);
        const data = try std.Io.Dir.cwd().readFileAlloc(io, dpath, gpa, .limited(256 * 1024 * 1024));
        defer gpa.free(data);
        const tmpls = try openfastz.xml_templates.load(arena, xml);
        var dec = fast.Decoder.init(gpa, tmpls);
        defer dec.deinit();
        dec.lenient = true;
        if (prime) |id| try dec.primeTemplateId(id);
        var msg_arena = std.heap.ArenaAllocator.init(gpa);
        defer msg_arena.deinit();
        var pos: usize = 0;
        var n: usize = 0;
        var bad: usize = 0;
        var skipped: usize = 0;
        while (pos < data.len) {
            _ = msg_arena.reset(.retain_capacity);
            const d = dec.decode(msg_arena.allocator(), data[pos..]) catch |e| {
                // Messages are unframed, so probe forward byte by byte until one decodes.
                try w.print("error at byte {d}: {s}; resyncing\n", .{ pos, @errorName(e) });
                bad += 1;
                pos += 1;
                skipped += 1;
                continue;
            };
            pos += d.len;
            n += 1;
            try w.print("#{d} ", .{n});
            try printRecord(w, d.template.name, d.template.fields, d.record);
            try w.writeByte('\n');
        }
        try w.print("{d} messages, {d} bytes decoded, {d} errors, {d} bytes skipped\n", .{ n, pos - skipped, bad, skipped });
        return;
    }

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
    var errors: usize = 0;
    while (pos < wire.len) {
        const d = dec.decode(arena, wire[pos..]) catch |e| {
            try w.print("error at byte {d}: {s}; resyncing\n", .{ pos, @errorName(e) });
            errors += 1;
            pos += 1;
            continue;
        };
        market.applyDecoded(d) catch |e| {
            try w.print("error at byte {d}: {s}; message skipped\n", .{ pos, @errorName(e) });
            errors += 1;
        };
        pos += d.len;
        count += 1;
    }
    try w.print("{d} messages, {d} errors\n", .{ count, errors });

    for (market.books.keys(), market.books.values()) |sym, b| {
        try w.print("{s}\n  BID: ", .{sym});
        for (b.bids.items) |l| try w.print("{d}x{d} ", .{ l.price, l.size });
        try w.writeAll("\n  ASK: ");
        for (b.offers.items) |l| try w.print("{d}x{d} ", .{ l.price, l.size });
        try w.writeByte('\n');
    }
}

fn printRecord(w: *std.Io.Writer, name: []const u8, fields: []const fast.Field, rec: fast.Record) std.Io.Writer.Error!void {
    try w.print("{s}{{", .{name});
    var first = true;
    for (fields, rec.values) |f, v| {
        const val = v orelse continue;
        if (!first) try w.writeAll(", ");
        first = false;
        try w.print("{s}=", .{f.name});
        try printValue(w, f, val);
    }
    try w.writeByte('}');
}

fn printValue(w: *std.Io.Writer, f: fast.Field, v: fast.Value) std.Io.Writer.Error!void {
    switch (v) {
        .uint => |x| try w.print("{d}", .{x}),
        .int => |x| try w.print("{d}", .{x}),
        .str => |x| try w.print("\"{s}\"", .{x}),
        .dec => |x| try w.print("{d}e{d}", .{ x.mantissa, x.exponent }),
        .bytes => |x| try w.print("0x{x}", .{x}),
        .seq => |recs| {
            try w.writeByte('[');
            for (recs, 0..) |r, i| {
                if (i != 0) try w.writeAll(", ");
                try printRecord(w, "", f.fields, r);
            }
            try w.writeByte(']');
        },
        .group => |g| try printRecord(w, "", if (f.ref) |t| t.fields else f.fields, g),
        .dyn => |d| try printRecord(w, d.template.name, d.template.fields, d.record),
    }
}
