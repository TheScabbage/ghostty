const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const adw = @import("adw");
const gdk = @import("gdk");
const gobject = @import("gobject");
const gtk = @import("gtk");

const Application = @import("application.zig").Application;
const Common = @import("../class.zig").Common;

/// Shows tab categories, with the tabs of the focused category below its
/// title. The width is divided into equal slots: one for each tab in the
/// focused category, and one for each other category. When the slots change,
/// the categories slide and squish to their new places.
///
/// With only one category, this shows just the tab bar.
pub const CategoryBar = extern struct {
    const Self = @This();
    parent_instance: Parent,
    pub const Parent = gtk.Widget;
    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "GhosttyCategoryBar",
        .instanceInit = &init,
        .classInit = &Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
    });

    pub const properties = struct {
        /// The tab bar showing the tabs of the focused category.
        pub const @"tab-bar" = struct {
            pub const name = "tab-bar";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                ?*adw.TabBar,
                .{
                    .accessor = gobject.ext.typedAccessor(
                        Self,
                        ?*adw.TabBar,
                        .{
                            .getter = Self.getTabBar,
                            .setter = Self.setTabBar,
                            .setter_transfer = .none,
                        },
                    ),
                },
            );
        };
    };

    pub const signals = struct {
        /// Emitted when an unfocused category is clicked, with its index.
        pub const @"category-clicked" = struct {
            pub const name = "category-clicked";
            pub const connect = impl.connect;
            const impl = gobject.ext.defineSignal(
                name,
                Self,
                &.{c_uint},
                void,
            );
        };
    };

    const Private = struct {
        /// Owned by us as our last child, so that it is above the buttons.
        tab_bar: ?*adw.TabBar = null,

        layout: Layout = .{},

        /// Set while the layout is moving.
        tick_callback: ?c_uint = null,

        /// Frame time of the last step in microseconds. Null if the next
        /// frame is the first one of an animation.
        last_frame_time: ?i64 = null,

        pub var offset: c_int = 0;
    };

    pub const Category = struct {
        /// Identifies the category between calls to `setCategories`. This is
        /// never dereferenced.
        key: *const anyopaque,

        title: [:0]const u8,

        /// Title of the selected tab, shown while the category is unfocused.
        tab_title: [:0]const u8,

        /// Whether any tab in the category needs attention.
        needs_attention: bool,
    };

    fn init(self: *Self, _: *Class) callconv(.c) void {
        const widget = self.as(gtk.Widget);
        widget.addCssClass("category-bar");
        widget.setOverflow(.hidden);
    }

    fn getTabBar(self: *Self) ?*adw.TabBar {
        return self.private().tab_bar;
    }

    fn setTabBar(self: *Self, tab_bar_: ?*adw.TabBar) void {
        const priv = self.private();
        if (priv.tab_bar) |v| v.as(gtk.Widget).unparent();
        priv.tab_bar = tab_bar_;
        if (tab_bar_) |v| v.as(gtk.Widget).insertBefore(self.as(gtk.Widget), null);
    }

    /// Update the categories shown. `focused` is an index into `categories`,
    /// and `n_tabs` is the number of tabs in that category.
    pub fn setCategories(
        self: *Self,
        categories: []const Category,
        focused: usize,
        n_tabs: usize,
    ) void {
        const priv = self.private();
        const alloc = Application.default().allocator();

        const keys = alloc.alloc(*const anyopaque, categories.len) catch
            @panic("oom");
        defer alloc.free(keys);
        for (categories, keys) |category, *key| key.* = category.key;
        priv.layout.update(alloc, keys, focused, n_tabs) catch |err| switch (err) {
            error.OutOfMemory => @panic("oom"),
        };

        for (priv.layout.items.items) |*item| {
            const button = item.button orelse button: {
                const button = self.addButton();
                item.button = button;
                break :button button;
            };
            const category: ?Category = if (item.closing) null else categories[item.index];
            updateButton(button, category, item.focused);
        }
        self.syncButtonsVisible();

        // This is also called when only a title changed. The animation must
        // carry on as it was in that case.
        if (!priv.layout.settled()) self.animate();
        self.as(gtk.Widget).queueAllocate();
    }

    /// The titles are only shown while there are several categories, including
    /// any that are still collapsing.
    fn syncButtonsVisible(self: *Self) void {
        const items = self.private().layout.items.items;
        for (items) |item| {
            const button = item.button orelse continue;
            button.as(gtk.Widget).setVisible(@intFromBool(items.len > 1));
        }
    }

    //---------------------------------------------------------------
    // Animation

    fn animate(self: *Self) void {
        const priv = self.private();
        const widget = self.as(gtk.Widget);

        // Tick callbacks don't run while we're hidden.
        if (widget.getMapped() == 0 or adw.getEnableAnimations(widget) == 0) {
            priv.layout.snap();
            self.finishAnimation();
            return;
        }

        if (priv.tick_callback != null) return;
        priv.last_frame_time = null;
        priv.tick_callback = widget.addTickCallback(tick, null, null);
    }

    fn tick(
        widget: *gtk.Widget,
        frame_clock: *gdk.FrameClock,
        _: ?*anyopaque,
    ) callconv(.c) c_int {
        const self = gobject.ext.cast(Self, widget) orelse return 0;
        const priv = self.private();

        const now = frame_clock.getFrameTime();
        const last = priv.last_frame_time orelse now;
        priv.last_frame_time = now;
        priv.layout.step(@as(f64, @floatFromInt(now - last)) / std.time.us_per_s);
        widget.queueAllocate();

        if (!priv.layout.settled()) return 1;
        priv.tick_callback = null;
        priv.layout.snap();
        self.finishAnimation();
        return 0;
    }

    /// Clean up the categories that have finished collapsing.
    fn finishAnimation(self: *Self) void {
        const priv = self.private();
        if (priv.tick_callback) |v| {
            self.as(gtk.Widget).removeTickCallback(v);
            priv.tick_callback = null;
        }

        while (priv.layout.popClosed()) |item| {
            if (item.button) |v| v.as(gtk.Widget).unparent();
        }
        self.syncButtonsVisible();
        self.as(gtk.Widget).queueAllocate();
    }

    //---------------------------------------------------------------
    // Buttons

    /// Add a button below the tab bar. Its labels are set by updateButton.
    fn addButton(self: *Self) *gtk.Button {
        const title = gtk.Label.new(null);
        title.setEllipsize(.end);
        title.as(gtk.Widget).addCssClass("category-title");

        const tab_title = gtk.Label.new(null);
        tab_title.setEllipsize(.end);
        tab_title.as(gtk.Widget).addCssClass("category-tab-title");
        tab_title.as(gtk.Widget).setVexpand(@intFromBool(true));

        const box = gtk.Box.new(.vertical, 0);
        box.append(title.as(gtk.Widget));
        box.append(tab_title.as(gtk.Widget));

        const button = gtk.Button.new();
        button.setChild(box.as(gtk.Widget));
        button.as(gtk.Widget).addCssClass("flat");
        button.as(gtk.Widget).addCssClass("category");
        button.as(gtk.Widget).setCanFocus(@intFromBool(false));
        button.as(gtk.Widget).setFocusOnClick(@intFromBool(false));
        _ = gtk.Button.signals.clicked.connect(
            button,
            *Self,
            buttonClicked,
            self,
            .{},
        );

        button.as(gtk.Widget).insertAfter(self.as(gtk.Widget), null);
        return button;
    }

    /// The category is null if it is collapsing, which leaves the labels as
    /// they were.
    fn updateButton(button: *gtk.Button, category_: ?Category, focused: bool) void {
        const widget = button.as(gtk.Widget);
        toggleCssClass(widget, "focused", focused);

        // The labels created by addButton.
        const box = button.getChild() orelse return;
        const title = box.getFirstChild() orelse return;
        const tab_title = title.getNextSibling() orelse return;

        // The tab bar takes the place of the tab title.
        tab_title.setVisible(@intFromBool(!focused));

        const category = category_ orelse return;
        toggleCssClass(widget, "needs-attention", category.needs_attention);
        if (gobject.ext.cast(gtk.Label, title)) |v| v.setLabel(category.title);
        if (gobject.ext.cast(gtk.Label, tab_title)) |v| v.setLabel(category.tab_title);
    }

    fn toggleCssClass(widget: *gtk.Widget, class: [:0]const u8, value: bool) void {
        if (value) widget.addCssClass(class) else widget.removeCssClass(class);
    }

    fn buttonClicked(button: *gtk.Button, self: *Self) callconv(.c) void {
        const index = for (self.private().layout.items.items) |item| {
            if (item.button != button) continue;
            if (item.closing or item.focused) return;
            break item.index;
        } else return;

        signals.@"category-clicked".impl.emit(
            self,
            null,
            .{@as(c_uint, @intCast(index))},
            null,
        );
    }

    //---------------------------------------------------------------
    // Virtual methods

    const Size = struct { minimum: c_int, natural: c_int };

    fn measureChild(child: *gtk.Widget, orientation: gtk.Orientation) Size {
        var size: Size = undefined;
        child.measure(orientation, -1, &size.minimum, &size.natural, null, null);
        return size;
    }

    /// Height of the row of titles.
    fn titleHeight(self: *Self) c_int {
        for (self.private().layout.items.items) |item| {
            const button = item.button orelse continue;
            if (item.focused) return measureChild(button.as(gtk.Widget), .vertical).natural;
        }
        return 0;
    }

    fn measure(
        self: *Self,
        orientation: gtk.Orientation,
        _: c_int,
        minimum: ?*c_int,
        natural: ?*c_int,
        minimum_baseline: ?*c_int,
        natural_baseline: ?*c_int,
    ) callconv(.c) void {
        const priv = self.private();
        const tab_bar: Size = if (priv.tab_bar) |v|
            measureChild(v.as(gtk.Widget), orientation)
        else
            .{ .minimum = 0, .natural = 0 };

        const size: Size = switch (orientation) {
            .vertical => vertical: {
                const title = self.titleHeight();
                var size: Size = .{
                    .minimum = title + tab_bar.minimum,
                    .natural = title + tab_bar.natural,
                };
                for (priv.layout.items.items) |item| {
                    const button = item.button orelse continue;
                    const v = measureChild(button.as(gtk.Widget), .vertical);
                    size.minimum = @max(size.minimum, v.minimum);
                    size.natural = @max(size.natural, v.natural);
                }
                break :vertical size;
            },

            // Children that don't fit are clipped, so that having many of
            // them never forces the window to be wider.
            else => .{
                .minimum = if (priv.layout.items.items.len > 1) 0 else tab_bar.minimum,
                .natural = tab_bar.natural,
            },
        };

        if (minimum) |v| v.* = size.minimum;
        if (natural) |v| v.* = size.natural;
        if (minimum_baseline) |v| v.* = -1;
        if (natural_baseline) |v| v.* = -1;
    }

    /// The horizontal pixels that an item covers.
    const Extent = struct { x: c_int, width: c_int };

    fn itemExtent(self: *Self, item: Layout.Item) Extent {
        const widget = self.as(gtk.Widget);
        return item.extent(widget.getWidth(), widget.getDirection() == .rtl);
    }

    fn sizeAllocate(
        self: *Self,
        width: c_int,
        height: c_int,
        _: c_int,
    ) callconv(.c) void {
        const priv = self.private();
        const rtl = self.as(gtk.Widget).getDirection() == .rtl;
        const title_height = @min(self.titleHeight(), height);

        var tab_bar_extent: Extent = .{ .x = 0, .width = width };
        for (priv.layout.items.items) |item| {
            const extent = item.extent(width, rtl);
            if (item.focused) tab_bar_extent = extent;
            const button = item.button orelse continue;
            allocateChild(
                button.as(gtk.Widget),
                extent,
                0,
                if (item.focused) title_height else height,
            );
        }

        if (priv.tab_bar) |v| allocateChild(
            v.as(gtk.Widget),
            tab_bar_extent,
            title_height,
            height - title_height,
        );
    }

    /// Children can't be made smaller than their minimum width. They are
    /// centered over their extent instead, and `snapshot` clips the rest.
    fn allocateChild(child: *gtk.Widget, extent: Extent, y: c_int, height: c_int) void {
        if (child.shouldLayout() == 0) return;
        const child_width = @max(extent.width, measureChild(child, .horizontal).minimum);
        const child_height = @max(height, measureChild(child, .vertical).minimum);
        child.sizeAllocate(&.{
            .f_x = extent.x - @divTrunc(child_width - extent.width, 2),
            .f_y = y,
            .f_width = child_width,
            .f_height = child_height,
        }, -1);
    }

    fn snapshot(self: *Self, snap: *gtk.Snapshot) callconv(.c) void {
        const priv = self.private();
        const widget = self.as(gtk.Widget);

        // Categories overlap while they trade places. The focused one is
        // drawn on top.
        var tab_bar_extent: Extent = .{ .x = 0, .width = widget.getWidth() };
        for ([_]bool{ false, true }) |focused| {
            for (priv.layout.items.items) |item| {
                if (item.focused != focused) continue;
                const extent = self.itemExtent(item);
                if (focused) tab_bar_extent = extent;
                const button = item.button orelse continue;
                self.snapshotClipped(snap, button.as(gtk.Widget), extent);
            }
        }
        if (priv.tab_bar) |v| {
            self.snapshotClipped(snap, v.as(gtk.Widget), tab_bar_extent);
        }
    }

    fn snapshotClipped(
        self: *Self,
        snap: *gtk.Snapshot,
        child: *gtk.Widget,
        extent: Extent,
    ) void {
        if (extent.width <= 0) return;
        const widget = self.as(gtk.Widget);
        snap.pushClip(&.{
            .f_origin = .{ .f_x = @floatFromInt(extent.x), .f_y = 0 },
            .f_size = .{
                .f_width = @floatFromInt(extent.width),
                .f_height = @floatFromInt(widget.getHeight()),
            },
        });
        defer snap.pop();
        widget.snapshotChild(child, snap);
    }

    fn dispose(self: *Self) callconv(.c) void {
        const priv = self.private();
        const widget = self.as(gtk.Widget);

        if (priv.tick_callback) |v| {
            widget.removeTickCallback(v);
            priv.tick_callback = null;
        }
        priv.tab_bar = null;
        priv.layout.deinit(Application.default().allocator());
        priv.layout = .{};
        while (widget.getFirstChild()) |child| child.unparent();

        gobject.Object.virtual_methods.dispose.call(
            Class.parent,
            self.as(Parent),
        );
    }

    const C = Common(Self, Private);
    pub const as = C.as;
    pub const ref = C.ref;
    pub const unref = C.unref;
    const private = C.private;

    pub const Class = extern struct {
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            // Properties
            gobject.ext.registerProperties(class, &.{
                properties.@"tab-bar".impl,
            });

            // Signals
            signals.@"category-clicked".impl.register(.{});

            // Virtual methods
            gobject.Object.virtual_methods.dispose.implement(class, &dispose);
            gtk.Widget.virtual_methods.measure.implement(class, &measure);
            gtk.Widget.virtual_methods.size_allocate.implement(class, &sizeAllocate);
            gtk.Widget.virtual_methods.snapshot.implement(class, &snapshot);
        }

        pub const as = C.Class.as;
    };
};

