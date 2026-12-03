const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const GcKind = enum(u8) {
    string,
    list,
    tuple,
    dict,
    set,
    range,
    complex,
    bytes,
    instance,
    bound_method,
    bigint,
    iterator,
};

pub const GcObj = struct {
    next: ?*GcObj = null,
    marked: bool = false,
    immortal: bool = false,
    kind: GcKind,
};

pub const GcStats = struct {
    collections: usize = 0,
    bytes_freed: usize = 0,
    objects_freed: usize = 0,
};

pub const FreeResult = struct {
    bytes: usize,
    payload_addr: usize,
};

pub const TraceFns = struct {
    mark_obj: *const fn (heap: *GcHeap, obj: *GcObj) void,
    free_obj: *const fn (heap: *GcHeap, obj: *GcObj) FreeResult,
    mark_roots: *const fn (heap: *GcHeap, ctx: *anyopaque) void,
    obj_addr: *const fn (obj: *GcObj) usize,
};

pub const GcHeap = struct {
    allocator: Allocator,
    head: ?*GcObj = null,
    ptrs: std.AutoHashMapUnmanaged(usize, *GcObj) = .empty,
    worklist: std.ArrayList(*GcObj) = .empty,
    bytes_allocated: usize = 0,
    next_gc: usize = 8 * 1024 * 1024, // 8 MB initial GC threshold: low RSS with zero impact on compute loops
    min_ptr: usize = std.math.maxInt(usize),
    max_ptr: usize = 0,
    marked_count: usize = 0,
    tombstones: usize = 0,
    stack_top: usize = 0,
    disable_depth: u32 = 0,
    collecting: bool = false,
    stats: GcStats = .{},
    trace: ?TraceFns = null,
    root_ctx: ?*anyopaque = null,

    pub fn init(allocator: Allocator) GcHeap {
        var dummy: usize = 0;
        const addr = @intFromPtr(&dummy);
        return .{
            .allocator = allocator,
            .stack_top = addr,
        };
    }

    pub fn deinit(self: *GcHeap) void {
        var cur = self.head;
        while (cur) |obj| {
            const next = obj.next;
            if (self.trace) |tr| {
                _ = tr.free_obj(self, obj);
            }
            cur = next;
        }
        self.head = null;
        self.ptrs.deinit(self.allocator);
        self.worklist.deinit(self.allocator);
    }

    pub inline fn captureStackTop(self: *GcHeap, local_ptr: *const anyopaque) void {
        const addr = @intFromPtr(local_ptr);
        if (addr > self.stack_top) {
            self.stack_top = addr;
        }
    }

    pub inline fn register(self: *GcHeap, obj: *GcObj, payload_addr: usize, size_bytes: usize) !void {
        if (obj.immortal) return;
        obj.next = self.head;
        obj.marked = false;
        self.head = obj;
        try self.ptrs.put(self.allocator, payload_addr, obj);
        if (payload_addr < self.min_ptr) self.min_ptr = payload_addr;
        if (payload_addr > self.max_ptr) self.max_ptr = payload_addr;
        self.bytes_allocated += size_bytes;
    }

    pub inline fn accountBytes(self: *GcHeap, delta_add: usize, delta_sub: usize) void {
        self.bytes_allocated = (self.bytes_allocated + delta_add) -| delta_sub;
    }

    pub inline fn shouldCollect(self: *const GcHeap) bool {
        if (self.bytes_allocated >= self.next_gc) {
            @branchHint(.cold);
            return self.disable_depth == 0 and !self.collecting and self.trace != null and self.root_ctx != null;
        }
        return false;
    }

    pub inline fn markObj(self: *GcHeap, obj: *GcObj) void {
        if (obj.immortal or obj.marked) return;
        obj.marked = true;
        self.marked_count += 1;
        self.worklist.append(self.allocator, obj) catch {};
    }

    pub inline fn markPtr(self: *GcHeap, addr: usize) void {
        if (addr < self.min_ptr or addr > self.max_ptr or (addr & 0x7) != 0) return;
        if (self.ptrs.get(addr)) |obj| {
            self.markObj(obj);
        }
    }

    pub fn maybeCollect(self: *GcHeap) void {
        if (!self.shouldCollect()) return;
        self.collect();
    }

    pub noinline fn collect(self: *GcHeap) void {
        if (self.collecting or self.disable_depth > 0) return;
        const tr = self.trace orelse return;
        const ctx = self.root_ctx orelse return;

        self.collecting = true;
        defer self.collecting = false;

        // Spill callee-saved registers onto the C stack before scanning
        var r_rbx: usize = 0;
        var r_rbp: usize = 0;
        var r_r12: usize = 0;
        var r_r13: usize = 0;
        var r_r14: usize = 0;
        var r_r15: usize = 0;
        if (builtin.cpu.arch == .x86_64) {
            asm volatile (
                \\mov %%rbx, %[o0]
                \\mov %%rbp, %[o1]
                \\mov %%r12, %[o2]
                \\mov %%r13, %[o3]
                \\mov %%r14, %[o4]
                \\mov %%r15, %[o5]
                : [o0] "=r" (r_rbx),
                  [o1] "=r" (r_rbp),
                  [o2] "=r" (r_r12),
                  [o3] "=r" (r_r13),
                  [o4] "=r" (r_r14),
                  [o5] "=r" (r_r15),
            );
        }
        var reg_spill: [6]usize = .{ r_rbx, r_rbp, r_r12, r_r13, r_r14, r_r15 };
        std.mem.doNotOptimizeAway(&reg_spill);

        self.collectInner(tr, ctx, @intFromPtr(&reg_spill));
    }

    noinline fn collectInner(self: *GcHeap, tr: TraceFns, ctx: *anyopaque, stack_low: usize) void {
        self.marked_count = 0;

        // 1. Mark exact VM/Interpreter roots
        tr.mark_roots(self, ctx);

        // 2. Conservative C-stack scan validated strictly against known live GcObj payload addresses
        if (self.stack_top > stack_low and self.stack_top - stack_low < 16 * 1024 * 1024) {
            const aligned_low = (stack_low + 7) & ~@as(usize, 7);
            const aligned_high = self.stack_top & ~@as(usize, 7);
            if (aligned_high > aligned_low) {
                const count = (aligned_high - aligned_low) / @sizeOf(usize);
                const words: [*]const usize = @ptrFromInt(aligned_low);
                const lo_p = self.min_ptr;
                const hi_p = self.max_ptr;
                for (words[0..count]) |w| {
                    if (w >= lo_p and w <= hi_p and (w & 0x7) == 0) {
                        if (self.ptrs.get(w)) |obj| {
                            self.markObj(obj);
                        }
                    }
                }
            }
        }

        // 3. Drain grey worklist
        while (self.worklist.pop()) |obj| {
            tr.mark_obj(self, obj);
        }

        // 4. Sweep unmarked objects and reclaim memory cleanly
        const total_ptrs = self.ptrs.count();
        const expect_freed = total_ptrs -| self.marked_count;
        const batch_rebuild_ptrs = (total_ptrs > 0) and (expect_freed * 2 >= total_ptrs);

        var prev: ?*GcObj = null;
        var cur = self.head;
        var freed_bytes: usize = 0;
        var freed_objs: usize = 0;

        while (cur) |obj| {
            const next = obj.next;
            if (obj.marked or obj.immortal) {
                obj.marked = false;
                prev = obj;
                cur = next;
            } else {
                if (prev) |p| {
                    p.next = next;
                } else {
                    self.head = next;
                }
                const res = tr.free_obj(self, obj);
                if (!batch_rebuild_ptrs) {
                    _ = self.ptrs.remove(res.payload_addr);
                    self.tombstones += 1;
                }
                freed_bytes += res.bytes;
                freed_objs += 1;
                cur = next;
            }
        }

        // Prevent AutoHashMap tombstone buildup (`remove()` keeps tombstones and
        // increments `available`, causing O(cap) probe chains if not cleared).
        if (batch_rebuild_ptrs or (self.tombstones * 2 >= self.ptrs.capacity() and self.ptrs.capacity() > 0)) {
            self.ptrs.clearRetainingCapacity();
            self.tombstones = 0;
            self.min_ptr = std.math.maxInt(usize);
            self.max_ptr = 0;
            var rc = self.head;
            while (rc) |robj| : (rc = robj.next) {
                const raddr = tr.obj_addr(robj);
                self.ptrs.put(self.allocator, raddr, robj) catch {};
                if (raddr < self.min_ptr) self.min_ptr = raddr;
                if (raddr > self.max_ptr) self.max_ptr = raddr;
            }
        }

        self.bytes_allocated -|= freed_bytes;
        self.stats.collections += 1;
        self.stats.bytes_freed += freed_bytes;
        self.stats.objects_freed += freed_objs;
        self.next_gc = @max(self.bytes_allocated * 2, 8 * 1024 * 1024);
    }
};
