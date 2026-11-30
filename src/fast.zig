//! FAST (FIX Adapted for STreaming, v1.1) codec: stop-bit encoding, presence
//! maps, field operators (none, constant, default, copy, increment, delta),
//! optional/nullable fields, sequences, decimals and byte vectors.
//!
//! Groups and static/dynamic template references nest records.
//! Delta applies to integers and ASCII strings; tail to ASCII strings.
//! Unicode strings are length-prefixed UTF-8 (`Value.str`). Integers are carried
//! as 64-bit values; `Field.bits` = 32 adds a range check. Decimals are an exponent/mantissa
//! pair.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { uint, int, ascii, decimal, bytes, unicode, sequence, group, templateRef };
/// Previous-value dictionary scope. `.field` (default) gives each field
/// definition its own entry; `.template` and `.global` share entries between
/// fields of the same name within a template or across all templates.
/// `.named` shares entries between fields of the same name in the dictionary
/// called `Field.dict_name`.
pub const Scope = enum { field, template, global, named };
pub const Op = enum { none, constant, default, copy, increment, delta, tail };

pub const Record = struct {
    /// One slot per template field; null means the (optional) field is absent.
    values: []?Value,
};

pub const Decimal = struct {
    exponent: i32,
    mantissa: i64,
};

pub const Dynamic = struct {
    template: *const Template,
    record: Record,
};

pub const Value = union(enum) {
    uint: u64,
    int: i64,
    str: []const u8,
    dec: Decimal,
    bytes: []const u8,
    seq: []Record,
    /// Value of a group or static template reference.
    group: Record,
    /// Value of a dynamic template reference (template chosen per message).
    dyn: Dynamic,

    fn eql(a: Value, b: Value) bool {
        return switch (a) {
            .uint => |x| b == .uint and b.uint == x,
            .int => |x| b == .int and b.int == x,
            .str => |x| b == .str and std.mem.eql(u8, x, b.str),
            .dec => |x| b == .dec and b.dec.exponent == x.exponent and b.dec.mantissa == x.mantissa,
            .bytes => |x| b == .bytes and std.mem.eql(u8, x, b.bytes),
            .seq, .group, .dyn => false,
        };
    }

    /// The heap-owned payload of string-like values, if any.
    fn payload(self: Value) ?[]const u8 {
        return switch (self) {
            .str => |s| s,
            .bytes => |s| s,
            else => null,
        };
    }

    fn withPayload(self: Value, p: []const u8) Value {
        return switch (self) {
            .str => .{ .str = p },
            .bytes => .{ .bytes = p },
            else => self,
        };
    }
};

/// A field definition. For `.sequence` fields, `op`/`optional`/`initial`
/// describe the length field and `fields` describes each element. A `.group`
/// uses `fields` and `optional`; a `.templateRef` inlines `ref`'s fields into
/// the enclosing presence map. A `.templateRef` with `ref == null` is dynamic:
/// the template id is carried in the stream.
pub const Field = struct {
    name: []const u8,
    kind: Kind,
    optional: bool = false,
    op: Op = .none,
    initial: ?Value = null,
    fields: []const Field = &.{},
    ref: ?*const Template = null,
    /// Integer width, 32 or 64; values outside the range are rejected.
    bits: u7 = 64,
    dictionary: Scope = .field,
    dict_name: []const u8 = "",
    /// Dictionary key for shared scopes; defaults to `name`.
    key: []const u8 = "",

    fn dictKey(self: Field) []const u8 {
        return if (self.key.len > 0) self.key else self.name;
    }
};

/// Template id used for templates that carry none (only reachable by reference).
pub const no_template_id = std.math.maxInt(u64);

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
    OutOfRange,
    InvalidUtf8,
} || Allocator.Error;

const template_id_field: Field = .{ .name = "TemplateID", .kind = .uint, .op = .copy };

fn usesPmapBit(f: Field) bool {
    return switch (f.op) {
        .none, .delta => false,
        .constant => f.optional,
        .default, .copy, .increment, .tail => true,
    };
}

fn needsPmap(fields: []const Field) bool {
    for (fields) |f| switch (f.kind) {
        .group => if (f.optional) return true,
        .templateRef => if (f.ref) |t| {
            if (needsPmap(t.fields)) return true;
        } else return true,
        else => if (usesPmapBit(f)) return true,
    };
    return false;
}