/// The last component of a path, or all of it if that is empty.
pub fn directoryName(path: [:0]const u8) [:0]const u8 {
    var start = path.len;
    while (start > 0 and path[start - 1] != '/') start -= 1;
    return if (start == path.len) path else path[start..];
}

/// Move an index by an offset, wrapping around at either end.
pub fn wrapIndex(index: usize, offset: isize, len: usize) usize {
    assert(index < len);
    const n: isize = @intCast(len);
    return @intCast(@mod(@as(isize, @intCast(index)) + @rem(offset, n), n));
}

/// An animated value that a spring pulls to its target.
const Spring = struct {
    /// How hard the spring pulls. It covers about 90% of the distance in
    /// `3.9 / sqrt(stiffness)` seconds.
    const stiffness: f64 = 600;

    /// Damping ratio. 1 is critically damped, and less than that is bouncy.
    const damping: f64 = 1;

    /// Longest step in seconds, which keeps the integration accurate.
    const max_step: f64 = 1.0 / 240.0;

    /// Longest frame in seconds. A stalled frame shouldn't skip the animation.
    const max_frame: f64 = 1.0 / 30.0;

    position: f64,
    velocity: f64 = 0,
    target: f64,

    fn criticalDamping(k: f64) f64 {
        return 2 * @sqrt(k);
    }

    fn step(self: *Spring, seconds: f64) void {
        var remaining = std.math.clamp(seconds, 0, max_frame);
        while (remaining > 0) {
            const dt = @min(remaining, max_step);
            remaining -= dt;
            const pull = (self.target - self.position) * stiffness;
            const drag = -self.velocity * damping * criticalDamping(stiffness);
            self.velocity += (pull + drag) * dt;
            self.position += self.velocity * dt;
        }
    }

    fn settled(self: Spring) bool {
        return @abs(self.target - self.position) < 0.0002 and
            @abs(self.velocity) < 0.005;
    }

    fn snap(self: *Spring) void {
        self.position = self.target;
        self.velocity = 0;
    }
};

