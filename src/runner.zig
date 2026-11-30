const std = @import("std");
const lish = @import("lish");
const prog_mod = @import("programme.zig");

const Allocator = std.mem.Allocator;
const Programme = prog_mod.Programme;
const ProgrammeScene = prog_mod.ProgrammeScene;
const ProgrammeBeat = prog_mod.ProgrammeBeat;
const ProgrammeNode = prog_mod.ProgrammeNode;
const ProgrammeBlock = prog_mod.ProgrammeBlock;

/// A place in the .folio source, both counted from 1; the column counts characters.
pub const Location = struct {
    line: usize,
    column: usize,
};

/// Interface for receiving runner output. Implement by constructing a
/// RenderTarget with a context pointer and a Vtable of function pointers.
pub const RenderTarget = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Error = std.Io.Writer.Error;

    pub const Vtable = struct {
        /// Called once per character during typewriter emission, with the character's UTF-8 bytes.
        appendChar: *const fn (*anyopaque, []const u8) Error!void,
        /// Called to emit a string all at once (instant display).
        appendText: *const fn (*anyopaque, []const u8) Error!void,
        /// Called when transitioning to the next section.
        clear: *const fn (*anyopaque) Error!void,
        /// Called when a lish expression fails at runtime, with where in the script when known. message
        /// is valid only for the duration of the call: copy it to keep it.
        reportError: *const fn (*anyopaque, []const u8, ?Location) Error!void,
    };

    pub fn appendChar(self: RenderTarget, character: []const u8) Error!void {
        return self.vtable.appendChar(self.context, character);
    }

    pub fn appendText(self: RenderTarget, text: []const u8) Error!void {
        return self.vtable.appendText(self.context, text);
    }

    pub fn clear(self: RenderTarget) Error!void {
        return self.vtable.clear(self.context);
    }

    pub fn reportError(self: RenderTarget, message: []const u8, location: ?Location) Error!void {
        return self.vtable.reportError(self.context, message, location);
    }
};

pub const RunnerConfig = struct {
    /// Characters emitted per second during typewriter effect.
    chars_per_sec: f64 = 60.0,
    /// If true, confirm() while emitting flushes the current section instantly.
    confirm_skips: bool = true,
    /// If true, text nodes are emitted instantly instead of character-by-char on scene load.
    instant_mode: bool = false,
};

pub const RunnerState = enum {
    /// Typewriter is actively emitting characters.
    emitting,
    /// Current section fully displayed; waiting for confirm().
    waiting,
    /// Scene complete; no more beats.
    done,
};

