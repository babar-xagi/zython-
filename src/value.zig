const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const gc_mod = @import("gc.zig");
pub const GcObj = gc_mod.GcObj;
pub const GcKind = gc_mod.GcKind;
pub const GcHeap = gc_mod.GcHeap;

/// Global flag set to true once user threads are spawned; allows zero-overhead
/// single-threaded fast paths when no OS threads are running.
pub var threading_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Thread-local active GC heap pointer for dynamic allocations inside runtime/VM.
pub threadlocal var active_gc: ?*GcHeap = null;

inline fn gcRegister(obj: *GcObj, payload_addr: usize, size_bytes: usize) void {
    if (active_gc) |heap| {
        if (!obj.immortal) {
            heap.register(obj, payload_addr, size_bytes) catch {};
        }
    }
}

pub inline fn gcMaybeCollect() void {
    if (threading_active.load(.monotonic)) return;
    if (active_gc) |heap| {
        heap.maybeCollect();
    }
}

pub const PyRange = struct {
    gc: GcObj = .{ .kind = .range },
    start: i64,
    stop: i64,
    step: i64,

    pub fn create(allocator: Allocator, start: i64, stop: i64, step: i64) !*PyRange {
        const self = try allocator.create(PyRange);
        self.* = .{
            .gc = .{ .kind = .range },
            .start = start,
            .stop = stop,
            .step = step,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyRange));
        return self;
    }

    pub fn length(self: PyRange) usize {
        if (self.step > 0 and self.start < self.stop) {
            const diff: i128 = @as(i128, self.stop) - 1 - @as(i128, self.start);
            return @intCast(@divFloor(diff, self.step) + 1);
        } else if (self.step < 0 and self.start > self.stop) {
            const diff: i128 = @as(i128, self.start) - 1 - @as(i128, self.stop);
            return @intCast(@divFloor(diff, -@as(i128, self.step)) + 1);
        }
        return 0;
    }

    pub fn get(self: PyRange, idx: usize) ?i64 {
        if (idx >= self.length()) return null;
        return @intCast(@as(i128, self.start) + @as(i128, @intCast(idx)) * @as(i128, self.step));
    }
};

pub const PyComplex = struct {
    gc: GcObj = .{ .kind = .complex },
    re: f64,
    im: f64,

    pub fn create(allocator: Allocator, re: f64, im: f64) !*PyComplex {
        const self = try allocator.create(PyComplex);
        self.* = .{ .gc = .{ .kind = .complex }, .re = re, .im = im };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyComplex));
        return self;
    }
};

pub const PyBytes = struct {
    gc: GcObj = .{ .kind = .bytes },
    bytes: []u8,
    is_bytearray: bool = false,

    pub fn init(allocator: Allocator, data: []const u8, is_bytearray: bool) !*PyBytes {
        const buf = try allocator.dupe(u8, data);
        const self = try allocator.create(PyBytes);
        self.* = .{
            .gc = .{ .kind = .bytes },
            .bytes = buf,
            .is_bytearray = is_bytearray,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyBytes) + buf.len);
        return self;
    }
};

pub const DictEntry = struct {
    key: Value,
    val: Value,
    hash: u64 = 0,
    occupied: bool = true,
};

pub const SetEntry = struct {
    key: Value,
    hash: u64 = 0,
    occupied: bool = true,
};

pub const FieldSlot = struct {
    name: []const u8,
    val: Value,
};

pub const AsciiState = enum(u2) {
    unknown = 0,
    ascii = 1,
    utf8 = 2,
};

pub const PyString = struct {
    gc: GcObj = .{ .kind = .string },
    bytes: []const u8,
    hash_cache: u64 = 0,
    has_hash: bool = false,
    cap: usize = 0, // > 0 when bytes buffer is mutable & owned on allocator
    shared: bool = true, // false when uniquely owned by one binding (`s += ch`)
    ascii_state: AsciiState = .unknown,

    pub fn initImmortal(allocator: Allocator, s: []const u8) !*PyString {
        const self = try allocator.create(PyString);
        self.* = .{
            .gc = .{ .kind = .string, .immortal = true },
            .bytes = s,
            .cap = 0,
            .shared = true,
        };
        return self;
    }

    pub fn init(allocator: Allocator, s: []const u8) !*PyString {
        const self = try allocator.create(PyString);
        self.* = .{
            .gc = .{ .kind = .string },
            .bytes = s,
            .cap = 0,
            .shared = true,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyString));
        return self;
    }

    pub fn initOwned(allocator: Allocator, buf: []u8, len: usize) !*PyString {
        const self = try allocator.create(PyString);
        self.* = .{
            .gc = .{ .kind = .string },
            .bytes = buf[0..len],
            .cap = buf.len,
            .shared = false,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyString) + buf.len);
        return self;
    }

    pub fn initCopy(allocator: Allocator, s: []const u8) !*PyString {
        const min_cap = @max(s.len, 32);
        const buf = try allocator.alloc(u8, min_cap);
        @memcpy(buf[0..s.len], s);
        return initOwned(allocator, buf, s.len);
    }

    pub fn concat(allocator: Allocator, a: []const u8, b: []const u8) !*PyString {
        const total = a.len + b.len;
        const cap = @max(total, 32);
        const buf = try allocator.alloc(u8, cap);
        @memcpy(buf[0..a.len], a);
        @memcpy(buf[a.len..total], b);
        return initOwned(allocator, buf, total);
    }

    /// O(1) amortized in-place append when this string is unaliased (`!shared`)
    /// and owns a mutable backing buffer (`cap > 0`). Falls back safely to copy
    /// whenever the string may be aliased or is a literal slice.
    pub fn appendOrConcat(self: *PyString, allocator: Allocator, suffix: []const u8) !*PyString {
        if (suffix.len == 0 and !self.shared and self.cap > 0) {
            return self;
        }
        const new_len = self.bytes.len + suffix.len;
        if (!self.shared and self.cap > 0) {
            const cur_ptr: [*]u8 = @constCast(self.bytes.ptr);
            if (new_len <= self.cap) {
                @memcpy(cur_ptr[self.bytes.len..new_len], suffix);
                self.bytes = cur_ptr[0..new_len];
                self.has_hash = false;
                self.ascii_state = .unknown;
                return self;
            }
            const new_cap = @max(self.cap * 2, new_len + 64);
            const new_buf = try allocator.realloc(cur_ptr[0..self.cap], new_cap);
            @memcpy(new_buf[self.bytes.len..new_len], suffix);
            if (active_gc) |heap| {
                heap.accountBytes(new_cap, self.cap);
            }
            self.bytes = new_buf[0..new_len];
            self.cap = new_cap;
            self.has_hash = false;
            self.ascii_state = .unknown;
            return self;
        }
        const alloc_cap = @max(new_len * 2, 64);
        const buf = try allocator.alloc(u8, alloc_cap);
        @memcpy(buf[0..self.bytes.len], self.bytes);
        @memcpy(buf[self.bytes.len..new_len], suffix);
        return initOwned(allocator, buf, new_len);
    }

    pub inline fn markShared(self: *PyString) void {
        self.shared = true;
    }

    pub inline fn getHash(self: *PyString) u64 {
        if (!self.has_hash) {
            self.hash_cache = std.hash.Wyhash.hash(0, self.bytes);
            self.has_hash = true;
        }
        return self.hash_cache;
    }

    /// Vectorized SIMD ASCII scan (Zig 0.17 @Vector(32, u8)).
    pub fn isAscii(self: *PyString) bool {
        if (self.ascii_state != .unknown) return self.ascii_state == .ascii;
        const b = self.bytes;
        var i: usize = 0;
        const Vec = @Vector(32, u8);
        const high_mask: Vec = @splat(0x80);
        const zero_vec: Vec = @splat(0);
        while (i + 32 <= b.len) : (i += 32) {
            const chunk: Vec = b[i..][0..32].*;
            if (@reduce(.Or, (chunk & high_mask) != zero_vec)) {
                self.ascii_state = .utf8;
                return false;
            }
        }
        while (i < b.len) : (i += 1) {
            if (b[i] >= 0x80) {
                self.ascii_state = .utf8;
                return false;
            }
        }
        self.ascii_state = .ascii;
        return true;
    }

    pub fn charLen(self: *PyString) usize {
        if (self.isAscii()) return self.bytes.len;
        return std.unicode.utf8CountCodepoints(self.bytes) catch self.bytes.len;
    }

    pub fn charAt(self: *PyString, allocator: Allocator, idx_raw: i64) !?Value {
        const clen: i64 = @intCast(self.charLen());
        var idx = idx_raw;
        if (idx < 0) idx += clen;
        if (idx < 0 or idx >= clen) return null;
        const u_idx: usize = @intCast(idx);
        if (self.isAscii()) {
            const out = try allocator.alloc(u8, 1);
            out[0] = self.bytes[u_idx];
            return .{ .string = try PyString.initOwned(allocator, out, 1) };
        }
        var it = std.unicode.Utf8View.initUnchecked(self.bytes).iterator();
        var cur: usize = 0;
        while (it.nextCodepointSlice()) |cp_slice| : (cur += 1) {
            if (cur == u_idx) {
                const out = try allocator.dupe(u8, cp_slice);
                return .{ .string = try PyString.initOwned(allocator, out, out.len) };
            }
        }
        return null;
    }
};

pub const ListKind = enum(u8) {
    packed_i64 = 0,
    packed_f64 = 1,
    generic = 2,
};