/// Where each category is, as fractions of the width of the bar.
const Layout = struct {
    /// From left to right, or the reverse for right-to-left languages.
    items: std.ArrayList(Item) = .empty,

    const Item = struct {
        key: *const anyopaque,
        left: Spring,
        right: Spring,

        /// Index of the category. Not valid while closing.
        index: usize = 0,
        focused: bool = false,

        /// The category is gone, and this is collapsing to nothing.
        closing: bool = false,

        button: ?*gtk.Button = null,

        fn extent(self: Item, width: c_int, rtl: bool) CategoryBar.Extent {
            // Round the edges and not the width, so that there are no gaps.
            const left = pixel(self.left.position, width);
            const right = @max(left, pixel(self.right.position, width));
            return .{
                .x = if (rtl) width - right else left,
                .width = right - left,
            };
        }

        fn pixel(fraction: f64, width: c_int) c_int {
            return @intFromFloat(@round(fraction * @as(f64, @floatFromInt(width))));
        }
    };

    fn deinit(self: *Layout, alloc: Allocator) void {
        self.items.deinit(alloc);
    }

    /// Change the categories. Existing ones move to their new places, new ones
    /// grow from nothing, and missing ones collapse.
    fn update(
        self: *Layout,
        alloc: Allocator,
        keys: []const *const anyopaque,
        focused: usize,
        n_tabs: usize,
    ) Allocator.Error!void {
        assert(focused < keys.len);

        // The focused category can briefly have no tabs, but still needs space.
        const focused_slots = @max(n_tabs, 1);
        const slot = 1 / @as(f64, @floatFromInt(keys.len - 1 + focused_slots));

        // The first categories don't animate.
        const initial = self.items.items.len == 0;

        var items: std.ArrayList(Item) = .empty;
        errdefer items.deinit(alloc);
        try items.ensureTotalCapacity(alloc, keys.len + self.items.items.len);

        var slots: usize = 0;
        for (keys, 0..) |key, i| {
            const left = @as(f64, @floatFromInt(slots)) * slot;
            slots += if (i == focused) focused_slots else 1;
            const right = @as(f64, @floatFromInt(slots)) * slot;

            var item: Item = if (find(self.items.items, key)) |v|
                self.items.items[v]
            else new: {
                // Grow from the edge of the category before it.
                const edge: Spring = if (items.getLastOrNull()) |v|
                    v.right
                else
                    .{ .position = 0, .target = 0 };
                break :new .{ .key = key, .left = edge, .right = edge };
            };
            item.left.target = left;
            item.right.target = right;
            item.index = i;
            item.focused = i == focused;
            item.closing = false;
            items.appendAssumeCapacity(item);
        }

        // Collapse the others onto the edge of whatever was before them.
        for (self.items.items, 0..) |old, i| {
            if (find(items.items, old.key) != null) continue;
            const position = if (i == 0)
                0
            else
                find(items.items, self.items.items[i - 1].key).? + 1;
            const edge = if (position == 0) 0 else items.items[position - 1].right.target;

            var item = old;
            item.left.target = edge;
            item.right.target = edge;
            item.focused = false;
            item.closing = true;
            items.insertAssumeCapacity(position, item);
        }

        self.items.deinit(alloc);
        self.items = items;
        if (initial) self.snap();
    }

    fn find(items: []const Item, key: *const anyopaque) ?usize {
        for (items, 0..) |item, i| if (item.key == key) return i;
        return null;
    }

    fn step(self: *Layout, seconds: f64) void {
        for (self.items.items) |*item| {
            item.left.step(seconds);
            item.right.step(seconds);
        }
    }

    /// Whether nothing is moving.
    fn settled(self: *const Layout) bool {
        for (self.items.items) |item| {
            if (!item.left.settled() or !item.right.settled()) return false;
        }
        return true;
    }

    /// Move everything to its target.
    fn snap(self: *Layout) void {
        for (self.items.items) |*item| {
            item.left.snap();
            item.right.snap();
        }
    }

    /// Remove a category that was collapsing. Returns null if there are none.
    fn popClosed(self: *Layout) ?Item {
        for (self.items.items, 0..) |item, i| {
            if (item.closing) return self.items.orderedRemove(i);
        }
        return null;
    }
};

