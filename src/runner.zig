const std = @import("std");
const lish = @import("lish");
const prog_mod = @import("programme.zig");

const Allocator = std.mem.Allocator;
const Programme = prog_mod.Programme;
const ProgrammeScene = prog_mod.ProgrammeScene;
const ProgrammeBeat = prog_mod.ProgrammeBeat;
const ProgrammeNode = prog_mod.ProgrammeNode;
const ProgrammeBlock = prog_mod.ProgrammeBlock;

/// The typewriter speeds a script names (`{ speed fast }`); a game uses them as `setSpeed(SpeedPreset.fast.charactersPerSecond())`.
pub const SpeedPreset = enum {
    slow,
    normal,
    fast,

    pub fn charactersPerSecond(preset: SpeedPreset) f64 {
        return switch (preset) {
            .slow => 30,
            .normal => 60,
            .fast => 120,
        };
    }
};

/// The pauses a script names (`{ delay short }`); a game uses them as `delay(DelayPreset.short.milliseconds())`.
pub const DelayPreset = enum {
    short,
    medium,
    long,

    pub fn milliseconds(preset: DelayPreset) f64 {
        return switch (preset) {
            .short => 250,
            .medium => 500,
            .long => 1000,
        };
    }
};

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

/// The lasting settings: each scene load restores them, so a command that changes one lasts until the next scene.
pub const RunnerConfig = struct {
    /// Characters emitted per second during typewriter effect; 0 or more, where 0 pauses typing.
    chars_per_sec: f64 = SpeedPreset.normal.charactersPerSecond(),
    /// If true, confirm() while emitting flushes the current section instantly.
    confirm_skips: bool = true,
    /// If true, text nodes are emitted instantly instead of character by character; typewriter_string and
    /// typewriter_lish nodes are always typed.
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
    // Consumer-provided (borrowed: must outlive the Runner)
    programme: *const Programme,
    registry: *lish.Registry,
    scope: *const lish.Scope,
    render_target: RenderTarget,
    /// The lasting settings, restored on each scene load; `config` is what commands changed since.
    base_config: RunnerConfig,
    config: RunnerConfig,

    // Allocator for lish evaluation results (reset per section)
    allocator: Allocator,
    evaluation_arena: std.heap.ArenaAllocator,

    // Commands deferred with %{ }: fired in order when the player confirms.
    deferred_queue: std.ArrayList(ProgrammeBlock),

    // Position
    runner_state: RunnerState,
    scene: ProgrammeScene,
    beat_index: usize,
    node_index: usize,

    // Current character-by-character text and position within it
    current_text: []const u8,
    character_index: usize,

    // Accumulated time since last character emission (milliseconds)
    character_timer: f64,
    /// From `config.chars_per_sec`, kept current by every change to it (infinite at speed 0).
    milliseconds_per_character: f64,

    /// Remaining delay before typewriter resumes (milliseconds). Set by `delay`.
    pause_remaining: f64,

    /// `config.chars_per_sec` must be 0 or more.
    pub fn init(
        programme: *const Programme,
        registry: *lish.Registry,
        scope: *const lish.Scope,
        render_target: RenderTarget,
        config: RunnerConfig,
        allocator: Allocator,
    ) error{InvalidSpeed}!Runner {
        try checkConfig(config);
        return .{
            .programme = programme,
            .registry = registry,
            .scope = scope,
            .render_target = render_target,
            .base_config = config,
            .config = config,
            .allocator = allocator,
            .evaluation_arena = std.heap.ArenaAllocator.init(allocator),
            .deferred_queue = .empty,
            .runner_state = .done,
            .scene = &.{},
            .beat_index = 0,
            .node_index = 0,
            .current_text = "",
            .character_index = 0,
            .character_timer = 0,
            .milliseconds_per_character = millisecondsPerCharacter(config.chars_per_sec),
            .pause_remaining = 0,
        };
    }

    pub fn deinit(self: *Runner) void {
        self.deferred_queue.deinit(self.allocator);
        self.evaluation_arena.deinit();
    }

    /// Replaces the lasting settings and applies them now.
    pub fn setConfig(self: *Runner, config: RunnerConfig) error{InvalidSpeed}!void {
        try checkConfig(config);
        self.base_config = config;
        self.applyConfig(config);
    }

    /// Resets the runner's state, restores the lasting settings and starts at the first beat (the `scene` op).
    pub fn loadScene(self: *Runner, name: []const u8) error{UnknownScene}!void {
        const scene = self.programme.getScene(name) orelse return error.UnknownScene;
        self.scene = scene;
        self.beat_index = 0;
        self.character_timer = 0;
        self.pause_remaining = 0;
        self.applyConfig(self.base_config);
        if (scene.len > 0) {
            self.enterBeat();
        } else {
            self.runner_state = .done;
        }
    }

    /// Drains any delay first, then types; time left over after a delay carries into typing, and a delay set mid-frame is paid from the frame's leftover time.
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

        self.character_timer += remaining;
        while (try self.step()) {
            if (self.pause_remaining > 0 and self.delayOutlastsFrame()) break;
        }

        return self.runner_state;
    }

    /// Flushes a typing beat when `confirm_skips` is on; on a waiting beat, moves to the next one (or done).
    pub fn confirm(self: *Runner) RenderTarget.Error!void {
        switch (self.runner_state) {
            .emitting => if (self.config.confirm_skips) try self.flushBeat(),
            .waiting => try self.advanceBeat(),
            .done => {},
        }
    }

    /// Flushes the current beat and waits, without advancing (the `continue` op).
    pub fn continueBeat(self: *Runner) RenderTarget.Error!void {
        try self.flushBeat();
    }

    /// Flushes the current beat and advances to the next (the `skip` op).
    pub fn skipBeat(self: *Runner) RenderTarget.Error!void {
        try self.flushBeat();
        try self.advanceBeat();
    }

    /// Clears the render target (the `clear` op).
    pub fn clear(self: *Runner) RenderTarget.Error!void {
        try self.render_target.clear();
    }

    /// Ends the scene now, whatever beats remain (the `end` op).
    pub fn endScene(self: *Runner) void {
        self.runner_state = .done;
    }

    /// Typing speed from the next character until the next scene (the `speed` op); 0 pauses typing.
    pub fn setSpeed(self: *Runner, characters_per_second: f64) error{InvalidSpeed}!void {
        if (!isZeroOrMore(characters_per_second)) return error.InvalidSpeed;
        self.applySpeed(characters_per_second);
    }

    /// Back to the lasting speed (`{ speed }` with nothing after it).
    pub fn resetSpeed(self: *Runner) void {
        self.applySpeed(self.base_config.chars_per_sec);
    }

    pub fn speed(self: *const Runner) f64 {
        return self.config.chars_per_sec;
    }

    /// Holds the typewriter for `milliseconds`, in place of any delay still running (the `delay` op).
    pub fn delay(self: *Runner, milliseconds: f64) error{InvalidDelay}!void {
        if (!isZeroOrMore(milliseconds)) return error.InvalidDelay;
        self.pause_remaining = milliseconds;
    }

    /// Until the next scene (the `instant` op).
    pub fn setInstantMode(self: *Runner, on: bool) void {
        self.config.instant_mode = on;
    }

    pub fn instantMode(self: *const Runner) bool {
        return self.config.instant_mode;
    }

    /// Until the next scene (the `ffwd` op).
    pub fn setConfirmSkips(self: *Runner, on: bool) void {
        self.config.confirm_skips = on;
    }

    pub fn confirmSkips(self: *const Runner) bool {
        return self.config.confirm_skips;
    }

    pub fn getState(self: *const Runner) RunnerState {
        return self.runner_state;
    }

    /// Pays a delay set mid-frame from the frame's leftover time; true while some of the delay remains.
    fn delayOutlastsFrame(self: *Runner) bool {
        const paid = @min(self.character_timer, self.pause_remaining);
        self.character_timer -= paid;
        self.pause_remaining -= paid;
        return self.pause_remaining > 0;
    }

    fn applyConfig(self: *Runner, config: RunnerConfig) void {
        self.config = config;
        self.applySpeed(config.chars_per_sec);
    }

    fn applySpeed(self: *Runner, characters_per_second: f64) void {
        self.config.chars_per_sec = characters_per_second;
        self.milliseconds_per_character = millisecondsPerCharacter(characters_per_second);
    }

    fn currentBeat(self: *const Runner) ?ProgrammeBeat {
        if (self.beat_index >= self.scene.len) return null;
        return self.scene[self.beat_index];
    }

    fn enterBeat(self: *Runner) void {
        _ = self.evaluation_arena.reset(.retain_capacity);
        self.node_index = 0;
        self.current_text = "";
        self.character_index = 0;
        self.deferred_queue.clearRetainingCapacity();

        if (self.currentBeat() == null) {
            self.runner_state = .done;
            return;
        }

        self.runner_state = .emitting;
    }

    fn step(self: *Runner) RenderTarget.Error!bool {
        // True while there may be more to do this frame.
        if (self.runner_state != .emitting) return false;

        // If we have pending chars in the current text node, try to drip one.
        if (self.current_text.len > 0) {
            if (self.character_index < self.current_text.len) {
                // Read for every character, so a speed change applies from the next one.
                if (self.character_timer < self.milliseconds_per_character) {
                    // Speed 0 is a pause: time spent in it isn't owed once the speed comes back.
                    if (self.config.chars_per_sec == 0) self.character_timer = 0;
                    return false;
                }
                const character = characterAt(self.current_text, self.character_index);
                try self.render_target.appendChar(character);
                self.character_index += character.len;
                self.character_timer -= self.milliseconds_per_character;
                return true;
            }
            // Current text node exhausted; advance to the next node.
            self.node_index += 1;
            self.current_text = "";
            self.character_index = 0;
        }

        return self.loadNode();
    }

    fn loadNode(self: *Runner) RenderTarget.Error!bool {
        // Free nodes run at once and a text node is set up to type; false once the beat has no nodes left.
        const beat = self.currentBeat() orelse {
            self.runner_state = .waiting;
            return false;
        };

        if (self.node_index >= beat.len) {
            self.runner_state = .waiting;
            return false;
        }

        switch (beat[self.node_index]) {
            .inline_lish => |block| {
                // Fires at typewriter position: immediately before the next character.
                self.node_index += 1;
                _ = try self.runBlock(block);
                return true;
            },
            .deferred_lish => |block| {
                // Queued for confirm time: fires when the player advances.
                self.node_index += 1;
                try self.deferUnit(block);
                return true;
            },
            .instant_string => |text| {
                try self.render_target.appendText(text);
                self.node_index += 1;
                return true;
            },
            .instant_lish => |block| {
                const text = try self.evaluateToString(block);
                if (text.len > 0) try self.render_target.appendText(text);
                self.node_index += 1;
                return true;
            },
            .text => |text| {
                if (self.config.instant_mode) {
                    try self.render_target.appendText(text);
                    self.node_index += 1;
                    return true;
                }
                self.current_text = text;
                self.character_index = 0;
                return true;
            },
            .typewriter_string => |text| {
                // Always character by character regardless of instant_mode.
                self.current_text = text;
                self.character_index = 0;
                return true;
            },
            .typewriter_lish => |block| {
                // Always character by character; evaluate once then drip.
                self.current_text = try self.evaluateToString(block);
                self.character_index = 0;
                return true;
            },
        }
    }

    fn flushBeat(self: *Runner) RenderTarget.Error!void {
        const beat = self.currentBeat() orelse {
            self.runner_state = .waiting;
            return;
        };

        // Emit any remaining chars of the current text node.
        if (self.current_text.len > 0) {
            if (self.character_index < self.current_text.len) {
                try self.render_target.appendText(self.current_text[self.character_index..]);
            }
            self.current_text = "";
            self.character_index = 0;
            self.node_index += 1;
        }

        // Process all remaining nodes instantly.
        while (self.node_index < beat.len) {
            const programme_node = beat[self.node_index];
            self.node_index += 1;
            switch (programme_node) {
                .inline_lish => |block| _ = try self.runBlock(block),
                .deferred_lish => |block| try self.deferUnit(block),
                .text, .typewriter_string => |text| try self.render_target.appendText(text),
                .instant_string => |text| try self.render_target.appendText(text),
                .typewriter_lish, .instant_lish => |block| {
                    const text = try self.evaluateToString(block);
                    if (text.len > 0) try self.render_target.appendText(text);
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
            _ = try self.runBlock(block);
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

    fn runBlock(self: *Runner, block: ProgrammeBlock) RenderTarget.Error!?lish.Value {
        var env = lish.Env{
            .registry = self.registry,
            .allocator = self.evaluation_arena.allocator(),
        };
        const frame = env.enterUnit(block.unit.unit_id, block.unit.site_count) catch |err| switch (err) {
            error.OutOfMemory => {
                try self.render_target.reportError("out of memory", null);
                return null;
            },
        };
        defer env.exitUnit(frame);
        return block.unit.root.run(&env, self.scope) catch |err| {
            try self.reportFailure(&env, err, block);
            return null;
        };
    }

    fn evaluateToString(self: *Runner, block: ProgrammeBlock) RenderTarget.Error![]const u8 {
        const value = (try self.runBlock(block)) orelse return "";
        return valueToString(value, self.evaluation_arena.allocator()) catch |err| switch (err) {
            error.OutOfMemory => {
                try self.render_target.reportError("out of memory", null);
                return "";
            },
        };
    }

    fn reportFailure(self: *Runner, env: *const lish.Env, err: lish.exec.ExecutionError, block: ProgrammeBlock) RenderTarget.Error!void {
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

fn millisecondsPerCharacter(characters_per_second: f64) f64 {
    return 1000.0 / characters_per_second;
}

fn checkConfig(config: RunnerConfig) error{InvalidSpeed}!void {
    if (!isZeroOrMore(config.chars_per_sec)) return error.InvalidSpeed;
}

fn isZeroOrMore(number: f64) bool {
    // NaN fails this comparison, like a negative; infinity passes.
    return number >= 0;
}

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
        .string => |text| text,
        .int => |integer| allocator.print("{}", .{integer}),
        .float => |float| allocator.print("{d}", .{float}),
        .list => |items| listToText(items, allocator),
    };
}

fn listToText(items: []const ?lish.Value, allocator: Allocator) Allocator.Error![]const u8 {
    // A stack of frames instead of recursion, so any nesting depth is safe.
    var buffer: std.ArrayList(u8) = .empty;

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

        if (frame.emitted_any) try buffer.append(allocator, ' ');
        frame.emitted_any = true;

        // Appending may grow the stack and move `frame`; it is not read again
        // this iteration.
        switch (item) {
            .list => |nested| try stack.append(allocator, .{ .items = nested }),
            else => try buffer.appendSlice(allocator, try valueToString(item, allocator)),
        }
    }

    return buffer.items;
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
        .ok => |programme| programme,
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
    /// Slices into the runner's evaluation arena: valid as long as the runner is alive.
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

    fn appendChar(context: *anyopaque, character: []const u8) RenderTarget.Error!void {
        const self: *TestTarget = @ptrCast(@alignCast(context));
        self.buffer.appendSlice(self.allocator, character) catch return error.WriteFailed;
    }

    fn appendText(context: *anyopaque, text: []const u8) RenderTarget.Error!void {
        const self: *TestTarget = @ptrCast(@alignCast(context));
        self.buffer.appendSlice(self.allocator, text) catch return error.WriteFailed;
    }

    fn clear(context: *anyopaque) RenderTarget.Error!void {
        const self: *TestTarget = @ptrCast(@alignCast(context));
        self.buffer.clearRetainingCapacity();
        self.clears += 1;
    }

    fn reportError(context: *anyopaque, message: []const u8, location: ?Location) RenderTarget.Error!void {
        const self: *TestTarget = @ptrCast(@alignCast(context));
        self.error_log.append(self.allocator, message) catch return error.WriteFailed;
        self.error_locations.append(self.allocator, location) catch return error.WriteFailed;
    }
};

test "loadScene refuses an unknown scene and leaves the runner as it was" {
    var programme = try parseAndCompile("::main\nHello.", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();

    try std.testing.expectError(error.UnknownScene, runner.loadScene("unknown"));
    try std.testing.expectEqual(RunnerState.done, runner.getState());
}

test "advance emits text character by character" {
    var programme = try parseAndCompile("::main\nhello", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    // 1 char per second, so ms_per_char = 1000ms; advance(1000) emits exactly 1 char
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");

    _ = try runner.advance(1000.0);
    try std.testing.expectEqualStrings("h", target.output());

    _ = try runner.advance(1000.0);
    try std.testing.expectEqualStrings("he", target.output());

    _ = try runner.advance(1000.0);
    try std.testing.expectEqualStrings("hel", target.output());
}

test "advance completes section and enters waiting state" {
    var programme = try parseAndCompile("::main\nhi", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");

    // "hi" = 2 chars; 2000ms covers both
    const state = runner.advance(2000.0);
    try std.testing.expectEqualStrings("hi", target.output());
    try std.testing.expectEqual(RunnerState.waiting, state);
}

test "instant_string emits all at once" {
    var programme = try parseAndCompile("::main\n#\"hello\"", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    // Very slow typewriter: instant_string should bypass it entirely
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 0.001 }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");
    _ = try runner.advance(1.0);

    // Instant string appears even though timer hasn't budged enough for chars
    try std.testing.expectEqualStrings("hello", target.output());
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());
}

test "typewriter_string always typewriter even in instant_mode" {
    var programme = try parseAndCompile("::main\n@\"hi\"", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");
    runner.setInstantMode(true);

    // Only one char-worth of time: should emit 'h' only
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
    var programme = try parseAndCompile(source, std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");

    // Finish section 1
    _ = try runner.advance(1_000_000.0);
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());

    try runner.confirm();

    // clear() should have been called; buffer reset
    try std.testing.expectEqual(@as(usize, 1), target.clears);
    try std.testing.expectEqual(RunnerState.emitting, runner.getState());
}

test "confirm with confirm_skips flushes remaining text" {
    var programme = try parseAndCompile("::main\nhello", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0, .confirm_skips = true }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");

    // Emit only 'h'
    _ = try runner.advance(1000.0);
    try std.testing.expectEqualStrings("h", target.output());

    // Confirm while still emitting: should flush rest
    try runner.confirm();
    try std.testing.expectEqualStrings("hello", target.output());
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());
}

test "confirm without confirm_skips does not flush" {
    var programme = try parseAndCompile("::main\nhello", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0, .confirm_skips = false }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");

    _ = try runner.advance(1000.0);
    try std.testing.expectEqualStrings("h", target.output());

    try runner.confirm();
    // Still emitting, nothing flushed
    try std.testing.expectEqualStrings("h", target.output());
    try std.testing.expectEqual(RunnerState.emitting, runner.getState());
}

test "last section confirm results in done" {
    var programme = try parseAndCompile("::main\nhi", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");
    _ = try runner.advance(1_000_000.0);
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());

    try runner.confirm();
    try std.testing.expectEqual(RunnerState.done, runner.getState());
}

/// Test-only op that increments a counter each time it is called.
const FireCounter = struct {
    count: usize = 0,

    fn inc(self: *FireCounter, args: lish.Args) lish.exec.ExecutionError!?lish.Value {
        _ = args;
        self.count += 1;
        return null;
    }
};

test "inline_lish fires between preceding and following text" {
    // Beat: text("A"), inline_lish(ping), text("B")
    // After 'A' is emitted, ping fires and 'B' is loaded, but not yet emitted.
    var programme = try parseAndCompile("::main\nA{ ping }B", std.testing.allocator);
    defer programme.deinit();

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

    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    try runner.loadScene("main");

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

test "inline_lish at beat end fires when waiting state begins" {
    // Beat: text("A"), inline_lish(ping): inline is the last node
    var programme = try parseAndCompile("::main\nA{ ping }", std.testing.allocator);
    defer programme.deinit();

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

    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    try runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);
    try std.testing.expectEqual(@as(usize, 1), counter.count);
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());
}

test "deferred_lish does not fire during advance, fires on confirm" {
    // Beat: text("AB"), deferred_lish(ping): deferred should be silent until confirm
    var programme = try parseAndCompile("::main\nAB%{ ping }", std.testing.allocator);
    defer programme.deinit();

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

    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    try runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);
    try std.testing.expectEqualStrings("AB", target.output());
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());
    // Deferred command has NOT fired yet
    try std.testing.expectEqual(@as(usize, 0), counter.count);

    try runner.confirm();
    // Now it fires
    try std.testing.expectEqual(@as(usize, 1), counter.count);
}

test "deferred_lish fires in declaration order" {
    // Two deferred pings: both fire on confirm, first then second
    var programme = try parseAndCompile("::main\n%{ ping }%{ ping }", std.testing.allocator);
    defer programme.deinit();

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

    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();
    try runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());
    try std.testing.expectEqual(@as(usize, 0), counter.count);

    try runner.confirm();
    try std.testing.expectEqual(@as(usize, 2), counter.count);
}