pub const Runner = struct {
    // Consumer-provided (borrowed — must outlive the Runner)
    programme: *const Programme,
    registry: *lish.Registry,
    scope: *const lish.Scope,
    render_target: RenderTarget,
    config: RunnerConfig,

    // Allocator for lish evaluation results (reset per section)
    allocator: Allocator,
    eval_arena: std.heap.ArenaAllocator,

    // Commands deferred with %{ } — fired in order when the player confirms.
    deferred_queue: std.ArrayList(ProgrammeBlock),

    // Position
    runner_state: RunnerState,
    scene: ProgrammeScene,
    beat_index: usize,
    node_index: usize,

    // Current char-by-char text and position within it
    current_text: []const u8,
    char_index: usize,

    // Accumulated time since last character emission (milliseconds)
    char_timer: f64,

    /// Remaining delay before typewriter resumes (milliseconds). Set by the delay op.
    pause_remaining: f64,

    /// When true, text nodes are emitted instantly instead of character-by-char.
    /// char_string and char_lish nodes always use typewriter regardless of this flag.
    instant_mode: bool,

    // chars_per_sec, confirm_skips, and instant_mode from the initial config — restored on each scene load.
    base_chars_per_sec: f64,
    base_confirm_skips: bool,
    base_instant_mode: bool,

    pub fn init(
        programme: *const Programme,
        registry: *lish.Registry,
        scope: *const lish.Scope,
        render_target: RenderTarget,
        config: RunnerConfig,
        allocator: Allocator,
    ) Runner {
        return .{
            .programme = programme,
            .registry = registry,
            .scope = scope,
            .render_target = render_target,
            .config = config,
            .allocator = allocator,
            .eval_arena = std.heap.ArenaAllocator.init(allocator),
            .deferred_queue = .empty,
            .runner_state = .done,
            .scene = &.{},
            .beat_index = 0,
            .node_index = 0,
            .current_text = "",
            .char_index = 0,
            .char_timer = 0,
            .pause_remaining = 0,
            .instant_mode = config.instant_mode,
            .base_chars_per_sec = config.chars_per_sec,
            .base_confirm_skips = config.confirm_skips,
            .base_instant_mode = config.instant_mode,
        };
    }

    pub fn deinit(self: *Runner) void {
        self.deferred_queue.deinit(self.allocator);
        self.eval_arena.deinit();
    }

    /// Load a scene by name. Returns false if the scene does not exist.
    /// Resets all runner state and begins emission from the first beat.
    pub fn loadScene(self: *Runner, name: []const u8) bool {
        const scene = self.programme.getScene(name) orelse return false;
        self.scene = scene;
        self.beat_index = 0;
        self.char_timer = 0;
        self.pause_remaining = 0;
        self.instant_mode = self.base_instant_mode;
        self.config.chars_per_sec = self.base_chars_per_sec;
        self.config.confirm_skips = self.base_confirm_skips;
        if (scene.len > 0) {
            self.enterBeat();
        } else {
            self.runner_state = .done;
        }
        return true;
    }

    /// Advance the runner by delta_ms milliseconds. Drains any active delay
    /// first, then emits characters. Surplus time after a delay expires carries
    /// over into character emission. Returns the current state after advancement.
    pub fn advance(self: *Runner, delta_ms: f64) RenderTarget.Error!RunnerState {
        if (self.runner_state != .emitting) return self.runner_state;

        var remaining = delta_ms;

        if (self.pause_remaining > 0) {
            if (remaining <= self.pause_remaining) {
                self.pause_remaining -= remaining;
                return self.runner_state;
            }
            remaining -= self.pause_remaining;
            self.pause_remaining = 0;
        }

        // Speed 0 is a pause: time spent in it isn't owed once the speed comes back.
        if (self.config.chars_per_sec > 0) self.char_timer += remaining;
        const ms_per_char = 1000.0 / self.config.chars_per_sec;

        while (try self.step(ms_per_char)) {
            if (self.pause_remaining > 0) break;
        }

        return self.runner_state;
    }

    /// Handle player confirmation. Context-sensitive:
    ///   emitting + confirm_skips: flush current beat instantly → waiting
    ///   emitting + !confirm_skips: no effect
    ///   waiting: advance to next beat (or done)
    ///   done: no effect
    pub fn confirm(self: *Runner) RenderTarget.Error!void {
        switch (self.runner_state) {
            .emitting => if (self.config.confirm_skips) try self.flushBeat(),
            .waiting => try self.advanceBeat(),
            .done => {},
        }
    }

    /// Flush the current beat instantly without advancing. Transitions to waiting.
    /// Intended for use by the continue op.
    pub fn continueBeat(self: *Runner) RenderTarget.Error!void {
        try self.flushBeat();
    }

    /// Flush the current beat instantly and immediately advance to the next.
    /// Intended for use by the skip op.
    pub fn skipBeat(self: *Runner) RenderTarget.Error!void {
        try self.flushBeat();
        try self.advanceBeat();
    }

    /// Immediately end the scene regardless of remaining beats.
    /// Intended for use by the end op.
    pub fn endScene(self: *Runner) void {
        self.runner_state = .done;
    }

    pub fn getState(self: *const Runner) RunnerState {
        return self.runner_state;
    }

    fn currentBeat(self: *const Runner) ?ProgrammeBeat {
        if (self.beat_index >= self.scene.len) return null;
        return self.scene[self.beat_index];
    }

    fn enterBeat(self: *Runner) void {
        _ = self.eval_arena.reset(.retain_capacity);
        self.node_index = 0;
        self.current_text = "";
        self.char_index = 0;
        self.deferred_queue.clearRetainingCapacity();

        if (self.currentBeat() == null) {
            self.runner_state = .done;
            return;
        }

        self.runner_state = .emitting;
    }

    /// Process one step of the runner. Returns true if more processing may
    /// be possible this frame, false if we should stop (timer exhausted or done).
    fn step(self: *Runner, ms_per_char: f64) RenderTarget.Error!bool {
        if (self.runner_state != .emitting) return false;

        // If we have pending chars in the current text node, try to drip one.
        if (self.current_text.len > 0) {
            if (self.char_index < self.current_text.len) {
                if (self.char_timer < ms_per_char) return false;
                const character = characterAt(self.current_text, self.char_index);
                try self.render_target.appendChar(character);
                self.char_index += character.len;
                self.char_timer -= ms_per_char;
                return true;
            }
            // Current text node exhausted; advance to the next node.
            self.node_index += 1;
            self.current_text = "";
            self.char_index = 0;
        }

        return self.loadNode();
    }

    /// Load and process the node at the current node_index.
    /// Free nodes (instant, void) are consumed immediately and return true.
    /// Char nodes set current_text and return true (to drip on next step).
    /// Returns false when the section is exhausted (sets state to waiting).
    fn loadNode(self: *Runner) RenderTarget.Error!bool {
        const beat = self.currentBeat() orelse {
            self.runner_state = .waiting;
            return false;
        };

        if (self.node_index >= beat.len) {
            self.runner_state = .waiting;
            return false;
        }

        switch (beat[self.node_index]) {
            .lish_inline => |block| {
                // Fires at typewriter position — immediately before the next character.
                self.node_index += 1;
                try self.executeSideEffect(block);
                return true;
            },
            .lish_defer => |block| {
                // Queued for confirm time — fires when the player advances.
                self.node_index += 1;
                try self.deferUnit(block);
                return true;
            },
            .instant_string => |str| {
                try self.render_target.appendText(str);
                self.node_index += 1;
                return true;
            },
            .instant_lish => |block| {
                const str = try self.evaluateToString(block);
                if (str.len > 0) try self.render_target.appendText(str);
                self.node_index += 1;
                return true;
            },
            .text => |str| {
                if (self.instant_mode) {
                    try self.render_target.appendText(str);
                    self.node_index += 1;
                    return true;
                }
                self.current_text = str;
                self.char_index = 0;
                return true;
            },
            .char_string => |str| {
                // Always char-by-char regardless of instant_mode.
                self.current_text = str;
                self.char_index = 0;
                return true;
            },
            .char_lish => |block| {
                // Always char-by-char; evaluate once then drip.
                self.current_text = try self.evaluateToString(block);
                self.char_index = 0;
                return true;
            },
        }
    }

    /// Flush all remaining content in the current beat instantly.
    fn flushBeat(self: *Runner) RenderTarget.Error!void {
        const beat = self.currentBeat() orelse {
            self.runner_state = .waiting;
            return;
        };

        // Emit any remaining chars of the current text node.
        if (self.current_text.len > 0) {
            if (self.char_index < self.current_text.len) {
                try self.render_target.appendText(self.current_text[self.char_index..]);
            }
            self.current_text = "";
            self.char_index = 0;
            self.node_index += 1;
        }

        // Process all remaining nodes instantly.
        while (self.node_index < beat.len) {
            const prog_node = beat[self.node_index];
            self.node_index += 1;
            switch (prog_node) {
                .lish_inline => |block| try self.executeSideEffect(block),
                .lish_defer => |block| try self.deferUnit(block),
                .text, .char_string => |str| try self.render_target.appendText(str),
                .instant_string => |str| try self.render_target.appendText(str),
                .char_lish, .instant_lish => |block| {
                    const str = try self.evaluateToString(block);
                    if (str.len > 0) try self.render_target.appendText(str);
                },
            }
        }

        self.runner_state = .waiting;
    }

    fn advanceBeat(self: *Runner) RenderTarget.Error!void {
        // Drain deferred queue by swapping it out before iterating.
        // This keeps the list stable even if a command (e.g. scene op) calls
        // enterBeat() and clears self.deferred_queue mid-execution.
        var pending = self.deferred_queue;
        self.deferred_queue = .empty;
        defer pending.deinit(self.allocator);

        for (pending.items) |block| {
            try self.executeSideEffect(block);
        }

        try self.render_target.clear();

        // If a deferred command changed runner state (e.g. scene op called
        // loadScene which called enterBeat), don't auto-advance.
        if (self.runner_state != .waiting) return;

        self.beat_index += 1;
        if (self.beat_index >= self.scene.len) {
            self.runner_state = .done;
            return;
        }
        self.enterBeat();
    }

    fn deferUnit(self: *Runner, block: ProgrammeBlock) RenderTarget.Error!void {
        self.deferred_queue.append(self.allocator, block) catch |err| switch (err) {
            error.OutOfMemory => try self.render_target.reportError("out of memory", null),
        };
    }

    fn executeSideEffect(self: *Runner, block: ProgrammeBlock) RenderTarget.Error!void {
        var env = lish.Env{
            .registry = self.registry,
            .allocator = self.eval_arena.allocator(),
        };
        const frame = env.enterUnit(block.unit.unit_id, block.unit.site_count) catch |err| switch (err) {
            error.OutOfMemory => return self.render_target.reportError("out of memory", null),
        };
        defer env.exitUnit(frame);
        _ = block.unit.root.proc(&env, self.scope) catch |err| try self.reportFailure(&env, err, block);
    }

    fn evaluateToString(self: *Runner, block: ProgrammeBlock) RenderTarget.Error![]const u8 {
        const eval_alloc = self.eval_arena.allocator();
        var env = lish.Env{
            .registry = self.registry,
            .allocator = eval_alloc,
        };
        const frame = env.enterUnit(block.unit.unit_id, block.unit.site_count) catch |err| switch (err) {
            error.OutOfMemory => {
                try self.render_target.reportError("out of memory", null);
                return "";
            },
        };
        defer env.exitUnit(frame);
        const result = block.unit.root.proc(&env, self.scope) catch |err| {
            try self.reportFailure(&env, err, block);
            return "";
        };
        const value = result orelse return "";
        return valueToString(value, eval_alloc) catch |err| switch (err) {
            error.OutOfMemory => {
                try self.render_target.reportError("out of memory", null);
                return "";
            },
        };
    }

    fn reportFailure(self: *Runner, env: *const lish.Env, err: lish.exec.ExecError, block: ProgrammeBlock) RenderTarget.Error!void {
        switch (err) {
            error.OutOfMemory => return self.render_target.reportError("out of memory", null),
            error.RuntimeError => {
                const problem = env.runtime_error orelse return self.render_target.reportError("unknown error", self.locate(block.start));
                return self.render_target.reportError(problem.message, self.locate(failureOffset(block, problem)));
            },
        }
    }

    fn locate(self: *const Runner, offset: usize) Location {
        const where = lish.diagnostics.locate(self.programme.source, offset);
        return .{ .line = where.line, .column = where.column };
    }
};