const TestLayout = struct {
    const names = "abcdef";
    layout: Layout = .{},

    fn deinit(self: *TestLayout) void {
        self.layout.deinit(std.testing.allocator);
    }

    /// Categories are named by letters.
    fn update(self: *TestLayout, categories: []const u8, focused: usize, n_tabs: usize) !void {
        var keys: [names.len]*const anyopaque = undefined;
        for (categories, 0..) |c, i| keys[i] = &names[c - 'a'];
        try self.layout.update(
            std.testing.allocator,
            keys[0..categories.len],
            focused,
            n_tabs,
        );
    }

    /// Expect the pixels where the categories start, followed by the width.
    fn expectEdges(self: *TestLayout, expected: []const c_int) !void {
        const width = expected[expected.len - 1];
        const items = self.layout.items.items;
        try std.testing.expectEqual(expected.len - 1, items.len);
        for (items, 0..) |item, i| {
            const extent = item.extent(width, false);
            try std.testing.expectEqual(expected[i], extent.x);
            try std.testing.expectEqual(expected[i + 1], extent.x + extent.width);
        }
    }
};

test "category layout: the focused category gets one slot for each tab" {
    var t: TestLayout = .{};
    defer t.deinit();
    try t.update("abc", 1, 3);
    try t.expectEdges(&.{ 0, 100, 400, 500 });
}

