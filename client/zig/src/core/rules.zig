//! The client-side rules of schema/SCHEMA.md that the server does not enforce: ids,
//! timestamps, the delete plan, and the forest problems `seshat check` reports. Pure: the
//! caller supplies the random bytes and the clock.
const std = @import("std");
const taskmod = @import("task.zig");
const Task = taskmod.Task;
const Content = taskmod.Content;
const Status = taskmod.Status;

const crockford = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

// 16 random bytes as an id: the 26-character text form of a ULID.
pub fn encodeId(bytes: [16]u8) [26]u8 {
    const v = std.mem.readInt(u128, &bytes, .big);
    var out: [26]u8 = undefined;
    for (&out, 0..) |*c, i| c.* = crockford[@intCast((v >> @intCast(125 - 5 * i)) & 31)];
    return out;
}

fn isClosed(s: Status) bool {
    return s == .done or s == .cancelled;
}

// completed_at is set when a task closes, cleared when it reopens, and otherwise kept.
fn completedAt(from: Status, at: ?i64, to: Status, now: i64) ?i64 {
    if (!isClosed(from) and isClosed(to)) return now;
    if (isClosed(from) and !isClosed(to)) return null;
    return at;
}

// A new task holding `content`, stamped as created at `now`.
pub fn created(id: []const u8, content: Content, now: i64) Task {
    return .{ .id = id, .content = content, .meta = .{
        .created_at = now,
        .updated_at = now,
        .completed_at = completedAt(.todo, null, content.status, now),
    } };
}

// `old` holding `content`, stamped as written at `now`. `meta.version` stays old's: it is
// the update's expected version.
pub fn edited(old: Task, content: Content, now: i64) Task {
    var t = old;
    t.content = content;
    t.meta.updated_at = now;
    t.meta.completed_at = completedAt(old.content.status, old.meta.completed_at, content.status, now);
    return t;
}

// One write request, in tasks. An update's and a delete's `meta.version` is the expected version.
pub const Write = struct {
    create: []const Task = &.{},
    update: []const Task = &.{},
    delete: []const Task = &.{},
};

// The request that deletes `target`: the delete, and an update of every other task whose
// child_ids lists it, with it removed. Its children become roots.
pub fn planDelete(a: std.mem.Allocator, tasks: []const Task, target: Task, now: i64) !Write {
    var updates: std.ArrayList(Task) = .empty;
    for (tasks) |t| {
        if (std.mem.eql(u8, t.id, target.id)) continue;
        var kept: std.ArrayList([]const u8) = .empty;
        for (t.content.child_ids) |c| {
            if (!std.mem.eql(u8, c, target.id)) try kept.append(a, c);
        }
        if (kept.items.len == t.content.child_ids.len) continue;
        var u = t;
        u.content.child_ids = try kept.toOwnedSlice(a);
        u.meta.updated_at = now;
        try updates.append(a, u);
    }
    const del = try a.alloc(Task, 1);
    del[0] = target;
    return .{ .update = try updates.toOwnedSlice(a), .delete = del };
}

// The tasks no root reaches. A root is a task in no child_ids list, so every member of a
// cycle is unreachable unless a root reaches the cycle. Keys borrow the tasks' ids.
pub fn unreachableSet(a: std.mem.Allocator, tasks: []const Task) !std.StringHashMap(void) {
    var by_id = std.StringHashMap(Task).init(a);
    defer by_id.deinit();
    var listed = std.StringHashMap(void).init(a);
    defer listed.deinit();
    for (tasks) |t| {
        try by_id.put(t.id, t);
        for (t.content.child_ids) |c| try listed.put(c, {});
    }
    var reached = std.StringHashMap(void).init(a);
    defer reached.deinit();
    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(a);
    for (tasks) |t| if (!listed.contains(t.id)) try stack.append(a, t.id);
    while (stack.pop()) |id| {
        const t = by_id.get(id) orelse continue;
        if ((try reached.getOrPut(id)).found_existing) continue;
        for (t.content.child_ids) |c| try stack.append(a, c);
    }
    var out = std.StringHashMap(void).init(a);
    errdefer out.deinit();
    for (tasks) |t| if (!reached.contains(t.id)) try out.put(t.id, {});
    return out;
}

// The stop of schema/SCHEMA.md → Encryption: the account has tasks and none of them opens. A
// task opens if it is readable or decrypts but is not a task: either proves the key.
pub fn noTaskOpens(tasks: []const Task) bool {
    for (tasks) |t| {
        const why = t.unreadable orelse return false;
        if (why == .not_a_task) return false;
    }
    return tasks.len > 0;
}

pub const Kind = enum { dangling, duplicate, multi_parent, @"unreachable", unreadable, blank_title };

// `ids` is [parent, child] for dangling and duplicate, else [task].
pub const Problem = struct { kind: Kind, ids: []const []const u8 };

