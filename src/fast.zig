//! FAST (FIX Adapted for STreaming, v1.1) codec: stop-bit encoding, presence
//! maps, field operators (none, constant, default, copy, increment, delta),
//! optional/nullable fields and sequences.
//!
//! Integers are carried as 64-bit values. Decimals are not modelled; prices
//! are scaled integers. Delta is supported for integer fields only.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { uint, int, ascii, sequence };
pub const Op = enum { none, constant, default, copy, increment, delta };

pub const Record = struct {
    /// One slot per template field; null means the (optional) field is absent.
    values: []?Value,
};

pub const Value = union(enum) {
    uint: u64,
    int: i64,
    str: []const u8,
    seq: []Record,

    fn eql(a: Value, b: Value) bool {
        return switch (a) {
            .uint => |x| b == .uint and b.uint == x,
            .int => |x| b == .int and b.int == x,
            .str => |x| b == .str and std.mem.eql(u8, x, b.str),
            .seq => false,
        };
    }
};

/// A field definition. For `.sequence` fields, `op`/`optional`/`initial`
/// describe the length field and `fields` describes each element.
pub const Field = struct {
    name: []const u8,
    kind: Kind,
    optional: bool = false,
    op: Op = .none,
    initial: ?Value = null,
    fields: []const Field = &.{},
};

pub const Template = struct {
    id: u64,
    name: []const u8,
    fields: []const Field,
};

pub const Error = error{
    UnexpectedEof,
    Overflow,
    InvalidString,
    MissingValue,
    UnknownTemplate,
    UnsupportedOperator,
    ValueMismatch,
    ColumnMismatch,
} || Allocator.Error;

const template_id_field: Field = .{ .name = "TemplateID", .kind = .uint, .op = .copy };

fn usesPmapBit(f: Field) bool {
    return switch (f.op) {
        .none, .delta => false,
        .constant => f.optional,
        .default, .copy, .increment => true,
    };
}

fn needsPmap(fields: []const Field) bool {
    for (fields) |f| if (usesPmapBit(f)) return true;
    return false;
}

// ---------------------------------------------------------------- dictionary

const DictState = union(enum) { undef, empty, set: Value };

/// Previous-value dictionary keyed by field identity. Templates must have
/// stable addresses (e.g. file-level constants).
const Dict = struct {
    gpa: Allocator,
    map: std.AutoHashMapUnmanaged(*const Field, DictState) = .empty,

    fn deinit(self: *Dict) void {
        var it = self.map.iterator();
        while (it.next()) |e| self.release(e.value_ptr.*);
        self.map.deinit(self.gpa);
    }

    fn release(self: *Dict, s: DictState) void {
        if (s == .set and s.set == .str) self.gpa.free(s.set.str);
    }

    fn reset(self: *Dict) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.release(e.value_ptr.*);
            e.value_ptr.* = .undef;
        }
    }

    fn get(self: *Dict, f: *const Field) DictState {
        return self.map.get(f) orelse .undef;
    }

    fn put(self: *Dict, f: *const Field, v: ?Value) Allocator.Error!void {
        var stored: DictState = .empty;
        if (v) |val| {
            stored = .{ .set = switch (val) {
                .str => |s| .{ .str = try self.gpa.dupe(u8, s) },
                else => val,
            } };
        }
        errdefer self.release(stored);
        const gop = try self.map.getOrPut(self.gpa, f);
        if (gop.found_existing) self.release(gop.value_ptr.*);
        gop.value_ptr.* = stored;
    }

    const Implied = union(enum) { must_send, value: ?Value };

    /// The value implied when the presence-map bit of a copy/increment field is clear.
    fn implied(self: *Dict, f: *const Field) Implied {
        switch (self.get(f)) {
            .undef => {
                if (f.initial) |i| return .{ .value = i };
                return if (f.optional) .{ .value = null } else .must_send;
            },
            .empty => return if (f.optional) .{ .value = null } else .must_send,
            .set => |v| {
                if (f.op == .increment) return .{ .value = switch (v) {
                    .uint => |x| .{ .uint = x +% 1 },
                    .int => |x| .{ .int = x +% 1 },
                    else => v,
                } };
                return .{ .value = v };
            },
        }
    }
};