// ---------------------------------------------------------------- dictionary

const DictState = union(enum) { undef, empty, set: Value };

/// Previous-value dictionary keyed by field identity. Templates must have
/// stable addresses (e.g. file-level constants).
const DictKey = struct {
    owner: usize,
    dict: []const u8 = "",
    name: []const u8,

    const Ctx = struct {
        pub fn hash(_: Ctx, k: DictKey) u64 {
            var h = std.hash.Wyhash.init(k.owner);
            h.update(k.dict);
            h.update("\x00");
            h.update(k.name);
            return h.final();
        }
        pub fn eql(_: Ctx, a: DictKey, b: DictKey) bool {
            return a.owner == b.owner and std.mem.eql(u8, a.dict, b.dict) and std.mem.eql(u8, a.name, b.name);
        }
    };
};

const Dict = struct {
    gpa: Allocator,
    /// Template whose fields are being coded, for template-scoped entries.
    current: ?*const Template = null,
    map: std.HashMapUnmanaged(DictKey, DictState, DictKey.Ctx, 80) = .empty,
    /// While `journaling`, `put` records the replaced state so a failed
    /// message can be rolled back.
    journaling: bool = false,
    journal: std.ArrayList(Undo) = .empty,

    const Undo = struct { key: DictKey, old: ?DictState };

    fn begin(self: *Dict) void {
        self.journaling = true;
    }

    fn commit(self: *Dict) void {
        for (self.journal.items) |u| if (u.old) |o| self.release(o);
        self.journal.clearRetainingCapacity();
        self.journaling = false;
    }

    fn rollback(self: *Dict) void {
        var i = self.journal.items.len;
        while (i > 0) {
            i -= 1;
            const u = self.journal.items[i];
            if (self.map.getPtr(u.key)) |cur| {
                self.release(cur.*);
                if (u.old) |o| cur.* = o else _ = self.map.remove(u.key);
            }
        }
        self.journal.clearRetainingCapacity();
        self.journaling = false;
    }

    fn key(self: *const Dict, f: *const Field) DictKey {
        return switch (f.dictionary) {
            .field => .{ .owner = @intFromPtr(f), .name = "" },
            .template => .{ .owner = @intFromPtr(self.current), .name = f.dictKey() },
            .global => .{ .owner = 0, .name = f.dictKey() },
            .named => .{ .owner = 0, .dict = f.dict_name, .name = f.dictKey() },
        };
    }

    fn deinit(self: *Dict) void {
        var it = self.map.iterator();
        while (it.next()) |e| self.release(e.value_ptr.*);
        self.map.deinit(self.gpa);
        for (self.journal.items) |u| if (u.old) |o| self.release(o);
        self.journal.deinit(self.gpa);
    }

    fn release(self: *Dict, s: DictState) void {
        if (s == .set) if (s.set.payload()) |p| self.gpa.free(p);
    }

    fn reset(self: *Dict) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.release(e.value_ptr.*);
            e.value_ptr.* = .undef;
        }
    }

    fn get(self: *Dict, f: *const Field) DictState {
        return self.map.get(self.key(f)) orelse .undef;
    }

    fn put(self: *Dict, f: *const Field, v: ?Value) Allocator.Error!void {
        var stored: DictState = .empty;
        if (v) |val| {
            stored = .{ .set = if (val.payload()) |p| val.withPayload(try self.gpa.dupe(u8, p)) else val };
        }
        errdefer self.release(stored);
        const k = self.key(f);
        if (self.journaling) try self.journal.append(self.gpa, .{ .key = k, .old = self.map.get(k) });
        const gop = try self.map.getOrPut(self.gpa, k);
        if (gop.found_existing and !self.journaling) self.release(gop.value_ptr.*);
        gop.value_ptr.* = stored;
    }

    /// Base string for delta/tail: previous value, else the initial value, else empty.
    fn baseStr(self: *Dict, f: *const Field) Error![]const u8 {
        return switch (self.get(f)) {
            .set => |v| if (v == .str) v.str else error.ValueMismatch,
            .empty => if (f.op == .delta) error.MissingValue else "",
            .undef => if (f.initial) |i| (if (i == .str) i.str else error.ValueMismatch) else "",
        };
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
        .decimal => {
            const e = try r.int();
            if (nullable and e == 0) return null;
            const exp = if (nullable and e > 0) e - 1 else e;
            if (exp < -63 or exp > 63) return error.Overflow;
            return .{ .dec = .{ .exponent = @intCast(exp), .mantissa = try r.int() } };
        },
        .bytes, .unicode => {
            const n = try r.uint();
            if (nullable and n == 0) return null;
            const len = std.math.cast(usize, if (nullable) n - 1 else n) orelse return error.Overflow;
            if (r.data.len - r.pos < len) return error.UnexpectedEof;
            const buf = try arena.dupe(u8, r.data[r.pos..][0..len]);
            r.pos += len;
            if (f.kind == .unicode) {
                if (!std.unicode.utf8ValidateSlice(buf)) return error.InvalidUtf8;
                return .{ .str = buf };
            }
            return .{ .bytes = buf };
        },
        .sequence, .group, .templateRef => unreachable,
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
        .decimal => {
            const val = v orelse {
                if (!nullable) return error.MissingValue;
                return writeInt(out, gpa, 0);
            };
            if (val != .dec) return error.ValueMismatch;
            const d = val.dec;
            if (d.exponent < -63 or d.exponent > 63) return error.Overflow;
            const e: i64 = d.exponent;
            try writeInt(out, gpa, if (nullable and e >= 0) e + 1 else e);
            return writeInt(out, gpa, d.mantissa);
        },
        .bytes, .unicode => {
            const val = v orelse {
                if (!nullable) return error.MissingValue;
                return writeUint(out, gpa, 0);
            };
            const data = switch (val) {
                .bytes => |b| if (f.kind == .bytes) b else return error.ValueMismatch,
                .str => |b| if (f.kind == .unicode) b else return error.ValueMismatch,
                else => return error.ValueMismatch,
            };
            if (f.kind == .unicode and !std.unicode.utf8ValidateSlice(data)) return error.InvalidUtf8;
            try writeUint(out, gpa, data.len + @intFromBool(nullable));
            return out.appendSlice(gpa, data);
        },
        .sequence, .group, .templateRef => unreachable,
    }
}