test "category layout: a focused category without tabs still gets a slot" {
    var t: TestLayout = .{};
    defer t.deinit();
    try t.update("ab", 0, 0);
    try t.expectEdges(&.{ 0, 100, 200 });
}

test "category layout: mirrored for right-to-left" {
    var t: TestLayout = .{};
    defer t.deinit();
    try t.update("ab", 1, 3);
    try std.testing.expectEqual(
        CategoryBar.Extent{ .x = 300, .width = 100 },
        t.layout.items.items[0].extent(400, true),
    );
}

test "category layout: switching squishes without gaps or overshoot" {
    const testing = std.testing;
    var t: TestLayout = .{};
    defer t.deinit();
    try t.update("abc", 0, 4);
    try t.update("abc", 1, 2);

    // Nothing has moved yet.
    try t.expectEdges(&.{ 0, 400, 500, 600 });
    try testing.expect(!t.layout.settled());

    var frames: usize = 0;
    var last_width: c_int = 400;
    while (!t.layout.settled()) : (frames += 1) {
        try testing.expect(frames < 60);
        t.layout.step(1.0 / 60.0);
        const items = t.layout.items.items;
        try testing.expectEqual(0, items[0].left.position);
        try testing.expectApproxEqAbs(1, items[2].right.position, 1e-9);
        for (items[0 .. items.len - 1], items[1..]) |a, b| {
            try testing.expectApproxEqAbs(a.right.position, b.left.position, 1e-9);
        }
        const width = items[0].extent(600, false).width;
        try testing.expect(width <= last_width and width >= 150);
        last_width = width;
    }

    t.layout.snap();
    try t.expectEdges(&.{ 0, 150, 450, 600 });
}

