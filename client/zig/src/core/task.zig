const std = @import("std");
const seal = @import("seal.zig");

pub const Status = enum {
    todo,
    in_progress,
    done,
    cancelled,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Status {
        const s = try std.json.innerParse([]const u8, allocator, source, options);
        return std.meta.stringToEnum(Status, s) orelse .todo;
    }
};

pub const Priority = enum {
    none,
    low,
    medium,
    high,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Priority {
        const s = try std.json.innerParse([]const u8, allocator, source, options);
        return std.meta.stringToEnum(Priority, s) orelse .none;
    }
};

pub const Content = struct {
    title: []const u8,
    description: []const u8 = "",
    status: Status = .todo,
    priority: Priority = .none,
    child_ids: [][]const u8 = &.{},
    tags: [][]const u8 = &.{},
    due_at: ?i64 = null,
    scheduled_at: ?i64 = null,
};

// `version` comes from the envelope, the timestamps from the payload.
pub const Meta = struct {
    created_at: i64 = 0,
    updated_at: i64 = 0,
    completed_at: ?i64 = null,
    version: u64 = 0,
};

// Why a payload did not read (schema/SCHEMA.md → Reading).
pub const Unreadable = enum { not_ciphertext, does_not_decrypt, not_a_task };

pub const Task = struct {
    id: []const u8,
    content: Content,
    meta: Meta,
    // Set when the payload did not read; such a task can be deleted, never updated.
    unreadable: ?Unreadable = null,

    // `show --json`: `{id, content, meta}`, plus the reason's tag as `unreadable` only when
    // it is set.
    pub fn jsonStringify(self: Task, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(self.id);
        try jw.objectField("content");
        try jw.write(self.content);
        try jw.objectField("meta");
        try jw.write(self.meta);
        if (self.unreadable) |why| {
            try jw.objectField("unreadable");
            try jw.write(why);
        }
        try jw.endObject();
    }
};

// A title is blank if it holds nothing but space, tab, CR and LF.
pub fn isBlank(s: []const u8) bool {
    return std.mem.trim(u8, s, " \t\r\n").len == 0;
}

// The payload as read: every key optional, so an absent key and `null` both give the default.
const PayloadIn = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    status: ?Status = null,
    priority: ?Priority = null,
    child_ids: ?[][]const u8 = null,
    tags: ?[][]const u8 = null,
    due_at: ?i64 = null,
    scheduled_at: ?i64 = null,
    created_at: ?i64 = null,
    updated_at: ?i64 = null,
    completed_at: ?i64 = null,
};

// Opens one task's payload under `key`, then decodes it. A payload that does not read gives
// an unreadable task; only OutOfMemory fails.
pub fn fromWire(alloc: std.mem.Allocator, key: [32]u8, id: []const u8, version: u64, payload: []const u8) !Task {
    const plaintext = seal.open(alloc, key, id, payload) catch |err| return .{
        .id = id,
        .content = .{ .title = "" },
        .meta = .{ .version = version },
        .unreadable = switch (err) {
            error.NotCiphertext => .not_ciphertext,
            error.DoesNotDecrypt => .does_not_decrypt,
            error.OutOfMemory => return error.OutOfMemory,
        },
    };
    defer alloc.free(plaintext); // decodePayload copies every string it keeps
    return decodePayload(alloc, id, version, plaintext);
}