/// Adaptive homogeneous-or-generic Python list:
/// - `packed_i64`: contiguous `[]i64` (8 bytes/elem — half RSS, 2x cache density, native JIT direct indexing)
/// - `packed_f64`: contiguous `[]f64` (8 bytes/elem)
/// - `generic`:    contiguous `[]Value` (16 bytes/elem)
/// Seamless O(1) amortized append and automatic one-way demotion to `generic` on mixed element types.
pub const PyList = struct {
    gc: GcObj = .{ .kind = .list },
    kind: ListKind = .packed_i64,
    len: usize = 0,
    cap: usize = 0,
    data: usize = 0,
    mutex: AtomicMutex = .{},
    allocator: Allocator,

    pub fn init(allocator: Allocator) !*PyList {
        const self = try allocator.create(PyList);
        self.* = .{
            .gc = .{ .kind = .list },
            .kind = .packed_i64,
            .len = 0,
            .cap = 0,
            .data = 0,
            .mutex = .{},
            .allocator = allocator,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyList));
        return self;
    }

    pub fn initWithCapacity(allocator: Allocator, capacity: usize, kind: ListKind) !*PyList {
        const self = try init(allocator);
        if (capacity > 0) {
            try self.ensureCapForKind(allocator, capacity, kind);
        }
        return self;
    }

    pub fn makeRepeated(allocator: Allocator, val: Value, count: usize) !*PyList {
        if (count == 0) return init(allocator);
        const self = try init(allocator);
        switch (val) {
            .int => |iv| {
                const slice = try allocator.alloc(i64, count);
                @memset(slice, iv);
                self.kind = .packed_i64;
                self.len = count;
                self.cap = count;
                self.data = @intFromPtr(slice.ptr);
                if (active_gc) |heap| heap.accountBytes(count * @sizeOf(i64), 0);
                gcMaybeCollect();
                return self;
            },
            .float => |fv| {
                const slice = try allocator.alloc(f64, count);
                @memset(slice, fv);
                self.kind = .packed_f64;
                self.len = count;
                self.cap = count;
                self.data = @intFromPtr(slice.ptr);
                if (active_gc) |heap| heap.accountBytes(count * @sizeOf(f64), 0);
                gcMaybeCollect();
                return self;
            },
            else => {
                const slice = try allocator.alloc(Value, count);
                @memset(slice, val);
                self.kind = .generic;
                self.len = count;
                self.cap = count;
                self.data = @intFromPtr(slice.ptr);
                if (active_gc) |heap| heap.accountBytes(count * @sizeOf(Value), 0);
                gcMaybeCollect();
                return self;
            },
        }
    }

    inline fn lockIfThreaded(self: *PyList) bool {
        if (threading_active.load(.monotonic)) {
            @branchHint(.cold);
            self.mutex.lock();
            return true;
        }
        return false;
    }

    inline fn unlockIfThreaded(self: *PyList, locked: bool) void {
        if (locked) self.mutex.unlock();
    }

    pub inline fn i64Slice(self: *const PyList) []i64 {
        if (self.cap == 0) return &.{};
        const ptr: [*]i64 = @ptrFromInt(self.data);
        return ptr[0..self.len];
    }

    pub inline fn f64Slice(self: *const PyList) []f64 {
        if (self.cap == 0) return &.{};
        const ptr: [*]f64 = @ptrFromInt(self.data);
        return ptr[0..self.len];
    }

    pub inline fn genericSlice(self: *const PyList) []Value {
        if (self.cap == 0) return &.{};
        const ptr: [*]Value = @ptrFromInt(self.data);
        return ptr[0..self.len];
    }

    fn ensureCapForKind(self: *PyList, allocator: Allocator, needed: usize, kind: ListKind) !void {
        if (needed <= self.cap) {
            if (self.len == 0) self.kind = kind;
            return;
        }
        const elem_size: usize = switch (kind) {
            .packed_i64 => @sizeOf(i64),
            .packed_f64 => @sizeOf(f64),
            .generic => @sizeOf(Value),
        };
        const new_cap = @max(@max(self.cap * 2, needed), 8);
        const old_bytes = self.cap * elem_size;
        const new_bytes = new_cap * elem_size;
        switch (kind) {
            .packed_i64 => {
                if (self.cap == 0) {
                    const buf = try allocator.alloc(i64, new_cap);
                    self.data = @intFromPtr(buf.ptr);
                } else {
                    const old: [*]i64 = @ptrFromInt(self.data);
                    const buf = try allocator.realloc(old[0..self.cap], new_cap);
                    self.data = @intFromPtr(buf.ptr);
                }
            },
            .packed_f64 => {
                if (self.cap == 0) {
                    const buf = try allocator.alloc(f64, new_cap);
                    self.data = @intFromPtr(buf.ptr);
                } else {
                    const old: [*]f64 = @ptrFromInt(self.data);
                    const buf = try allocator.realloc(old[0..self.cap], new_cap);
                    self.data = @intFromPtr(buf.ptr);
                }
            },
            .generic => {
                if (self.cap == 0) {
                    const buf = try allocator.alloc(Value, new_cap);
                    self.data = @intFromPtr(buf.ptr);
                } else {
                    const old: [*]Value = @ptrFromInt(self.data);
                    const buf = try allocator.realloc(old[0..self.cap], new_cap);
                    self.data = @intFromPtr(buf.ptr);
                }
            },
        }
        self.kind = kind;
        self.cap = new_cap;
        self.allocator = allocator;
        if (active_gc) |heap| heap.accountBytes(new_bytes, old_bytes);
    }

    pub fn promoteToGeneric(self: *PyList, allocator: Allocator) !void {
        if (self.kind == .generic) return;
        const new_cap = @max(self.cap, 8);
        const new_buf = try allocator.alloc(Value, new_cap);
        const old_bytes = self.cap * 8;
        if (self.kind == .packed_i64) {
            const src = self.i64Slice();
            for (src, 0..) |iv, i| new_buf[i] = .{ .int = iv };
            if (self.cap > 0) {
                const old: [*]i64 = @ptrFromInt(self.data);
                allocator.free(old[0..self.cap]);
            }
        } else {
            const src = self.f64Slice();
            for (src, 0..) |fv, i| new_buf[i] = .{ .float = fv };
            if (self.cap > 0) {
                const old: [*]f64 = @ptrFromInt(self.data);
                allocator.free(old[0..self.cap]);
            }
        }
        self.kind = .generic;
        self.cap = new_cap;
        self.data = @intFromPtr(new_buf.ptr);
        self.allocator = allocator;
        if (active_gc) |heap| heap.accountBytes(new_cap * @sizeOf(Value), old_bytes);
    }

    pub fn asGenericSlice(self: *PyList, allocator: Allocator) ![]Value {
        try self.promoteToGeneric(allocator);
        return self.genericSlice();
    }

    pub inline fn get(self: *const PyList, idx: usize) Value {
        return switch (self.kind) {
            .packed_i64 => .{ .int = self.i64Slice()[idx] },
            .packed_f64 => .{ .float = self.f64Slice()[idx] },
            .generic => self.genericSlice()[idx],
        };
    }

    pub inline fn set(self: *PyList, allocator: Allocator, idx: usize, val: Value) !void {
        switch (self.kind) {
            .packed_i64 => {
                if (val == .int) {
                    self.i64Slice()[idx] = val.int;
                    return;
                }
                try self.promoteToGeneric(allocator);
                self.genericSlice()[idx] = val;
            },
            .packed_f64 => {
                if (val == .float) {
                    self.f64Slice()[idx] = val.float;
                    return;
                }
                try self.promoteToGeneric(allocator);
                self.genericSlice()[idx] = val;
            },
            .generic => self.genericSlice()[idx] = val,
        }
    }

    pub inline fn append(self: *PyList, allocator: Allocator, val: Value) !void {
        const locked = self.lockIfThreaded();
        defer self.unlockIfThreaded(locked);
        try self.appendUnlocked(allocator, val);
    }

    pub fn appendUnlocked(self: *PyList, allocator: Allocator, val: Value) !void {
        if (val == .string) val.string.markShared();
        if (self.len == 0 and self.cap == 0) {
            const k: ListKind = switch (val) {
                .int => .packed_i64,
                .float => .packed_f64,
                else => .generic,
            };
            try self.ensureCapForKind(allocator, 8, k);
        } else if (self.kind == .packed_i64 and val != .int) {
            try self.promoteToGeneric(allocator);
        } else if (self.kind == .packed_f64 and val != .float) {
            try self.promoteToGeneric(allocator);
        }

        if (self.len == self.cap) {
            try self.ensureCapForKind(allocator, self.len + 1, self.kind);
        }

        switch (self.kind) {
            .packed_i64 => self.i64Slice().ptr[self.len] = val.int,
            .packed_f64 => self.f64Slice().ptr[self.len] = val.float,
            .generic => self.genericSlice().ptr[self.len] = val,
        }
        self.len += 1;
    }

    pub fn extendSlice(self: *PyList, allocator: Allocator, other: *const PyList) !void {
        const locked = self.lockIfThreaded();
        defer self.unlockIfThreaded(locked);
        var i: usize = 0;
        while (i < other.len) : (i += 1) {
            try self.appendUnlocked(allocator, other.get(i));
        }
    }

    pub fn popAt(self: *PyList, allocator: Allocator, idx: usize) !Value {
        const locked = self.lockIfThreaded();
        defer self.unlockIfThreaded(locked);
        _ = allocator;
        if (idx >= self.len) return error.IndexError;
        const val = self.get(idx);
        const tail = self.len - 1 - idx;
        if (tail > 0) {
            switch (self.kind) {
                .packed_i64 => {
                    const s = self.i64Slice();
                    std.mem.copyForwards(i64, s[idx .. self.len - 1], s[idx + 1 .. self.len]);
                },
                .packed_f64 => {
                    const s = self.f64Slice();
                    std.mem.copyForwards(f64, s[idx .. self.len - 1], s[idx + 1 .. self.len]);
                },
                .generic => {
                    const s = self.genericSlice();
                    std.mem.copyForwards(Value, s[idx .. self.len - 1], s[idx + 1 .. self.len]);
                },
            }
        }
        self.len -= 1;
        return val;
    }

    pub fn insertAt(self: *PyList, allocator: Allocator, idx: usize, val: Value) !void {
        const locked = self.lockIfThreaded();
        defer self.unlockIfThreaded(locked);
        try self.appendUnlocked(allocator, val);
        if (idx >= self.len - 1) return;
        const last_idx = self.len - 1;
        switch (self.kind) {
            .packed_i64 => {
                const s = self.i64Slice();
                const tmp = s[last_idx];
                std.mem.copyBackwards(i64, s[idx + 1 .. self.len], s[idx..last_idx]);
                s[idx] = tmp;
            },
            .packed_f64 => {
                const s = self.f64Slice();
                const tmp = s[last_idx];
                std.mem.copyBackwards(f64, s[idx + 1 .. self.len], s[idx..last_idx]);
                s[idx] = tmp;
            },
            .generic => {
                const s = self.genericSlice();
                const tmp = s[last_idx];
                std.mem.copyBackwards(Value, s[idx + 1 .. self.len], s[idx..last_idx]);
                s[idx] = tmp;
            },
        }
    }

    pub fn reverse(self: *PyList) void {
        const locked = self.lockIfThreaded();
        defer self.unlockIfThreaded(locked);
        switch (self.kind) {
            .packed_i64 => std.mem.reverse(i64, self.i64Slice()),
            .packed_f64 => std.mem.reverse(f64, self.f64Slice()),
            .generic => std.mem.reverse(Value, self.genericSlice()),
        }
    }

    pub fn clear(self: *PyList) void {
        const locked = self.lockIfThreaded();
        defer self.unlockIfThreaded(locked);
        self.len = 0;
    }

    pub fn freeBacking(self: *PyList) usize {
        if (self.cap == 0) return 0;
        const bytes: usize = switch (self.kind) {
            .packed_i64 => blk: {
                const ptr: [*]i64 = @ptrFromInt(self.data);
                const b = self.cap * @sizeOf(i64);
                self.allocator.free(ptr[0..self.cap]);
                break :blk b;
            },
            .packed_f64 => blk: {
                const ptr: [*]f64 = @ptrFromInt(self.data);
                const b = self.cap * @sizeOf(f64);
                self.allocator.free(ptr[0..self.cap]);
                break :blk b;
            },
            .generic => blk: {
                const ptr: [*]Value = @ptrFromInt(self.data);
                const b = self.cap * @sizeOf(Value);
                self.allocator.free(ptr[0..self.cap]);
                break :blk b;
            },
        };
        self.cap = 0;
        self.len = 0;
        self.data = 0;
        return bytes;
    }
};

pub const PyTuple = struct {
    gc: GcObj = .{ .kind = .tuple },
    items: []Value,
    allocator: ?Allocator = null,

    pub fn create(allocator: Allocator, items: []Value) !*PyTuple {
        const self = try allocator.create(PyTuple);
        self.* = .{
            .gc = .{ .kind = .tuple },
            .items = items,
            .allocator = allocator,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyTuple) + items.len * @sizeOf(Value));
        return self;
    }

    pub fn initDupe(allocator: Allocator, items: []const Value) !*PyTuple {
        const buf = try allocator.dupe(Value, items);
        return create(allocator, buf);
    }
};

const EMPTY_SLOT: u32 = std.math.maxInt(u32);
const TOMB_SLOT: u32 = std.math.maxInt(u32) - 1;

inline fn splitmix64(x_in: u64) u64 {
    var x = x_in +% 0x9e3779b97f4a7c15;
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    return x ^ (x >> 31);
}

pub fn hashValue(v: Value) ?u64 {
    switch (v) {
        .none => return 0x517cc1b727220a95,
        .bool => |b| return splitmix64(if (b) 1 else 0),
        .int => |i| return splitmix64(@bitCast(i)),
        .bignum => |b| {
            if (b.managed.toInt(i64)) |iv| {
                return splitmix64(@bitCast(iv));
            } else |_| {
                var h: u64 = if (b.managed.isPositive()) 0x12345678 else 0x87654321;
                for (b.managed.limbs[0..b.managed.len()]) |limb| {
                    h = splitmix64(h ^ @as(u64, limb));
                }
                return h;
            }
        },
        .float => |f| {
            if (f == 0.0) return splitmix64(0);
            if (!std.math.isNan(f) and !std.math.isInf(f) and f == @trunc(f) and
                f >= @as(f64, @floatFromInt(std.math.minInt(i64))) and
                f <= 9223372036854774784.0)
            {
                const iv: i64 = @intFromFloat(f);
                return splitmix64(@bitCast(iv));
            }
            return splitmix64(@bitCast(f));
        },
        .string => |s| return s.getHash(),
        .bytes => |by| return std.hash.Wyhash.hash(1, by.bytes),
        .tuple => |t| {
            var acc: u64 = 0x345678;
            for (t.items) |it| {
                const ih = hashValue(it) orelse return null;
                acc = acc *% 1000003 ^ ih;
            }
            return splitmix64(acc +% @as(u64, t.items.len));
        },
        .range => |r| return splitmix64(@bitCast(r.start ^ r.stop ^ r.step)),
        .function => |p| return splitmix64(@intFromPtr(p)),
        .builtin => |p| return splitmix64(@intFromPtr(p)),
        .class => |p| return splitmix64(@intFromPtr(p)),
        .instance => |p| return splitmix64(@intFromPtr(p)),
        else => return null,
    }
}

