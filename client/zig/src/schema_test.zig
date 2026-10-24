const std = @import("std");
const taskmod = @import("core/task.zig");
const rules = @import("core/rules.zig");
const edit = @import("core/edit.zig");
const seal = @import("core/seal.zig");
const config = @import("core/config.zig");

const fixtures_dir = "../../schema/fixtures";

fn readFixture(a: std.mem.Allocator, comptime path: []const u8, args: anytype) ![]u8 {
    const full = try std.fmt.allocPrint(a, fixtures_dir ++ "/" ++ path, args);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, full, a, .limited(64 * 1024));
}

// The Go half (internal/task/schema_test.go) holds the same table.
const PayloadCase = struct {
    name: []const u8,
    unreadable: bool,
    title: []const u8,
    status: taskmod.Status,
    priority: taskmod.Priority,
    children: usize,
    tags: usize,
    created_at: i64,
    valid: bool,
};

const payload_cases = [_]PayloadCase{
    .{ .name = "minimal.json", .unreadable = false, .title = "a task", .status = .todo, .priority = .none, .children = 0, .tags = 0, .created_at = 1718100000, .valid = true },
    .{ .name = "full.json", .unreadable = false, .title = "Prepare omelet", .status = .in_progress, .priority = .high, .children = 2, .tags = 2, .created_at = 1718100000, .valid = true },
    .{ .name = "forest.json", .unreadable = false, .title = "root with subtree", .status = .todo, .priority = .medium, .children = 2, .tags = 0, .created_at = 1718100000, .valid = true },
    .{ .name = "optional-absent.json", .unreadable = false, .title = "sparse", .status = .todo, .priority = .low, .children = 0, .tags = 0, .created_at = 1718100000, .valid = true },
    .{ .name = "unicode.json", .unreadable = false, .title = "café ☕ — réveil", .status = .todo, .priority = .none, .children = 0, .tags = 2, .created_at = 1718100000, .valid = true },
    .{ .name = "unknown-enum.json", .unreadable = false, .title = "from the future", .status = .todo, .priority = .none, .children = 0, .tags = 0, .created_at = 1718100000, .valid = true },
    .{ .name = "unknown-fields.json", .unreadable = false, .title = "future", .status = .todo, .priority = .none, .children = 0, .tags = 0, .created_at = 1718100000, .valid = true },
    .{ .name = "null-arrays.json", .unreadable = false, .title = "null arrays", .status = .todo, .priority = .none, .children = 0, .tags = 0, .created_at = 1718100000, .valid = true },
    .{ .name = "null-scalars.json", .unreadable = false, .title = "", .status = .todo, .priority = .none, .children = 0, .tags = 0, .created_at = 0, .valid = false },
    .{ .name = "missing-fields.json", .unreadable = false, .title = "only a title", .status = .todo, .priority = .none, .children = 0, .tags = 0, .created_at = 0, .valid = true },
    .{ .name = "duplicate-key.json", .unreadable = false, .title = "second", .status = .todo, .priority = .none, .children = 0, .tags = 0, .created_at = 0, .valid = true },
    .{ .name = "blank-title.json", .unreadable = false, .title = " \t\r\n", .status = .todo, .priority = .none, .children = 0, .tags = 0, .created_at = 0, .valid = false },
    .{ .name = "vt-title.json", .unreadable = false, .title = "\x0b", .status = .todo, .priority = .none, .children = 0, .tags = 0, .created_at = 0, .valid = true },
    .{ .name = "wrong-type.json", .unreadable = true, .title = "", .status = .todo, .priority = .none, .children = 0, .tags = 0, .created_at = 0, .valid = false },
    .{ .name = "not-json.json", .unreadable = true, .title = "", .status = .todo, .priority = .none, .children = 0, .tags = 0, .created_at = 0, .valid = false },
};

