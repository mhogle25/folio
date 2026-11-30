const std = @import("std");
const lish = @import("lish");
const runner_mod = @import("runner.zig");

const Allocator = std.mem.Allocator;
const Args = lish.Args;
const ExecError = lish.exec.ExecError;
const Operation = lish.Operation;
const Param = lish.Param;
const LishType = lish.LishType;
const Registry = lish.Registry;
const Runner = runner_mod.Runner;

const on_off = [_]Param{.{ .name = "on", .arity = .optional }};

// Named presets, single-sourced: the op looks values up here, and each signature's
// literal-set is derived from `.keys()` (below) so the two can't drift.
const speed_presets = std.StaticStringMap(f32).initComptime(.{
    .{ "slow", 30.0 }, .{ "normal", 60.0 }, .{ "fast", 120.0 },
});
const delay_presets = std.StaticStringMap(f32).initComptime(.{
    .{ "short", 250.0 }, .{ "medium", 500.0 }, .{ "long", 1000.0 },
});

const op_instant = "instant";
const op_ffwd = "ffwd";
const op_speed = "speed";
const op_delay = "delay";
const op_scene = "scene";
const op_skip = "skip";
const op_continue = "continue";
const op_clear = "clear";
const op_end = "end";

// Op metadata (signature + description) lives here once, shared by the live
// registration below (which binds each op to the runner) and the metadata-only
// registration used by `--dump-ops`, so the dumped signatures cannot drift from
// the real ops.
const meta_instant = Operation.Meta{
    .signature = .{ .params = &on_off, .returns = .none },
    .description = "Toggle instant mode, or set it by truthiness.",
};
const meta_ffwd = Operation.Meta{
    .signature = .{ .params = &on_off, .returns = .none },
    .description = "Toggle skip confirmation (fast-forward), or set it by truthiness.",
};
const meta_speed = Operation.Meta{
    .signature = .{ .params = &.{Param{ .name = "speed", .arity = .optional, .type = LishType.oneOf(&.{.number}, speed_presets.keys()) }}, .returns = .none },
    .description = "Set typewriter speed: chars/sec, or a named preset; no arg resets to default.",
};
const meta_delay = Operation.Meta{
    .signature = .{ .params = &.{Param{ .name = "duration", .type = LishType.oneOf(&.{.number}, delay_presets.keys()) }}, .returns = .none },
    .description = "Pause the typewriter: milliseconds, or a named preset.",
};
const meta_scene = Operation.Meta{
    .signature = .{ .params = &.{Param{ .name = "name", .type = .string }}, .returns = .none },
    .description = "Jump to a named scene.",
};
const meta_skip = Operation.Meta{
    .signature = .{ .returns = .none },
    .description = "Flush and advance to the next beat without waiting for confirm.",
};
const meta_continue = Operation.Meta{
    .signature = .{ .returns = .none },
    .description = "Flush the current beat to waiting state without advancing.",
};
const meta_clear = Operation.Meta{
    .signature = .{ .returns = .none },
    .description = "Clear the render target.",
};
const meta_end = Operation.Meta{
    .signature = .{ .returns = .none },
    .description = "Immediately end the scene, bypassing remaining beats.",
};

/// Register all folio runner ops into the given registry, bound to the given runner.
pub fn registerAll(registry: *Registry, runner: *Runner, allocator: Allocator) lish.exec.RegisterOperationError!void {
    const g = registry.group(allocator, "folio");
    try g.register(op_instant, Operation.fromBoundFn(Runner, instantOp, runner, meta_instant));
    try g.register(op_ffwd, Operation.fromBoundFn(Runner, ffwdOp, runner, meta_ffwd));
    try g.register(op_speed, Operation.fromBoundFn(Runner, speedOp, runner, meta_speed));
    try g.register(op_delay, Operation.fromBoundFn(Runner, delayOp, runner, meta_delay));
    try g.register(op_scene, Operation.fromBoundFn(Runner, sceneOp, runner, meta_scene));
    try g.register(op_skip, Operation.fromBoundFn(Runner, skipOp, runner, meta_skip));
    try g.register(op_continue, Operation.fromBoundFn(Runner, continueOp, runner, meta_continue));
    try g.register(op_clear, Operation.fromBoundFn(Runner, clearOp, runner, meta_clear));
    try g.register(op_end, Operation.fromBoundFn(Runner, endOp, runner, meta_end));
}

/// Register only the metadata for folio's ops (no runner binding), so a registry
/// can describe folio's vocabulary without standing up a live session. Used by
/// `--dump-ops` to expose folio ops to editor tooling. The registered call is a
/// no-op: these entries describe the ops, they are never executed.
pub fn registerMetadataInto(registry: *Registry, allocator: Allocator) lish.exec.RegisterOperationError!void {
    const g = registry.group(allocator, "folio");
    try g.register(op_instant, Operation.fromFn(metadataNoop, meta_instant));
    try g.register(op_ffwd, Operation.fromFn(metadataNoop, meta_ffwd));
    try g.register(op_speed, Operation.fromFn(metadataNoop, meta_speed));
    try g.register(op_delay, Operation.fromFn(metadataNoop, meta_delay));
    try g.register(op_scene, Operation.fromFn(metadataNoop, meta_scene));
    try g.register(op_skip, Operation.fromFn(metadataNoop, meta_skip));
    try g.register(op_continue, Operation.fromFn(metadataNoop, meta_continue));
    try g.register(op_clear, Operation.fromFn(metadataNoop, meta_clear));
    try g.register(op_end, Operation.fromFn(metadataNoop, meta_end));
}

fn metadataNoop(_: Args) ExecError!?lish.Value {
    return null;
}