/// Insertion-ordered, O(1) open-addressed Python dict for ALL hashable key types.
pub const PyDict = struct {
    gc: GcObj = .{ .kind = .dict },
    entries: std.ArrayList(DictEntry) = .empty,
    slots: []u32 = &.{},
    live_count: usize = 0,
    used_slots: usize = 0,
    has_tombstones: bool = false,
    mutex: AtomicMutex = .{},
    allocator: Allocator,

    pub fn init(allocator: Allocator) !*PyDict {
        const self = try allocator.create(PyDict);
        self.* = .{
            .gc = .{ .kind = .dict },
            .entries = .empty,
            .slots = &.{},
            .live_count = 0,
            .used_slots = 0,
            .has_tombstones = false,
            .mutex = .{},
            .allocator = allocator,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyDict));
        return self;
    }

    inline fn lockIfThreaded(self: *PyDict) bool {
        if (threading_active.load(.monotonic)) {
            @branchHint(.cold);
            self.mutex.lock();
            return true;
        }
        return false;
    }

    inline fn unlockIfThreaded(self: *PyDict, locked: bool) void {
        if (locked) self.mutex.unlock();
    }

    fn rebuildSlots(self: *PyDict, allocator: Allocator, min_cap: usize) !void {
        var new_cap: usize = 16;
        while (new_cap < min_cap) new_cap *= 2;

        if (self.has_tombstones) {
            var write_idx: usize = 0;
            for (self.entries.items) |e| {
                if (e.occupied) {
                    self.entries.items[write_idx] = e;
                    write_idx += 1;
                }
            }
            self.entries.items.len = write_idx;
            self.has_tombstones = false;
        }

        const old_bytes = self.slots.len * @sizeOf(u32);
        if (self.slots.len > 0) self.allocator.free(self.slots);

        const new_slots = try allocator.alloc(u32, new_cap);
        @memset(new_slots, EMPTY_SLOT);
        const mask = new_cap - 1;
        for (self.entries.items, 0..) |e, ei| {
            var idx: usize = @intCast(e.hash & mask);
            while (new_slots[idx] != EMPTY_SLOT) {
                idx = (idx + 1) & mask;
            }
            new_slots[idx] = @intCast(ei);
        }
        self.slots = new_slots;
        self.used_slots = self.entries.items.len;
        self.allocator = allocator;
        if (active_gc) |heap| heap.accountBytes(new_cap * @sizeOf(u32), old_bytes);
    }

    pub fn getWithHash(self: *PyDict, key: Value, h: u64) ?Value {
        if (self.slots.len == 0) {
            for (self.entries.items) |e| {
                if (e.occupied and e.hash == h and e.key.keyEquals(key)) return e.val;
            }
            return null;
        }
        const mask = self.slots.len - 1;
        var idx: usize = @intCast(h & mask);
        while (true) {
            const s = self.slots[idx];
            if (s == EMPTY_SLOT) return null;
            if (s != TOMB_SLOT) {
                const e = self.entries.items[s];
                if (e.hash == h and e.key.keyEquals(key)) return e.val;
            }
            idx = (idx + 1) & mask;
        }
    }

    pub fn get(self: *PyDict, key: Value) ?Value {
        const locked = self.lockIfThreaded();
        defer self.unlockIfThreaded(locked);
        const h = hashValue(key) orelse return null;
        return self.getWithHash(key, h);
    }

    pub fn put(self: *PyDict, allocator: Allocator, key: Value, val: Value) !void {
        const locked = self.lockIfThreaded();
        defer self.unlockIfThreaded(locked);
        if (key == .string) key.string.markShared();
        if (val == .string) val.string.markShared();
        const h = hashValue(key) orelse return error.TypeError;

        if (self.slots.len == 0) {
            for (self.entries.items) |*e| {
                if (e.occupied and e.hash == h and e.key.keyEquals(key)) {
                    e.val = val;
                    return;
                }
            }
            if (self.entries.items.len < 6) {
                try self.entries.append(allocator, .{ .key = key, .val = val, .hash = h, .occupied = true });
                self.live_count += 1;
                return;
            }
            try self.rebuildSlots(allocator, 16);
        }

        if ((self.used_slots + 1) * 3 >= self.slots.len * 2) {
            try self.rebuildSlots(allocator, @max(self.live_count * 2 + 8, self.slots.len * 2));
        }

        const mask = self.slots.len - 1;
        var idx: usize = @intCast(h & mask);
        var first_tomb: ?usize = null;
        while (true) {
            const s = self.slots[idx];
            if (s == EMPTY_SLOT) {
                const target_slot = first_tomb orelse idx;
                const entry_idx = self.entries.items.len;
                try self.entries.append(allocator, .{ .key = key, .val = val, .hash = h, .occupied = true });
                if (self.slots[target_slot] == EMPTY_SLOT) self.used_slots += 1;
                self.slots[target_slot] = @intCast(entry_idx);
                self.live_count += 1;
                return;
            }
            if (s == TOMB_SLOT) {
                if (first_tomb == null) first_tomb = idx;
            } else {
                const e = &self.entries.items[s];
                if (e.hash == h and e.key.keyEquals(key)) {
                    e.val = val;
                    return;
                }
            }
            idx = (idx + 1) & mask;
        }
    }

    pub fn remove(self: *PyDict, key: Value) ?Value {
        const locked = self.lockIfThreaded();
        defer self.unlockIfThreaded(locked);
        const h = hashValue(key) orelse return null;
        if (self.slots.len == 0) {
            for (self.entries.items) |*e| {
                if (e.occupied and e.hash == h and e.key.keyEquals(key)) {
                    e.occupied = false;
                    self.has_tombstones = true;
                    self.live_count -= 1;
                    return e.val;
                }
            }
            return null;
        }
        const mask = self.slots.len - 1;
        var idx: usize = @intCast(h & mask);
        while (true) {
            const s = self.slots[idx];
            if (s == EMPTY_SLOT) return null;
            if (s != TOMB_SLOT) {
                const e = &self.entries.items[s];
                if (e.hash == h and e.key.keyEquals(key)) {
                    const old = e.val;
                    e.occupied = false;
                    self.slots[idx] = TOMB_SLOT;
                    self.has_tombstones = true;
                    self.live_count -= 1;
                    return old;
                }
            }
            idx = (idx + 1) & mask;
        }
    }

    pub fn clear(self: *PyDict) void {
        const locked = self.lockIfThreaded();
        defer self.unlockIfThreaded(locked);
        self.entries.clearRetainingCapacity();
        if (self.slots.len > 0) @memset(self.slots, EMPTY_SLOT);
        self.live_count = 0;
        self.used_slots = 0;
        self.has_tombstones = false;
    }

    pub fn freeBacking(self: *PyDict) usize {
        var bytes: usize = self.entries.capacity * @sizeOf(DictEntry);
        self.entries.deinit(self.allocator);
        if (self.slots.len > 0) {
            bytes += self.slots.len * @sizeOf(u32);
            self.allocator.free(self.slots);
            self.slots = &.{};
        }
        return bytes;
    }
};

/// O(1) open-addressed Python set (and frozenset).
pub const PySet = struct {
    gc: GcObj = .{ .kind = .set },
    entries: std.ArrayList(SetEntry) = .empty,
    slots: []u32 = &.{},
    live_count: usize = 0,
    used_slots: usize = 0,
    has_tombstones: bool = false,
    is_frozen: bool = false,
    mutex: AtomicMutex = .{},
    allocator: Allocator,

    pub fn init(allocator: Allocator) !*PySet {
        const self = try allocator.create(PySet);
        self.* = .{
            .gc = .{ .kind = .set },
            .entries = .empty,
            .slots = &.{},
            .live_count = 0,
            .used_slots = 0,
            .has_tombstones = false,
            .is_frozen = false,
            .mutex = .{},
            .allocator = allocator,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PySet));
        return self;
    }

    fn rebuildSlots(self: *PySet, allocator: Allocator, min_cap: usize) !void {
        var new_cap: usize = 16;
        while (new_cap < min_cap) new_cap *= 2;
        if (self.has_tombstones) {
            var write_idx: usize = 0;
            for (self.entries.items) |e| {
                if (e.occupied) {
                    self.entries.items[write_idx] = e;
                    write_idx += 1;
                }
            }
            self.entries.items.len = write_idx;
            self.has_tombstones = false;
        }
        const old_bytes = self.slots.len * @sizeOf(u32);
        if (self.slots.len > 0) self.allocator.free(self.slots);
        const new_slots = try allocator.alloc(u32, new_cap);
        @memset(new_slots, EMPTY_SLOT);
        const mask = new_cap - 1;
        for (self.entries.items, 0..) |e, ei| {
            var idx: usize = @intCast(e.hash & mask);
            while (new_slots[idx] != EMPTY_SLOT) idx = (idx + 1) & mask;
            new_slots[idx] = @intCast(ei);
        }
        self.slots = new_slots;
        self.used_slots = self.entries.items.len;
        self.allocator = allocator;
        if (active_gc) |heap| heap.accountBytes(new_cap * @sizeOf(u32), old_bytes);
    }

    pub fn contains(self: *PySet, val: Value) bool {
        const h = hashValue(val) orelse return false;
        if (self.slots.len == 0) {
            for (self.entries.items) |e| {
                if (e.occupied and e.hash == h and e.key.keyEquals(val)) return true;
            }
            return false;
        }
        const mask = self.slots.len - 1;
        var idx: usize = @intCast(h & mask);
        while (true) {
            const s = self.slots[idx];
            if (s == EMPTY_SLOT) return false;
            if (s != TOMB_SLOT) {
                const e = self.entries.items[s];
                if (e.hash == h and e.key.keyEquals(val)) return true;
            }
            idx = (idx + 1) & mask;
        }
    }

    pub fn add(self: *PySet, allocator: Allocator, val: Value) !void {
        if (val == .string) val.string.markShared();
        const h = hashValue(val) orelse return error.TypeError;
        if (self.slots.len == 0) {
            for (self.entries.items) |e| {
                if (e.occupied and e.hash == h and e.key.keyEquals(val)) return;
            }
            if (self.entries.items.len < 6) {
                try self.entries.append(allocator, .{ .key = val, .hash = h, .occupied = true });
                self.live_count += 1;
                return;
            }
            try self.rebuildSlots(allocator, 16);
        }
        if ((self.used_slots + 1) * 3 >= self.slots.len * 2) {
            try self.rebuildSlots(allocator, @max(self.live_count * 2 + 8, self.slots.len * 2));
        }
        const mask = self.slots.len - 1;
        var idx: usize = @intCast(h & mask);
        var first_tomb: ?usize = null;
        while (true) {
            const s = self.slots[idx];
            if (s == EMPTY_SLOT) {
                const target_slot = first_tomb orelse idx;
                const entry_idx = self.entries.items.len;
                try self.entries.append(allocator, .{ .key = val, .hash = h, .occupied = true });
                if (self.slots[target_slot] == EMPTY_SLOT) self.used_slots += 1;
                self.slots[target_slot] = @intCast(entry_idx);
                self.live_count += 1;
                return;
            }
            if (s == TOMB_SLOT) {
                if (first_tomb == null) first_tomb = idx;
            } else {
                const e = self.entries.items[s];
                if (e.hash == h and e.key.keyEquals(val)) return;
            }
            idx = (idx + 1) & mask;
        }
    }

    pub fn remove(self: *PySet, val: Value) bool {
        const h = hashValue(val) orelse return false;
        if (self.slots.len == 0) {
            for (self.entries.items) |*e| {
                if (e.occupied and e.hash == h and e.key.keyEquals(val)) {
                    e.occupied = false;
                    self.has_tombstones = true;
                    self.live_count -= 1;
                    return true;
                }
            }
            return false;
        }
        const mask = self.slots.len - 1;
        var idx: usize = @intCast(h & mask);
        while (true) {
            const s = self.slots[idx];
            if (s == EMPTY_SLOT) return false;
            if (s != TOMB_SLOT) {
                const e = &self.entries.items[s];
                if (e.hash == h and e.key.keyEquals(val)) {
                    e.occupied = false;
                    self.slots[idx] = TOMB_SLOT;
                    self.has_tombstones = true;
                    self.live_count -= 1;
                    return true;
                }
            }
            idx = (idx + 1) & mask;
        }
    }

    pub fn clear(self: *PySet) void {
        self.entries.clearRetainingCapacity();
        if (self.slots.len > 0) @memset(self.slots, EMPTY_SLOT);
        self.live_count = 0;
        self.used_slots = 0;
        self.has_tombstones = false;
    }

    pub fn freeBacking(self: *PySet) usize {
        var bytes: usize = self.entries.capacity * @sizeOf(SetEntry);
        self.entries.deinit(self.allocator);
        if (self.slots.len > 0) {
            bytes += self.slots.len * @sizeOf(u32);
            self.allocator.free(self.slots);
            self.slots = &.{};
        }
        return bytes;
    }
};

pub const BuiltinFn = *const fn (allocator: Allocator, env_opaque: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value;

pub const PyBuiltin = struct {
    name: []const u8,
    func: BuiltinFn,
    extra: ?*anyopaque = null,
};

pub const PyFunction = struct {
    name: []const u8,
    param_names: [][]const u8,
    kwonly_names: [][]const u8 = &.{},
    kwonly_defaults: []?Value = &.{},
    defaults: []Value,
    vararg: ?[]const u8,
    kwarg: ?[]const u8,
    body_opaque: *const anyopaque,
    body_len: usize,
    closure_env: ?*anyopaque,
    chunk: ?*anyopaque = null,
    jit_entry: ?*const anyopaque = null,
    jit_raw_entry: ?*const anyopaque = null,
    jit_kind: u8 = 0,
    jit_failed: bool = false,
    call_count: u32 = 0,
    is_generator: bool = false,
    is_async: bool = false,
};

pub const PyDescriptor = struct {
    kind: enum(u8) { staticmethod, classmethod, property },
    func: Value,
    setter: Value = .none,
};

pub const PySuper = struct {
    cls: *PyClass,
    instance: Value,
};

pub const PyException = struct {
    type_name: []const u8,
    message: []const u8,
    cls: ?*PyClass = null,
};

pub const PyGenerator = struct {
    name: []const u8,
    items: std.ArrayList(Value),
    index: usize = 0,

    pub fn init(allocator: Allocator, name: []const u8) !*PyGenerator {
        const self = try allocator.create(PyGenerator);
        self.* = .{
            .name = name,
            .items = .empty,
            .index = 0,
        };
        return self;
    }

    pub fn next(self: *PyGenerator) ?Value {
        if (self.index < self.items.items.len) {
            const val = self.items.items[self.index];
            self.index += 1;
            return val;
        }
        return null;
    }
};

pub const PyCoroutine = struct {
    name: []const u8,
    result: Value,

    pub fn init(allocator: Allocator, name: []const u8, result: Value) !*PyCoroutine {
        const self = try allocator.create(PyCoroutine);
        self.* = .{
            .name = name,
            .result = result,
        };
        return self;
    }
};

pub const AtomicMutex = struct {
    state: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn lock(self: *AtomicMutex) void {
        while (self.state.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.Thread.yield() catch {};
        }
    }

    pub fn unlock(self: *AtomicMutex) void {
        self.state.store(false, .release);
    }
};

pub const AtomicEvent = struct {
    state: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn set(self: *AtomicEvent) void {
        self.state.store(true, .release);
    }

    pub fn wait(self: *AtomicEvent) void {
        while (!self.state.load(.acquire)) {
            std.Thread.yield() catch {};
        }
    }

    pub fn isSet(self: *AtomicEvent) bool {
        return self.state.load(.acquire);
    }
};

pub const PyThread = struct {
    name: []const u8,
    ident: i64,
    target: Value,
    args: []const Value,
    thread_handle: ?std.Thread = null,
    is_alive: bool = false,
    has_joined: bool = false,
    daemon: bool = false,
    result: Value = .none,
    err: ?anyerror = null,
    mutex: AtomicMutex = .{},

    pub fn init(allocator: Allocator, name: []const u8, ident: i64, target: Value, args: []const Value) !*PyThread {
        const self = try allocator.create(PyThread);
        const persistent_args = try allocator.dupe(Value, args);
        self.* = .{
            .name = name,
            .ident = ident,
            .target = target,
            .args = persistent_args,
            .thread_handle = null,
            .is_alive = false,
            .has_joined = false,
            .daemon = false,
            .result = .none,
            .err = null,
            .mutex = .{},
        };
        return self;
    }
};

pub const PyLock = struct {
    mutex: AtomicMutex = .{},
    is_locked: bool = false,
    is_rlock: bool = false,
    acquire_count: u32 = 0,
    owner: ?std.Thread.Id = null,

    pub fn init(allocator: Allocator, is_rlock: bool) !*PyLock {
        const self = try allocator.create(PyLock);
        self.* = .{
            .mutex = .{},
            .is_locked = false,
            .is_rlock = is_rlock,
            .acquire_count = 0,
            .owner = null,
        };
        return self;
    }

    pub fn acquire(self: *PyLock) void {
        const tid = std.Thread.getCurrentId();
        if (self.is_rlock) {
            if (self.owner != null and self.owner.? == tid) {
                self.acquire_count += 1;
                return;
            }
        }
        self.mutex.lock();
        self.owner = tid;
        self.is_locked = true;
        self.acquire_count = 1;
    }

    pub fn release(self: *PyLock) void {
        if (self.acquire_count > 0) {
            self.acquire_count -= 1;
            if (self.acquire_count == 0) {
                self.owner = null;
                self.is_locked = false;
                self.mutex.unlock();
            }
        }
    }
};

pub const PySemaphore = struct {
    value: std.atomic.Value(i64),
    mutex: AtomicMutex = .{},

    pub fn init(allocator: Allocator, initial_val: i64) !*PySemaphore {
        const self = try allocator.create(PySemaphore);
        self.* = .{
            .value = std.atomic.Value(i64).init(initial_val),
            .mutex = .{},
        };
        return self;
    }

    pub fn acquire(self: *PySemaphore) void {
        while (true) {
            self.mutex.lock();
            const cur = self.value.load(.acquire);
            if (cur > 0) {
                self.value.store(cur - 1, .release);
                self.mutex.unlock();
                return;
            }
            self.mutex.unlock();
            std.Thread.yield() catch {};
        }
    }

    pub fn release(self: *PySemaphore) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        _ = self.value.fetchAdd(1, .release);
    }
};

