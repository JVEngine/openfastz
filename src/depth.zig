//! Market-depth (price-ladder) order books driven by FAST market-data messages.
//!
//! FIX tags: 279 MDUpdateAction (0 new, 1 change, 2 delete), 269 MDEntryType
//! (0 bid, 1 offer), 1023 MDPriceLevel (1-based), 270 MDEntryPx, 271 MDEntrySize.
//! Prices are scaled integers (e.g. ticks).
const std = @import("std");
const fast = @import("fast.zig");
const Allocator = std.mem.Allocator;

pub const template_incremental_id = 1;
pub const template_snapshot_id = 2;

pub const incremental_entry_fields = [_]fast.Field{
    .{ .name = "MDUpdateAction", .kind = .uint, .op = .default, .initial = .{ .uint = 0 } },
    .{ .name = "MDEntryType", .kind = .uint, .op = .copy },
    .{ .name = "MDPriceLevel", .kind = .uint, .op = .copy },
    .{ .name = "MDEntryPx", .kind = .int, .op = .delta },
    .{ .name = "MDEntrySize", .kind = .uint, .optional = true },
};

pub const snapshot_entry_fields = [_]fast.Field{
    .{ .name = "MDEntryType", .kind = .uint, .op = .copy },
    .{ .name = "MDEntryPx", .kind = .int },
    .{ .name = "MDEntrySize", .kind = .uint },
};

pub const incremental_fields = [_]fast.Field{
    .{ .name = "Symbol", .kind = .ascii, .op = .copy },
    .{ .name = "NoMDEntries", .kind = .sequence, .fields = &incremental_entry_fields },
};

pub const snapshot_fields = [_]fast.Field{
    .{ .name = "Symbol", .kind = .ascii, .op = .copy },
    .{ .name = "NoMDEntries", .kind = .sequence, .fields = &snapshot_entry_fields },
};

pub const templates = [_]fast.Template{
    .{ .id = template_incremental_id, .name = "MDIncrementalRefresh", .fields = &incremental_fields },
    .{ .id = template_snapshot_id, .name = "MDSnapshotFullRefresh", .fields = &snapshot_fields },
};

pub const Side = enum(u8) { bid = 0, offer = 1 };
pub const Action = enum(u8) { new = 0, change = 1, delete = 2 };

pub const Level = struct { price: i64, size: u64 };

pub const Error = error{ InvalidEntry, LevelOutOfRange, UnknownTemplate } || Allocator.Error;

pub const Book = struct {
    bids: std.ArrayList(Level) = .empty,
    offers: std.ArrayList(Level) = .empty,

    pub fn deinit(self: *Book, gpa: Allocator) void {
        self.bids.deinit(gpa);
        self.offers.deinit(gpa);
    }

    pub fn clear(self: *Book) void {
        self.bids.clearRetainingCapacity();
        self.offers.clearRetainingCapacity();
    }

    fn side(self: *Book, s: Side) *std.ArrayList(Level) {
        return if (s == .bid) &self.bids else &self.offers;
    }

    pub fn bestBid(self: *const Book) ?Level {
        return if (self.bids.items.len > 0) self.bids.items[0] else null;
    }

    pub fn bestOffer(self: *const Book) ?Level {
        return if (self.offers.items.len > 0) self.offers.items[0] else null;
    }

    /// Apply one entry at 1-based `level`.
    pub fn apply(self: *Book, gpa: Allocator, action: Action, s: Side, level: u64, lv: Level) Error!void {
        const list = self.side(s);
        if (level == 0 or level > list.items.len + 1) return error.LevelOutOfRange;
        const idx: usize = @intCast(level - 1);
        switch (action) {
            .new => try list.insert(gpa, idx, lv),
            .change => {
                if (idx >= list.items.len) return error.LevelOutOfRange;
                list.items[idx] = lv;
            },
            .delete => {
                if (idx >= list.items.len) return error.LevelOutOfRange;
                _ = list.orderedRemove(idx);
            },
        }
    }
};

