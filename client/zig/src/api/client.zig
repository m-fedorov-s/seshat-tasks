const std = @import("std");
const Config = @import("../core/config.zig").Config;
const types = @import("types.zig");
const taskmod = @import("../core/task.zig");
const Task = taskmod.Task;
const rules = @import("../core/rules.zig");
const seal = @import("../core/seal.zig");

// ApiError is a non-2xx response recorded on the Client instead of printed. A long-lived
// caller (the TUI) runs inside an alt-screen where a stray stderr write corrupts the
// display, so the failure has to be *data*, not output.
//
// `message` is OWNED by the Client: recordError dupes it out of the response body, and
// clearError frees it. It must never be a slice into a response body — parseServerError
// returns exactly such a slice, and the body lives in a per-request arena that is reset
// long before the message is rendered.
pub const ApiError = struct {
    code: u16,
    message: []const u8,
};

// The outcome of a write. A 409 and a 404 are not errors: the server hands back the fresh
// tasks a 409 was rejected against, and a 404 says something the request named is gone.
pub const WriteResult = union(enum) {
    ok: []Task,
    conflict: []Task,
    not_found,
};

// Zig 0.16's std.http.Client has no timeout, and neither does the socket layer under it
// (spec §5.1/D4), so the deadline is task cancellation: Io.Select races the request against
// Io.sleep. KNOWN GAP: macOS DNS is not cancellable (Threaded.zig:13704).

fn Ret(comptime f: anytype) type {
    return @typeInfo(@TypeOf(f)).@"fn".return_type.?;
}

fn Payload(comptime f: anytype) type {
    return @typeInfo(Ret(f)).error_union.payload;
}