pub const PyEvent = struct {
    state: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn init(allocator: Allocator) !*PyEvent {
        const self = try allocator.create(PyEvent);
        self.* = .{
            .state = std.atomic.Value(bool).init(false),
        };
        return self;
    }

    pub fn set(self: *PyEvent) void {
        self.state.store(true, .release);
    }

    pub fn clear(self: *PyEvent) void {
        self.state.store(false, .release);
    }

    pub fn isSet(self: *PyEvent) bool {
        return self.state.load(.acquire);
    }

    pub fn wait(self: *PyEvent) bool {
        while (!self.state.load(.acquire)) {
            std.Thread.yield() catch {};
        }
        return true;
    }
};

pub const PyFuture = struct {
    event: AtomicEvent = .{},
    result_val: Value = .none,
    err: ?anyerror = null,

    pub fn init(allocator: Allocator) !*PyFuture {
        const self = try allocator.create(PyFuture);
        self.* = .{
            .event = .{},
            .result_val = .none,
            .err = null,
        };
        return self;
    }

    pub fn setResult(self: *PyFuture, val: Value) void {
        self.result_val = val;
        self.event.set();
    }

    pub fn setError(self: *PyFuture, err: anyerror) void {
        self.err = err;
        self.event.set();
    }

    pub fn getResult(self: *PyFuture) anyerror!Value {
        self.event.wait();
        if (self.err) |e| return e;
        return self.result_val;
    }
};

pub const PyThreadPool = struct {
    max_workers: usize,
    allocator: Allocator,
    is_shutdown: bool = false,

    pub fn init(allocator: Allocator, max_workers: usize) !*PyThreadPool {
        const self = try allocator.create(PyThreadPool);
        self.* = .{
            .max_workers = if (max_workers == 0) 1 else max_workers,
            .allocator = allocator,
            .is_shutdown = false,
        };
        return self;
    }
};

pub const PyCType = enum {
    c_void,
    c_bool,
    c_byte,
    c_char,
    c_short,
    c_int,
    c_long,
    c_longlong,
    c_size_t,
    c_float,
    c_double,
    c_char_p,
    c_void_p,

    pub fn size(self: PyCType) usize {
        return switch (self) {
            .c_void => 0,
            .c_bool, .c_byte, .c_char => 1,
            .c_short => 2,
            .c_int, .c_float => 4,
            .c_long, .c_longlong, .c_size_t, .c_double, .c_char_p, .c_void_p => 8,
        };
    }

    pub fn name(self: PyCType) []const u8 {
        return switch (self) {
            .c_void => "c_void",
            .c_bool => "c_bool",
            .c_byte => "c_byte",
            .c_char => "c_char",
            .c_short => "c_short",
            .c_int => "c_int",
            .c_long => "c_long",
            .c_longlong => "c_longlong",
            .c_size_t => "c_size_t",
            .c_float => "c_float",
            .c_double => "c_double",
            .c_char_p => "c_char_p",
            .c_void_p => "c_void_p",
        };
    }
};

pub const PyCDll = struct {
    name: []const u8,
    dyn_lib: std.DynLib,
    symbols: std.StringHashMap(Value),
    allocator: Allocator,

    pub fn init(allocator: Allocator, name: []const u8, dyn_lib: std.DynLib) !*PyCDll {
        const self = try allocator.create(PyCDll);
        self.* = .{
            .name = name,
            .dyn_lib = dyn_lib,
            .symbols = std.StringHashMap(Value).init(allocator),
            .allocator = allocator,
        };
        return self;
    }

    pub fn lookupSymbol(self: *PyCDll, symbol_name: []const u8) ?Value {
        if (self.symbols.get(symbol_name)) |sym| return sym;

        const name_z = self.allocator.allocSentinel(u8, symbol_name.len, 0) catch return null;
        defer self.allocator.free(name_z);
        @memcpy(name_z, symbol_name);

        var addr: ?usize = null;
        if (self.dyn_lib.lookup(*const fn () callconv(.c) void, name_z)) |f| {
            addr = @intFromPtr(f);
        } else if (@hasDecl(@TypeOf(self.dyn_lib.inner), "lookupAddress")) {
            addr = self.dyn_lib.inner.lookupAddress("", symbol_name);
        }

        if (addr == null) return null;

        const c_func = PyCFunc.init(self.allocator, symbol_name, addr.?) catch return null;
        const val = Value{ .c_func = c_func };
        self.symbols.put(symbol_name, val) catch {};
        return val;
    }

    pub fn close(self: *PyCDll) void {
        self.dyn_lib.close();
    }
};

pub const PyCFunc = struct {
    name: []const u8,
    addr: usize,
    restype: PyCType = .c_int,
    argtypes: std.ArrayList(PyCType),
    is_c_extension: bool = false,
    ml_flags: c_int = 0,
    allocator: Allocator,

    pub fn init(allocator: Allocator, name: []const u8, addr: usize) !*PyCFunc {
        const self = try allocator.create(PyCFunc);
        self.* = .{
            .name = name,
            .addr = addr,
            .restype = .c_int,
            .argtypes = .empty,
            .is_c_extension = false,
            .ml_flags = 0,
            .allocator = allocator,
        };
        return self;
    }
};

pub const PyIterator = struct {
    pub const Kind = union(enum) {
        range: struct { current: i64, stop: i64, step: i64 },
        list: struct { list: *PyList, index: usize },
        tuple: struct { items: []Value, index: usize },
        dict: struct { dict: *PyDict, index: usize },
        set: struct { entries: []SetEntry, index: usize },
        string: struct { str: []const u8, index: usize },
        bytes: struct { data: []const u8, index: usize },
        generator: *PyGenerator,
        enumerate: struct { inner: *PyIterator, idx: i64 },
    };

    gc: GcObj = .{ .kind = .iterator },
    kind: Kind,

    pub fn init(allocator: Allocator, inner: Kind) !*PyIterator {
        const self = try allocator.create(PyIterator);
        self.* = .{
            .gc = .{ .kind = .iterator },
            .kind = inner,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyIterator));
        return self;
    }

    pub fn next(self: *PyIterator, allocator: Allocator) ?Value {
        switch (self.kind) {
            .generator => |g| return g.next(),
            .range => |*r| {
                if (r.step > 0) {
                    if (r.current < r.stop) {
                        const val = r.current;
                        r.current += r.step;
                        return Value.makeInt(val);
                    }
                } else if (r.step < 0) {
                    if (r.current > r.stop) {
                        const val = r.current;
                        r.current += r.step;
                        return Value.makeInt(val);
                    }
                }
                return null;
            },
            .list => |*l| {
                if (l.index < l.list.len) {
                    const it = l.list.get(l.index);
                    l.index += 1;
                    return it;
                }
                return null;
            },
            .tuple => |*t| {
                if (t.index < t.items.len) {
                    const it = t.items[t.index];
                    t.index += 1;
                    return it;
                }
                return null;
            },
            .dict => |*d| {
                while (d.index < d.dict.entries.items.len) {
                    const e = d.dict.entries.items[d.index];
                    d.index += 1;
                    if (e.occupied) return e.key;
                }
                return null;
            },
            .set => |*s| {
                while (s.index < s.entries.len) {
                    const e = s.entries[s.index];
                    s.index += 1;
                    if (e.occupied) return e.key;
                }
                return null;
            },
            .string => |*st| {
                if (st.index < st.str.len) {
                    const b = st.str[st.index];
                    const cp_len: usize = if (b < 0x80) 1 else std.unicode.utf8ByteSequenceLength(b) catch 1;
                    const end = @min(st.index + cp_len, st.str.len);
                    const slice = st.str[st.index..end];
                    st.index = end;
                    const out = allocator.dupe(u8, slice) catch return null;
                    const py_s = PyString.initOwned(allocator, out, out.len) catch return null;
                    return Value{ .string = py_s };
                }
                return null;
            },
            .bytes => |*by| {
                if (by.index < by.data.len) {
                    const val = by.data[by.index];
                    by.index += 1;
                    return Value.makeInt(val);
                }
                return null;
            },
            .enumerate => |*en| {
                if (en.inner.next(allocator)) |val| {
                    const idx = en.idx;
                    en.idx += 1;
                    const pair = allocator.alloc(Value, 2) catch return null;
                    pair[0] = Value.makeInt(idx);
                    pair[1] = val;
                    const tup = PyTuple.create(allocator, pair) catch return null;
                    return Value{ .tuple = tup };
                }
                return null;
            },
        }
    }
};

pub const PyClass = struct {
    name: []const u8,
    bases: []*PyClass,
    attributes: std.StringHashMap(Value),
    is_builtin: bool = false,

    pub fn init(allocator: Allocator, name: []const u8, bases: []*PyClass) !*PyClass {
        const self = try allocator.create(PyClass);
        self.* = .{
            .name = name,
            .bases = bases,
            .attributes = std.StringHashMap(Value).init(allocator),
            .is_builtin = false,
        };
        return self;
    }

    pub fn lookup(self: *PyClass, name: []const u8) ?Value {
        if (self.attributes.get(name)) |v| return v;
        for (self.bases) |base| {
            if (base.lookup(name)) |v| return v;
        }
        return null;
    }
};

pub const PyInstance = struct {
    gc: GcObj = .{ .kind = .instance },
    class: *PyClass,
    inline_slots: [16]FieldSlot = undefined,
    inline_count: u8 = 0,
    attributes: ?std.StringHashMap(Value) = null,
    allocator: Allocator,

    pub fn init(allocator: Allocator, class: *PyClass) !*PyInstance {
        const self = try allocator.create(PyInstance);
        self.* = .{
            .gc = .{ .kind = .instance },
            .class = class,
            .inline_count = 0,
            .attributes = null,
            .allocator = allocator,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyInstance));
        return self;
    }

    pub fn setAttr(self: *PyInstance, allocator: Allocator, name: []const u8, val: Value) !void {
        if (val == .string) val.string.markShared();
        var i: u8 = 0;
        while (i < self.inline_count) : (i += 1) {
            if (self.inline_slots[i].name.ptr == name.ptr or std.mem.eql(u8, self.inline_slots[i].name, name)) {
                self.inline_slots[i].val = val;
                return;
            }
        }
        if (self.inline_count < 16) {
            self.inline_slots[self.inline_count] = .{ .name = name, .val = val };
            self.inline_count += 1;
            return;
        }
        if (self.attributes == null) {
            self.attributes = std.StringHashMap(Value).init(allocator);
        }
        try self.attributes.?.put(name, val);
    }

    pub fn getAttrRaw(self: *PyInstance, name: []const u8) ?Value {
        var i: u8 = 0;
        while (i < self.inline_count) : (i += 1) {
            if (self.inline_slots[i].name.ptr == name.ptr or std.mem.eql(u8, self.inline_slots[i].name, name)) {
                return self.inline_slots[i].val;
            }
        }
        if (self.attributes) |*attrs| {
            if (attrs.get(name)) |v| return v;
        }
        return null;
    }

    pub fn getAttr(self: *PyInstance, allocator: Allocator, name: []const u8) ?Value {
        if (self.getAttrRaw(name)) |v| return v;
        if (self.class.lookup(name)) |v| {
            if (v == .function or v == .builtin) {
                return .{ .bound_method = PyBoundMethod.create(allocator, .{ .instance = self }, v) catch return v };
            }
            if (v == .descriptor) {
                switch (v.descriptor.kind) {
                    .staticmethod => return v.descriptor.func,
                    .classmethod => return .{ .bound_method = PyBoundMethod.create(allocator, .{ .class = self.class }, v.descriptor.func) catch return v },
                    .property => return v, // handled specially by evalAttribute
                }
            }
            return v;
        }
        return null;
    }
};

pub const PyBoundMethod = struct {
    gc: GcObj = .{ .kind = .bound_method },
    instance: Value,
    function: Value,

    pub fn create(allocator: Allocator, inst: Value, func: Value) !*PyBoundMethod {
        const self = try allocator.create(PyBoundMethod);
        self.* = .{
            .gc = .{ .kind = .bound_method },
            .instance = inst,
            .function = func,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyBoundMethod));
        return self;
    }
};