test "category layout: updating without a change doesn't disturb the animation" {
    const testing = std.testing;
    var t: TestLayout = .{};
    defer t.deinit();
    try t.update("ab", 0, 3);
    try t.update("ab", 1, 3);
    t.layout.step(0.03);
    const before = t.layout.items.items[0];
    try testing.expect(before.right.velocity != 0);
    try t.update("ab", 1, 3);
    try testing.expectEqual(before, t.layout.items.items[0]);
}

test "category layout: new categories grow after the one before them" {
    var t: TestLayout = .{};
    defer t.deinit();
    try t.update("ab", 0, 1);
    try t.update("acb", 1, 1);
    try t.expectEdges(&.{ 0, 150, 150, 300 });
    t.layout.snap();
    try t.expectEdges(&.{ 0, 100, 200, 300 });
}

test "category layout: removed categories collapse" {
    const testing = std.testing;
    var t: TestLayout = .{};
    defer t.deinit();
    try t.update("abc", 1, 1);
    try t.update("ac", 1, 1);
    try t.expectEdges(&.{ 0, 100, 200, 300 });
    try testing.expect(t.layout.items.items[1].closing);
    t.layout.snap();
    try t.expectEdges(&.{ 0, 150, 150, 300 });
    try testing.expect(t.layout.popClosed() != null);
    try testing.expect(t.layout.popClosed() == null);
    try t.expectEdges(&.{ 0, 150, 300 });
}