// The babysitter half of the race. `.awake` is std.Io's monotonic clock.
fn tick(io: std.Io, ms: u32) void {
    std.Io.sleep(io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

pub const Client = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    config: *const Config,
    // Owned by `allocator` (see recordError/clearError). Null until a request fails.
    last_error: ?ApiError = null,
    // D6: set when a request ran with NO deadline (`concurrent` refused); the front ends
    // announce it once per process. Atomic: the TUI writes it from a worker, reads on the loop.
    deadline_unavailable: std.atomic.Value(bool) = .init(false),
    // How many tasks the fetch that returned error.NoTaskOpens held, for its message.
    task_count: usize = 0,

    pub fn init(io: std.Io, allocator: std.mem.Allocator, config: *const Config) Client {
        return .{ .io = io, .allocator = allocator, .config = config };
    }

    pub fn deinit(self: *Client) void {
        self.clearError(self.allocator);
    }

    fn endpointUrl(self: *Client, alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ self.config.url, path });
    }

    // recordError stores a non-2xx response as data. `alloc` owns the resulting message
    // and must be the SAME allocator later passed to clearError — pass a long-lived one
    // (self.allocator), never the per-request arena the body came from.
    //
    // The message is the server's own `{"error": "..."}` text, falling back to
    // defaultMessage(code). It is duped: parseServerError's result aliases `body`.
    // Recording twice frees the previous message first, so it cannot leak.
    pub fn recordError(self: *Client, alloc: std.mem.Allocator, code: u16, body: []const u8) !void {
        // parseServerError may allocate (an escaped JSON string), so give it scratch we
        // can drop wholesale; only the duped message survives.
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const msg = parseServerError(scratch.allocator(), body) orelse defaultMessage(code);
        // Dupe BEFORE clearing: on OOM the previous error is left intact, and `body` is
        // allowed to alias the message we are about to free.
        const owned = try alloc.dupe(u8, msg);
        self.clearError(alloc);
        self.last_error = .{ .code = code, .message = owned };
    }

    // clearError frees the recorded message. Idempotent.
    pub fn clearError(self: *Client, alloc: std.mem.Allocator) void {
        if (self.last_error) |e| alloc.free(e.message);
        self.last_error = null;
    }

    // lastError returns the failure recorded by the most recent request. The message is
    // valid until the next recordError/clearError.
    pub fn lastError(self: *const Client) ?ApiError {
        return self.last_error;
    }

    // fail records a non-2xx response and returns error.ApiFailed. The caller decides how
    // to surface it: the CLI prints `server error (<code>): <message>` and exits nonzero;
    // the TUI puts it in the status line.
    // The return type is an error SET (an error value, not an error union), NOT anyerror:
    // anyerror would collapse the inferred error sets of fetchTasks/postJson themselves,
    // widening what callers within this file must account for and losing compile-time
    // error-set checking at those call sites. An error-set return is also what lets
    // `return self.fail(...)` sit in functions with different payload types.
    fn fail(self: *Client, status: std.http.Status, body: []const u8) error{ ApiFailed, OutOfMemory } {
        // Recorded against self.allocator, not the per-request `alloc`: the message has to
        // outlive the request whose arena the body lives in.
        // (An error-set return type cannot host `try`, hence the explicit catch.)
        self.recordError(self.allocator, @intFromEnum(status), body) catch |e| return e;
        return error.ApiFailed;
    }

    const RawResponse = struct { status: std.http.Status, body: []u8 };

    /// Runs `f(args)` with a wall-clock deadline of `self.config.timeout_ms`; 0 disables it.
    ///
    /// INVARIANT: `cancelDiscard` on every path out after a task has been spawned —
    /// `sel`/`buf` are locals, and a live task writing into a popped frame will not
    /// reproduce under test (std/Io.zig:1434).
    /// INVARIANT: `alloc` must be an arena, and the calling thread must not touch it while
    /// the request is in flight — a cancelled task's result is dropped unfreed
    /// (std/Io.zig:1518) and ArenaAllocator is not threadsafe.
    /// `concurrent`, never `async`: the async path silently runs inline when out of budget.
    /// `DeadlineExceeded`, not `Timeout`: `error.Timeout` is already reachable from Io.net.
    fn deadlined(self: *Client, comptime f: anytype, args: std.meta.ArgsTuple(@TypeOf(f))) !Payload(f) {
        const timeout_ms = self.config.timeout_ms;
        if (timeout_ms == 0) return @call(.auto, f, args);

        const U = union(enum) { done: Ret(f), tick: void };
        var buf: [2]U = undefined;
        var sel = std.Io.Select(U).init(self.io, &buf);

        sel.concurrent(.done, f, args) catch {
            self.deadline_unavailable.store(true, .monotonic);
            return @call(.auto, f, args);
        };
        sel.concurrent(.tick, tick, .{ self.io, timeout_ms }) catch {
            self.deadline_unavailable.store(true, .monotonic);
            const only = sel.await() catch |e| {
                sel.cancelDiscard();
                return e;
            };
            sel.cancelDiscard();
            switch (only) {
                .done => |r| return r,
                .tick => unreachable,
            }
        };

        // `await`'s only error is error.Canceled, meaning THIS task was cancelled — not
        // that the deadline expired. Propagated as itself.
        switch (sel.await() catch |e| {
            sel.cancelDiscard();
            return e;
        }) {
            .done => |r| {
                sel.cancelDiscard();
                return r;
            },
            .tick => {
                sel.cancelDiscard();
                return error.DeadlineExceeded;
            },
        }
    }

    // The ONE network chokepoint; `main.zig`'s "every HTTP call site is deadlined" test
    // fails if a second std.http.Client appears under src/. Parsing stays in the callers,
    // outside the deadline, so a cancelled task can only discard a body buffer. `self` is in
    // the args tuple because Select.concurrent takes a plain ArgsTuple, not a bound method.
    fn requestInner(
        self: *Client,
        alloc: std.mem.Allocator,
        method: std.http.Method,
        path: []const u8,
        body: ?[]u8,
    ) !RawResponse {
        var client = std.http.Client{ .io = self.io, .allocator = alloc };
        defer client.deinit();

        const url = try self.endpointUrl(alloc, path);
        defer alloc.free(url);
        const uri = try std.Uri.parse(url);

        var req = if (body == null)
            try client.request(method, uri, .{
                .headers = .{ .authorization = .{ .override = self.config.secret } },
            })
        else
            try client.request(method, uri, .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "application/json" },
                    .{ .name = "Authorization", .value = self.config.secret },
                },
            });
        defer req.deinit();

        if (body) |b| {
            req.transfer_encoding = .{ .content_length = b.len };
            try req.sendBodyComplete(b);
        } else {
            try req.sendBodiless();
        }

        var rb: [1024]u8 = undefined;
        var resp = try req.receiveHead(&rb);
        return .{
            .status = resp.head.status,
            .body = try resp.reader(&.{}).allocRemaining(alloc, .unlimited),
        };
    }

    // Every HTTP request goes through here, and therefore through the deadline.
    fn request(
        self: *Client,
        alloc: std.mem.Allocator,
        method: std.http.Method,
        path: []const u8,
        body: ?[]u8,
    ) !RawResponse {
        return self.deadlined(requestInner, .{ self, alloc, method, path, body });
    }

    // GET all tasks. Everything comes from `alloc`, which MUST be an arena (see
    // `deadlined`); the tasks are parsed .alloc_always, so they do NOT alias the body.
    // The one call that sees the whole account, so the one that applies the stop.
    pub fn fetchTasks(self: *Client, alloc: std.mem.Allocator) ![]Task {
        const res = try self.request(alloc, .GET, "/api/tasks/get", null);
        defer alloc.free(res.body);
        if (res.status != .ok) return self.fail(res.status, res.body);
        const tasks = try parseTasks(alloc, self.config.key_bytes, res.body);
        if (rules.noTaskOpens(tasks)) {
            self.task_count = tasks.len;
            return error.NoTaskOpens;
        }
        return tasks;
    }

    // writeTasks sends one atomic write. A 409 comes back as `.conflict` carrying the
    // server's fresh tasks and a 404 as `.not_found`, NOT as errors.
    pub fn writeTasks(self: *Client, alloc: std.mem.Allocator, w: rules.Write) !WriteResult {
        const res = try self.postJson(alloc, "/api/tasks/write", try writeRequest(alloc, self.io, self.config.key_bytes, w), write_statuses);
        defer alloc.free(res.body);
        return writeResultFrom(alloc, self.config.key_bytes, res.status, res.body);
    }

    // The statuses writeTasks accepts. 409 and 404 are in here on purpose — they are
    // outcomes, not failures — and dropping one would route it through fail().
    const write_statuses: []const std.http.Status = &.{ .ok, .conflict, .not_found };

    // Returns the status + body for any status in ok_statuses; anything else goes to fail().
    fn postJson(
        self: *Client,
        alloc: std.mem.Allocator,
        path: []const u8,
        payload: anytype,
        ok_statuses: []const std.http.Status,
    ) !RawResponse {
        // `payload: anytype` must not cross the deadline boundary: ArgsTuple does not
        // exist for a generic function.
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        var w = std.json.Stringify{ .writer = &aw.writer, .options = .{} };
        try w.write(payload);

        // aw.deinit() frees the body on the way out; safe because `deadlined` joins the
        // request task before returning.
        const res = try self.request(alloc, .POST, path, aw.written());
        for (ok_statuses) |st| if (res.status == st) return res;
        defer alloc.free(res.body);
        return self.fail(res.status, res.body);
    }
};