test "inline_lish runtime error is reported" {
    // 'unknown' is not registered: should produce a runtime error
    var programme = try parseAndCompile("::main\nA{ unknown }B", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();
    try runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);

    try std.testing.expectEqual(@as(usize, 1), target.error_log.items.len);
}

test "deferred_lish runtime error is reported on confirm" {
    var programme = try parseAndCompile("::main\nAB%{ unknown }", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();
    try runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);
    // No errors yet: deferred has not fired
    try std.testing.expectEqual(@as(usize, 0), target.error_log.items.len);
    try std.testing.expectEqual(RunnerState.waiting, runner.getState());

    try runner.confirm();
    try std.testing.expectEqual(@as(usize, 1), target.error_log.items.len);
}

test "instant_lish runtime error is reported and output is empty" {
    var programme = try parseAndCompile("::main\n#{ unknown }", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();
    try runner.loadScene("main");

    _ = try runner.advance(1_000_000.0);

    try std.testing.expectEqual(@as(usize, 1), target.error_log.items.len);
    try std.testing.expectEqualStrings("", target.output());
}

const ops_mod = @import("ops.zig");

test "ffwd with no args toggles confirm_skips" {
    // Start with confirm_skips = true; { ffwd } should flip it to false
    var programme = try parseAndCompile("::main\n{ ffwd }", std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);

    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .confirm_skips = true }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try runner.loadScene("main");
    try std.testing.expect(runner.confirmSkips());

    _ = try runner.advance(1_000_000.0);
    try std.testing.expect(!runner.confirmSkips());
}