test "category layout: several removed at once, including the first" {
    var t: TestLayout = .{};
    defer t.deinit();
    try t.update("abcd", 0, 1);
    try t.update("d", 0, 2);
    t.layout.snap();
    try t.expectEdges(&.{ 0, 0, 0, 0, 400 });
}

test "category layout: categories trade places" {
    var t: TestLayout = .{};
    defer t.deinit();
    try t.update("ab", 0, 3);
    try t.update("ba", 1, 3);
    try std.testing.expect(!t.layout.settled());
    t.layout.snap();
    try t.expectEdges(&.{ 0, 100, 400 });
}

test "category wrap index" {
    const testing = std.testing;
    try testing.expectEqual(1, wrapIndex(0, 1, 3));
    try testing.expectEqual(0, wrapIndex(2, 1, 3));
    try testing.expectEqual(2, wrapIndex(0, -1, 3));
    try testing.expectEqual(1, wrapIndex(0, -5, 3));
    try testing.expectEqual(0, wrapIndex(0, std.math.minInt(isize), 1));
}

test "category directory name" {
    const testing = std.testing;
    try testing.expectEqualStrings("ghostty", directoryName("/home/me/ghostty"));
    try testing.expectEqualStrings("/", directoryName("/"));
    try testing.expectEqualStrings("", directoryName(""));
}