// ------------------------------------------------------------ stop-bit I/O

fn writeUint(out: *std.ArrayList(u8), gpa: Allocator, v: u64) Allocator.Error!void {
    var groups: u8 = 1;
    var t = v >> 7;
    while (t != 0) : (t >>= 7) groups += 1;
    var i: u8 = groups;
    while (i > 0) {
        i -= 1;
        var b: u8 = @intCast((v >> @intCast(7 * i)) & 0x7f);
        if (i == 0) b |= 0x80;
        try out.append(gpa, b);
    }
}

fn writeInt(out: *std.ArrayList(u8), gpa: Allocator, v: i64) Allocator.Error!void {
    var tmp: [10]u8 = undefined;
    var n: usize = 0;
    var x = v;
    while (true) {
        const b: u8 = @intCast(x & 0x7f);
        x >>= 7;
        tmp[n] = b;
        n += 1;
        if ((x == 0 and b & 0x40 == 0) or (x == -1 and b & 0x40 != 0)) break;
    }
    tmp[0] |= 0x80;
    while (n > 0) {
        n -= 1;
        try out.append(gpa, tmp[n]);
    }
}

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn byte(self: *Reader) Error!u8 {
        if (self.pos >= self.data.len) return error.UnexpectedEof;
        defer self.pos += 1;
        return self.data[self.pos];
    }

    fn uint(self: *Reader) Error!u64 {
        var v: u64 = 0;
        while (true) {
            const b = try self.byte();
            if (v >> 57 != 0) return error.Overflow;
            v = (v << 7) | (b & 0x7f);
            if (b & 0x80 != 0) return v;
        }
    }

    fn int(self: *Reader) Error!i64 {
        const first = try self.byte();
        var v: i128 = if (first & 0x40 != 0) -1 else 0;
        var b = first;
        while (true) {
            v = (v << 7) | (b & 0x7f);
            if (v > std.math.maxInt(i64) or v < std.math.minInt(i64)) return error.Overflow;
            if (b & 0x80 != 0) return @intCast(v);
            b = try self.byte();
        }
    }

    fn pmap(self: *Reader) Error!Pmap {
        const start = self.pos;
        while ((try self.byte()) & 0x80 == 0) {}
        return .{ .bytes = self.data[start..self.pos] };
    }
};

const Pmap = struct {
    bytes: []const u8,
    bit: usize = 0,

    fn next(self: *Pmap) bool {
        const idx = self.bit / 7;
        const shift: u3 = @intCast(6 - self.bit % 7);
        self.bit += 1;
        if (idx >= self.bytes.len) return false;
        return (self.bytes[idx] >> shift) & 1 == 1;
    }
};

fn readScalar(r: *Reader, arena: Allocator, f: Field, nullable: bool) Error!?Value {
    switch (f.kind) {
        .uint => {
            const v = try r.uint();
            if (!nullable) return .{ .uint = v };
            return if (v == 0) null else .{ .uint = v - 1 };
        },
        .int => {
            const v = try r.int();
            if (!nullable) return .{ .int = v };
            if (v == 0) return null;
            return .{ .int = if (v > 0) v - 1 else v };
        },
        .ascii => {
            const start = r.pos;
            while ((try r.byte()) & 0x80 == 0) {}
            const raw = r.data[start..r.pos];
            const buf = try arena.alloc(u8, raw.len);
            for (raw, buf) |c, *o| o.* = c & 0x7f;
            const all_zero = std.mem.allEqual(u8, buf, 0);
            if (all_zero) {
                if (nullable) {
                    if (buf.len == 1) return null;
                    return .{ .str = buf[2..] };
                }
                return .{ .str = buf[1..] };
            }
            return .{ .str = buf };
        },
        .sequence => unreachable,
    }
}