/// Toggle instant mode (0 args), or set it by truthiness (1 arg).
fn instantOp(self: *Runner, args: Args) ExecError!?lish.Value {
    switch (args.count()) {
        0 => self.instant_mode = !self.instant_mode,
        1 => self.instant_mode = (try args.at(0).get()) != null,
        else => |count| return args.env.failFmt(.arity_mismatch, "'" ++ op_instant ++ "' expects 0 or 1 arguments, got {d}", .{count}),
    }
    return null;
}

/// Toggle confirm_skips (0 args), or set it by truthiness (1 arg).
fn ffwdOp(self: *Runner, args: Args) ExecError!?lish.Value {
    switch (args.count()) {
        0 => self.config.confirm_skips = !self.config.confirm_skips,
        1 => self.config.confirm_skips = (try args.at(0).get()) != null,
        else => |count| return args.env.failFmt(.arity_mismatch, "'" ++ op_ffwd ++ "' expects 0 or 1 arguments, got {d}", .{count}),
    }
    return null;
}

/// Set the typewriter speed. Accepts a number (chars/sec) or one of:
///   "slow" = 30, "normal" = 60, "fast" = 120
/// With no arguments, resets to the host-configured default.
fn speedOp(self: *Runner, args: Args) ExecError!?lish.Value {
    if (args.count() == 0) {
        self.config.chars_per_sec = self.base_chars_per_sec;
        return null;
    }
    const value = try args.resolveSingle(op_speed);
    switch (value) {
        .string => |str| self.config.chars_per_sec = speed_presets.get(str) orelse
            return args.env.failFmt(.invalid_argument, "'" ++ op_speed ++ "' has no preset named '{s}'", .{str}),
        .int => |n| self.config.chars_per_sec = try zeroOrMore(args, op_speed, @floatFromInt(n)),
        .float => |f| self.config.chars_per_sec = try zeroOrMore(args, op_speed, f),
        .list => return args.env.failFmt(.type_mismatch, "'" ++ op_speed ++ "' expects a number or a preset name, got {s}", .{value.typeName()}),
    }
    return null;
}

/// Pause the typewriter for a duration. Accepts a number (milliseconds) or one of:
///   "short" = 250, "medium" = 500, "long" = 1000
fn delayOp(self: *Runner, args: Args) ExecError!?lish.Value {
    const value = try args.resolveSingle(op_delay);
    switch (value) {
        .string => |str| self.pause_remaining = delay_presets.get(str) orelse
            return args.env.failFmt(.invalid_argument, "'" ++ op_delay ++ "' has no preset named '{s}'", .{str}),
        .int => |n| self.pause_remaining = try zeroOrMore(args, op_delay, @floatFromInt(n)),
        .float => |f| self.pause_remaining = try zeroOrMore(args, op_delay, f),
        .list => return args.env.failFmt(.type_mismatch, "'" ++ op_delay ++ "' expects a number or a preset name, got {s}", .{value.typeName()}),
    }
    return null;
}

/// Jump to a named scene.
fn sceneOp(self: *Runner, args: Args) ExecError!?lish.Value {
    var name_buffer: [256]u8 = undefined;
    const name = try (try args.single(op_scene)).resolveString(op_scene, &name_buffer);
    if (!self.loadScene(name)) {
        return args.env.failFmt(.invalid_argument, "'" ++ op_scene ++ "': no scene named '{s}'", .{name});
    }
    return null;
}

/// Flush and immediately advance to the next beat without waiting for confirm.
fn skipOp(self: *Runner, args: Args) ExecError!?lish.Value {
    self.skipBeat() catch return outputFailed(args, op_skip);
    return null;
}

/// Flush the current beat to waiting state without advancing.
fn continueOp(self: *Runner, args: Args) ExecError!?lish.Value {
    self.continueBeat() catch return outputFailed(args, op_continue);
    return null;
}

/// Clear the render target.
fn clearOp(self: *Runner, args: Args) ExecError!?lish.Value {
    self.render_target.clear() catch return outputFailed(args, op_clear);
    return null;
}

fn zeroOrMore(args: Args, comptime op: []const u8, number: f64) ExecError!f64 {
    // NaN fails this comparison, like a negative.
    if (number >= 0) return number;
    return args.env.failFmt(.invalid_argument, "'" ++ op ++ "' expects a number that is 0 or more, got {d}", .{number});
}

fn outputFailed(args: Args, comptime op: []const u8) ExecError {
    // An op's error type is lish's, so a render failure becomes a lish error that stops the script.
    return args.env.fail(.internal, "'" ++ op ++ "' couldn't write its output");
}

/// Immediately end the scene, bypassing any remaining beats.
fn endOp(self: *Runner, args: Args) ExecError!?lish.Value {
    _ = args;
    self.endScene();
    return null;
}

const testing = std.testing;

test "registerMetadataInto exposes exactly folio's ops" {
    var registry = Registry.init(testing.allocator);
    defer registry.deinit(testing.allocator);
    try registerMetadataInto(&registry, testing.allocator);

    // Every op registered live by registerAll must also be described here (they
    // share the op-name consts and meta_* values), so the dump can't omit one.
    const names = [_][]const u8{
        op_instant, op_ffwd,     op_speed, op_delay, op_scene,
        op_skip,    op_continue, op_clear, op_end,
    };
    for (names) |name| try testing.expect(registry.getOperation(name) != null);

    // And no extras: exactly these folio-category ops, nothing stray.
    var folio_count: usize = 0;
    var it = registry.operationIterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.category) |category| {
            if (std.mem.eql(u8, category, "folio")) folio_count += 1;
        }
    }
    try testing.expectEqual(names.len, folio_count);
}