// Every problem of SCHEMA.md's Forest table, in task order. Slices borrow the tasks' ids.
pub fn problems(a: std.mem.Allocator, tasks: []const Task) ![]Problem {
    var out: std.ArrayList(Problem) = .empty;
    var exists = std.StringHashMap(void).init(a);
    defer exists.deinit();
    for (tasks) |t| try exists.put(t.id, {});
    var lists = std.StringHashMap(u32).init(a); // how many lists name each task
    defer lists.deinit();
    var seen = std.StringHashMap(u32).init(a); // occurrences of each id in one list
    defer seen.deinit();
    for (tasks) |t| {
        seen.clearRetainingCapacity();
        for (t.content.child_ids) |c| {
            const n = try seen.getOrPut(c);
            if (n.found_existing) {
                n.value_ptr.* += 1;
                if (n.value_ptr.* == 2) try out.append(a, .{ .kind = .duplicate, .ids = try a.dupe([]const u8, &.{ t.id, c }) });
                continue;
            }
            n.value_ptr.* = 1;
            if (!exists.contains(c)) {
                try out.append(a, .{ .kind = .dangling, .ids = try a.dupe([]const u8, &.{ t.id, c }) });
                continue;
            }
            const l = try lists.getOrPut(c);
            l.value_ptr.* = if (l.found_existing) l.value_ptr.* + 1 else 1;
        }
    }
    var unreachable_ = try unreachableSet(a, tasks);
    defer unreachable_.deinit();
    for (tasks) |t| {
        const one = try a.dupe([]const u8, &.{t.id});
        if ((lists.get(t.id) orelse 0) > 1) try out.append(a, .{ .kind = .multi_parent, .ids = one });
        if (unreachable_.contains(t.id)) try out.append(a, .{ .kind = .@"unreachable", .ids = one });
        if (t.unreadable != null) {
            try out.append(a, .{ .kind = .unreadable, .ids = one });
        } else if (taskmod.isBlank(t.content.title)) {
            try out.append(a, .{ .kind = .blank_title, .ids = one });
        }
    }
    return out.toOwnedSlice(a);
}

fn task(id: []const u8, kids: []const []const u8) Task {
    return .{ .id = id, .content = .{ .title = id, .child_ids = @constCast(kids) }, .meta = .{ .version = 1 } };
}

test "encodeId gives the ULID text of the bytes" {
    var counting: [16]u8 = undefined;
    for (&counting, 0..) |*b, i| b.* = @intCast(i);
    // Both expected strings are oklog/ulid's String() of the same bytes.
    try std.testing.expectEqualStrings("00041061050R3GG28A1C60T3GF", &encodeId(counting));
    try std.testing.expectEqualStrings("7ZZZZZZZZZZZZZZZZZZZZZZZZZ", &encodeId(@splat(0xff)));
}

test "created and edited apply the timestamp rules" {
    const c = created("A", .{ .title = "t" }, 1000);
    try std.testing.expectEqual(taskmod.Meta{ .created_at = 1000, .updated_at = 1000 }, c.meta);
    try std.testing.expectEqual(@as(?i64, 1000), created("A", .{ .title = "t", .status = .done }, 1000).meta.completed_at);

    const old = Task{ .id = "A", .content = .{ .title = "t", .status = .done }, .meta = .{ .created_at = 1, .updated_at = 2, .completed_at = 500, .version = 7 } };
    const reopened = edited(old, .{ .title = "t", .status = .todo }, 1000);
    try std.testing.expectEqual(taskmod.Meta{ .created_at = 1, .updated_at = 1000, .completed_at = null, .version = 7 }, reopened.meta);
    try std.testing.expectEqual(@as(?i64, 500), edited(old, .{ .title = "t", .status = .cancelled }, 1000).meta.completed_at);
    try std.testing.expectEqual(@as(?i64, 1000), edited(reopened, .{ .title = "t", .status = .done }, 1000).meta.completed_at);
}

test "planDelete removes the target from every list holding it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tasks = [_]Task{ task("P", &.{ "X", "Y" }), task("Q", &.{"X"}), task("X", &.{"C"}), task("Y", &.{}), task("C", &.{}) };
    const w = try planDelete(arena.allocator(), &tasks, tasks[2], 1000);
    try std.testing.expectEqual(@as(usize, 0), w.create.len);
    try std.testing.expectEqual(@as(usize, 1), w.delete.len);
    try std.testing.expectEqualStrings("X", w.delete[0].id);
    try std.testing.expectEqual(@as(usize, 2), w.update.len);
    try std.testing.expectEqualStrings("P", w.update[0].id);
    try std.testing.expectEqual(@as(usize, 1), w.update[0].content.child_ids.len);
    try std.testing.expectEqualStrings("Y", w.update[0].content.child_ids[0]);
    try std.testing.expectEqual(@as(i64, 1000), w.update[0].meta.updated_at);
    try std.testing.expectEqualStrings("Q", w.update[1].id);
    try std.testing.expectEqual(@as(usize, 0), w.update[1].content.child_ids.len);
    try std.testing.expectEqual(@as(usize, 2), tasks[0].content.child_ids.len); // input untouched
}

test "problems reports an unreadable task and a blank title, but not both for one task" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var blank = task("B", &.{});
    blank.content.title = " ";
    var broken = task("U", &.{});
    broken.content.title = "";
    broken.unreadable = .not_a_task;
    const found = try problems(arena.allocator(), &.{ blank, broken });
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqual(Kind.blank_title, found[0].kind);
    try std.testing.expectEqual(Kind.unreadable, found[1].kind);
}

test "noTaskOpens holds only when the account has tasks and none opens" {
    const readable = task("R", &.{});
    var foreign = task("F", &.{});
    foreign.unreadable = .does_not_decrypt;
    var plain = task("P", &.{});
    plain.unreadable = .not_ciphertext;
    var not_a_task = task("N", &.{});
    not_a_task.unreadable = .not_a_task;
    try std.testing.expect(!noTaskOpens(&.{}));
    try std.testing.expect(noTaskOpens(&.{ foreign, plain }));
    try std.testing.expect(!noTaskOpens(&.{ foreign, readable, plain }));
    try std.testing.expect(!noTaskOpens(&.{ foreign, not_a_task, plain }));
}