fn writeScalar(out: *std.ArrayList(u8), gpa: Allocator, f: Field, nullable: bool, v: ?Value) Error!void {
    switch (f.kind) {
        .uint => {
            if (v) |val| {
                if (val != .uint) return error.ValueMismatch;
                if (!nullable) return writeUint(out, gpa, val.uint);
                if (val.uint == std.math.maxInt(u64)) return error.Overflow;
                return writeUint(out, gpa, val.uint + 1);
            }
            if (!nullable) return error.MissingValue;
            return writeUint(out, gpa, 0);
        },
        .int => {
            if (v) |val| {
                if (val != .int) return error.ValueMismatch;
                if (!nullable or val.int < 0) return writeInt(out, gpa, val.int);
                if (val.int == std.math.maxInt(i64)) return error.Overflow;
                return writeInt(out, gpa, val.int + 1);
            }
            if (!nullable) return error.MissingValue;
            return writeInt(out, gpa, 0);
        },
        .ascii => {
            if (v) |val| {
                if (val != .str) return error.ValueMismatch;
                const s = val.str;
                for (s) |c| if (c == 0 or c >= 0x80) return error.InvalidString;
                if (s.len == 0) {
                    if (nullable) try out.append(gpa, 0x00);
                    return out.append(gpa, 0x80);
                }
                try out.appendSlice(gpa, s);
                out.items[out.items.len - 1] |= 0x80;
                return;
            }
            if (!nullable) return error.MissingValue;
            return out.append(gpa, 0x80);
        },
        .sequence => unreachable,
    }
}

// ------------------------------------------------------------------ decoder

pub const Decoded = struct {
    template: *const Template,
    record: Record,
    /// Number of bytes consumed from the input.
    len: usize,
};

pub const Decoder = struct {
    dict: Dict,
    templates: []const Template,

    pub fn init(gpa: Allocator, templates: []const Template) Decoder {
        return .{ .dict = .{ .gpa = gpa }, .templates = templates };
    }

    pub fn deinit(self: *Decoder) void {
        self.dict.deinit();
    }

    /// Clear all previous values (e.g. on a stream reset).
    pub fn reset(self: *Decoder) void {
        self.dict.reset();
    }

    /// Decode one message. Result memory is allocated from `arena`.
    pub fn decode(self: *Decoder, arena: Allocator, data: []const u8) Error!Decoded {
        var r: Reader = .{ .data = data };
        var pm = try r.pmap();
        const tid = (try self.decodeScalar(&r, &pm, arena, &template_id_field)) orelse return error.MissingValue;
        const tmpl = for (self.templates) |*t| {
            if (t.id == tid.uint) break t;
        } else return error.UnknownTemplate;
        const rec = try self.decodeFields(&r, &pm, arena, tmpl.fields);
        return .{ .template = tmpl, .record = rec, .len = r.pos };
    }

    fn decodeFields(self: *Decoder, r: *Reader, pm: *Pmap, arena: Allocator, fields: []const Field) Error!Record {
        const values = try arena.alloc(?Value, fields.len);
        for (fields, values) |*f, *slot| {
            if (f.kind == .sequence) {
                const len = try self.decodeScalar(r, pm, arena, f);
                if (len) |n| {
                    const recs = try arena.alloc(Record, std.math.cast(usize, n.uint) orelse return error.Overflow);
                    for (recs) |*rec| {
                        var local: Pmap = if (needsPmap(f.fields)) try r.pmap() else .{ .bytes = &.{} };
                        rec.* = try self.decodeFields(r, &local, arena, f.fields);
                    }
                    slot.* = .{ .seq = recs };
                } else slot.* = null;
            } else slot.* = try self.decodeScalar(r, pm, arena, f);
        }
        return .{ .values = values };
    }

    fn decodeScalar(self: *Decoder, r: *Reader, pm: *Pmap, arena: Allocator, f: *const Field) Error!?Value {
        var tmp = f.*;
        if (f.kind == .sequence) tmp.kind = .uint;
        switch (f.op) {
            .none => return readScalar(r, arena, tmp, f.optional),
            .constant => {
                if (f.optional and !pm.next()) return null;
                return f.initial orelse error.MissingValue;
            },
            .default => {
                if (pm.next()) return readScalar(r, arena, tmp, f.optional);
                return f.initial;
            },
            .copy, .increment => {
                if (pm.next()) {
                    const v = try readScalar(r, arena, tmp, f.optional);
                    try self.dict.put(f, v);
                    return v;
                }
                switch (self.dict.implied(f)) {
                    .must_send => return error.MissingValue,
                    .value => |v| {
                        // Detach from the dictionary: `put` frees the previous string.
                        const out: ?Value = if (v) |x| switch (x) {
                            .str => |str| .{ .str = try arena.dupe(u8, str) },
                            else => x,
                        } else null;
                        try self.dict.put(f, out);
                        return out;
                    },
                }
            },
            .delta => {
                if (f.kind == .ascii) return error.UnsupportedOperator;
                var dtmp = tmp;
                dtmp.kind = .int;
                const d = (try readScalar(r, arena, dtmp, f.optional)) orelse return null;
                const base: i128 = switch (self.dict.get(f)) {
                    .undef => if (f.initial) |i| valueAsInt(i) else 0,
                    .empty => return error.MissingValue,
                    .set => |v| valueAsInt(v),
                };
                const sum = base + d.int;
                const out: Value = if (f.kind == .uint)
                    .{ .uint = std.math.cast(u64, sum) orelse return error.Overflow }
                else
                    .{ .int = std.math.cast(i64, sum) orelse return error.Overflow };
                try self.dict.put(f, out);
                return out;
            },
        }
    }
};

