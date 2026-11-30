//! Assemble decoded chunks into an instance tree (class, name, parent,
//! source) and recover script sources.

const std = @import("std");
const rbxm = @import("rbxm.zig");
const extract = @import("extract.zig");
const Allocator = std.mem.Allocator;

pub const Error = extract.Error || error{ OutOfMemory, InvalidModel };

pub const Instance = struct {
    class: []const u8,
    name: []const u8 = "",
    source: ?[]const u8 = null,
    parent: ?usize = null,
    children: std.ArrayList(usize) = .empty,
};

pub const Model = struct {
    a: Allocator,
    instances: std.ArrayList(Instance) = .empty,
    roots: std.ArrayList(usize) = .empty,

    pub fn deinit(self: *Model) void {
        for (self.instances.items) |*inst| inst.children.deinit(self.a);
        self.instances.deinit(self.a);
        self.roots.deinit(self.a);
    }
};

/// Read the leading `u32 type_id` of a PROP chunk body, then the property name
/// as a binary string. Returns null if the header is malformed.
pub const PropHeader = struct { type_id: u32, name: []const u8, binary_type: u8 };

pub fn propHeader(body: []const u8) ?PropHeader {
    if (body.len < 9) return null;
    const type_id = std.mem.readInt(u32, body[0..4], .little);
    const name_len = std.mem.readInt(u32, body[4..8], .little);
    if (8 + name_len + 1 > body.len) return null;
    return .{
        .type_id = type_id,
        .name = body[8 .. 8 + name_len],
        .binary_type = body[8 + name_len],
    };
}

/// Apply all string-typed PROP chunks whose name is `want` (e.g. "Name" or
/// "Source") onto the instances of their class.
fn applyStringProp(
    a: Allocator,
    model: *Model,
    ranges: []const TypeSlot,
    chunk_body: []const u8,
    comptime want: []const u8,
    comptime is_source: bool,
) !void {
    const hdr = propHeader(chunk_body) orelse return;
    if (!std.mem.eql(u8, hdr.name, want)) return;
    const want_type: u8 = if (is_source) 0x1d else 0x01;
    if (hdr.binary_type != want_type) return;
    const slot = ranges[hdr.type_id];
    if (slot.count == 0) return;

    var strs = try extract.readStrings(a, chunk_body, slot.count);
    defer strs.deinit(a);

    const available = @min(strs.count, slot.count);
    for (0..available) |i| {
        const s = strs.get(i);
        if (is_source) {
            if (s.len == 0) continue;
            model.instances.items[slot.start + i].source = try a.dupe(u8, s);
        } else {
            model.instances.items[slot.start + i].name = try a.dupe(u8, s);
        }
    }
}

pub const TypeSlot = struct { start: usize = 0, count: usize = 0 };

/// Build the tree from a decoded file.
pub fn build(a: Allocator, file: rbxm.File) !Model {
    var model = Model{ .a = a };
    errdefer model.deinit();

    var ref_index = std.AutoHashMap(i32, usize).init(a);
    defer ref_index.deinit();

    const slots = try a.alloc(TypeSlot, file.num_types);
    defer a.free(slots);
    @memset(slots, .{});

    // Pass 1: materialise instances from every INST chunk.
    for (file.chunks) |chunk| {
        if (!chunk.is("INST")) continue;
        const inst = try extract.readInst(a, chunk.data);
        defer {
            a.free(inst.name);
            a.free(inst.referents);
        }
        const start = model.instances.items.len;
        for (inst.referents) |ref| {
            try model.instances.append(a, .{ .class = inst.name });
            try ref_index.put(ref, model.instances.items.len - 1);
        }
        slots[inst.id] = .{ .start = start, .count = inst.referents.len };
    }

    // Pass 2: parent links.
    if (file.chunk("PRNT")) |chunk| {
        const prnt = try extract.readPrnt(a, chunk.data);
        defer {
            a.free(prnt.subjects);
            a.free(prnt.parents);
        }
        for (prnt.subjects, prnt.parents) |subject, parent| {
            const child_idx = ref_index.get(subject) orelse continue;
            if (parent == -1) {
                model.instances.items[child_idx].parent = null;
                try model.roots.append(a, child_idx);
                continue;
            }
            const parent_idx = ref_index.get(parent) orelse {
                try model.roots.append(a, child_idx);
                continue;
            };
            model.instances.items[child_idx].parent = parent_idx;
            try model.instances.items[parent_idx].children.append(a, child_idx);
        }
    }

    // Pass 3: Name and Source properties.
    for (file.chunks) |chunk| {
        if (!chunk.is("PROP")) continue;
        try applyStringProp(a, &model, slots, chunk.data, "Name", false);
        try applyStringProp(a, &model, slots, chunk.data, "Source", true);
    }

    return model;
}
