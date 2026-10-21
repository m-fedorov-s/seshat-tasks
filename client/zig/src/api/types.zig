// The wire of schema/SCHEMA.md: a task as the server stores and serves it, and the bodies
// of the task endpoints. Payloads are decoded by core/task.zig's fromWire.

pub const WireTask = struct {
    id: []const u8,
    version: u64,
    payload: []const u8,
};

// GET /api/tasks/get, and the 200 of POST /api/tasks/write.
pub const TasksResponse = struct {
    state_version: u64 = 0,
    tasks: []WireTask,
};

// The 409 of POST /api/tasks/write: the stored tasks the request conflicted with, which
// is how a caller reconciles without a refetch.
pub const ConflictResponse = struct {
    conflicts: []WireTask,
};

pub const CreateOp = struct { id: []const u8, payload: []const u8 };
pub const UpdateOp = struct { id: []const u8, expected_version: u64, payload: []const u8 };
pub const DeleteOp = struct { id: []const u8, expected_version: u64 };

// POST /api/tasks/write: applied whole or not at all.
pub const WriteRequest = struct {
    create: []const CreateOp,
    update: []const UpdateOp,
    delete: []const DeleteOp,
};