test "ffwd with $none disables confirm_skips" {
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try lish.builtins.registerAll(&registry, std.testing.allocator);

    var programme = try parseAndCompile("::main\n{ ffwd $none }", std.testing.allocator);
    defer programme.deinit();
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .confirm_skips = true }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try runner.loadScene("main");
    _ = try runner.advance(1_000_000.0);
    try std.testing.expect(!runner.confirmSkips());
}

test "ffwd with truthy value enables confirm_skips" {
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);

    var programme = try parseAndCompile("::main\n{ ffwd \"yes\" }", std.testing.allocator);
    defer programme.deinit();
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .confirm_skips = false }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try runner.loadScene("main");
    _ = try runner.advance(1_000_000.0);
    try std.testing.expect(runner.confirmSkips());
}

test "loadScene resets confirm_skips to configured default" {
    const source =
        \\::main
        \\{ ffwd $none }
        \\
        \\::other
        \\hello
    ;
    var programme = try parseAndCompile(source, std.testing.allocator);
    defer programme.deinit();

    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();

    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    try lish.builtins.registerAll(&registry, std.testing.allocator);

    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .confirm_skips = true }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try runner.loadScene("main");
    _ = try runner.advance(1_000_000.0);
    // ffwd $none ran: confirm_skips should now be false
    try std.testing.expect(!runner.confirmSkips());

    // Loading a new scene resets to the configured default (true)
    try runner.loadScene("other");
    try std.testing.expect(runner.confirmSkips());
}