pub const PyModule = struct {
    name: []const u8,
    attributes: std.StringHashMap(Value),

    pub fn init(allocator: Allocator, name: []const u8) !*PyModule {
        const self = try allocator.create(PyModule);
        self.* = .{
            .name = name,
            .attributes = std.StringHashMap(Value).init(allocator),
        };
        return self;
    }
};

pub const PyBigInt = struct {
    gc: GcObj = .{ .kind = .bigint },
    managed: std.math.big.int.Managed,

    pub fn init(allocator: Allocator, val: i64) !*PyBigInt {
        const self = try allocator.create(PyBigInt);
        self.* = .{
            .gc = .{ .kind = .bigint },
            .managed = try std.math.big.int.Managed.initSet(allocator, val),
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyBigInt) + 32);
        return self;
    }

    pub fn initFromManaged(allocator: Allocator, m: std.math.big.int.Managed) !*PyBigInt {
        const self = try allocator.create(PyBigInt);
        self.* = .{
            .gc = .{ .kind = .bigint },
            .managed = m,
        };
        gcRegister(&self.gc, @intFromPtr(self), @sizeOf(PyBigInt) + m.limbs.len * @sizeOf(usize));
        return self;
    }

    pub fn toString(self: *PyBigInt, allocator: Allocator) Allocator.Error![]const u8 {
        return self.managed.toString(allocator, 10, .lower) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidBase => unreachable,
        };
    }
};

extern "c" fn fgetc(stream: *std.c.FILE) c_int;
extern "c" fn fseek(stream: *std.c.FILE, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *std.c.FILE) c_long;
extern "c" fn fflush(stream: *std.c.FILE) c_int;

pub const PyFile = struct {
    path: []const u8,
    mode: []const u8,
    handle: ?*std.c.FILE,
    is_closed: bool = false,
    allocator: Allocator,

    pub fn open(allocator: Allocator, path: []const u8, mode: []const u8) !*PyFile {
        const path_z = try allocator.allocSentinel(u8, path.len, 0);
        defer allocator.free(path_z);
        @memcpy(path_z, path);

        const mode_z = try allocator.allocSentinel(u8, mode.len, 0);
        defer allocator.free(mode_z);
        @memcpy(mode_z, mode);

        const f = std.c.fopen(path_z.ptr, mode_z.ptr);
        if (f == null) return error.FileNotFound;

        const path_copy = try allocator.dupe(u8, path);
        const mode_copy = try allocator.dupe(u8, mode);

        const self = try allocator.create(PyFile);
        self.* = .{
            .path = path_copy,
            .mode = mode_copy,
            .handle = f,
            .is_closed = false,
            .allocator = allocator,
        };
        return self;
    }

    pub fn read(self: *PyFile, max_size: ?usize) ![]const u8 {
        if (self.is_closed or self.handle == null) return error.ValueError;
        const h = self.handle.?;
        if (max_size) |sz| {
            const buf = try self.allocator.alloc(u8, sz);
            const n = std.c.fread(buf.ptr, 1, sz, h);
            if (n < sz) return self.allocator.realloc(buf, n);
            return buf;
        }
        var list: std.ArrayList(u8) = .empty;
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = std.c.fread(&chunk, 1, 4096, h);
            if (n == 0) break;
            try list.appendSlice(self.allocator, chunk[0..n]);
            if (n < 4096) break;
        }
        return list.toOwnedSlice(self.allocator);
    }

    pub fn readline(self: *PyFile) ![]const u8 {
        if (self.is_closed or self.handle == null) return error.ValueError;
        const h = self.handle.?;
        var list: std.ArrayList(u8) = .empty;
        while (true) {
            const c = fgetc(h);
            if (c == -1) break;
            const b: u8 = @intCast(c);
            try list.append(self.allocator, b);
            if (b == '\n') break;
        }
        return list.toOwnedSlice(self.allocator);
    }

    pub fn readlines(self: *PyFile) !*PyList {
        const py_list = try PyList.init(self.allocator);
        while (true) {
            const line = try self.readline();
            if (line.len == 0) break;
            const str_val = try Value.makeString(self.allocator, line);
            try py_list.append(self.allocator, str_val);
        }
        return py_list;
    }

    pub fn write(self: *PyFile, data: []const u8) !usize {
        if (self.is_closed or self.handle == null) return error.ValueError;
        return std.c.fwrite(data.ptr, 1, data.len, self.handle.?);
    }

    pub fn writelines(self: *PyFile, lines: []const Value) !void {
        for (lines) |item| {
            const s = try item.str(self.allocator);
            _ = try self.write(s);
        }
    }

    pub fn seek(self: *PyFile, offset: i64, whence: i32) !void {
        if (self.is_closed or self.handle == null) return error.ValueError;
        if (fseek(self.handle.?, @intCast(offset), whence) != 0) return error.OSError;
    }

    pub fn tell(self: *PyFile) !i64 {
        if (self.is_closed or self.handle == null) return error.ValueError;
        const res = ftell(self.handle.?);
        if (res < 0) return error.OSError;
        return @intCast(res);
    }

    pub fn flush(self: *PyFile) void {
        if (!self.is_closed and self.handle != null) {
            _ = fflush(self.handle.?);
        }
    }

    pub fn close(self: *PyFile) void {
        if (!self.is_closed and self.handle != null) {
            _ = std.c.fclose(self.handle.?);
            self.handle = null;
            self.is_closed = true;
        }
    }
};

pub const SockAddrIn = extern struct {
    sin_family: u16 = 2,
    sin_port: u16 = 0,
    sin_addr: u32 = 0,
    sin_zero: [8]u8 = @splat(0),
};

pub const PySocket = struct {
    handle: ?c_int,
    family: i32,
    type: i32,
    proto: i32,
    is_closed: bool = false,
    allocator: Allocator,

    pub fn create(allocator: Allocator, family: i32, sock_type: i32, proto: i32) !*PySocket {
        const fd = std.c.socket(@intCast(family), @intCast(sock_type), @intCast(proto));
        if (fd < 0) return error.OSError;
        const self = try allocator.create(PySocket);
        self.* = .{
            .handle = fd,
            .family = family,
            .type = sock_type,
            .proto = proto,
            .is_closed = false,
            .allocator = allocator,
        };
        return self;
    }

    pub fn connect(self: *PySocket, host: []const u8, port: u16) !void {
        if (self.is_closed or self.handle == null) return error.ValueError;
        var addr = SockAddrIn{
            .sin_family = 2,
            .sin_port = std.mem.nativeToBig(u16, port),
            .sin_addr = 0x0100007f,
        };
        if (std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "localhost")) {
            addr.sin_addr = 0x0100007f;
        } else if (std.mem.eql(u8, host, "0.0.0.0")) {
            addr.sin_addr = 0;
        }
        const ptr: *const std.c.sockaddr = @ptrCast(&addr);
        if (std.c.connect(self.handle.?, ptr, @sizeOf(SockAddrIn)) < 0) return error.OSError;
    }

    pub fn bind(self: *PySocket, host: []const u8, port: u16) !void {
        if (self.is_closed or self.handle == null) return error.ValueError;
        var opt: c_int = 1;
        _ = std.c.setsockopt(self.handle.?, 1, 2, &opt, @sizeOf(c_int));
        var addr = SockAddrIn{
            .sin_family = 2,
            .sin_port = std.mem.nativeToBig(u16, port),
            .sin_addr = if (std.mem.eql(u8, host, "0.0.0.0") or host.len == 0) 0 else 0x0100007f,
        };
        const ptr: *const std.c.sockaddr = @ptrCast(&addr);
        if (std.c.bind(self.handle.?, ptr, @sizeOf(SockAddrIn)) < 0) return error.OSError;
    }

    pub fn listen(self: *PySocket, backlog: i32) !void {
        if (self.is_closed or self.handle == null) return error.ValueError;
        if (std.c.listen(self.handle.?, @intCast(backlog)) < 0) return error.OSError;
    }

    pub fn accept(self: *PySocket) !*PySocket {
        if (self.is_closed or self.handle == null) return error.ValueError;
        var client_addr: SockAddrIn = undefined;
        var addr_len: std.c.socklen_t = @sizeOf(SockAddrIn);
        const ptr: *std.c.sockaddr = @ptrCast(&client_addr);
        const client_fd = std.c.accept(self.handle.?, ptr, &addr_len);
        if (client_fd < 0) return error.OSError;
        const client = try self.allocator.create(PySocket);
        client.* = .{
            .handle = client_fd,
            .family = self.family,
            .type = self.type,
            .proto = self.proto,
            .is_closed = false,
            .allocator = self.allocator,
        };
        return client;
    }

    pub fn send(self: *PySocket, data: []const u8) !usize {
        if (self.is_closed or self.handle == null) return error.ValueError;
        const res = std.c.send(self.handle.?, data.ptr, data.len, 0);
        if (res < 0) return error.OSError;
        return @intCast(res);
    }

    pub fn recv(self: *PySocket, buf_size: usize) ![]u8 {
        if (self.is_closed or self.handle == null) return error.ValueError;
        const buf = try self.allocator.alloc(u8, buf_size);
        const res = std.c.recv(self.handle.?, buf.ptr, buf_size, 0);
        if (res < 0) return error.OSError;
        const n: usize = @intCast(res);
        if (n < buf_size) return self.allocator.realloc(buf, n);
        return buf;
    }

    pub fn close(self: *PySocket) void {
        if (!self.is_closed and self.handle != null) {
            _ = std.c.close(self.handle.?);
            self.handle = null;
            self.is_closed = true;
        }
    }
};