// ---------------------------------------------------------------------------------------
// Response parsing.
//
// EVERY parse below uses `.allocate = .alloc_always`, and that is the single most important
// invariant in this file. The default (.alloc_if_needed) hands back task strings that are
// SLICES INTO the response body — and every caller frees the body immediately, or resets the
// arena it came from. Under the CLI's process arena that bug is invisible (nothing is ever
// reclaimed, so an aliased string reads correctly forever); under the TUI's per-request arena
// it surfaces as corrupted titles mid-session, nowhere near this code.
//
// Each of these is a separate function purely so a test can feed it a body owned by its own
// arena, destroy that arena, and then read the returned strings. Do not inline them back into
// the request functions — that would make the invariant untestable again.
// ---------------------------------------------------------------------------------------

// parseTasks: a `{state_version, tasks}` body (get, and a write's 200) -> the tasks.
fn parseTasks(alloc: std.mem.Allocator, key: [32]u8, body: []const u8) ![]Task {
    const parsed = try std.json.parseFromSliceLeaky(types.TasksResponse, alloc, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    return decodeAll(alloc, key, parsed.tasks);
}

// decodeAll opens and decodes each payload on its own, so one bad payload is one unreadable
// task. The envelope is strict: a task without an id, a version or a payload fails them all.
fn decodeAll(alloc: std.mem.Allocator, key: [32]u8, wire: []const types.WireTask) ![]Task {
    const out = try alloc.alloc(Task, wire.len);
    for (wire, out) |w, *t| {
        if (w.id.len == 0 or w.version == 0 or w.payload.len == 0) return error.BadEnvelope;
        t.* = try taskmod.fromWire(alloc, key, w.id, w.version, w.payload);
    }
    return out;
}

// writeResultFrom turns a (status, body) pair into a WriteResult. Split out of writeTasks
// purely so the 409 and 404 branches are reachable from a unit test.
fn writeResultFrom(alloc: std.mem.Allocator, key: [32]u8, status: std.http.Status, body: []const u8) !WriteResult {
    return switch (status) {
        .conflict => .{ .conflict = try parseConflict(alloc, key, body) },
        .not_found => .not_found,
        else => .{ .ok = try parseTasks(alloc, key, body) },
    };
}

// parseConflict pulls the server's fresh tasks out of a 409 body. A body that is not a
// parseable ConflictResponse yields an empty slice — a conflict the caller cannot reconcile
// from is still a conflict, and there is no better answer than "no fresh tasks". OOM
// propagates (it is not a statement about the body).
pub fn parseConflict(alloc: std.mem.Allocator, key: [32]u8, body: []const u8) ![]Task {
    const parsed = std.json.parseFromSliceLeaky(types.ConflictResponse, alloc, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return &.{},
    };
    return decodeAll(alloc, key, parsed.conflicts) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return &.{},
    };
}