fn valueAsInt(v: Value) i128 {
    return switch (v) {
        .uint => |x| x,
        .int => |x| x,
        else => 0,
    };
}

// ------------------------------------------------------------------ encoder

pub const Encoder = struct {
    dict: Dict,
    gpa: Allocator,

    pub fn init(gpa: Allocator) Encoder {
        return .{ .dict = .{ .gpa = gpa }, .gpa = gpa };
    }

    pub fn deinit(self: *Encoder) void {
        self.dict.deinit();
    }

    pub fn reset(self: *Encoder) void {
        self.dict.reset();
    }

    /// Append one encoded message to `out`.
    pub fn encode(self: *Encoder, out: *std.ArrayList(u8), tmpl: *const Template, rec: Record) Error!void {
        if (rec.values.len != tmpl.fields.len) return error.ColumnMismatch;
        var bits: std.ArrayList(bool) = .empty;
        defer bits.deinit(self.gpa);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);

        try self.encodeScalar(&body, &bits, &template_id_field, .{ .uint = tmpl.id });
        try self.encodeFields(&body, &bits, tmpl.fields, rec);
        try self.flush(out, &bits, &body);
    }

    fn flush(self: *Encoder, out: *std.ArrayList(u8), bits: *std.ArrayList(bool), body: *std.ArrayList(u8)) Error!void {
        var n = bits.items.len;
        while (n > 0 and !bits.items[n - 1]) n -= 1;
        const nbytes = @max(1, (n + 6) / 7);
        var i: usize = 0;
        while (i < nbytes) : (i += 1) {
            var b: u8 = 0;
            var j: usize = 0;
            while (j < 7) : (j += 1) {
                const idx = i * 7 + j;
                if (idx < n and bits.items[idx]) b |= @as(u8, 0x40) >> @intCast(j);
            }
            if (i == nbytes - 1) b |= 0x80;
            try out.append(self.gpa, b);
        }
        try out.appendSlice(self.gpa, body.items);
    }

    fn encodeFields(self: *Encoder, body: *std.ArrayList(u8), bits: *std.ArrayList(bool), fields: []const Field, rec: Record) Error!void {
        if (rec.values.len != fields.len) return error.ColumnMismatch;
        for (fields, rec.values) |*f, v| {
            if (f.kind != .sequence) {
                try self.encodeScalar(body, bits, f, v);
                continue;
            }
            const len_val: ?Value = if (v) |s| blk: {
                if (s != .seq) return error.ValueMismatch;
                break :blk .{ .uint = s.seq.len };
            } else null;
            try self.encodeScalar(body, bits, f, len_val);
            if (v) |s| {
                for (s.seq) |elem| {
                    var ebits: std.ArrayList(bool) = .empty;
                    defer ebits.deinit(self.gpa);
                    var ebody: std.ArrayList(u8) = .empty;
                    defer ebody.deinit(self.gpa);
                    try self.encodeFields(&ebody, &ebits, f.fields, elem);
                    if (needsPmap(f.fields)) {
                        try self.flush(body, &ebits, &ebody);
                    } else try body.appendSlice(self.gpa, ebody.items);
                }
            }
        }
    }

    fn encodeScalar(self: *Encoder, body: *std.ArrayList(u8), bits: *std.ArrayList(bool), f: *const Field, v: ?Value) Error!void {
        const g = self.gpa;
        var tmp = f.*;
        if (f.kind == .sequence) tmp.kind = .uint;
        if (v == null and !f.optional) return error.MissingValue;
        switch (f.op) {
            .none => try writeScalar(body, g, tmp, f.optional, v),
            .constant => {
                const c = f.initial orelse return error.MissingValue;
                if (v) |val| {
                    if (!val.eql(c)) return error.ValueMismatch;
                } else if (!f.optional) return error.MissingValue;
                if (f.optional) try bits.append(g, v != null);
            },
            .default => {
                if (optEql(v, f.initial)) {
                    try bits.append(g, false);
                } else {
                    try bits.append(g, true);
                    try writeScalar(body, g, tmp, f.optional, v);
                }
            },
            .copy, .increment => {
                const same = switch (self.dict.implied(f)) {
                    .must_send => false,
                    .value => |imp| optEql(v, imp),
                };
                try bits.append(g, !same);
                if (!same) try writeScalar(body, g, tmp, f.optional, v);
                try self.dict.put(f, v);
            },
            .delta => {
                if (f.kind == .ascii) return error.UnsupportedOperator;
                const val = v orelse {
                    var t = tmp;
                    t.kind = .int;
                    return writeScalar(body, g, t, f.optional, null);
                };
                const base: i128 = switch (self.dict.get(f)) {
                    .undef => if (f.initial) |i| valueAsInt(i) else 0,
                    .empty => return error.MissingValue,
                    .set => |p| valueAsInt(p),
                };
                const d = std.math.cast(i64, valueAsInt(val) - base) orelse return error.Overflow;
                var t = tmp;
                t.kind = .int;
                try writeScalar(body, g, t, f.optional, .{ .int = d });
                try self.dict.put(f, val);
            },
        }
    }
};