// ------------------------------------------------------------------ decoder

pub const Decoded = struct {
    template: *const Template,
    record: Record,
    /// Number of bytes consumed from the input.
    len: usize,
};

/// Sanity bound on decoded sequence lengths, so corrupt input cannot force huge allocations.
pub const max_sequence_len = 1 << 20;

pub const Decoder = struct {
    dict: Dict,
    templates: []const Template,
    /// Treat a mandatory copy/increment field whose previous value is unknown
    /// (stream joined mid-way) as null instead of failing the message.
    lenient: bool = false,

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

    /// Seed the copy state of the template id, as when joining a stream
    /// mid-way after messages that were not captured.
    pub fn primeTemplateId(self: *Decoder, id: u64) Allocator.Error!void {
        try self.dict.put(&template_id_field, .{ .uint = id });
    }

    /// Decode one message. Result memory is allocated from `arena`.
    /// On error the decoder state is left exactly as before the call.
    pub fn decode(self: *Decoder, arena: Allocator, data: []const u8) Error!Decoded {
        const outer = self.dict.current;
        self.dict.begin();
        const d = self.decodeMessage(arena, data) catch |e| {
            self.dict.rollback();
            self.dict.current = outer;
            return e;
        };
        self.dict.commit();
        return d;
    }

    fn decodeMessage(self: *Decoder, arena: Allocator, data: []const u8) Error!Decoded {
        var r: Reader = .{ .data = data };
        var pm = try r.pmap();
        const tid = (try self.decodeScalar(&r, &pm, arena, &template_id_field)) orelse return error.MissingValue;
        const tmpl = self.findTemplate(tid.uint) orelse return error.UnknownTemplate;
        self.dict.current = tmpl;
        const rec = try self.decodeFields(&r, &pm, arena, tmpl.fields);
        return .{ .template = tmpl, .record = rec, .len = r.pos };
    }

    fn findTemplate(self: *Decoder, id: u64) ?*const Template {
        for (self.templates) |*t| if (t.id == id) return t;
        return null;
    }

    fn decodeFields(self: *Decoder, r: *Reader, pm: *Pmap, arena: Allocator, fields: []const Field) Error!Record {
        const values = try arena.alloc(?Value, fields.len);
        for (fields, values) |*f, *slot| {
            if (f.kind == .group) {
                if (f.optional and !pm.next()) {
                    slot.* = null;
                    continue;
                }
                var local: Pmap = if (needsPmap(f.fields)) try r.pmap() else .{ .bytes = &.{} };
                slot.* = .{ .group = try self.decodeFields(r, &local, arena, f.fields) };
            } else if (f.kind == .templateRef) {
                if (f.ref) |t| {
                    slot.* = .{ .group = try self.decodeFields(r, pm, arena, t.fields) };
                } else {
                    const tid = (try self.decodeScalar(r, pm, arena, &template_id_field)) orelse return error.MissingValue;
                    const t = self.findTemplate(tid.uint) orelse return error.UnknownTemplate;
                    const outer = self.dict.current;
                    self.dict.current = t;
                    defer self.dict.current = outer;
                    slot.* = .{ .dyn = .{ .template = t, .record = try self.decodeFields(r, pm, arena, t.fields) } };
                }
            } else if (f.kind == .sequence) {
                const len = try self.decodeScalar(r, pm, arena, f);
                if (len) |n| {
                    if (n.uint > max_sequence_len) return error.Overflow;
                    const recs = try arena.alloc(Record, @intCast(n.uint));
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
        const v = try self.decodeScalarRaw(r, pm, arena, f);
        try checkRange(f, v);
        return v;
    }

    fn decodeScalarRaw(self: *Decoder, r: *Reader, pm: *Pmap, arena: Allocator, f: *const Field) Error!?Value {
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
            .copy, .increment, .tail => {
                if (pm.next()) {
                    var v = try readScalar(r, arena, tmp, f.optional);
                    if (f.op == .tail) if (v) |t| {
                        if (f.kind != .ascii) return error.UnsupportedOperator;
                        const base = try self.dict.baseStr(f);
                        if (t.str.len < base.len) {
                            const joined = try arena.alloc(u8, base.len);
                            @memcpy(joined[0 .. base.len - t.str.len], base[0 .. base.len - t.str.len]);
                            @memcpy(joined[base.len - t.str.len ..], t.str);
                            v = .{ .str = joined };
                        }
                    };
                    try self.dict.put(f, v);
                    return v;
                }
                switch (self.dict.implied(f)) {
                    .must_send => return if (self.lenient) null else error.MissingValue,
                    .value => |v| {
                        // Detach from the dictionary: `put` frees the previous string.
                        const out: ?Value = if (v) |x|
                            (if (x.payload()) |p| x.withPayload(try arena.dupe(u8, p)) else x)
                        else
                            null;
                        try self.dict.put(f, out);
                        return out;
                    },
                }
            },
            .delta => {
                if (f.kind == .ascii) {
                    var st = tmp;
                    st.kind = .int;
                    const sub = (try readScalar(r, arena, st, f.optional)) orelse return null;
                    var dt = tmp;
                    dt.optional = false;
                    const delta = (try readScalar(r, arena, dt, false)).?.str;
                    const base = try self.dict.baseStr(f);
                    const front = sub.int < 0;
                    const n: usize = std.math.cast(usize, if (front) -(sub.int + 1) else sub.int) orelse return error.Overflow;
                    if (n > base.len) return error.Overflow;
                    const joined = try arena.alloc(u8, base.len - n + delta.len);
                    if (front) {
                        @memcpy(joined[0..delta.len], delta);
                        @memcpy(joined[delta.len..], base[n..]);
                    } else {
                        @memcpy(joined[0 .. base.len - n], base[0 .. base.len - n]);
                        @memcpy(joined[base.len - n ..], delta);
                    }
                    const out: Value = .{ .str = joined };
                    try self.dict.put(f, out);
                    return out;
                }
                if (f.kind != .uint and f.kind != .int) return error.UnsupportedOperator;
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

fn checkRange(f: *const Field, v: ?Value) Error!void {
    if (f.bits >= 64) return;
    const val = v orelse return;
    const ok = switch (val) {
        .uint => |x| (f.kind == .uint or f.kind == .sequence) and x >> @intCast(f.bits) == 0,
        .int => |x| f.kind == .int and x >= -(@as(i64, 1) << @intCast(f.bits - 1)) and
            x < (@as(i64, 1) << @intCast(f.bits - 1)),
        else => true,
    };
    if (!ok) return error.OutOfRange;
}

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

        self.dict.current = tmpl;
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
            if (f.kind == .group) {
                const present = v != null;
                if (!present and !f.optional) return error.MissingValue;
                if (f.optional) try bits.append(self.gpa, present);
                const g = v orelse continue;
                if (g != .group) return error.ValueMismatch;
                var gbits: std.ArrayList(bool) = .empty;
                defer gbits.deinit(self.gpa);
                var gbody: std.ArrayList(u8) = .empty;
                defer gbody.deinit(self.gpa);
                try self.encodeFields(&gbody, &gbits, f.fields, g.group);
                if (needsPmap(f.fields)) {
                    try self.flush(body, &gbits, &gbody);
                } else try body.appendSlice(self.gpa, gbody.items);
                continue;
            }
            if (f.kind == .templateRef) {
                const g = v orelse return error.MissingValue;
                if (f.ref) |t| {
                    if (g != .group) return error.ValueMismatch;
                    try self.encodeFields(body, bits, t.fields, g.group);
                } else {
                    if (g != .dyn) return error.ValueMismatch;
                    try self.encodeScalar(body, bits, &template_id_field, .{ .uint = g.dyn.template.id });
                    const outer = self.dict.current;
                    self.dict.current = g.dyn.template;
                    defer self.dict.current = outer;
                    try self.encodeFields(body, bits, g.dyn.template.fields, g.dyn.record);
                }
                continue;
            }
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
        try checkRange(f, v);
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
            .copy, .increment, .tail => {
                const same = switch (self.dict.implied(f)) {
                    .must_send => false,
                    .value => |imp| optEql(v, imp),
                };
                try bits.append(g, !same);
                if (!same) {
                    var wire = v;
                    if (f.op == .tail) if (v) |val| {
                        if (f.kind != .ascii) return error.UnsupportedOperator;
                        if (val != .str) return error.ValueMismatch;
                        const base = try self.dict.baseStr(f);
                        if (val.str.len < base.len) return error.ValueMismatch;
                        if (val.str.len == base.len) {
                            var p: usize = 0;
                            while (p < base.len and base[p] == val.str[p]) p += 1;
                            wire = .{ .str = val.str[p..] };
                        }
                    };
                    try writeScalar(body, g, tmp, f.optional, wire);
                }
                try self.dict.put(f, v);
            },
            .delta => {
                if (f.kind == .ascii) {
                    var st = tmp;
                    st.kind = .int;
                    const val = v orelse return writeScalar(body, g, st, f.optional, null);
                    if (val != .str) return error.ValueMismatch;
                    const base = try self.dict.baseStr(f);
                    const s = val.str;
                    var pre: usize = 0;
                    while (pre < @min(base.len, s.len) and base[pre] == s[pre]) pre += 1;
                    var suf: usize = 0;
                    while (suf < @min(base.len, s.len) and base[base.len - 1 - suf] == s[s.len - 1 - suf]) suf += 1;
                    var sub: i64 = undefined;
                    var delta: []const u8 = undefined;
                    if (s.len - pre <= s.len - suf) {
                        sub = @intCast(base.len - pre);
                        delta = s[pre..];
                    } else {
                        sub = -@as(i64, @intCast(base.len - suf)) - 1;
                        delta = s[0 .. s.len - suf];
                    }
                    try writeScalar(body, g, st, f.optional, .{ .int = sub });
                    try writeScalar(body, g, .{ .name = f.name, .kind = .ascii }, false, .{ .str = delta });
                    try self.dict.put(f, val);
                    return;
                }
                if (f.kind != .uint and f.kind != .int) return error.UnsupportedOperator;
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

test "decimals and byte vectors" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fields = [_]Field{
        .{ .name = "Px", .kind = .decimal },
        .{ .name = "OptPx", .kind = .decimal, .optional = true },
        .{ .name = "Blob", .kind = .bytes, .op = .copy },
        .{ .name = "OptBlob", .kind = .bytes, .optional = true },
    };
    const tmpls = [_]Template{.{ .id = 9, .name = "T", .fields = &fields }};

    const mk = struct {
        fn f(a: Allocator, px: Decimal, opt: ?Decimal, blob: []const u8, ob: ?[]const u8) !Record {
            const v = try a.alloc(?Value, 4);
            v[0] = .{ .dec = px };
            v[1] = if (opt) |d| .{ .dec = d } else null;
            v[2] = .{ .bytes = blob };
            v[3] = if (ob) |b| .{ .bytes = b } else null;
            return .{ .values = v };
        }
    }.f;

    var enc = Encoder.init(gpa);
    defer enc.deinit();
    var dec = Decoder.init(gpa, &tmpls);
    defer dec.deinit();

    const msgs = [_]Record{
        try mk(arena, .{ .exponent = -2, .mantissa = 94275500 }, .{ .exponent = 0, .mantissa = -7 }, "abc", ""),
        try mk(arena, .{ .exponent = 3, .mantissa = 1 }, null, "abc", null),
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (msgs) |m| try enc.encode(&out, &tmpls[0], m);

    var pos: usize = 0;
    for (msgs) |m| {
        const d = try dec.decode(arena, out.items[pos..]);
        pos += d.len;
        for (m.values, d.record.values) |want, got| try std.testing.expect(optEql(want, got));
    }
    try std.testing.expectEqual(out.items.len, pos);
}

test "string delta and tail operators" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fields = [_]Field{
        .{ .name = "D", .kind = .ascii, .op = .delta },
        .{ .name = "OD", .kind = .ascii, .op = .delta, .optional = true },
        .{ .name = "T", .kind = .ascii, .op = .tail },
        .{ .name = "OT", .kind = .ascii, .op = .tail, .optional = true },
    };
    const tmpls = [_]Template{.{ .id = 5, .name = "S", .fields = &fields }};
    const words = [_][4]?[]const u8{
        .{ "GEH6", "GEH6", "ABCD", "ABCD" },
        .{ "GEM6", "ZGEM6", "ABXY", null },
        .{ "XGEM6", null, "ABXY", "Q" },
        .{ "", "", "WXYZZ", "Q" },
    };

    var enc = Encoder.init(gpa);
    defer enc.deinit();
    var dec = Decoder.init(gpa, &tmpls);
    defer dec.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var recs: [words.len]Record = undefined;
    for (words, &recs) |w, *rec| {
        const v = try arena.alloc(?Value, 4);
        for (w, v) |x, *o| o.* = if (x) |str| .{ .str = str } else null;
        rec.* = .{ .values = v };
        try enc.encode(&out, &tmpls[0], rec.*);
    }
    var pos: usize = 0;
    for (recs) |rec| {
        const d = try dec.decode(arena, out.items[pos..]);
        pos += d.len;
        for (rec.values, d.record.values) |want, got| try std.testing.expect(optEql(want, got));
    }
    try std.testing.expectEqual(out.items.len, pos);
}

const ref_fields = [_]Field{
    .{ .name = "Qty", .kind = .uint, .op = .copy },
};
const ref_template: Template = .{ .id = 20, .name = "Ref", .fields = &ref_fields };

test "groups and static template references" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const inner = [_]Field{
        .{ .name = "A", .kind = .uint, .op = .copy },
        .{ .name = "B", .kind = .ascii },
    };
    const fields = [_]Field{
        .{ .name = "G", .kind = .group, .fields = &inner },
        .{ .name = "OG", .kind = .group, .optional = true, .fields = &inner },
        .{ .name = "R", .kind = .templateRef, .ref = &ref_template },
        .{ .name = "Tail", .kind = .uint },
    };
    const tmpls = [_]Template{.{ .id = 7, .name = "G", .fields = &fields }};

    const mkRec = struct {
        fn f(a: Allocator, vals: []const ?Value) !Record {
            return .{ .values = try a.dupe(?Value, vals) };
        }
    }.f;
    const msgs = [_]struct { og: bool, a: u64, qty: u64 }{
        .{ .og = true, .a = 1, .qty = 5 },
        .{ .og = false, .a = 1, .qty = 5 },
        .{ .og = true, .a = 2, .qty = 6 },
    };

    var enc = Encoder.init(gpa);
    defer enc.deinit();
    var dec = Decoder.init(gpa, &tmpls);
    defer dec.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var recs: [msgs.len]Record = undefined;
    for (msgs, &recs) |m, *rec| {
        const g = try mkRec(arena, &.{ .{ .uint = m.a }, .{ .str = "x" } });
        rec.* = try mkRec(arena, &.{
            .{ .group = g },
            if (m.og) .{ .group = g } else null,
            .{ .group = try mkRec(arena, &.{.{ .uint = m.qty }}) },
            .{ .uint = 9 },
        });
        try enc.encode(&out, &tmpls[0], rec.*);
    }
    var pos: usize = 0;
    for (recs) |rec| {
        const d = try dec.decode(arena, out.items[pos..]);
        pos += d.len;
        try std.testing.expectEqual(rec.values[1] == null, d.record.values[1] == null);
        try std.testing.expectEqual(rec.values[0].?.group.values[0].?.uint, d.record.values[0].?.group.values[0].?.uint);
        try std.testing.expectEqual(rec.values[2].?.group.values[0].?.uint, d.record.values[2].?.group.values[0].?.uint);
        try std.testing.expectEqual(@as(u64, 9), d.record.values[3].?.uint);
    }
    try std.testing.expectEqual(out.items.len, pos);
}

test "dynamic template reference" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const other_fields = [_]Field{.{ .name = "S", .kind = .ascii }};
    const tmpls = [_]Template{
        .{ .id = 30, .name = "Outer", .fields = &.{
            .{ .name = "Dyn", .kind = .templateRef },
            .{ .name = "After", .kind = .uint },
        } },
        ref_template,
        .{ .id = 21, .name = "Other", .fields = &other_fields },
    };

    var enc = Encoder.init(gpa);
    defer enc.deinit();
    var dec = Decoder.init(gpa, &tmpls);
    defer dec.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    const inner_a = try arena.dupe(?Value, &.{.{ .uint = 4 }});
    const inner_b = try arena.dupe(?Value, &.{.{ .str = "hi" }});
    const sel = [_]struct { t: *const Template, rec: Record }{
        .{ .t = &tmpls[1], .rec = .{ .values = inner_a } },
        .{ .t = &tmpls[2], .rec = .{ .values = inner_b } },
        .{ .t = &tmpls[1], .rec = .{ .values = inner_a } },
    };
    for (sel) |m| {
        const vals = try arena.dupe(?Value, &.{ .{ .dyn = .{ .template = m.t, .record = m.rec } }, .{ .uint = 1 } });
        try enc.encode(&out, &tmpls[0], .{ .values = vals });
    }
    var pos: usize = 0;
    for (sel) |m| {
        const d = try dec.decode(arena, out.items[pos..]);
        pos += d.len;
        const dyn = d.record.values[0].?.dyn;
        try std.testing.expectEqual(m.t, dyn.template);
        try std.testing.expect(optEql(m.rec.values[0], dyn.record.values[0]));
    }
    try std.testing.expectEqual(out.items.len, pos);
}

test "unicode strings and 32-bit ranges" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fields = [_]Field{
        .{ .name = "U", .kind = .unicode, .op = .copy },
        .{ .name = "OU", .kind = .unicode, .optional = true },
        .{ .name = "I", .kind = .int, .bits = 32 },
        .{ .name = "N", .kind = .uint, .bits = 32, .optional = true },
    };
    const tmpls = [_]Template{.{ .id = 11, .name = "U", .fields = &fields }};
    var enc = Encoder.init(gpa);
    defer enc.deinit();
    var dec = Decoder.init(gpa, &tmpls);
    defer dec.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    const vals = try arena.dupe(?Value, &.{ .{ .str = "héllo €" }, null, .{ .int = -2147483648 }, .{ .uint = 4294967295 } });
    try enc.encode(&out, &tmpls[0], .{ .values = vals });
    const d = try dec.decode(arena, out.items);
    try std.testing.expectEqual(out.items.len, d.len);
    for (vals, d.record.values) |want, got| try std.testing.expect(optEql(want, got));

    const bad_int = try arena.dupe(?Value, &.{ .{ .str = "a" }, null, .{ .int = 2147483648 }, null });
    try std.testing.expectError(error.OutOfRange, enc.encode(&out, &tmpls[0], .{ .values = bad_int }));
    const bad_utf = try arena.dupe(?Value, &.{ .{ .str = "\xff" }, null, .{ .int = 0 }, null });
    try std.testing.expectError(error.InvalidUtf8, enc.encode(&out, &tmpls[0], .{ .values = bad_utf }));
}

test "dictionary scopes share previous values by name" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = [_]Field{.{ .name = "X", .kind = .uint, .op = .copy, .dictionary = .global }};
    const b = [_]Field{.{ .name = "X", .kind = .uint, .op = .copy, .dictionary = .global }};
    const c = [_]Field{.{ .name = "Y", .kind = .uint, .op = .copy, .dictionary = .template }};
    const d = [_]Field{.{ .name = "Y", .kind = .uint, .op = .copy, .dictionary = .template }};
    const tmpls = [_]Template{
        .{ .id = 1, .name = "A", .fields = &a },
        .{ .id = 2, .name = "B", .fields = &b },
        .{ .id = 3, .name = "C", .fields = &c },
        .{ .id = 4, .name = "D", .fields = &d },
    };
    var enc = Encoder.init(gpa);
    defer enc.deinit();
    var dec = Decoder.init(gpa, &tmpls);
    defer dec.deinit();

    const vals = try arena.dupe(?Value, &.{.{ .uint = 42 }});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var ends: [4]usize = undefined;
    for (&tmpls, &ends) |*t, *e| {
        try enc.encode(&out, t, .{ .values = vals });
        e.* = out.items.len;
    }
    // Global scope: B reuses A's value (no payload byte). Template scope: D cannot reuse C's.
    try std.testing.expect(ends[1] - ends[0] < ends[0]);
    try std.testing.expect(ends[3] - ends[2] >= ends[2] - ends[1]);

    var pos: usize = 0;
    for (tmpls) |_| {
        const r = try dec.decode(arena, out.items[pos..]);
        pos += r.len;
        try std.testing.expectEqual(@as(u64, 42), r.record.values[0].?.uint);
    }
}

test "failed decode rolls back state and corrupt input never panics" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fields = [_]Field{
        .{ .name = "A", .kind = .uint, .op = .copy, .dictionary = .global },
        .{ .name = "S", .kind = .ascii, .op = .copy, .dictionary = .global },
        .{ .name = "B", .kind = .uint },
    };
    const tmpls = [_]Template{.{ .id = 1, .name = "T", .fields = &fields }};
    var enc = Encoder.init(gpa);
    defer enc.deinit();
    var dec = Decoder.init(gpa, &tmpls);
    defer dec.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const v1 = try arena.dupe(?Value, &.{ .{ .uint = 7 }, .{ .str = "AB" }, .{ .uint = 1 } });
    try enc.encode(&out, &tmpls[0], .{ .values = v1 });
    const m1 = out.items.len;
    const v2 = try arena.dupe(?Value, &.{ .{ .uint = 8 }, .{ .str = "CD" }, .{ .uint = 2 } });
    try enc.encode(&out, &tmpls[0], .{ .values = v2 });

    // A truncated second message must fail without disturbing copy state.
    _ = try dec.decode(arena, out.items[0..m1]);
    try std.testing.expectError(error.UnexpectedEof, dec.decode(arena, out.items[m1 .. m1 + 2]));
    const r2 = try dec.decode(arena, out.items[m1..]);
    try std.testing.expectEqual(@as(u64, 8), r2.record.values[0].?.uint);
    try std.testing.expectEqualStrings("CD", r2.record.values[1].?.str);

    var prng = std.Random.DefaultPrng.init(1);
    var buf: [64]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&buf);
        _ = dec.decode(arena, buf[0..prng.random().uintAtMost(usize, buf.len)]) catch {};
    }
}

test "lenient decoder yields null for unknown mandatory copy state" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fields = [_]Field{.{ .name = "A", .kind = .uint, .op = .copy, .dictionary = .global }};
    const tmpls = [_]Template{.{ .id = 1, .name = "T", .fields = &fields }};
    // pmap with template-id bit clear and field bit clear.
    const wire = [_]u8{0x80};
    var strict = Decoder.init(gpa, &tmpls);
    defer strict.deinit();
    try strict.primeTemplateId(1);
    try std.testing.expectError(error.MissingValue, strict.decode(arena, &wire));

    var lenient = Decoder.init(gpa, &tmpls);
    defer lenient.deinit();
    lenient.lenient = true;
    try lenient.primeTemplateId(1);
    const r = try lenient.decode(arena, &wire);
    try std.testing.expect(r.record.values[0] == null);
}