// writeRequest is the wire form of `w`: each created and updated task's payload encoded and
// sealed, and each update's and delete's `meta.version` as its expected version.
fn writeRequest(alloc: std.mem.Allocator, io: std.Io, key: [32]u8, w: rules.Write) !types.WriteRequest {
    const create = try alloc.alloc(types.CreateOp, w.create.len);
    for (w.create, create) |t, *op| op.* = .{ .id = t.id, .payload = try sealedPayload(alloc, io, key, t) };
    const update = try alloc.alloc(types.UpdateOp, w.update.len);
    for (w.update, update) |t, *op| op.* = .{ .id = t.id, .expected_version = t.meta.version, .payload = try sealedPayload(alloc, io, key, t) };
    const delete = try alloc.alloc(types.DeleteOp, w.delete.len);
    for (w.delete, delete) |t, *op| op.* = .{ .id = t.id, .expected_version = t.meta.version };
    return .{ .create = create, .update = update, .delete = delete };
}

// `t`'s payload sealed under its id, with a nonce of its own from the OS: `io.random` would
// fall back to a pid-and-clock seed.
fn sealedPayload(alloc: std.mem.Allocator, io: std.Io, key: [32]u8, t: Task) ![]u8 {
    var nonce: [seal.nonce_length]u8 = undefined;
    try io.randomSecure(&nonce);
    return seal.seal(alloc, key, nonce, t.id, try taskmod.encodePayload(alloc, t));
}

// parseServerError extracts the message from the server's `{"error": "..."}` body.
// Returns null when the body is not a JSON object carrying a string `error` field.
//
// LIFETIME: ParseOptions.allocate defaults to .alloc_if_needed for parseFromSlice*,
// so for an unescaped string the result is a SLICE INTO `body`, not a fresh
// allocation — it lives exactly as long as body does. This is why recordError DUPES the
// result before storing it on the Client: the body lives in a per-request arena that is
// reset long before the message is rendered. Do not store this slice directly.
//
// Note: `error` is a Zig keyword, hence the @"error" field name.
pub fn parseServerError(allocator: std.mem.Allocator, body: []const u8) ?[]const u8 {
    const Envelope = struct { @"error": []const u8 };
    const parsed = std.json.parseFromSliceLeaky(Envelope, allocator, body, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    return parsed.@"error";
}

// defaultMessage is the fallback when the server sent no parseable body. Switches on
// the numeric code rather than std.http.Status tags, whose names have churned across
// Zig releases.
pub fn defaultMessage(code: u16) []const u8 {
    return switch (code) {
        429 => "rate limited; try again shortly",
        413 => "request too large",
        403 => "access denied (check your secret)",
        404 => "not found",
        else => "unexpected response from server",
    };
}

test "parseServerError extracts the message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const msg = parseServerError(arena.allocator(), "{\"error\":\"rate limited\"}");
    try std.testing.expect(msg != null);
    try std.testing.expectEqualStrings("rate limited", msg.?);
}

test "parseServerError ignores unknown fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const msg = parseServerError(arena.allocator(), "{\"error\":\"not found\",\"ids\":[\"a\"]}");
    try std.testing.expectEqualStrings("not found", msg.?);
}

test "parseServerError returns null on a body with no error field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(parseServerError(arena.allocator(), "{\"state_version\":1}") == null);
}

test "parseServerError returns null on malformed input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(parseServerError(arena.allocator(), "not json at all") == null);
    try std.testing.expect(parseServerError(arena.allocator(), "") == null);
}

// The payloads below are sealed under this key at test time.
const test_key: [32]u8 = @splat(7);