test "valueToString joins nested leaves with spaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const inner = try allocator.alloc(?lish.Value, 2);
    inner[0] = .{ .int = 2 };
    inner[1] = .{ .int = 3 };
    const outer = try allocator.alloc(?lish.Value, 3);
    outer[0] = .{ .int = 1 };
    outer[1] = .{ .list = inner };
    outer[2] = .{ .int = 4 };

    const text = try valueToString(.{ .list = outer }, allocator);
    try std.testing.expectEqualStrings("1 2 3 4", text);
}

test "valueToString handles deep nesting without native recursion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // A chain this deep overflows the native stack if the walk recurses.
    var deep: lish.Value = .{ .int = 7 };
    for (0..100_000) |_| {
        const items = try allocator.alloc(?lish.Value, 1);
        items[0] = deep;
        deep = .{ .list = items };
    }

    const text = try valueToString(deep, allocator);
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
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");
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
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, failing.allocator());
    defer runner.deinit();

    try runner.loadScene("main");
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
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try runner.loadScene("main");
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
        var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, std.testing.allocator);
        defer runner.deinit();
        try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

        try runner.loadScene("main");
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
        var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{}, fail_once.allocator());
        defer runner.deinit();

        try runner.loadScene("main");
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
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try runner.loadScene("main");
    _ = try runner.advance(0);
    _ = try runner.advance(10_000);
    try std.testing.expectEqualStrings("", target.output());

    try runner.setSpeed(1.0);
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
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    try lish.builtins.registerAll(&registry, std.testing.allocator);
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try runner.loadScene("main");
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
        var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
        defer runner.deinit();
        try lish.builtins.registerAll(&registry, std.testing.allocator);
        try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

        try runner.loadScene("main");
        _ = try runner.advance(0);
        try std.testing.expectEqual(@as(usize, 1), target.error_log.items.len);
        try std.testing.expectEqualStrings(case.message, target.error_log.items[0]);
        try std.testing.expectEqual(@as(f64, 1.0), runner.speed());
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
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");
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
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");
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
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");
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
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");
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
        var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
        defer runner.deinit();
        try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

        try runner.loadScene("main");
        _ = try runner.advance(0);
        try std.testing.expectEqual(@as(usize, 1), target.error_log.items.len);
        try std.testing.expectEqualStrings(case.message, target.error_log.items[0]);
    }
}