// Decodes one plaintext payload by the reading rules of schema/SCHEMA.md; one that does not
// decode gives a `not_a_task` task. Only OutOfMemory fails. The result's strings come from
// `alloc`, except `id`, which is the argument itself.
pub fn decodePayload(alloc: std.mem.Allocator, id: []const u8, version: u64, plaintext: []const u8) !Task {
    const p = std.json.parseFromSliceLeaky(PayloadIn, alloc, plaintext, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .use_last,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .id = id, .content = .{ .title = "" }, .meta = .{ .version = version }, .unreadable = .not_a_task },
    };
    return .{
        .id = id,
        .content = .{
            .title = p.title orelse "",
            .description = p.description orelse "",
            .status = p.status orelse .todo,
            .priority = p.priority orelse .none,
            .child_ids = p.child_ids orelse &.{},
            .tags = p.tags orelse &.{},
            .due_at = p.due_at,
            .scheduled_at = p.scheduled_at,
        },
        .meta = .{
            .created_at = p.created_at orelse 0,
            .updated_at = p.updated_at orelse 0,
            .completed_at = p.completed_at,
            .version = version,
        },
    };
}

// The payload of `t`: its content and timestamps, flat, in the field order of SCHEMA.md.
pub fn encodePayload(alloc: std.mem.Allocator, t: Task) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var w = std.json.Stringify{ .writer = &aw.writer, .options = .{} };
    w.write(.{
        .title = t.content.title,
        .description = t.content.description,
        .status = t.content.status,
        .priority = t.content.priority,
        .child_ids = t.content.child_ids,
        .tags = t.content.tags,
        .due_at = t.content.due_at,
        .scheduled_at = t.content.scheduled_at,
        .created_at = t.meta.created_at,
        .updated_at = t.meta.updated_at,
        .completed_at = t.meta.completed_at,
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

const test_key: [32]u8 = @splat(7);

test "a payload round trips through encodePayload, seal and fromWire" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var kids = [_][]const u8{"B"};
    const in = Task{
        .id = "A",
        .content = .{ .title = "t \"quoted\"", .status = .done, .priority = .high, .child_ids = &kids, .due_at = 5 },
        .meta = .{ .created_at = 1, .updated_at = 2, .completed_at = 2, .version = 3 },
    };
    const payload = try seal.seal(a, test_key, @splat(1), "A", try encodePayload(a, in));
    const out = try fromWire(a, test_key, "A", 3, payload);
    try std.testing.expect(out.unreadable == null);
    try std.testing.expectEqualStrings("t \"quoted\"", out.content.title);
    try std.testing.expectEqual(Status.done, out.content.status);
    try std.testing.expectEqualStrings("B", out.content.child_ids[0]);
    try std.testing.expectEqual(@as(?i64, 5), out.content.due_at);
    try std.testing.expectEqual(in.meta, out.meta);
}

test "fromWire says why a payload is unreadable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const not_json = try seal.seal(a, test_key, @splat(1), "A", "not json");
    const cases = [_]struct { key: [32]u8, payload: []const u8, why: Unreadable }{
        .{ .key = test_key, .payload = "{\"title\":\"plaintext\"}", .why = .not_ciphertext },
        .{ .key = @splat(8), .payload = not_json, .why = .does_not_decrypt },
        .{ .key = test_key, .payload = not_json, .why = .not_a_task },
    };
    for (cases) |c| {
        const t = try fromWire(a, c.key, "A", 4, c.payload);
        try std.testing.expectEqual(c.why, t.unreadable.?);
        try std.testing.expectEqual(@as(u64, 4), t.meta.version);
    }
}

test "a plaintext that is not an object is not a task" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "null", "[]", "\"title\"", "not json" }) |raw| {
        const t = try decodePayload(arena.allocator(), "A", 4, raw);
        try std.testing.expectEqual(Unreadable.not_a_task, t.unreadable.?);
    }
}

test "show --json adds the reason's tag of an unreadable task only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var w = std.json.Stringify{ .writer = &out.writer, .options = .{} };
    try w.write([_]Task{
        .{ .id = "A", .content = .{ .title = "t" }, .meta = .{} },
        .{ .id = "B", .content = .{ .title = "" }, .meta = .{}, .unreadable = .does_not_decrypt },
    });
    const s = out.written();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, s, "\"unreadable\""));
    try std.testing.expect(std.mem.indexOf(u8, s, "\"unreadable\":\"does_not_decrypt\"") != null);
}