/// Books for many instruments, fed by decoded FAST records.
pub const Market = struct {
    gpa: Allocator,
    books: std.StringArrayHashMapUnmanaged(Book) = .empty,

    pub fn init(gpa: Allocator) Market {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Market) void {
        for (self.books.keys(), self.books.values()) |k, *b| {
            self.gpa.free(k);
            b.deinit(self.gpa);
        }
        self.books.deinit(self.gpa);
    }

    pub fn book(self: *Market, symbol: []const u8) ?*Book {
        return self.books.getPtr(symbol);
    }

    fn bookFor(self: *Market, symbol: []const u8) Allocator.Error!*Book {
        if (self.books.getPtr(symbol)) |b| return b;
        const key = try self.gpa.dupe(u8, symbol);
        errdefer self.gpa.free(key);
        const gop = try self.books.getOrPut(self.gpa, key);
        gop.value_ptr.* = .{};
        return gop.value_ptr;
    }

    pub fn applyDecoded(self: *Market, d: fast.Decoded) Error!void {
        const vals = d.record.values;
        const symbol = (vals[0] orelse return error.InvalidEntry).str;
        const entries = (vals[1] orelse return error.InvalidEntry).seq;
        switch (d.template.id) {
            template_incremental_id => {
                const b = try self.bookFor(symbol);
                for (entries) |e| {
                    const v = e.values;
                    const action = std.enums.fromInt(Action, (v[0] orelse return error.InvalidEntry).uint) orelse return error.InvalidEntry;
                    const s = std.enums.fromInt(Side, (v[1] orelse return error.InvalidEntry).uint) orelse return error.InvalidEntry;
                    const level = (v[2] orelse return error.InvalidEntry).uint;
                    const px = (v[3] orelse return error.InvalidEntry).int;
                    const size: u64 = if (v[4]) |x| x.uint else 0;
                    try b.apply(self.gpa, action, s, level, .{ .price = px, .size = size });
                }
            },
            template_snapshot_id => {
                const b = try self.bookFor(symbol);
                b.clear();
                for (entries) |e| {
                    const v = e.values;
                    const s = std.enums.fromInt(Side, (v[0] orelse return error.InvalidEntry).uint) orelse return error.InvalidEntry;
                    const lv: Level = .{ .price = (v[1] orelse return error.InvalidEntry).int, .size = (v[2] orelse return error.InvalidEntry).uint };
                    try b.side(s).append(self.gpa, lv);
                }
            },
            else => return error.UnknownTemplate,
        }
    }
};

fn entry(arena: Allocator, vals: []const ?fast.Value) !fast.Record {
    return .{ .values = try arena.dupe(?fast.Value, vals) };
}

/// Build an incremental-refresh record (used by tests and the demo).
pub fn incrementalRecord(arena: Allocator, symbol: []const u8, entries: []const struct { Action, Side, u64, i64, ?u64 }) !fast.Record {
    const recs = try arena.alloc(fast.Record, entries.len);
    for (entries, recs) |e, *r| r.* = try entry(arena, &.{
        .{ .uint = @backingInt(e[0]) },
        .{ .uint = @backingInt(e[1]) },
        .{ .uint = e[2] },
        .{ .int = e[3] },
        if (e[4]) |q| .{ .uint = q } else null,
    });
    return entry(arena, &.{ .{ .str = symbol }, .{ .seq = recs } });
}

test "incremental feed over FAST builds and updates a book" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var enc = fast.Encoder.init(gpa);
    defer enc.deinit();
    var dec = fast.Decoder.init(gpa, &templates);
    defer dec.deinit();
    var market = Market.init(gpa);
    defer market.deinit();

    const m1 = try incrementalRecord(arena, "EURUSD", &.{
        .{ .new, .bid, 1, 10000, 500 },
        .{ .new, .bid, 2, 9999, 300 },
        .{ .new, .offer, 1, 10002, 400 },
    });
    const m2 = try incrementalRecord(arena, "EURUSD", &.{
        .{ .change, .bid, 1, 10000, 650 },
        .{ .new, .bid, 1, 10001, 100 },
        .{ .delete, .offer, 1, 10002, null },
    });

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    try enc.encode(&wire, &templates[0], m1);
    try enc.encode(&wire, &templates[0], m2);

    var pos: usize = 0;
    while (pos < wire.items.len) {
        const d = try dec.decode(arena, wire.items[pos..]);
        pos += d.len;
        try market.applyDecoded(d);
    }

    const b = market.book("EURUSD").?;
    try std.testing.expectEqual(@as(usize, 3), b.bids.items.len);
    try std.testing.expectEqual(Level{ .price = 10001, .size = 100 }, b.bestBid().?);
    try std.testing.expectEqual(Level{ .price = 10000, .size = 650 }, b.bids.items[1]);
    try std.testing.expect(b.bestOffer() == null);
}

test "snapshot replaces book; bad level rejected" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var market = Market.init(gpa);
    defer market.deinit();
    const snap = try entry(arena, &.{ .{ .str = "X" }, .{ .seq = try arena.dupe(fast.Record, &.{
        try entry(arena, &.{ .{ .uint = 0 }, .{ .int = 5 }, .{ .uint = 1 } }),
        try entry(arena, &.{ .{ .uint = 1 }, .{ .int = 6 }, .{ .uint = 2 } }),
    }) } });
    try market.applyDecoded(.{ .template = &templates[1], .record = snap, .len = 0 });
    const b = market.book("X").?;
    try std.testing.expectEqual(@as(u64, 2), b.bestOffer().?.size);

    const bad = try incrementalRecord(arena, "X", &.{.{ .new, .bid, 5, 1, 1 }});
    try std.testing.expectError(error.LevelOutOfRange, market.applyDecoded(.{ .template = &templates[0], .record = bad, .len = 0 }));
}
