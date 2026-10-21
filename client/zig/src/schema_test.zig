const std = @import("std");
const taskmod = @import("core/task.zig");
const rules = @import("core/rules.zig");
const edit = @import("core/edit.zig");

const fixtures_dir = "../../schema/fixtures";

fn readFixture(a: std.mem.Allocator, kind: []const u8, name: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ fixtures_dir, kind, name });
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(64 * 1024));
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
        const t = try taskmod.fromWire(a, "X", 1, try readFixture(a, "payload", c.name));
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
        const f = try std.json.parseFromSliceLeaky(Forest, a, try readFixture(a, "forest", name), .{});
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