// One task as the server serves it, its payload sealed under test_key.
fn wireTask(a: std.mem.Allocator, id: []const u8, version: u64, payload: []const u8) ![]u8 {
    const sealed = try seal.seal(a, test_key, @splat(1), id, payload);
    return std.json.Stringify.valueAlloc(a, types.WireTask{ .id = id, .version = version, .payload = sealed }, .{});
}

test "parseConflict extracts the fresh tasks from a 409 body" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const body = try std.fmt.allocPrint(arena.allocator(), "{{\"conflicts\":[{s}]}}", .{try wireTask(arena.allocator(), "abc", 9, "{\"title\":\"t\"}")});
    const tasks = try parseConflict(arena.allocator(), test_key, body);
    try std.testing.expectEqual(@as(usize, 1), tasks.len);
    try std.testing.expectEqualStrings("abc", tasks[0].id);
    try std.testing.expectEqual(@as(u64, 9), tasks[0].meta.version);
}

// The envelope is a literal in wire.Conflicts' shape, not built with the client's own types.
test "parseConflict reads a 409 body in the server's wire shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const id = "01KYZE7W631M7R58PDM356968X";
    const sealed = try seal.seal(arena.allocator(), test_key, @splat(1), id, "{\"title\":\"Buy gift\",\"tags\":[\"home\"]}");
    const body = try std.fmt.allocPrint(arena.allocator(), "{{\"conflicts\":[{{\"id\":\"{s}\",\"version\":4,\"payload\":\"{s}\"}}]}}\n", .{ id, sealed });
    const tasks = try parseConflict(arena.allocator(), test_key, body);
    try std.testing.expectEqual(@as(usize, 1), tasks.len);
    try std.testing.expectEqualStrings(id, tasks[0].id);
    try std.testing.expectEqual(@as(u64, 4), tasks[0].meta.version);
    try std.testing.expectEqualStrings("Buy gift", tasks[0].content.title);
    try std.testing.expectEqual(@as(usize, 1), tasks[0].content.tags.len);
}

// The parsed tasks must not alias the body (.alloc_always): the TUI parses out of a
// per-request arena and keeps the tasks in a different, longer-lived one.
test "parseConflict tasks do NOT alias the response body" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    var body_arena = std.heap.ArenaAllocator.init(a);
    const body = try std.fmt.allocPrint(
        body_arena.allocator(),
        "{{\"conflicts\":[{s}]}}",
        .{try aliasTask(body_arena.allocator())},
    );
    const tasks = try parseConflict(arena.allocator(), test_key, body);
    body_arena.deinit(); // the body is GONE

    try expectOutlivedBody(tasks[0]);
}

// --- non-aliasing coverage for EVERY parse site that hands tasks to a caller ------------
//
// `.allocate = .alloc_always` is the property this whole rework exists to guarantee, and it
// has to be pinned at each parse site independently: flipping any one of them back to
// .alloc_if_needed still compiles, still round-trips, and is invisible under the CLI's
// process arena. Each test below parses from a body owned by its OWN arena, destroys that
// arena, and only then reads the strings — so an aliased result reads freed memory.
//
// If you add a parse that returns tasks, add a test here too.

fn aliasTask(a: std.mem.Allocator) ![]u8 {
    return wireTask(a, "01ID", 9,
        \\{"title":"keep me","description":"and me","child_ids":["kid"],"tags":["tag1"]}
    );
}

// Every string on the task, not just the id — .alloc_if_needed aliases all of them.
fn expectOutlivedBody(t: Task) !void {
    try std.testing.expectEqualStrings("01ID", t.id);
    try std.testing.expectEqualStrings("keep me", t.content.title);
    try std.testing.expectEqualStrings("and me", t.content.description);
    try std.testing.expectEqualStrings("kid", t.content.child_ids[0]);
    try std.testing.expectEqualStrings("tag1", t.content.tags[0]);
}

test "fetched tasks do NOT alias the response body" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    var body_arena = std.heap.ArenaAllocator.init(a);
    const body = try std.fmt.allocPrint(
        body_arena.allocator(),
        "{{\"state_version\":3,\"tasks\":[{s}]}}",
        .{try aliasTask(body_arena.allocator())},
    );
    const tasks = try parseTasks(arena.allocator(), test_key, body);
    body_arena.deinit(); // the body is GONE

    try std.testing.expectEqual(@as(usize, 1), tasks.len);
    try expectOutlivedBody(tasks[0]);
}