fn failureOffset(block: ProgrammeBlock, problem: lish.exec.RuntimeErr) usize {
    // A place inside a macro's own text isn't in the .folio file, so the block stands in for it.
    if (problem.macro != null) return block.start;
    const position = problem.position orelse return block.start;
    return block.start + position.start;
}

fn characterAt(text: []const u8, index: usize) []const u8 {
    if (std.ascii.isAscii(text[index])) return text[index..][0..1];
    const length = std.unicode.utf8ByteSequenceLength(text[index]) catch |err| switch (err) {
        // A byte that doesn't start a UTF-8 character stands alone.
        error.Utf8InvalidStartByte => return text[index..][0..1],
    };
    return text[index..@min(text.len, index + length)];
}

fn valueToString(value: lish.Value, allocator: Allocator) Allocator.Error![]const u8 {
    return switch (value) {
        .string => |str| str,
        .int => |n| allocator.print("{}", .{n}),
        .float => |f| allocator.print("{d}", .{f}),
        .list => |items| listToText(items, allocator),
    };
}

/// Join every non-list leaf under `items` with single spaces, in order.
/// Walks with an index-frame stack, so nesting depth is unbounded (no native
/// recursion to overflow).
fn listToText(items: []const ?lish.Value, allocator: Allocator) Allocator.Error![]const u8 {
    var buf: std.ArrayList(u8) = .empty;

    var stack: std.ArrayList(TextFrame) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .items = items });

    while (stack.items.len > 0) {
        const frame = &stack.items[stack.items.len - 1];
        if (frame.index >= frame.items.len) {
            _ = stack.pop();
            continue;
        }

        const item = frame.items[frame.index] orelse {
            frame.index += 1;
            continue;
        };
        frame.index += 1;

        if (frame.emitted_any) try buf.append(allocator, ' ');
        frame.emitted_any = true;

        // Appending may grow the stack and move `frame`; it is not read again
        // this iteration.
        switch (item) {
            .list => |nested| try stack.append(allocator, .{ .items = nested }),
            else => try buf.appendSlice(allocator, try valueToString(item, allocator)),
        }
    }

    return buf.items;
}