fn optEql(a: ?Value, b: ?Value) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.?.eql(b.?);
}

// -------------------------------------------------------------------- tests

fn expectBytes(expected: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected, actual);
}

test "stop-bit unsigned and signed (spec examples)" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    try writeUint(&out, gpa, 942755);
    try expectBytes(&.{ 0x39, 0x45, 0xa3 }, out.items);
    out.clearRetainingCapacity();
    try writeUint(&out, gpa, 0);
    try expectBytes(&.{0x80}, out.items);
    out.clearRetainingCapacity();
    try writeInt(&out, gpa, -942755);
    try expectBytes(&.{ 0x46, 0x3a, 0xdd }, out.items);
    out.clearRetainingCapacity();
    try writeInt(&out, gpa, 8193);
    try expectBytes(&.{ 0x00, 0x40, 0x81 }, out.items);
    out.clearRetainingCapacity();
    try writeInt(&out, gpa, -64);
    try expectBytes(&.{0xc0}, out.items);

    var r: Reader = .{ .data = &.{ 0x46, 0x3a, 0xdd } };
    try std.testing.expectEqual(@as(i64, -942755), try r.int());
    r = .{ .data = &.{ 0x39, 0x45, 0xa3 } };
    try std.testing.expectEqual(@as(u64, 942755), try r.uint());
    r = .{ .data = &.{ 0x39, 0x45 } };
    try std.testing.expectError(error.UnexpectedEof, r.uint());
}

test "strings and nullables" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    const f: Field = .{ .name = "s", .kind = .ascii };
    try writeScalar(&out, gpa, f, false, .{ .str = "ABC" });
    try expectBytes(&.{ 0x41, 0x42, 0xc3 }, out.items);
    out.clearRetainingCapacity();
    try writeScalar(&out, gpa, f, true, null);
    try writeScalar(&out, gpa, f, true, .{ .str = "" });
    try expectBytes(&.{ 0x80, 0x00, 0x80 }, out.items);

    var r: Reader = .{ .data = out.items };
    try std.testing.expect((try readScalar(&r, arena, f, true)) == null);
    try std.testing.expectEqualStrings("", (try readScalar(&r, arena, f, true)).?.str);

    out.clearRetainingCapacity();
    try writeScalar(&out, gpa, .{ .name = "u", .kind = .uint }, true, .{ .uint = 0 });
    try expectBytes(&.{0x81}, out.items);
    try std.testing.expectError(error.InvalidString, writeScalar(&out, gpa, f, false, .{ .str = "a\x00" }));
}