test "writeResultFrom .ok tasks do NOT alias the response body" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    var body_arena = std.heap.ArenaAllocator.init(a);
    const body = try std.fmt.allocPrint(
        body_arena.allocator(),
        "{{\"state_version\":3,\"tasks\":[{s}]}}",
        .{try aliasTask(body_arena.allocator())},
    );
    const res = try writeResultFrom(arena.allocator(), test_key, .ok, body);
    body_arena.deinit(); // the body is GONE

    try expectOutlivedBody(res.ok[0]);
}

test "parseTasks refuses a malformed envelope, the old task shape included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bodies = [_][]const u8{
        \\{"tasks":[{"id":"a","payload":"{}"}]}
        ,
        \\{"tasks":[{"id":"a","version":0,"payload":"{}"}]}
        ,
        \\{"tasks":[{"id":"a","version":1,"payload":""}]}
        ,
        \\{"tasks":[{"id":"","version":1,"payload":"{}"}]}
        ,
        \\{"tasks":[{"id":"a","content":{"title":"t"},"meta":{"version":1}}]}
    };
    for (bodies) |body| {
        if (parseTasks(arena.allocator(), test_key, body)) |_| return error.TestUnexpectedSuccess else |_| {}
    }
}

test "parseConflict returns an empty slice for an unparseable body" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tasks = try parseConflict(arena.allocator(), test_key, "not json");
    try std.testing.expectEqual(@as(usize, 0), tasks.len);
}

test "the recorded ApiError message OUTLIVES the response body" {
    const a = std.testing.allocator;
    var c = Client{ .io = undefined, .allocator = a, .config = undefined };
    defer c.clearError(a);

    var body_arena = std.heap.ArenaAllocator.init(a);
    const body = try body_arena.allocator().dupe(u8, "{\"error\":\"rate limited\"}");
    try c.recordError(a, 429, body);
    body_arena.deinit(); // the body is GONE

    const e = c.lastError().?;
    try std.testing.expectEqual(@as(u16, 429), e.code);
    try std.testing.expectEqualStrings("rate limited", e.message);
}

test "recordError falls back to a default message for an unparseable body" {
    const a = std.testing.allocator;
    var c = Client{ .io = undefined, .allocator = a, .config = undefined };
    defer c.clearError(a);
    try c.recordError(a, 413, "<html>");
    try std.testing.expectEqual(@as(u16, 413), c.lastError().?.code);
    try std.testing.expect(c.lastError().?.message.len > 0);
}

// writeTasks' 409 branch: a conflict must come back as DATA carrying the server's fresh
// tasks, never as an error. This is the TUI's whole conflict path.
test "writeResultFrom maps a 409 to .conflict with the server's fresh tasks" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const body = try std.fmt.allocPrint(arena.allocator(), "{{\"conflicts\":[{s}]}}", .{try wireTask(arena.allocator(), "abc", 9, "{\"title\":\"theirs\"}")});
    const res = try writeResultFrom(arena.allocator(), test_key, .conflict, body);
    switch (res) {
        .ok, .not_found => return error.TestExpectedConflict,
        .conflict => |tasks| {
            try std.testing.expectEqual(@as(usize, 1), tasks.len);
            try std.testing.expectEqualStrings("theirs", tasks[0].content.title);
            try std.testing.expectEqual(@as(u64, 9), tasks[0].meta.version);
        },
    }
}

test "writeResultFrom maps a 404 to .not_found" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const res = try writeResultFrom(arena.allocator(), test_key, .not_found, "{\"error\":\"not found\"}");
    try std.testing.expect(res == .not_found);
}

test "writeResultFrom maps a 200 to .ok with the echoed tasks" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const body = try std.fmt.allocPrint(arena.allocator(), "{{\"state_version\":7,\"tasks\":[{s}]}}", .{try wireTask(arena.allocator(), "abc", 3, "{\"title\":\"mine\",\"status\":\"done\"}")});
    const res = try writeResultFrom(arena.allocator(), test_key, .ok, body);
    switch (res) {
        .conflict, .not_found => return error.TestUnexpectedConflict,
        .ok => |tasks| {
            try std.testing.expectEqual(@as(usize, 1), tasks.len);
            try std.testing.expectEqualStrings("mine", tasks[0].content.title);
        },
    }
}