test "a speed change applies from the next character, and resuming after speed 0 types no burst" {
    var programme = try parseAndCompile("::main\nHello { speed 0 } world", std.testing.allocator);
    defer programme.deinit();
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try runner.loadScene("main");
    _ = try runner.advance(1_000_000);
    try std.testing.expectEqualStrings("Hello ", target.output());

    try runner.setSpeed(1.0);
    _ = try runner.advance(1000);
    try std.testing.expectEqualStrings("Hello  ", target.output());
}

test "a delay set mid-frame is paid from that frame's leftover time, so one long frame types what many short ones do" {
    var programme = try parseAndCompile("::main\nHello{ delay 500 } world", std.testing.allocator);
    defer programme.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const one_frame = try typedAfter(&programme, 1, 1500, arena.allocator());
    const many_frames = try typedAfter(&programme, 150, 10, arena.allocator());
    try std.testing.expectEqualStrings("Hello worl", many_frames);
    try std.testing.expectEqualStrings(many_frames, one_frame);
}

/// What 10 characters a second types in `frames` frames of `frame_ms` each; the text goes in `memory`.
fn typedAfter(programme: *const Programme, frames: usize, frame_ms: f64, memory: Allocator) ![]const u8 {
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 10 }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try runner.loadScene("main");
    for (0..frames) |_| _ = try runner.advance(frame_ms);
    return memory.dupe(u8, target.output());
}