const test_fields = [_]Field{
    .{ .name = "Sym", .kind = .ascii, .op = .copy },
    .{ .name = "Seq", .kind = .uint, .op = .increment },
    .{ .name = "Px", .kind = .int, .op = .delta },
    .{ .name = "Qty", .kind = .uint, .optional = true },
    .{ .name = "Side", .kind = .uint, .op = .default, .initial = .{ .uint = 7 } },
    .{ .name = "Ver", .kind = .uint, .op = .constant, .initial = .{ .uint = 1 } },
    .{ .name = "Legs", .kind = .sequence, .optional = true, .fields = &.{
        .{ .name = "Id", .kind = .uint, .op = .copy },
        .{ .name = "Amt", .kind = .int },
    } },
};
const test_templates = [_]Template{.{ .id = 99, .name = "T", .fields = &test_fields }};

fn testRecord(arena: Allocator, sym: []const u8, seq: u64, px: i64, qty: ?u64, legs: ?[]const [2]i64) !Record {
    const vals = try arena.alloc(?Value, 7);
    vals[0] = .{ .str = sym };
    vals[1] = .{ .uint = seq };
    vals[2] = .{ .int = px };
    vals[3] = if (qty) |q| .{ .uint = q } else null;
    vals[4] = .{ .uint = 7 };
    vals[5] = .{ .uint = 1 };
    vals[6] = null;
    if (legs) |ls| {
        const recs = try arena.alloc(Record, ls.len);
        for (ls, recs) |l, *rec| {
            const lv = try arena.alloc(?Value, 2);
            lv[0] = .{ .uint = @intCast(l[0]) };
            lv[1] = .{ .int = l[1] };
            rec.* = .{ .values = lv };
        }
        vals[6] = .{ .seq = recs };
    }
    return .{ .values = vals };
}

test "round trip with operators, optional fields and sequences" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var enc = Encoder.init(gpa);
    defer enc.deinit();
    var dec = Decoder.init(gpa, &test_templates);
    defer dec.deinit();

    const msgs = [_]Record{
        try testRecord(arena, "EURUSD", 1, 10000, 5, &.{ .{ 1, -5 }, .{ 2, 6 } }),
        try testRecord(arena, "EURUSD", 2, 10005, null, null),
        try testRecord(arena, "GBPUSD", 3, 9990, 0, &.{}),
    };

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var ends: [3]usize = undefined;
    for (msgs, &ends) |m, *e| {
        try enc.encode(&out, &test_templates[0], m);
        e.* = out.items.len;
    }
    // Second message benefits from copy/increment/delta compression.
    try std.testing.expect(ends[1] - ends[0] < ends[0]);

    var pos: usize = 0;
    for (msgs) |m| {
        const d = try dec.decode(arena, out.items[pos..]);
        pos += d.len;
        try std.testing.expectEqual(@as(u64, 99), d.template.id);
        for (m.values, d.record.values) |a, b| {
            if (a == null or b == null) {
                try std.testing.expect(a == null and b == null);
            } else if (a.? == .seq) {
                try std.testing.expectEqual(a.?.seq.len, b.?.seq.len);
                for (a.?.seq, b.?.seq) |x, y| for (x.values, y.values) |p, q| try std.testing.expect(p.?.eql(q.?));
            } else try std.testing.expect(a.?.eql(b.?));
        }
    }
    try std.testing.expectEqual(out.items.len, pos);
}

test "unknown template and truncated input" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var dec = Decoder.init(gpa, &test_templates);
    defer dec.deinit();
    // pmap 0b1100_0000 (tid bit set), tid = 5
    try std.testing.expectError(error.UnknownTemplate, dec.decode(arena_state.allocator(), &.{ 0xc0, 0x85 }));
    try std.testing.expectError(error.UnexpectedEof, dec.decode(arena_state.allocator(), &.{0xc0}));
}