const TextFrame = struct {
    items: []const ?lish.Value,
    index: usize = 0,
    emitted_any: bool = false,
};

const lexer = @import("lexer.zig");
const parser = @import("parser.zig");

fn parseAndCompile(source: []const u8, allocator: Allocator) !prog_mod.Programme {
    var result = try prog_mod.compileSource(source, allocator);
    return switch (result) {
        .ok => |prog| prog,
        .err => |*errors| {
            errors.deinit();
            return error.CompileFailed;
        },
    };
}

const TestTarget = struct {
    allocator: Allocator,
    buffer: std.ArrayList(u8),
    clears: usize,
    /// Slices into the runner's eval arena — valid as long as the runner is alive.
    error_log: std.ArrayList([]const u8),
    error_locations: std.ArrayList(?Location),

    fn init(allocator: Allocator) TestTarget {
        return .{ .allocator = allocator, .buffer = .empty, .clears = 0, .error_log = .empty, .error_locations = .empty };
    }

    fn deinit(self: *TestTarget) void {
        self.buffer.deinit(self.allocator);
        self.error_log.deinit(self.allocator);
        self.error_locations.deinit(self.allocator);
    }

    fn renderTarget(self: *TestTarget) RenderTarget {
        return .{ .context = self, .vtable = &vtable };
    }

    fn output(self: *const TestTarget) []const u8 {
        return self.buffer.items;
    }

    const vtable = RenderTarget.Vtable{
        .appendChar = appendChar,
        .appendText = appendText,
        .clear = clear,
        .reportError = reportError,
    };

    fn appendChar(ctx: *anyopaque, character: []const u8) RenderTarget.Error!void {
        const self: *TestTarget = @ptrCast(@alignCast(ctx));
        self.buffer.appendSlice(self.allocator, character) catch return error.WriteFailed;
    }

    fn appendText(ctx: *anyopaque, text: []const u8) RenderTarget.Error!void {
        const self: *TestTarget = @ptrCast(@alignCast(ctx));
        self.buffer.appendSlice(self.allocator, text) catch return error.WriteFailed;
    }

    fn clear(ctx: *anyopaque) RenderTarget.Error!void {
        const self: *TestTarget = @ptrCast(@alignCast(ctx));
        self.buffer.clearRetainingCapacity();
        self.clears += 1;
    }

    fn reportError(ctx: *anyopaque, message: []const u8, location: ?Location) RenderTarget.Error!void {
        const self: *TestTarget = @ptrCast(@alignCast(ctx));
        self.error_log.append(self.allocator, message) catch return error.WriteFailed;
        self.error_locations.append(self.allocator, location) catch return error.WriteFailed;
    }
};

test "loadScene returns false for unknown scene" {
    var prog = try parseAndCompile("::main\nHello.", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();

    try std.testing.expect(!runner.loadScene("unknown"));
    try std.testing.expectEqual(RunnerState.done, runner.getState());
}

test "advance emits text character by character" {
    var prog = try parseAndCompile("::main\nhello", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    // 1 char per second → ms_per_char = 1000ms; advance(1000) emits exactly 1 char
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    _ = runner.loadScene("main");

    _ = try runner.advance(1000.0);
    try std.testing.expectEqualStrings("h", target.output());

    _ = try runner.advance(1000.0);
    try std.testing.expectEqualStrings("he", target.output());

    _ = try runner.advance(1000.0);
    try std.testing.expectEqualStrings("hel", target.output());
}

test "advance completes section and enters waiting state" {
    var prog = try parseAndCompile("::main\nhi", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    _ = runner.loadScene("main");

    // "hi" = 2 chars; 2000ms covers both
    const state = runner.advance(2000.0);
    try std.testing.expectEqualStrings("hi", target.output());
    try std.testing.expectEqual(RunnerState.waiting, state);
}

test "instant_string emits all at once" {
    var prog = try parseAndCompile("::main\n#\"hello\"", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    // Very slow typewriter — instant_string should bypass it entirely
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 0.001 }, std.testing.allocator);
    defer runner.deinit();

    _ = runner.loadScene("main");
    _ = try runner.advance(1.0);

    // Instant string appears even though timer hasn't budged enough for chars
    try std.testing.expectEqualStrings("hello", target.output());
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());
}

test "char_string always typewriter even in instant_mode" {
    var prog = try parseAndCompile("::main\n@\"hi\"", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    _ = runner.loadScene("main");
    runner.instant_mode = true;

    // Only one char-worth of time — should emit 'h' only
    _ = try runner.advance(1000.0);
    try std.testing.expectEqualStrings("h", target.output());
    try std.testing.expectEqual(RunnerState.emitting, runner.getState());
}

test "confirm advances to next section and clears" {
    const source =
        \\::main
        \\Hello.
        \\;;
        \\World.
    ;
    var prog = try parseAndCompile(source, std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    _ = runner.loadScene("main");

    // Finish section 1
    _ = try runner.advance(1_000_000.0);
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());

    try runner.confirm();

    // clear() should have been called; buffer reset
    try std.testing.expectEqual(@as(usize, 1), target.clears);
    try std.testing.expectEqual(RunnerState.emitting, runner.getState());
}

test "confirm with confirm_skips flushes remaining text" {
    var prog = try parseAndCompile("::main\nhello", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0, .confirm_skips = true }, std.testing.allocator);
    defer runner.deinit();

    _ = runner.loadScene("main");

    // Emit only 'h'
    _ = try runner.advance(1000.0);
    try std.testing.expectEqualStrings("h", target.output());

    // Confirm while still emitting — should flush rest
    try runner.confirm();
    try std.testing.expectEqualStrings("hello", target.output());
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());
}