/// Compact 16-byte Python runtime Value.
pub const Value = union(enum) {
    none,
    bool: bool,
    int: i64,
    bignum: *PyBigInt,
    float: f64,
    complex: *PyComplex,
    string: *PyString,
    bytes: *PyBytes,
    list: *PyList,
    tuple: *PyTuple,
    dict: *PyDict,
    set: *PySet,
    range: *PyRange,
    function: *PyFunction,
    builtin: *PyBuiltin,
    class: *PyClass,
    instance: *PyInstance,
    bound_method: *PyBoundMethod,
    descriptor: *PyDescriptor,
    super_obj: *PySuper,
    exception: *PyException,
    module: *PyModule,
    iterator: *PyIterator,
    generator: *PyGenerator,
    coroutine: *PyCoroutine,
    thread: *PyThread,
    lock: *PyLock,
    semaphore: *PySemaphore,
    event: *PyEvent,
    future: *PyFuture,
    thread_pool: *PyThreadPool,
    c_dll: *PyCDll,
    c_func: *PyCFunc,
    c_type: PyCType,
    file: *PyFile,
    socket: *PySocket,
    return_flow,
    break_flow,
    continue_flow,

    comptime {
        std.debug.assert(@sizeOf(Value) == 16);
    }

    pub inline fn makeInt(n: i64) Value {
        return .{ .int = n };
    }

    pub inline fn makeFloat(f: f64) Value {
        return .{ .float = f };
    }

    pub inline fn makeBool(b: bool) Value {
        return .{ .bool = b };
    }

    pub inline fn makeNone() Value {
        return .none;
    }

    pub fn makeImmortalString(allocator: Allocator, s: []const u8) !Value {
        return .{ .string = try PyString.initImmortal(allocator, s) };
    }

    pub fn makeString(allocator: Allocator, s: []const u8) !Value {
        return .{ .string = try PyString.init(allocator, s) };
    }

    pub fn takeString(allocator: Allocator, s: []u8) !Value {
        return .{ .string = try PyString.initOwned(allocator, s, s.len) };
    }

    pub fn makeOwnedString(allocator: Allocator, s: []const u8) !Value {
        return .{ .string = try PyString.initCopy(allocator, s) };
    }

    pub fn markImmortal(self: Value) void {
        switch (self) {
            .string => |s| {
                s.gc.immortal = true;
                s.shared = true;
            },
            .list => |l| l.gc.immortal = true,
            .tuple => |t| {
                t.gc.immortal = true;
                for (t.items) |it| it.markImmortal();
            },
            .dict => |d| d.gc.immortal = true,
            .set => |s| s.gc.immortal = true,
            .range => |r| r.gc.immortal = true,
            .complex => |c| c.gc.immortal = true,
            .bytes => |b| b.gc.immortal = true,
            .bignum => |bi| bi.gc.immortal = true,
            else => {},
        }
    }

    pub inline fn asIntLike(self: Value) ?i64 {
        return switch (self) {
            .int => |i| i,
            .bool => |b| if (b) 1 else 0,
            else => null,
        };
    }

    pub inline fn asInt(self: Value) ?i64 {
        return self.asIntLike();
    }

    pub inline fn asFloat(self: Value) ?f64 {
        return switch (self) {
            .float => |f| f,
            .int => |i| @floatFromInt(i),
            .bool => |b| if (b) 1.0 else 0.0,
            .bignum => |bn| (bn.managed.toFloat(f64, .nearest_even))[0],
            else => null,
        };
    }

    pub fn isTruthy(self: Value) bool {
        return switch (self) {
            .none => false,
            .bool => |b| b,
            .int => |i| i != 0,
            .bignum => |b| !b.managed.eqlZero(),
            .float => |f| f != 0.0,
            .complex => |c| c.re != 0.0 or c.im != 0.0,
            .string => |s| s.bytes.len > 0,
            .bytes => |by| by.bytes.len > 0,
            .list => |l| l.len > 0,
            .tuple => |t| t.items.len > 0,
            .dict => |d| d.live_count > 0,
            .set => |s| s.live_count > 0,
            .range => |r| r.length() > 0,
            .function, .builtin, .class, .instance, .bound_method, .descriptor, .super_obj, .exception, .module, .iterator, .generator, .coroutine, .thread, .lock, .semaphore, .event, .future, .thread_pool, .c_dll, .c_func, .c_type, .file, .socket => true,
            .return_flow, .break_flow, .continue_flow => false,
        };
    }

    pub fn typeName(self: Value) []const u8 {
        return switch (self) {
            .none => "NoneType",
            .bool => "bool",
            .int, .bignum => "int",
            .float => "float",
            .complex => "complex",
            .string => "str",
            .bytes => |b| if (b.is_bytearray) "bytearray" else "bytes",
            .list => "list",
            .tuple => "tuple",
            .dict => "dict",
            .set => |s| if (s.is_frozen) "frozenset" else "set",
            .range => "range",
            .function => "function",
            .builtin => "builtin_function_or_method",
            .class => "type",
            .instance => |ins| ins.class.name,
            .bound_method => "method",
            .descriptor => "descriptor",
            .super_obj => "super",
            .exception => |ex| ex.type_name,
            .module => "module",
            .iterator => "iterator",
            .generator => "generator",
            .coroutine => "coroutine",
            .thread => "Thread",
            .lock => "Lock",
            .semaphore => "Semaphore",
            .event => "Event",
            .future => "Future",
            .thread_pool => "ThreadPoolExecutor",
            .c_dll => "CDLL",
            .c_func => "CFunction",
            .c_type => "PyCSimpleType",
            .file => "_io.TextIOWrapper",
            .socket => "socket.socket",
            .return_flow => "return",
            .break_flow => "break",
            .continue_flow => "continue",
        };
    }

    /// Strict Python key equality (hashable keys, bool == int == float equivalence).
    pub inline fn keyEquals(self: Value, other: Value) bool {
        if (self == .string and other == .string) {
            const a = self.string;
            const b = other.string;
            if (a == b) return true;
            if (a.has_hash and b.has_hash and a.hash_cache != b.hash_cache) return false;
            return std.mem.eql(u8, a.bytes, b.bytes);
        }
        return self.equals(other);
    }

    pub fn equals(self: Value, other: Value) bool {
        switch (self) {
            .none => return other == .none,
            .bool => |b| {
                const bi: i64 = if (b) 1 else 0;
                return switch (other) {
                    .bool => |ob| b == ob,
                    .int => |oi| bi == oi,
                    .float => |of| @as(f64, @floatFromInt(bi)) == of,
                    .bignum => |obn| if (obn.managed.toInt(i64)) |ov| bi == ov else |_| false,
                    else => false,
                };
            },
            .int => |i| {
                return switch (other) {
                    .int => |oi| i == oi,
                    .bool => |ob| i == (if (ob) @as(i64, 1) else @as(i64, 0)),
                    .bignum => |obn| if (obn.managed.toInt(i64)) |ov| i == ov else |_| false,
                    .float => |of| floatEqInt(of, i),
                    else => false,
                };
            },
            .bignum => |b| {
                return switch (other) {
                    .bignum => |ob| b.managed.eql(ob.managed),
                    .int => |oi| if (b.managed.toInt(i64)) |val| val == oi else |_| false,
                    .bool => |ob| if (b.managed.toInt(i64)) |val| val == (if (ob) @as(i64, 1) else 0) else |_| false,
                    .float => |of| blk: {
                        const ord = compareBigWithFloat(b, of) orelse break :blk false;
                        break :blk ord == .eq;
                    },
                    else => false,
                };
            },
            .float => |f| {
                return switch (other) {
                    .float => |of| f == of,
                    .int => |oi| floatEqInt(f, oi),
                    .bool => |ob| f == (if (ob) @as(f64, 1.0) else 0.0),
                    .bignum => |obn| blk: {
                        const ord = compareBigWithFloat(obn, f) orelse break :blk false;
                        break :blk ord == .eq;
                    },
                    else => false,
                };
            },
            .complex => |c| {
                if (other == .complex) return c.re == other.complex.re and c.im == other.complex.im;
                if (other == .int) return c.im == 0.0 and c.re == @as(f64, @floatFromInt(other.int));
                if (other == .float) return c.im == 0.0 and c.re == other.float;
                return false;
            },
            .string => |s| {
                if (other != .string) return false;
                if (s == other.string) return true;
                return std.mem.eql(u8, s.bytes, other.string.bytes);
            },
            .bytes => |by| {
                if (other != .bytes) return false;
                return std.mem.eql(u8, by.bytes, other.bytes.bytes);
            },
            .list => |l| {
                if (other != .list) return false;
                if (l.len != other.list.len) return false;
                if (l.kind == .packed_i64 and other.list.kind == .packed_i64) {
                    return std.mem.eql(i64, l.i64Slice(), other.list.i64Slice());
                }
                var idx: usize = 0;
                while (idx < l.len) : (idx += 1) {
                    if (!l.get(idx).equals(other.list.get(idx))) return false;
                }
                return true;
            },
            .tuple => |t| {
                if (other != .tuple) return false;
                if (t.items.len != other.tuple.items.len) return false;
                for (t.items, 0..) |it, idx| {
                    if (!it.equals(other.tuple.items[idx])) return false;
                }
                return true;
            },
            .dict => |d| {
                if (other != .dict) return false;
                if (d.live_count != other.dict.live_count) return false;
                for (d.entries.items) |e| {
                    if (!e.occupied) continue;
                    const other_val = other.dict.getWithHash(e.key, e.hash) orelse return false;
                    if (!e.val.equals(other_val)) return false;
                }
                return true;
            },
            .set => |s| {
                if (other != .set) return false;
                if (s.live_count != other.set.live_count) return false;
                for (s.entries.items) |e| {
                    if (e.occupied and !other.set.contains(e.key)) return false;
                }
                return true;
            },
            .range => |r| {
                if (other != .range) return false;
                return r.start == other.range.start and r.stop == other.range.stop and r.step == other.range.step;
            },
            .instance => |ins| return other == .instance and ins == other.instance,
            .function => |f| return other == .function and f == other.function,
            .class => |c| return other == .class and c == other.class,
            .builtin => |b| return other == .builtin and b == other.builtin,
            .bound_method => |bm| return other == .bound_method and bm == other.bound_method,
            .iterator => |it| return other == .iterator and it == other.iterator,
            .generator => |g| return other == .generator and g == other.generator,
            .coroutine => |co| return other == .coroutine and co == other.coroutine,
            .thread => |t| return other == .thread and t == other.thread,
            .lock => |l| return other == .lock and l == other.lock,
            .semaphore => |s| return other == .semaphore and s == other.semaphore,
            .event => |e| return other == .event and e == other.event,
            .future => |f| return other == .future and f == other.future,
            .thread_pool => |p| return other == .thread_pool and p == other.thread_pool,
            .c_dll => |d| return other == .c_dll and d == other.c_dll,
            .c_func => |cf| return other == .c_func and cf == other.c_func,
            .c_type => |ct| return other == .c_type and ct == other.c_type,
            else => return false,
        }
    }

    pub fn compareOrder(self: Value, other: Value) ?std.math.Order {
        if (self.asIntLike()) |a_i| {
            if (other.asIntLike()) |b_i| return std.math.order(a_i, b_i);
            if (other == .bignum) {
                if (other.bignum.managed.toInt(i64)) |b_i| {
                    return std.math.order(a_i, b_i);
                } else |_| {
                    return if (other.bignum.managed.isPositive()) .lt else .gt;
                }
            }
            if (other == .float) return compareIntWithFloat(a_i, other.float);
        }
        if (self == .bignum) {
            if (other.asIntLike()) |b_i| {
                if (self.bignum.managed.toInt(i64)) |a_i| {
                    return std.math.order(a_i, b_i);
                } else |_| {
                    return if (self.bignum.managed.isPositive()) .gt else .lt;
                }
            }
            if (other == .bignum) return self.bignum.managed.order(other.bignum.managed);
            if (other == .float) return compareBigWithFloat(self.bignum, other.float);
        }
        if (self == .float) {
            if (other == .float) {
                if (std.math.isNan(self.float) or std.math.isNan(other.float)) return null;
                return std.math.order(self.float, other.float);
            }
            if (other.asIntLike()) |b_i| {
                const ord = compareIntWithFloat(b_i, self.float) orelse return null;
                return ord.invert();
            }
            if (other == .bignum) {
                const ord = compareBigWithFloat(other.bignum, self.float) orelse return null;
                return ord.invert();
            }
        }
        if (self == .string and other == .string) {
            return std.mem.order(u8, self.string.bytes, other.string.bytes);
        }
        if (self == .bytes and other == .bytes) {
            return std.mem.order(u8, self.bytes.bytes, other.bytes.bytes);
        }
        if (self == .tuple and other == .tuple) {
            const min_len = @min(self.tuple.items.len, other.tuple.items.len);
            for (0..min_len) |idx| {
                if (!self.tuple.items[idx].equals(other.tuple.items[idx])) {
                    return self.tuple.items[idx].compareOrder(other.tuple.items[idx]);
                }
            }
            return std.math.order(self.tuple.items.len, other.tuple.items.len);
        }
        if (self == .list and other == .list) {
            const min_len = @min(self.list.len, other.list.len);
            for (0..min_len) |idx| {
                const av = self.list.get(idx);
                const bv = other.list.get(idx);
                if (!av.equals(bv)) return av.compareOrder(bv);
            }
            return std.math.order(self.list.len, other.list.len);
        }
        return null;
    }

    pub fn formatPythonFloat(allocator: Allocator, f: f64) Allocator.Error![]const u8 {
        if (std.math.isNan(f)) return "nan";
        if (std.math.isPositiveInf(f)) return "inf";
        if (std.math.isNegativeInf(f)) return "-inf";
        if (f == 0.0) {
            return if (std.math.signbit(f)) "-0.0" else "0.0";
        }
        const abs_f = @abs(f);
        if (abs_f >= 1e16 or abs_f < 1e-4) {
            const raw = try std.fmt.allocPrint(allocator, "{e}", .{f});
            // Normalize Zig `{e}` exponent (`1e16`, `1e-5`) -> Python (`1e+16`, `1e-05`)
            if (std.mem.indexOfScalar(u8, raw, 'e')) |e_pos| {
                const mantissa = raw[0..e_pos];
                const exp_part = raw[e_pos + 1 ..];
                var neg_exp = false;
                var digits = exp_part;
                if (digits.len > 0 and digits[0] == '-') {
                    neg_exp = true;
                    digits = digits[1..];
                } else if (digits.len > 0 and digits[0] == '+') {
                    digits = digits[1..];
                }
                const exp_sign: u8 = if (neg_exp) '-' else '+';
                if (digits.len == 1) {
                    return std.fmt.allocPrint(allocator, "{s}e{c}0{s}", .{ mantissa, exp_sign, digits });
                }
                return std.fmt.allocPrint(allocator, "{s}e{c}{s}", .{ mantissa, exp_sign, digits });
            }
            return raw;
        }
        const raw = try std.fmt.allocPrint(allocator, "{d}", .{f});
        if (std.mem.indexOfScalar(u8, raw, '.') == null) {
            return std.fmt.allocPrint(allocator, "{s}.0", .{raw});
        }
        return raw;
    }

    pub fn str(self: Value, allocator: Allocator) Allocator.Error![]const u8 {
        switch (self) {
            .none => return "None",
            .bool => |b| return if (b) "True" else "False",
            .int => |i| return std.fmt.allocPrint(allocator, "{d}", .{i}),
            .bignum => |b| return b.toString(allocator),
            .float => |f| return formatPythonFloat(allocator, f),
            .complex => |c| {
                const fmtComplexPart = struct {
                    fn go(alloc: Allocator, v: f64) Allocator.Error![]const u8 {
                        if (std.math.isFinite(v) and @floor(v) == v and @abs(v) < 1e15) {
                            const iv: i64 = @intFromFloat(v);
                            if (iv == 0 and std.math.signbit(v)) return alloc.dupe(u8, "-0");
                            return std.fmt.allocPrint(alloc, "{d}", .{iv});
                        }
                        return formatPythonFloat(alloc, v);
                    }
                }.go;
                if (c.re == 0.0 and !std.math.signbit(c.re)) {
                    const im_s = try fmtComplexPart(allocator, c.im);
                    return std.fmt.allocPrint(allocator, "{s}j", .{im_s});
                }
                const re_s = try fmtComplexPart(allocator, c.re);
                const im_s = try fmtComplexPart(allocator, @abs(c.im));
                const sign: u8 = if (c.im < 0.0) '-' else '+';
                return std.fmt.allocPrint(allocator, "({s}{c}{s}j)", .{ re_s, sign, im_s });
            },
            .string => |s| return s.bytes,
            .bytes => |by| {
                var buf: std.ArrayList(u8) = .empty;
                if (by.is_bytearray) {
                    try buf.appendSlice(allocator, "bytearray(b'");
                } else {
                    try buf.appendSlice(allocator, "b'");
                }
                for (by.bytes) |b| {
                    if (b == '\\') {
                        try buf.appendSlice(allocator, "\\\\");
                    } else if (b == '\'') {
                        try buf.appendSlice(allocator, "\\'");
                    } else if (b == '\n') {
                        try buf.appendSlice(allocator, "\\n");
                    } else if (b == '\r') {
                        try buf.appendSlice(allocator, "\\r");
                    } else if (b == '\t') {
                        try buf.appendSlice(allocator, "\\t");
                    } else if (b >= 32 and b < 127) {
                        try buf.append(allocator, b);
                    } else {
                        var hbuf: [4]u8 = undefined;
                        const hx = std.fmt.bufPrint(&hbuf, "\\x{x:0>2}", .{b}) catch "\\x00";
                        try buf.appendSlice(allocator, hx);
                    }
                }
                try buf.append(allocator, '\'');
                if (by.is_bytearray) try buf.append(allocator, ')');
                return buf.toOwnedSlice(allocator);
            },
            .list => |l| {
                var buf: std.ArrayList(u8) = .empty;
                try buf.append(allocator, '[');
                var i: usize = 0;
                while (i < l.len) : (i += 1) {
                    if (i > 0) try buf.appendSlice(allocator, ", ");
                    const rep = try l.get(i).repr(allocator);
                    try buf.appendSlice(allocator, rep);
                }
                try buf.append(allocator, ']');
                return buf.toOwnedSlice(allocator);
            },
            .tuple => |t| {
                var buf: std.ArrayList(u8) = .empty;
                try buf.append(allocator, '(');
                for (t.items, 0..) |item, i| {
                    if (i > 0) try buf.appendSlice(allocator, ", ");
                    const rep = try item.repr(allocator);
                    try buf.appendSlice(allocator, rep);
                }
                if (t.items.len == 1) try buf.append(allocator, ',');
                try buf.append(allocator, ')');
                return buf.toOwnedSlice(allocator);
            },
            .dict => |d| {
                var buf: std.ArrayList(u8) = .empty;
                try buf.append(allocator, '{');
                var first = true;
                for (d.entries.items) |entry| {
                    if (!entry.occupied) continue;
                    if (!first) try buf.appendSlice(allocator, ", ");
                    first = false;
                    const k_rep = try entry.key.repr(allocator);
                    const v_rep = try entry.val.repr(allocator);
                    try buf.appendSlice(allocator, k_rep);
                    try buf.appendSlice(allocator, ": ");
                    try buf.appendSlice(allocator, v_rep);
                }
                try buf.append(allocator, '}');
                return buf.toOwnedSlice(allocator);
            },
            .set => |s| {
                if (s.live_count == 0) return if (s.is_frozen) "frozenset()" else "set()";
                var buf: std.ArrayList(u8) = .empty;
                if (s.is_frozen) {
                    try buf.appendSlice(allocator, "frozenset({");
                } else {
                    try buf.append(allocator, '{');
                }
                var first = true;
                for (s.entries.items) |entry| {
                    if (!entry.occupied) continue;
                    if (!first) try buf.appendSlice(allocator, ", ");
                    first = false;
                    const rep = try entry.key.repr(allocator);
                    try buf.appendSlice(allocator, rep);
                }
                try buf.append(allocator, '}');
                if (s.is_frozen) try buf.append(allocator, ')');
                return buf.toOwnedSlice(allocator);
            },
            .range => |r| {
                if (r.step == 1) {
                    return std.fmt.allocPrint(allocator, "range({d}, {d})", .{ r.start, r.stop });
                }
                return std.fmt.allocPrint(allocator, "range({d}, {d}, {d})", .{ r.start, r.stop, r.step });
            },
            .function => |f| return std.fmt.allocPrint(allocator, "<function {s}>", .{f.name}),
            .builtin => |b| return std.fmt.allocPrint(allocator, "<built-in function {s}>", .{b.name}),
            .class => |c| return std.fmt.allocPrint(allocator, "<class '{s}'>", .{c.name}),
            .instance => |ins| return std.fmt.allocPrint(allocator, "<__main__.{s} object at 0x{x}>", .{ ins.class.name, @intFromPtr(ins) }),
            .bound_method => return "<bound method>",
            .descriptor => return "<descriptor>",
            .super_obj => return "<super>",
            .exception => |ex| return ex.message,
            .module => |m| return std.fmt.allocPrint(allocator, "<module '{s}'>", .{m.name}),
            .iterator => return "<iterator object>",
            .generator => |g| return std.fmt.allocPrint(allocator, "<generator object {s}>", .{g.name}),
            .coroutine => |co| return std.fmt.allocPrint(allocator, "<coroutine object {s}>", .{co.name}),
            .thread => |t| return std.fmt.allocPrint(allocator, "<Thread({s}, ident={d}, {s})>", .{ t.name, t.ident, if (t.is_alive) "alive" else "stopped" }),
            .lock => |l| return std.fmt.allocPrint(allocator, "<{s} _thread.lock object at 0x{x}>", .{ if (l.is_locked) "locked" else "unlocked", @intFromPtr(l) }),
            .semaphore => |s| return std.fmt.allocPrint(allocator, "<_thread.Semaphore object at 0x{x}>", .{@intFromPtr(s)}),
            .event => |e| return std.fmt.allocPrint(allocator, "<threading.Event object at 0x{x} is_set={s}>", .{ @intFromPtr(e), if (e.isSet()) "True" else "False" }),
            .future => |f| return std.fmt.allocPrint(allocator, "<Future at 0x{x} state={s}>", .{ @intFromPtr(f), if (f.event.isSet()) "finished" else "pending" }),
            .thread_pool => |p| return std.fmt.allocPrint(allocator, "<ThreadPoolExecutor max_workers={d}>", .{p.max_workers}),
            .c_dll => |d| return std.fmt.allocPrint(allocator, "<CDLL '{s}', handle 0x{x}>", .{ d.name, @intFromPtr(d) }),
            .c_func => |cf| return std.fmt.allocPrint(allocator, "<_FuncPtr '{s}'>", .{cf.name}),
            .c_type => |ct| return std.fmt.allocPrint(allocator, "<class 'ctypes.{s}'>", .{ct.name()}),
            .file => |fl| return std.fmt.allocPrint(allocator, "<_io.TextIOWrapper name='{s}' mode='{s}' encoding='utf-8'>", .{ fl.path, fl.mode }),
            .socket => |s| return std.fmt.allocPrint(allocator, "<socket.socket fd={?d}, family={d}, type={d}>", .{ s.handle, s.family, s.type }),
            .return_flow => return "return",
            .break_flow => return "break",
            .continue_flow => return "continue",
        }
    }

    /// Python string repr() respecting single vs double quotes when string contains `'`.
    pub fn repr(self: Value, allocator: Allocator) Allocator.Error![]const u8 {
        if (self == .string) {
            const bytes = self.string.bytes;
            const has_sq = std.mem.indexOfScalar(u8, bytes, '\'') != null;
            const has_dq = std.mem.indexOfScalar(u8, bytes, '"') != null;
            const quote: u8 = if (has_sq and !has_dq) '"' else '\'';
            var buf: std.ArrayList(u8) = .empty;
            try buf.append(allocator, quote);
            for (bytes) |c| {
                if (c == '\\') {
                    try buf.appendSlice(allocator, "\\\\");
                } else if (c == quote) {
                    try buf.append(allocator, '\\');
                    try buf.append(allocator, quote);
                } else if (c == '\n') {
                    try buf.appendSlice(allocator, "\\n");
                } else if (c == '\r') {
                    try buf.appendSlice(allocator, "\\r");
                } else if (c == '\t') {
                    try buf.appendSlice(allocator, "\\t");
                } else {
                    try buf.append(allocator, c);
                }
            }
            try buf.append(allocator, quote);
            return buf.toOwnedSlice(allocator);
        }
        return self.str(allocator);
    }
};