/// Each command, run once as its op in a script and once as its Runner method.
const Command = enum { speed_preset, speed_number, speed_reset, delay_preset, delay_number, instant, ffwd, clear, end, scene, skip, continue_beat };

fn commandScript(command: Command) []const u8 {
    return switch (command) {
        .speed_preset => "{ speed fast }",
        .speed_number => "{ speed 30 }",
        .speed_reset => "{ speed 5 }{ speed }",
        .delay_preset => "{ delay short }",
        .delay_number => "{ delay 40 }",
        .instant => "{ instant }",
        .ffwd => "{ ffwd }",
        .clear => "{ clear }",
        .end => "{ end }",
        .scene => "{ scene \"other\" }",
        .skip => "{ skip }",
        .continue_beat => "{ continue }",
    };
}

fn runCommand(runner: *Runner, command: Command) !void {
    switch (command) {
        .speed_preset => try runner.setSpeed(SpeedPreset.fast.charactersPerSecond()),
        .speed_number => try runner.setSpeed(30),
        .speed_reset => {
            try runner.setSpeed(5);
            runner.resetSpeed();
        },
        .delay_preset => try runner.delay(DelayPreset.short.milliseconds()),
        .delay_number => try runner.delay(40),
        .instant => runner.setInstantMode(!runner.instantMode()),
        .ffwd => runner.setConfirmSkips(!runner.confirmSkips()),
        .clear => try runner.clear(),
        .end => runner.endScene(),
        .scene => try runner.loadScene("other"),
        .skip => try runner.skipBeat(),
        .continue_beat => try runner.continueBeat(),
    }
}