test "confirm without confirm_skips does not flush" {
    var prog = try parseAndCompile("::main\nhello", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0, .confirm_skips = false }, std.testing.allocator);
    defer runner.deinit();

    _ = runner.loadScene("main");

    _ = try runner.advance(1000.0);
    try std.testing.expectEqualStrings("h", target.output());

    try runner.confirm();
    // Still emitting, nothing flushed
    try std.testing.expectEqualStrings("h", target.output());
    try std.testing.expectEqual(RunnerState.emitting, runner.getState());
}

test "last section confirm results in done" {
    var prog = try parseAndCompile("::main\nhi", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();

    _ = runner.loadScene("main");
    _ = try runner.advance(1_000_000.0);
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());

    try runner.confirm();
    try std.testing.expectEqual(RunnerState.done, runner.getState());
}

/// Test-only op that increments a counter each time it is called.
const FireCounter = struct {
    count: usize = 0,

    fn inc(self: *FireCounter, args: lish.Args) lish.exec.ExecError!?lish.Value {
        _ = args;
        self.count += 1;
        return null;
    }
};

test "lish_inline fires between preceding and following text" {
    // Beat: text("A"), lish_inline(ping), text("B")
    // After 'A' is emitted, ping fires and 'B' is loaded — but not yet emitted.
    var prog = try parseAndCompile("::main\nA{ ping }B", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var counter = FireCounter{};
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try registry.registerOperation(
        std.testing.allocator,
        "ping",
        lish.Operation.fromBoundFn(FireCounter, FireCounter.inc, &counter, .{ .signature = .{ .returns = .none }, .description = "Test op: count how many times it fires." }),
    );

    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    _ = runner.loadScene("main");

    // 500ms: timer building, nothing emitted yet
    _ = try runner.advance(500.0);
    try std.testing.expectEqualStrings("", target.output());
    try std.testing.expectEqual(@as(usize, 0), counter.count);

    // Another 500ms: 'A' emits, ping fires inline, 'B' loaded but not yet emitted
    _ = try runner.advance(500.0);
    try std.testing.expectEqualStrings("A", target.output());
    try std.testing.expectEqual(@as(usize, 1), counter.count);
    try std.testing.expectEqual(RunnerState.emitting, runner.getState());
}

test "lish_inline at beat end fires when waiting state begins" {
    // Beat: text("A"), lish_inline(ping) — inline is the last node
    var prog = try parseAndCompile("::main\nA{ ping }", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var counter = FireCounter{};
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try registry.registerOperation(
        std.testing.allocator,
        "ping",
        lish.Operation.fromBoundFn(FireCounter, FireCounter.inc, &counter, .{ .signature = .{ .returns = .none }, .description = "Test op: count how many times it fires." }),
    );

    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    _ = runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);
    try std.testing.expectEqual(@as(usize, 1), counter.count);
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());
}

test "lish_defer does not fire during advance, fires on confirm" {
    // Beat: text("AB"), lish_defer(ping) — deferred should be silent until confirm
    var prog = try parseAndCompile("::main\nAB%{ ping }", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var counter = FireCounter{};
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try registry.registerOperation(
        std.testing.allocator,
        "ping",
        lish.Operation.fromBoundFn(FireCounter, FireCounter.inc, &counter, .{ .signature = .{ .returns = .none }, .description = "Test op: count how many times it fires." }),
    );

    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    _ = runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);
    try std.testing.expectEqualStrings("AB", target.output());
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());
    // Deferred command has NOT fired yet
    try std.testing.expectEqual(@as(usize, 0), counter.count);

    try runner.confirm();
    // Now it fires
    try std.testing.expectEqual(@as(usize, 1), counter.count);
}

test "lish_defer fires in declaration order" {
    // Two deferred pings — both fire on confirm, first then second
    var prog = try parseAndCompile("::main\n%{ ping }%{ ping }", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var counter = FireCounter{};
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try registry.registerOperation(
        std.testing.allocator,
        "ping",
        lish.Operation.fromBoundFn(FireCounter, FireCounter.inc, &counter, .{ .signature = .{ .returns = .none }, .description = "Test op: count how many times it fires." }),
    );

    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();
    _ = runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());
    try std.testing.expectEqual(@as(usize, 0), counter.count);

    try runner.confirm();
    try std.testing.expectEqual(@as(usize, 2), counter.count);
}

test "lish_inline runtime error is reported" {
    // 'unknown' is not registered — should produce a runtime error
    var prog = try parseAndCompile("::main\nA{ unknown }B", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();
    _ = runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);

    try std.testing.expectEqual(@as(usize, 1), target.error_log.items.len);
}