test "payload fixtures decode by the reading rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (payload_cases) |c| {
        errdefer std.debug.print("fixture {s}\n", .{c.name});
        const t = try taskmod.decodePayload(a, "X", 1, try readFixture(a, "payload/{s}", .{c.name}));
        try std.testing.expectEqual(c.unreadable, t.unreadable != null);
        try std.testing.expectEqualStrings(c.title, t.content.title);
        try std.testing.expectEqual(c.status, t.content.status);
        try std.testing.expectEqual(c.priority, t.content.priority);
        try std.testing.expectEqual(c.children, t.content.child_ids.len);
        try std.testing.expectEqual(c.tags, t.content.tags.len);
        try std.testing.expectEqual(c.created_at, t.meta.created_at);
        const valid = if (edit.validate(t.content)) |_| true else |_| false;
        try std.testing.expectEqual(c.valid, valid);
    }
}

const Forest = struct {
    children: std.json.ArrayHashMap([][]const u8),
    violations: []const struct { kind: []const u8, ids: []const []const u8 },
};

fn sameProblem(p: rules.Problem, kind: []const u8, ids: []const []const u8) bool {
    if (!std.mem.eql(u8, @tagName(p.kind), kind) or p.ids.len != ids.len) return false;
    for (p.ids, ids) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

test "forest fixtures report exactly their violations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{
        "valid.json",                 "dangling.json",       "duplicate.json",      "multi-parent.json",
        "unreachable.json",           "self-reference.json", "two-task-cycle.json", "cycle-under-root.json",
        "dangling-in-two-lists.json", "mix.json",
    };
    for (names) |name| {
        errdefer std.debug.print("fixture {s}\n", .{name});
        const f = try std.json.parseFromSliceLeaky(Forest, a, try readFixture(a, "forest/{s}", .{name}), .{});
        var tasks: std.ArrayList(taskmod.Task) = .empty;
        var it = f.children.map.iterator();
        while (it.next()) |e| try tasks.append(a, .{ .id = e.key_ptr.*, .content = .{ .title = e.key_ptr.*, .child_ids = e.value_ptr.* }, .meta = .{ .version = 1 } });
        const found = try rules.problems(a, tasks.items);
        try std.testing.expectEqual(f.violations.len, found.len);
        for (f.violations) |v| {
            for (found) |p| {
                if (sameProblem(p, v.kind, v.ids)) break;
            } else return error.ViolationNotReported;
        }
    }
}

const Sealed = struct {
    key: []const u8,
    sealed: []const struct { id: []const u8, nonce: []const u8, plaintext: []const u8, padded_length: usize, title: []const u8, payload: []const u8 },
    refused: []const struct { id: []const u8, payload: []const u8, outcome: []const u8 },
};

// The Go half (TestSchemaSealed in internal/task/schema_test.go) reads the same file.
test "sealed vectors seal, open and refuse as in Go" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try std.json.parseFromSliceLeaky(Sealed, a, try readFixture(a, "sealed.json", .{}), .{});
    const key = try config.parseKey(f.key);
    for (f.sealed) |c| {
        errdefer std.debug.print("sealed {s}\n", .{c.id});
        var nonce: [seal.nonce_length]u8 = undefined;
        _ = try std.fmt.hexToBytes(&nonce, c.nonce);
        try std.testing.expectEqualStrings(c.payload, try seal.seal(a, key, nonce, c.id, c.plaintext));
        const opened = try seal.open(a, key, c.id, c.payload);
        try std.testing.expectEqual(c.padded_length, opened.len);
        try std.testing.expectEqualStrings(c.plaintext, opened[0..c.plaintext.len]);
        for (opened[c.plaintext.len..]) |ch| try std.testing.expectEqual(@as(u8, ' '), ch);
        const t = try taskmod.decodePayload(a, c.id, 1, opened);
        try std.testing.expect(t.unreadable == null);
        try std.testing.expectEqualStrings(c.title, t.content.title);
    }
    for (f.refused, 0..) |c, i| {
        errdefer std.debug.print("refused case {d}\n", .{i});
        const want: seal.OpenError = if (std.mem.eql(u8, c.outcome, "not_ciphertext")) error.NotCiphertext else error.DoesNotDecrypt;
        try std.testing.expectError(want, seal.open(a, key, c.id, c.payload));
    }
}