// A conflict whose body we cannot parse is still a conflict — it must not degrade into
// `.ok` (which would let the caller believe the write landed).
test "writeResultFrom still reports .conflict when the 409 body is unparseable" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const res = try writeResultFrom(arena.allocator(), test_key, .conflict, "<html>");
    try std.testing.expectEqual(@as(usize, 0), res.conflict.len);
}

// Guards the status list itself: drop .conflict or .not_found and it would be routed
// through fail() as a generic server error, never reaching writeResultFrom.
test "writeTasks accepts 409 and 404 as outcomes rather than errors" {
    var seen: usize = 0;
    for (Client.write_statuses) |s| {
        if (s == .conflict or s == .not_found) seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), seen);
}

// A create and a delete that rewrites two parents: three payloads, three nonces.
test "writeRequest seals each payload under its own id and its own nonce" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var kids = [_][]const u8{"X"};
    const c = Task{ .id = "C", .content = .{ .title = "new" }, .meta = .{ .created_at = 5, .updated_at = 5 } };
    const p1 = Task{ .id = "P1", .content = .{ .title = "one", .child_ids = &kids }, .meta = .{ .version = 3 } };
    const p2 = Task{ .id = "P2", .content = .{ .title = "two", .child_ids = &kids }, .meta = .{ .version = 4 } };
    const x = Task{ .id = "X", .content = .{ .title = "gone" }, .meta = .{ .version = 5 } };
    const plan = try rules.planDelete(a, &.{ p1, p2, x }, x, 9);
    const req = try writeRequest(a, std.testing.io, test_key, .{ .create = &.{c}, .update = plan.update, .delete = plan.delete });

    try std.testing.expectEqual(@as(usize, 2), req.update.len);
    try std.testing.expectEqual(@as(u64, 3), req.update[0].expected_version);
    try std.testing.expectEqual(@as(u64, 4), req.update[1].expected_version);
    try std.testing.expectEqualStrings("X", req.delete[0].id);
    try std.testing.expectEqual(@as(u64, 5), req.delete[0].expected_version);

    const written = [_]struct { t: Task, payload: []const u8 }{
        .{ .t = c, .payload = req.create[0].payload },
        .{ .t = plan.update[0], .payload = req.update[0].payload },
        .{ .t = plan.update[1], .payload = req.update[1].payload },
    };
    var nonces: [written.len][seal.nonce_length]u8 = undefined;
    for (written, &nonces) |w, *nonce| {
        const opened = try seal.open(a, test_key, w.t.id, w.payload);
        const encoded = try taskmod.encodePayload(a, w.t);
        try std.testing.expectEqual(@as(usize, 0), opened.len % 256);
        try std.testing.expectEqualStrings(encoded, opened[0..encoded.len]);
        for (opened[encoded.len..]) |ch| try std.testing.expectEqual(@as(u8, ' '), ch);
        try std.base64.standard.Decoder.decode(nonce, w.payload["e1:".len..][0..32]); // 24 bytes
    }
    try std.testing.expect(!std.mem.eql(u8, &nonces[0], &nonces[1]));
    try std.testing.expect(!std.mem.eql(u8, &nonces[0], &nonces[2]));
    try std.testing.expect(!std.mem.eql(u8, &nonces[1], &nonces[2]));
}

// Both halves run under std.testing.allocator, so a leaked first message or a leaked
// parse scratch buffer fails the BUILD STEP.
test "recording twice frees the first message; clearError is idempotent" {
    const a = std.testing.allocator;
    var c = Client{ .io = undefined, .allocator = a, .config = undefined };
    defer c.clearError(a);
    try c.recordError(a, 429, "{\"error\":\"rate limited\"}");
    try c.recordError(a, 404, "{\"error\":\"not found\"}");
    try std.testing.expectEqual(@as(u16, 404), c.lastError().?.code);
    try std.testing.expectEqualStrings("not found", c.lastError().?.message);
    c.clearError(a);
    try std.testing.expect(c.lastError() == null);
    c.clearError(a); // idempotent
    try std.testing.expect(c.lastError() == null);
}

// An escaped JSON string is the one case where parseServerError allocates rather than
// slicing into the body; recordError's scratch arena has to absorb that.
test "recordError unescapes without leaking the parse scratch" {
    const a = std.testing.allocator;
    var c = Client{ .io = undefined, .allocator = a, .config = undefined };
    defer c.clearError(a);
    try c.recordError(a, 400, "{\"error\":\"quota \\\"hard\\\" limit\"}");
    try std.testing.expectEqualStrings("quota \"hard\" limit", c.lastError().?.message);
}