test "lish_defer runtime error is reported on confirm" {
    var prog = try parseAndCompile("::main\nAB%{ unknown }", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();
    _ = runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);
    // No errors yet — deferred has not fired
    try std.testing.expectEqual(@as(usize, 0), target.error_log.items.len);
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());

    try runner.confirm();
    try std.testing.expectEqual(@as(usize, 1), target.error_log.items.len);
}

test "instant_lish runtime error is reported and output is empty" {
    var prog = try parseAndCompile("::main\n#{ unknown }", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();
    _ = runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);

    try std.testing.expectEqual(@as(usize, 1), target.error_log.items.len);
    try std.testing.expectEqualStrings("", target.output());
}

const ops_mod = @import("ops.zig");

test "ffwd with no args toggles confirm_skips" {
    // Start with confirm_skips = true; { ffwd } should flip it to false
    var prog = try parseAndCompile("::main\n{ ffwd }", std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);

    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .confirm_skips = true }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    _ = runner.loadScene("main");
    try std.testing.expect(runner.config.confirm_skips);

    _ = try runner.advance(1_000_000.0);
    try std.testing.expect(!runner.config.confirm_skips);
}

test "ffwd with $none disables confirm_skips" {
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try lish.builtins.registerAll(&registry, std.testing.allocator);

    var prog = try parseAndCompile("::main\n{ ffwd $none }", std.testing.allocator);
    defer prog.deinit();
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .confirm_skips = true }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    _ = runner.loadScene("main");
    _ = try runner.advance(1_000_000.0);
    try std.testing.expect(!runner.config.confirm_skips);
}

test "ffwd with truthy value enables confirm_skips" {
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);

    var prog = try parseAndCompile("::main\n{ ffwd \"yes\" }", std.testing.allocator);
    defer prog.deinit();
    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .confirm_skips = false }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    _ = runner.loadScene("main");
    _ = try runner.advance(1_000_000.0);
    try std.testing.expect(runner.config.confirm_skips);
}

test "loadScene resets confirm_skips to configured default" {
    const source =
        \\::main
        \\{ ffwd $none }
        \\
        \\::other
        \\hello
    ;
    var prog = try parseAndCompile(source, std.testing.allocator);
    defer prog.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try lish.builtins.registerAll(&registry, std.testing.allocator);

    var runner = Runner.init(&prog, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .confirm_skips = true }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    _ = runner.loadScene("main");
    _ = try runner.advance(1_000_000.0);
    // ffwd $none ran — confirm_skips should now be false
    try std.testing.expect(!runner.config.confirm_skips);

    // Loading a new scene resets to the configured default (true)
    _ = runner.loadScene("other");
    try std.testing.expect(runner.config.confirm_skips);
}

test "valueToString joins nested leaves with spaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const inner = try alloc.alloc(?lish.Value, 2);
    inner[0] = .{ .int = 2 };
    inner[1] = .{ .int = 3 };
    const outer = try alloc.alloc(?lish.Value, 3);
    outer[0] = .{ .int = 1 };
    outer[1] = .{ .list = inner };
    outer[2] = .{ .int = 4 };

    const text = try valueToString(.{ .list = outer }, alloc);
    try std.testing.expectEqualStrings("1 2 3 4", text);
}

test "valueToString handles deep nesting without native recursion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // A chain this deep overflows the native stack if the walk recurses.
    var deep: lish.Value = .{ .int = 7 };
    for (0..100_000) |_| {
        const items = try alloc.alloc(?lish.Value, 1);
        items[0] = deep;
        deep = .{ .list = items };
    }

    const text = try valueToString(deep, alloc);
    try std.testing.expectEqualStrings("7", text);
}

const BrokenOutputTarget = struct {
    reported: std.ArrayList([]const u8),
    allocator: Allocator,

    fn init(allocator: Allocator) BrokenOutputTarget {
        return .{ .reported = .empty, .allocator = allocator };
    }

    fn deinit(self: *BrokenOutputTarget) void {
        self.reported.deinit(self.allocator);
    }

    fn renderTarget(self: *BrokenOutputTarget) RenderTarget {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable = RenderTarget.Vtable{
        .appendChar = appendChar,
        .appendText = appendText,
        .clear = clear,
        .reportError = reportError,
    };

    fn appendChar(_: *anyopaque, _: []const u8) RenderTarget.Error!void {
        return error.WriteFailed;
    }

    fn appendText(_: *anyopaque, _: []const u8) RenderTarget.Error!void {
        return error.WriteFailed;
    }

    fn clear(_: *anyopaque) RenderTarget.Error!void {
        return error.WriteFailed;
    }

    fn reportError(context: *anyopaque, message: []const u8, _: ?Location) RenderTarget.Error!void {
        const self: *BrokenOutputTarget = @ptrCast(@alignCast(context));
        self.reported.append(self.allocator, message) catch return error.WriteFailed;
    }
};

test "a render that fails stops advance and confirm with WriteFailed" {
    var programme = try parseAndCompile("::main\nHello.\n", std.testing.allocator);
    defer programme.deinit();
    var target = BrokenOutputTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();

    try std.testing.expect(runner.loadScene("main"));
    try std.testing.expectError(error.WriteFailed, runner.advance(1000));
    try std.testing.expectError(error.WriteFailed, runner.confirm());
}

test "a deferred command that can't be queued is reported, not dropped" {
    var programme = try parseAndCompile("::main\n%{ 1 }\n", std.testing.allocator);
    defer programme.deinit();
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, failing.allocator());
    defer runner.deinit();

    try std.testing.expect(runner.loadScene("main"));
    _ = try runner.advance(1000);
    try std.testing.expectEqual(@as(usize, 1), target.error_log.items.len);
    try std.testing.expectEqualStrings("out of memory", target.error_log.items[0]);
}