fn floatEqInt(f: f64, i: i64) bool {
    if (std.math.isNan(f) or std.math.isInf(f) or f != @trunc(f)) return false;
    // IEEE-754 double can represent 2^63 accurately as 9223372036854775808.0 (outside signed i64)
    if (f < -9223372036854775808.0 or f >= 9223372036854775808.0) return false;
    const fi: i64 = @intFromFloat(f);
    return fi == i;
}

fn compareIntWithFloat(i: i64, f: f64) ?std.math.Order {
    if (std.math.isNan(f)) return null;
    if (f == std.math.inf(f64)) return .lt;
    if (f == -std.math.inf(f64)) return .gt;
    if (f >= 9223372036854775808.0) return .lt;
    if (f < -9223372036854775808.0) return .gt;
    const tr = @trunc(f);
    const fi: i64 = @intFromFloat(tr);
    if (i < fi) return .lt;
    if (i > fi) return .gt;
    if (f > tr) return .lt;
    if (f < tr) return .gt;
    return .eq;
}

fn compareBigWithFloat(b: *PyBigInt, f: f64) ?std.math.Order {
    if (std.math.isNan(f)) return null;
    if (f == std.math.inf(f64)) return .lt;
    if (f == -std.math.inf(f64)) return .gt;
    const bf_tup = b.managed.toFloat(f64, .nearest_even);
    const bf = bf_tup[0];
    if (bf < f) return .lt;
    if (bf > f) return .gt;
    if (bf_tup[1] == .exact) return .eq;
    // Compare precisely if quantized to same double
    var frac_m = std.math.big.int.Managed.initSet(b.managed.allocator, 0) catch return .eq;
    defer frac_m.deinit();
    const tr = @trunc(f);
    if (tr >= -9223372036854775808.0 and tr < 9223372036854775808.0) {
        frac_m.set(@as(i64, @intFromFloat(tr))) catch return .eq;
        const ord = b.managed.order(frac_m);
        if (ord != .eq) return ord;
        if (f > tr) return .lt;
        if (f < tr) return .gt;
        return .eq;
    }
    return .eq;
}

// ---------- Overflow-Safe BigInt & Arithmetic Helpers ----------

pub fn normalizeBig(allocator: Allocator, m_ptr: *std.math.big.int.Managed) !Value {
    if (m_ptr.toInt(i64)) |iv| {
        m_ptr.deinit();
        return Value.makeInt(iv);
    } else |_| {
        return .{ .bignum = try PyBigInt.initFromManaged(allocator, m_ptr.*) };
    }
}

pub fn bigAdd(allocator: Allocator, a: Value, b: Value) !Value {
    const ai = a.asIntLike();
    const bi = b.asIntLike();
    if (ai != null and bi != null) {
        const res = @addWithOverflow(ai.?, bi.?);
        if (res[1] == 0) {
            @branchHint(.likely);
            return Value.makeInt(res[0]);
        }
    }
    var am = try valueToManaged(allocator, a);
    var bm = try valueToManaged(allocator, b);
    defer am.deinit();
    defer bm.deinit();
    var out = try std.math.big.int.Managed.init(allocator);
    try out.add(&am, &bm);
    return normalizeBig(allocator, &out);
}

pub fn bigSub(allocator: Allocator, a: Value, b: Value) !Value {
    const ai = a.asIntLike();
    const bi = b.asIntLike();
    if (ai != null and bi != null) {
        const res = @subWithOverflow(ai.?, bi.?);
        if (res[1] == 0) {
            @branchHint(.likely);
            return Value.makeInt(res[0]);
        }
    }
    var am = try valueToManaged(allocator, a);
    var bm = try valueToManaged(allocator, b);
    defer am.deinit();
    defer bm.deinit();
    var out = try std.math.big.int.Managed.init(allocator);
    try out.sub(&am, &bm);
    return normalizeBig(allocator, &out);
}

pub fn bigMul(allocator: Allocator, a: Value, b: Value) !Value {
    const ai = a.asIntLike();
    const bi = b.asIntLike();
    if (ai != null and bi != null) {
        const res = @mulWithOverflow(ai.?, bi.?);
        if (res[1] == 0) {
            @branchHint(.likely);
            return Value.makeInt(res[0]);
        }
    }
    var am = try valueToManaged(allocator, a);
    var bm = try valueToManaged(allocator, b);
    defer am.deinit();
    defer bm.deinit();
    var out = try std.math.big.int.Managed.init(allocator);
    try out.mul(&am, &bm);
    return normalizeBig(allocator, &out);
}

pub fn bigFloorDiv(allocator: Allocator, a: Value, b: Value) !Value {
    const ai = a.asIntLike();
    const bi = b.asIntLike();
    if (ai != null and bi != null) {
        if (bi.? == 0) return error.ZeroDivisionError;
        if (!(ai.? == std.math.minInt(i64) and bi.? == -1)) {
            return Value.makeInt(@divFloor(ai.?, bi.?));
        }
    }
    var am = try valueToManaged(allocator, a);
    var bm = try valueToManaged(allocator, b);
    defer am.deinit();
    defer bm.deinit();
    if (bm.eqlZero()) return error.ZeroDivisionError;
    var q = try std.math.big.int.Managed.init(allocator);
    var r = try std.math.big.int.Managed.init(allocator);
    defer r.deinit();
    try q.divFloor(&r, &am, &bm);
    return normalizeBig(allocator, &q);
}

pub fn bigMod(allocator: Allocator, a: Value, b: Value) !Value {
    const ai = a.asIntLike();
    const bi = b.asIntLike();
    if (ai != null and bi != null) {
        if (bi.? == 0) return error.ZeroDivisionError;
        return Value.makeInt(@mod(ai.?, bi.?));
    }
    var am = try valueToManaged(allocator, a);
    var bm = try valueToManaged(allocator, b);
    defer am.deinit();
    defer bm.deinit();
    if (bm.eqlZero()) return error.ZeroDivisionError;
    var q = try std.math.big.int.Managed.init(allocator);
    var r = try std.math.big.int.Managed.init(allocator);
    defer q.deinit();
    try q.divFloor(&r, &am, &bm);
    return normalizeBig(allocator, &r);
}

pub fn bigNeg(allocator: Allocator, a: Value) !Value {
    if (a.asIntLike()) |ai| {
        if (ai != std.math.minInt(i64)) return Value.makeInt(-ai);
    }
    var am = try valueToManaged(allocator, a);
    am.negate();
    return normalizeBig(allocator, &am);
}