test "defaultMessage covers the statuses Stage 0 introduced" {
    try std.testing.expectEqualStrings("rate limited; try again shortly", defaultMessage(429));
    try std.testing.expectEqualStrings("request too large", defaultMessage(413));
    try std.testing.expectEqualStrings("access denied (check your secret)", defaultMessage(403));
    try std.testing.expectEqualStrings("unexpected response from server", defaultMessage(500));
}

// The only unit tests here that open a socket; `zig build test` only, since a bare
// `zig test src/api/client.zig` fails on the sibling imports (client/zig/CLAUDE.md).

// std.Io.net exposes no getsockname, so port 0 would leave the test unable to build a URL.
fn testListen(io: std.Io, first_port: u16) !struct { server: std.Io.net.Server, port: u16 } {
    const last = first_port +| 100;
    var port = first_port;
    while (port < last) : (port += 1) {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        const server = addr.listen(io, .{ .reuse_address = true }) catch continue;
        return .{ .server = server, .port = port };
    }
    return error.NoFreePort;
}

// Accept, then never write a byte.
fn blackHole(io: std.Io, listener: *std.Io.net.Server) void {
    var stream = listener.accept(io) catch return;
    defer stream.close(io);
    std.Io.sleep(io, .fromSeconds(5), .awake) catch {};
}

fn tinyResponder(io: std.Io, listener: *std.Io.net.Server) void {
    var stream = listener.accept(io) catch return;
    defer stream.close(io);

    var rbuf: [1024]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    _ = r.interface.peekDelimiterInclusive('\n') catch {};

    const payload = "{\"state_version\":1,\"tasks\":[]}";
    var wbuf: [512]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.print(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ payload.len, payload },
    ) catch {};
    w.interface.flush() catch {};
}

test "fetchTasks returns error.DeadlineExceeded against a server that never responds" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var l = try testListen(io, 18800);
    defer l.server.deinit(io);
    var hole = try io.concurrent(blackHole, .{ io, &l.server });
    defer _ = hole.cancel(io);

    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{l.port});
    const cfg = Config{ .url = url, .secret = "t", .timeout_ms = 200 };
    var client = Client.init(io, a, &cfg);

    const start = std.Io.Timestamp.now(io, .awake);
    // DeadlineExceeded is ours — no socket path produces it — so the deadline fired.
    try std.testing.expectError(error.DeadlineExceeded, client.fetchTasks(a));
    const elapsed = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
    try std.testing.expect(elapsed < 2 * std.time.ns_per_s);
}

test "a request that hits the deadline records no ApiError" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var l = try testListen(io, 18800);
    defer l.server.deinit(io);
    var hole = try io.concurrent(blackHole, .{ io, &l.server });
    defer _ = hole.cancel(io);

    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{l.port});
    const cfg = Config{ .url = url, .secret = "t", .timeout_ms = 200 };
    var client = Client.init(io, a, &cfg);

    try std.testing.expectError(error.DeadlineExceeded, client.fetchTasks(a));
    // Otherwise the CLI would print a stale `server error (409): …` from an earlier command.
    try std.testing.expect(client.lastError() == null);
}

test "timeout_ms = 0 disables the deadline" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var l = try testListen(io, 18900);
    defer l.server.deinit(io);
    var serving = try io.concurrent(tinyResponder, .{ io, &l.server });
    defer _ = serving.cancel(io);

    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{l.port});
    const cfg = Config{ .url = url, .secret = "t", .timeout_ms = 0 };
    var client = Client.init(io, a, &cfg);

    const tasks = try client.fetchTasks(a);
    try std.testing.expectEqual(@as(usize, 0), tasks.len);
}

// An error that happens BEFORE the deadline's own error can apply must still reach the
// caller as itself, not get swallowed or relabelled DeadlineExceeded. Binding then
// immediately closing the listener guarantees the port is refused, not merely unanswered.
test "a refused connection propagates through the deadline as ConnectionRefused" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var l = try testListen(io, 19000);
    l.server.deinit(io); // closed immediately: the port is refused, not merely silent

    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{l.port});
    const cfg = Config{ .url = url, .secret = "t", .timeout_ms = 10_000 };
    var client = Client.init(io, a, &cfg);

    const start = std.Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.ConnectionRefused, client.fetchTasks(a));
    const elapsed = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
    // Well under the 10s timeout_ms: the refusal is immediate, not deadline-timed.
    try std.testing.expect(elapsed < std.time.ns_per_s);
}