test "an op whose rendering fails stops its unit with a lish error naming the op" {
    var programme = try parseAndCompile("::main\n{ skip }first\n", std.testing.allocator);
    defer programme.deinit();
    var target = BrokenOutputTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try std.testing.expect(runner.loadScene("main"));
    _ = try runner.advance(1000);
    try std.testing.expectEqual(@as(usize, 1), target.reported.items.len);
    try std.testing.expectEqualStrings("'skip' couldn't write its output", target.reported.items[0]);
}

test "continue and clear whose rendering fails stop their unit with a lish error naming the op" {
    const cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "::main\n{ continue }first\n", .expected = "'continue' couldn't write its output" },
        .{ .source = "::main\n{ clear }first\n", .expected = "'clear' couldn't write its output" },
    };
    for (cases) |case| {
        var programme = try parseAndCompile(case.source, std.testing.allocator);
        defer programme.deinit();
        var target = BrokenOutputTarget.init(std.testing.allocator);
        defer target.deinit();
        var registry = lish.Registry.init(std.testing.allocator);
        defer registry.deinit(std.testing.allocator);
        var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
        defer runner.deinit();
        try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

        try std.testing.expect(runner.loadScene("main"));
        _ = runner.advance(1000) catch |err| try std.testing.expectEqual(error.WriteFailed, err);
        try std.testing.expectEqualStrings(case.expected, target.reported.items[0]);
    }
}

test "a value whose evaluation runs out of memory is reported, never shown as nothing" {
    // Small to evaluate, 200 KB as text, so turning it into text needs fresh memory.
    const line = "a hundred characters of dialogue, repeated until the text is far larger than the list holding it.";
    var programme = try parseAndCompile("::main\n#{ fillby 2000 \"" ++ line ++ "\" }\n", std.testing.allocator);
    defer programme.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try lish.builtins.registerAll(&registry, std.testing.allocator);

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var target = TestTarget.init(std.testing.allocator);
        defer target.deinit();
        var fail_once = lish.fail_once.FailOnceAllocator.init(std.testing.allocator, fail_index);
        var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, fail_once.allocator());
        defer runner.deinit();

        try std.testing.expect(runner.loadScene("main"));
        _ = try runner.advance(1000);
        try std.testing.expect(target.output().len > 0 or target.error_log.items.len > 0);
        if (!fail_once.failed) break;
    }
}

test "speed 0 pauses the typewriter, and the paused time isn't emitted when the speed comes back" {
    var programme = try parseAndCompile("::main\n{ speed 0 }ABCDE", std.testing.allocator);
    defer programme.deinit();
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try std.testing.expect(runner.loadScene("main"));
    _ = try runner.advance(0);
    _ = try runner.advance(10_000);
    try std.testing.expectEqualStrings("", target.output());

    runner.config.chars_per_sec = 1.0;
    _ = try runner.advance(1000);
    try std.testing.expectEqualStrings("A", target.output());
}

test "an infinite delay holds the typewriter" {
    var programme = try parseAndCompile("::main\n{ delay (** 10.0 400) }AB", std.testing.allocator);
    defer programme.deinit();
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    try lish.builtins.registerAll(&registry, std.testing.allocator);
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try std.testing.expect(runner.loadScene("main"));
    _ = try runner.advance(0);
    _ = try runner.advance(1e12);
    try std.testing.expectEqualStrings("", target.output());
    try std.testing.expectEqual(@as(usize, 0), target.error_log.items.len);
}

test "speed and delay refuse a negative number or NaN, naming it" {
    const cases = [_]struct { script: []const u8, message: []const u8 }{
        .{ .script = "::main\n{ speed -1 }A", .message = "'speed' expects a number that is 0 or more, got -1" },
        .{ .script = "::main\n{ speed -0.5 }A", .message = "'speed' expects a number that is 0 or more, got -0.5" },
        .{ .script = "::main\n{ speed (- (** 10.0 400) (** 10.0 400)) }A", .message = "'speed' expects a number that is 0 or more, got -nan" },
        .{ .script = "::main\n{ delay -5 }A", .message = "'delay' expects a number that is 0 or more, got -5" },
        .{ .script = "::main\n{ delay (- 0 (** 10.0 400)) }A", .message = "'delay' expects a number that is 0 or more, got -inf" },
    };
    for (cases) |case| {
        var programme = try parseAndCompile(case.script, std.testing.allocator);
        defer programme.deinit();
        var target = TestTarget.init(std.testing.allocator);
        defer target.deinit();
        var registry = lish.Registry.init(std.testing.allocator);
        defer registry.deinit(std.testing.allocator);
        var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
        defer runner.deinit();
        try lish.builtins.registerAll(&registry, std.testing.allocator);
        try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

        try std.testing.expect(runner.loadScene("main"));
        _ = try runner.advance(0);
        try std.testing.expectEqual(@as(usize, 1), target.error_log.items.len);
        try std.testing.expectEqualStrings(case.message, target.error_log.items[0]);
        try std.testing.expectEqual(@as(f64, 1.0), runner.config.chars_per_sec);
        try std.testing.expectEqual(@as(f64, 0), runner.pause_remaining);
    }
}