const CommandEffect = struct {
    settings: EffectSettings,
    output: []const u8,

    fn differs(effect: CommandEffect, other: CommandEffect) bool {
        return !std.meta.eql(effect.settings, other.settings) or !std.mem.eql(u8, effect.output, other.output);
    }
};

const EffectSettings = struct {
    speed: f64,
    instant_mode: bool,
    confirm_skips: bool,
    pause_remaining: f64,
    state: RunnerState,
    beat_index: usize,
    clears: usize,
};

/// Runs `command` before the first character of `::main`'s first beat, by its op or by its method, then gives one character's time; `output` goes in `memory`.
fn commandEffect(command: Command, by_op: bool, memory: Allocator) !CommandEffect {
    const before_text = if (by_op) commandScript(command) else "";
    const source = try std.mem.concat(memory, u8, &.{ "::main\n", before_text, "AB\n;;\nC\n\n::other\nD\n" });
    var programme = try parseAndCompile(source, std.testing.allocator);
    defer programme.deinit();
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    try ops_mod.registerAll(&registry, &runner, std.testing.allocator);

    try runner.loadScene("main");
    if (!by_op) try runCommand(&runner, command);
    _ = try runner.advance(0);
    _ = try runner.advance(1000);
    try std.testing.expectEqual(@as(usize, 0), target.error_log.items.len);
    return .{
        .settings = .{
            .speed = runner.speed(),
            .instant_mode = runner.instantMode(),
            .confirm_skips = runner.confirmSkips(),
            .pause_remaining = runner.pause_remaining,
            .state = runner.getState(),
            .beat_index = runner.beat_index,
            .clears = target.clears,
        },
        .output = try memory.dupe(u8, target.output()),
    };
}