pub fn bigPowInt(allocator: Allocator, base_val: Value, exp_val: Value) !Value {
    const exp_big = try valueToManaged(allocator, exp_val);
    var exp_mut = exp_big;
    defer exp_mut.deinit();

    if (!exp_mut.isPositive() and !exp_mut.eqlZero()) {
        // Negative exponent -> float
        const bf: f64 = switch (base_val) {
            .int => |iv| @floatFromInt(iv),
            .bool => |bv| if (bv) 1.0 else 0.0,
            .bignum => |bn| bn.managed.toFloat(f64, .nearest_even)[0],
            else => return error.TypeError,
        };
        const ef: f64 = exp_mut.toFloat(f64, .nearest_even)[0];
        if (bf == 0.0) return error.ZeroDivisionError;
        return Value.makeFloat(std.math.pow(f64, bf, ef));
    }
    const exp_u = exp_mut.toInt(u32) catch return error.Overflow;
    if (base_val.asIntLike()) |bi| {
        if (exp_u <= 62) {
            // Fast binary exponentiation with @mulWithOverflow
            var acc: i64 = 1;
            var b: i64 = bi;
            var e: u32 = exp_u;
            var overflowed = false;
            while (e > 0) : (e >>= 1) {
                if ((e & 1) != 0) {
                    const m = @mulWithOverflow(acc, b);
                    if (m[1] != 0) {
                        overflowed = true;
                        break;
                    }
                    acc = m[0];
                }
                if (e > 1) {
                    const s = @mulWithOverflow(b, b);
                    if (s[1] != 0) {
                        overflowed = true;
                        break;
                    }
                    b = s[0];
                }
            }
            if (!overflowed) return Value.makeInt(acc);
        }
    }
    var bm = try valueToManaged(allocator, base_val);
    defer bm.deinit();
    var out = try std.math.big.int.Managed.init(allocator);
    try out.pow(&bm, exp_u);
    return normalizeBig(allocator, &out);
}

pub fn bigModPow(allocator: Allocator, base_val: Value, exp_val: Value, mod_val: Value) !Value {
    const mi_opt = mod_val.asIntLike();
    const ei_opt = exp_val.asIntLike();
    const bi_opt = base_val.asIntLike();

    if (bi_opt != null and ei_opt != null and mi_opt != null) {
        const m_raw = mi_opt.?;
        if (m_raw == 0) return error.ValueError;
        if (ei_opt.? >= 0 and m_raw > 0 and m_raw <= (1 << 62)) {
            const m: i128 = m_raw;
            var b: i128 = @mod(@as(i128, bi_opt.?), m);
            var e: i64 = ei_opt.?;
            var res: i128 = @mod(@as(i128, 1), m);
            while (e > 0) : (e >>= 1) {
                if ((e & 1) != 0) res = @mod(res * b, m);
                b = @mod(b * b, m);
            }
            return Value.makeInt(@intCast(res));
        }
    }

    var bm = try valueToManaged(allocator, base_val);
    var em = try valueToManaged(allocator, exp_val);
    var mm = try valueToManaged(allocator, mod_val);
    defer bm.deinit();
    defer em.deinit();
    defer mm.deinit();
    if (mm.eqlZero()) return error.ValueError;
    if (!em.isPositive() and !em.eqlZero()) return error.ValueError;

    var q = try std.math.big.int.Managed.init(allocator);
    var r = try std.math.big.int.Managed.init(allocator);
    defer q.deinit();
    defer r.deinit();

    var base_cur = try std.math.big.int.Managed.init(allocator);
    defer base_cur.deinit();
    try q.divFloor(&base_cur, &bm, &mm);

    var one = try std.math.big.int.Managed.initSet(allocator, 1);
    defer one.deinit();
    var res = try std.math.big.int.Managed.init(allocator);
    try q.divFloor(&res, &one, &mm);

    var tmp = try std.math.big.int.Managed.init(allocator);
    defer tmp.deinit();

    var e_bits = em.bitCountAbs();
    const num_bits = e_bits;
    _ = &e_bits;
    var bit_i: usize = 0;
    while (bit_i < num_bits) : (bit_i += 1) {
        const limb_idx = bit_i / @bitSizeOf(usize);
        const bit_off: std.math.Log2Int(usize) = @intCast(bit_i % @bitSizeOf(usize));
        const is_set = (em.limbs[limb_idx] & (@as(usize, 1) << bit_off)) != 0;
        if (is_set) {
            try tmp.mul(&res, &base_cur);
            try q.divFloor(&res, &tmp, &mm);
        }
        if (bit_i + 1 < num_bits) {
            try tmp.sqr(&base_cur);
            try q.divFloor(&base_cur, &tmp, &mm);
        }
    }
    return normalizeBig(allocator, &res);
}

pub fn bigBitOp(allocator: Allocator, a: Value, b: Value, comptime kind: enum { bit_and, bit_or, bit_xor, lshift, rshift }) !Value {
    const ai = a.asIntLike();
    const bi = b.asIntLike();
    if (ai != null and bi != null) {
        switch (kind) {
            .bit_and => return Value.makeInt(ai.? & bi.?),
            .bit_or => return Value.makeInt(ai.? | bi.?),
            .bit_xor => return Value.makeInt(ai.? ^ bi.?),
            .lshift => {
                if (bi.? < 0) return error.ValueError;
                if (bi.? < 63) {
                    const sh_amt: u6 = @intCast(bi.?);
                    const shifted = @shlWithOverflow(ai.?, sh_amt);
                    if (shifted[1] == 0) return Value.makeInt(shifted[0]);
                }
            },
            .rshift => {
                if (bi.? < 0) return error.ValueError;
                const amt: u6 = @intCast(@min(bi.?, 63));
                return Value.makeInt(ai.? >> amt);
            },
        }
    }
    var am = try valueToManaged(allocator, a);
    var bm = try valueToManaged(allocator, b);
    defer am.deinit();
    defer bm.deinit();
    var out = try std.math.big.int.Managed.init(allocator);
    switch (kind) {
        .bit_and => try out.bitAnd(&am, &bm),
        .bit_or => try out.bitOr(&am, &bm),
        .bit_xor => try out.bitXor(&am, &bm),
        .lshift => {
            const s = bm.toInt(usize) catch return error.ValueError;
            try out.shiftLeft(&am, s);
        },
        .rshift => {
            const s = bm.toInt(usize) catch return error.ValueError;
            try out.shiftRight(&am, s);
        },
    }
    return normalizeBig(allocator, &out);
}

pub fn valueToManaged(allocator: Allocator, v: Value) !std.math.big.int.Managed {
    return switch (v) {
        .int => |i| std.math.big.int.Managed.initSet(allocator, i),
        .bool => |b| std.math.big.int.Managed.initSet(allocator, if (b) @as(i64, 1) else 0),
        .bignum => |bn| bn.managed.cloneWithDifferentAllocator(allocator),
        else => error.TypeError,
    };
}

/// Wire GC callbacks for runtime value traversal and reclamation.
pub fn attachGcTrace(heap: *GcHeap, ctx: *anyopaque, mark_roots_fn: *const fn (*GcHeap, *anyopaque) void) void {
    heap.root_ctx = ctx;
    heap.trace = .{
        .mark_roots = mark_roots_fn,
        .mark_obj = gcMarkObj,
        .free_obj = gcFreeObj,
        .obj_addr = gcObjAddr,
    };
    active_gc = heap;
}

fn gcObjAddr(obj: *GcObj) usize {
    return switch (obj.kind) {
        .string => @intFromPtr(@as(*PyString, @fieldParentPtr("gc", obj))),
        .list => @intFromPtr(@as(*PyList, @fieldParentPtr("gc", obj))),
        .tuple => @intFromPtr(@as(*PyTuple, @fieldParentPtr("gc", obj))),
        .dict => @intFromPtr(@as(*PyDict, @fieldParentPtr("gc", obj))),
        .set => @intFromPtr(@as(*PySet, @fieldParentPtr("gc", obj))),
        .range => @intFromPtr(@as(*PyRange, @fieldParentPtr("gc", obj))),
        .complex => @intFromPtr(@as(*PyComplex, @fieldParentPtr("gc", obj))),
        .bytes => @intFromPtr(@as(*PyBytes, @fieldParentPtr("gc", obj))),
        .instance => @intFromPtr(@as(*PyInstance, @fieldParentPtr("gc", obj))),
        .bound_method => @intFromPtr(@as(*PyBoundMethod, @fieldParentPtr("gc", obj))),
        .bigint => @intFromPtr(@as(*PyBigInt, @fieldParentPtr("gc", obj))),
        .iterator => @intFromPtr(@as(*PyIterator, @fieldParentPtr("gc", obj))),
    };
}

pub fn markValue(heap: *GcHeap, v: Value) void {
    switch (v) {
        .string => |p| heap.markObj(&p.gc),
        .list => |p| heap.markObj(&p.gc),
        .tuple => |p| heap.markObj(&p.gc),
        .dict => |p| heap.markObj(&p.gc),
        .set => |p| heap.markObj(&p.gc),
        .range => |p| heap.markObj(&p.gc),
        .complex => |p| heap.markObj(&p.gc),
        .bytes => |p| heap.markObj(&p.gc),
        .instance => |p| heap.markObj(&p.gc),
        .bound_method => |p| heap.markObj(&p.gc),
        .bignum => |p| heap.markObj(&p.gc),
        .iterator => |p| heap.markObj(&p.gc),
        else => {},
    }
}

fn gcMarkObj(heap: *GcHeap, obj: *GcObj) void {
    switch (obj.kind) {
        .list => {
            const l: *PyList = @fieldParentPtr("gc", obj);
            if (l.kind == .generic) {
                for (l.genericSlice()) |it| markValue(heap, it);
            }
        },
        .tuple => {
            const t: *PyTuple = @fieldParentPtr("gc", obj);
            for (t.items) |it| markValue(heap, it);
        },
        .dict => {
            const d: *PyDict = @fieldParentPtr("gc", obj);
            for (d.entries.items) |e| {
                if (e.occupied) {
                    markValue(heap, e.key);
                    markValue(heap, e.val);
                }
            }
        },
        .set => {
            const s: *PySet = @fieldParentPtr("gc", obj);
            for (s.entries.items) |e| {
                if (e.occupied) markValue(heap, e.key);
            }
        },
        .instance => {
            const ins: *PyInstance = @fieldParentPtr("gc", obj);
            var i: u8 = 0;
            while (i < ins.inline_count) : (i += 1) {
                markValue(heap, ins.inline_slots[i].val);
            }
            if (ins.attributes) |*attrs| {
                var it = attrs.valueIterator();
                while (it.next()) |vp| markValue(heap, vp.*);
            }
        },
        .bound_method => {
            const bm: *PyBoundMethod = @fieldParentPtr("gc", obj);
            markValue(heap, bm.instance);
            markValue(heap, bm.function);
        },
        .iterator => {
            const it: *PyIterator = @fieldParentPtr("gc", obj);
            switch (it.kind) {
                .list => |l| heap.markObj(&l.list.gc),
                .dict => |d| heap.markObj(&d.dict.gc),
                .enumerate => |en| heap.markObj(&en.inner.gc),
                else => {},
            }
        },
        .string, .range, .complex, .bytes, .bigint => {},
    }
}

fn gcFreeObj(heap: *GcHeap, obj: *GcObj) gc_mod.FreeResult {
    switch (obj.kind) {
        .string => {
            const s: *PyString = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(s);
            var b: usize = @sizeOf(PyString);
            if (s.cap > 0) {
                const ptr: [*]u8 = @constCast(s.bytes.ptr);
                heap.allocator.free(ptr[0..s.cap]);
                b += s.cap;
            }
            heap.allocator.destroy(s);
            return .{ .bytes = b, .payload_addr = addr };
        },
        .list => {
            const l: *PyList = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(l);
            const b = @sizeOf(PyList) + l.freeBacking();
            heap.allocator.destroy(l);
            return .{ .bytes = b, .payload_addr = addr };
        },
        .tuple => {
            const t: *PyTuple = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(t);
            var b: usize = @sizeOf(PyTuple);
            if (t.allocator) |a| {
                b += t.items.len * @sizeOf(Value);
                a.free(t.items);
            }
            heap.allocator.destroy(t);
            return .{ .bytes = b, .payload_addr = addr };
        },
        .dict => {
            const d: *PyDict = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(d);
            const b = @sizeOf(PyDict) + d.freeBacking();
            heap.allocator.destroy(d);
            return .{ .bytes = b, .payload_addr = addr };
        },
        .set => {
            const s: *PySet = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(s);
            const b = @sizeOf(PySet) + s.freeBacking();
            heap.allocator.destroy(s);
            return .{ .bytes = b, .payload_addr = addr };
        },
        .range => {
            const r: *PyRange = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(r);
            heap.allocator.destroy(r);
            return .{ .bytes = @sizeOf(PyRange), .payload_addr = addr };
        },
        .complex => {
            const c: *PyComplex = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(c);
            heap.allocator.destroy(c);
            return .{ .bytes = @sizeOf(PyComplex), .payload_addr = addr };
        },
        .bytes => {
            const by: *PyBytes = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(by);
            const b = @sizeOf(PyBytes) + by.bytes.len;
            heap.allocator.free(by.bytes);
            heap.allocator.destroy(by);
            return .{ .bytes = b, .payload_addr = addr };
        },
        .instance => {
            const ins: *PyInstance = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(ins);
            if (ins.attributes) |*attrs| attrs.deinit();
            heap.allocator.destroy(ins);
            return .{ .bytes = @sizeOf(PyInstance), .payload_addr = addr };
        },
        .bound_method => {
            const bm: *PyBoundMethod = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(bm);
            heap.allocator.destroy(bm);
            return .{ .bytes = @sizeOf(PyBoundMethod), .payload_addr = addr };
        },
        .bigint => {
            const bi: *PyBigInt = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(bi);
            const b = @sizeOf(PyBigInt) + bi.managed.limbs.len * @sizeOf(usize);
            bi.managed.deinit();
            heap.allocator.destroy(bi);
            return .{ .bytes = b, .payload_addr = addr };
        },
        .iterator => {
            const it: *PyIterator = @fieldParentPtr("gc", obj);
            const addr = @intFromPtr(it);
            heap.allocator.destroy(it);
            return .{ .bytes = @sizeOf(PyIterator), .payload_addr = addr };
        },
    }
}