test "a runtime mistake is placed in the .folio file: at the failing op, or at the call when it failed inside a macro" {
    var programme = try parseAndCompile("::main\nHi{ say 1 }{ panic \"boom\" }\n\u{e9}{ + 1 (boom \"inside\") }there", std.testing.allocator);
    defer programme.deinit();
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try lish.builtins.registerAll(&registry, std.testing.allocator);
    _ = try lish.process.loadMacroModule(&registry, "boom x | + 1 (panic :x) ;");
    var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try std.testing.expect(runner.loadScene("main"));
    _ = try runner.advance(1_000_000);
    try std.testing.expectEqual(@as(usize, 2), target.error_log.items.len);
    try std.testing.expectEqualStrings("boom", target.error_log.items[0]);
    try std.testing.expectEqual(@as(?Location, .{ .line = 2, .column = 14 }), target.error_locations.items[0]);
    try std.testing.expectEqualStrings("inside", target.error_log.items[1]);
    try std.testing.expectEqual(@as(?Location, .{ .line = 3, .column = 8 }), target.error_locations.items[1]);
}

test "the typewriter emits one whole character per step, however many bytes it is" {
    var programme = try parseAndCompile("::main\n\u{e9}\u{1f600}x", std.testing.allocator);
    defer programme.deinit();
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try std.testing.expect(runner.loadScene("main"));
    _ = try runner.advance(1000);
    try std.testing.expectEqualStrings("\u{e9}", target.output());
    _ = try runner.advance(1000);
    try std.testing.expectEqualStrings("\u{e9}\u{1f600}", target.output());
    _ = try runner.advance(1000);
    try std.testing.expectEqualStrings("\u{e9}\u{1f600}x", target.output());
}

test "a mistake lish places inside a macro's own text is placed at its block, never at the macro's offset" {
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    _ = try lish.process.loadMacroModule(&registry, "boom x | panic :x ;");
    const macro = registry.getMacro("boom") orelse return error.TestExpectedMacro;

    const block: ProgrammeBlock = .{ .unit = undefined, .start = 40 };
    const in_macro: lish.exec.RuntimeErr = .{ .category = .internal, .message = "inside", .macro = macro, .position = .{ .start = 9, .end = 14 } };
    try std.testing.expectEqual(@as(usize, 40), failureOffset(block, in_macro));
    const in_block: lish.exec.RuntimeErr = .{ .category = .internal, .message = "here", .position = .{ .start = 9, .end = 14 } };
    try std.testing.expectEqual(@as(usize, 49), failureOffset(block, in_block));
}

test "a runtime mistake deep in a block is placed at the failing expression, not the block's start" {
    var programme = try parseAndCompile("::main\nHi{ + 1 (panic \"boom\") }", std.testing.allocator);
    defer programme.deinit();
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try lish.builtins.registerAll(&registry, std.testing.allocator);
    var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try std.testing.expect(runner.loadScene("main"));
    _ = try runner.advance(1_000_000);
    try std.testing.expectEqual(@as(usize, 1), target.error_locations.items.len);
    try std.testing.expectEqual(@as(?Location, .{ .line = 2, .column = 9 }), target.error_locations.items[0]);
}

test "a compiled programme still runs after the text it was compiled from is gone" {
    const source = try std.testing.allocator.dupe(u8, "::main\n#{ concat \"a\" \"b\" }");
    var programme = try parseAndCompile(source, std.testing.allocator);
    defer programme.deinit();
    @memset(source, 'x');
    std.testing.allocator.free(source);

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try lish.builtins.registerAll(&registry, std.testing.allocator);
    var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try std.testing.expect(runner.loadScene("main"));
    _ = try runner.advance(1_000_000);
    try std.testing.expectEqualStrings("ab", target.output());
    try std.testing.expectEqual(@as(usize, 0), target.error_log.items.len);
}

test "folio's ops say what they got: the count, the preset name, the type, the scene name" {
    const cases = [_]struct { script: []const u8, message: []const u8 }{
        .{ .script = "::main\n{ instant 1 2 }A", .message = "'instant' expects 0 or 1 arguments, got 2" },
        .{ .script = "::main\n{ ffwd 1 2 3 }A", .message = "'ffwd' expects 0 or 1 arguments, got 3" },
        .{ .script = "::main\n{ speed \"turbo\" }A", .message = "'speed' has no preset named 'turbo'" },
        .{ .script = "::main\n{ speed [1] }A", .message = "'speed' expects a number or a preset name, got list" },
        .{ .script = "::main\n{ delay \"forever\" }A", .message = "'delay' has no preset named 'forever'" },
        .{ .script = "::main\n{ delay [1] }A", .message = "'delay' expects a number or a preset name, got list" },
        .{ .script = "::main\n{ scene \"shp\" }A\n::shop\nB", .message = "'scene': no scene named 'shp'" },
    };
    for (cases) |case| {
        var programme = try parseAndCompile(case.script, std.testing.allocator);
        defer programme.deinit();
        var target = TestTarget.init(std.testing.allocator);
        defer target.deinit();
        var registry = lish.Registry.init(std.testing.allocator);
        defer registry.deinit(std.testing.allocator);
        try lish.builtins.registerAll(&registry, std.testing.allocator);
        var runner = Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
        defer runner.deinit();
        try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

        try std.testing.expect(runner.loadScene("main"));
        _ = try runner.advance(0);
        try std.testing.expectEqual(@as(usize, 1), target.error_log.items.len);
        try std.testing.expectEqualStrings(case.message, target.error_log.items[0]);
    }
}