test "each command method does what its op does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const untouched = try commandEffect(.speed_reset, false, memory);
    for (std.enums.values(Command)) |command| {
        const by_op = try commandEffect(command, true, memory);
        const by_method = try commandEffect(command, false, memory);
        try std.testing.expectEqualDeep(by_op, by_method);
        if (command != .speed_reset) try std.testing.expect(by_method.differs(untouched));
    }
}

test "a speed or delay below 0, or NaN, is refused by setSpeed, delay, init and setConfig, which change nothing" {
    var programme = try parseAndCompile("::main\nA", std.testing.allocator);
    defer programme.deinit();
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);

    const refused = [_]f64{ -1, -0.5, -std.math.inf(f64), std.math.nan(f64) };
    for (refused) |number| {
        try std.testing.expectError(error.InvalidSpeed, Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = number }, std.testing.allocator));
    }

    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();
    try runner.loadScene("main");
    for (refused) |number| {
        try std.testing.expectError(error.InvalidSpeed, runner.setSpeed(number));
        try std.testing.expectError(error.InvalidDelay, runner.delay(number));
        try std.testing.expectError(error.InvalidSpeed, runner.setConfig(.{ .chars_per_sec = number }));
        try std.testing.expectEqual(@as(f64, 1.0), runner.speed());
        try std.testing.expectEqual(@as(f64, 1.0), runner.base_config.chars_per_sec);
        try std.testing.expectEqual(@as(f64, 0), runner.pause_remaining);
    }

    // 0 pauses and infinity types everything at once; both are allowed.
    for ([_]f64{ 0, std.math.inf(f64) }) |number| {
        try runner.setSpeed(number);
        try runner.delay(number);
        try runner.setConfig(.{ .chars_per_sec = number });
    }
}

test "a host's setSpeed lasts until the next scene, like a script's; setConfig lasts" {
    var programme = try parseAndCompile("::main\nA", std.testing.allocator);
    defer programme.deinit();
    var target = TestTarget.init(std.testing.allocator);
    defer target.deinit();
    var registry = lish.Registry.init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var runner = try Runner.init(&programme, &registry, &lish.Scope.EMPTY, target.renderTarget(), .{ .chars_per_sec = 1.0 }, std.testing.allocator);
    defer runner.deinit();

    try runner.loadScene("main");
    try runner.setSpeed(5);
    runner.setInstantMode(true);
    try std.testing.expectEqual(@as(f64, 5), runner.speed());
    try runner.loadScene("main");
    try std.testing.expectEqual(@as(f64, 1.0), runner.speed());
    try std.testing.expect(!runner.instantMode());

    try runner.setConfig(.{ .chars_per_sec = 7, .instant_mode = true });
    try std.testing.expectEqual(@as(f64, 7), runner.speed());
    try runner.loadScene("main");
    try std.testing.expectEqual(@as(f64, 7), runner.speed());
    try std.testing.expect(runner.instantMode());
    try runner.setSpeed(2);
    runner.resetSpeed();
    try std.testing.expectEqual(@as(f64, 7), runner.speed());
}
