import Foundation

/// Monotonic session clock in seconds; starts at 0 on `session.create`.
public final class SessionClock: @unchecked Sendable {
    private let start: UInt64
    public init() { start = DispatchTime.now().uptimeNanoseconds }
    public init(startNanos: UInt64) { start = startNanos }
    public func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds &- start) / 1e9 }
    public func ms(since t: Double) -> Double { (now() - t) * 1000 }
    /// A host-time instant (mach_absolute_time ticks, as ScreenCaptureKit's
    /// displayTime) on this clock; nil before the clock started.
    public func at(hostTicks: UInt64) -> Double? {
        var tb = mach_timebase_info_data_t()
        guard mach_timebase_info(&tb) == 0, tb.denom != 0 else { return nil }
        let nanos = UInt64((Double(hostTicks) * Double(tb.numer) / Double(tb.denom)).rounded())
        return at(uptimeNanos: nanos)
    }
    /// An uptime instant in nanoseconds (DispatchTime's) on this clock; nil before the clock started.
    public func at(uptimeNanos: UInt64) -> Double? {
        uptimeNanos >= start ? Double(uptimeNanos - start) / 1e9 : nil
    }
}

/// Esc twice within `window` seconds stops everything. Pure logic.
public struct KillSwitch: Sendable {
    public var window: Double
    public private(set) var lastEscape: Double?
    public private(set) var reason: String?
    public var stopped: Bool { reason != nil }

    public init(window: Double = 1.0) { self.window = window }

    /// Feed an Esc key-down at time `t` (seconds). True if this one triggers the stop.
    public mutating func onEscape(at t: Double) -> Bool {
        if let last = lastEscape, t - last >= 0, t - last <= window {
            trigger("Esc pressed twice")
            lastEscape = nil
            return true
        }
        lastEscape = t
        return false
    }

    public mutating func trigger(_ why: String) { if reason == nil { reason = why } }
    public mutating func reset() {
        reason = nil
        lastEscape = nil
    }
}

/// What the listen-only tap saw, reduced to what the arbiter needs.
public struct ObservedInput: Equatable, Sendable {
    public enum Kind: String, Sendable { case keyDown, keyUp, flagsChanged, mouseDown, mouseUp, mouseMove, mouseDrag, scroll }
    public var kind: Kind
    public var keyCode: UInt16?
    /// kCGEventSourceUserData of the event; Freefall tags its own events.
    public var userData: Int64
    public var time: Double
    /// Pointer location (Quartz global points) for mouse events, when known.
    public var x: Double?
    public var y: Double?
    /// Modifier state after a `flagsChanged` event (device-independent
    /// modifier bits of its CGEventFlags), when known.
    public var flags: UInt64?

    public init(kind: Kind, keyCode: UInt16? = nil, userData: Int64 = 0, time: Double, x: Double? = nil, y: Double? = nil,
                flags: UInt64? = nil) {
        self.kind = kind
        self.keyCode = keyCode
        self.userData = userData
        self.time = time
        self.x = x
        self.y = y
        self.flags = flags
    }

    public var isOurs: Bool { userData == Freefall.eventTag }
}

/// Decides what user input means for a running agent (user priority rules).
///
/// - Agent-tagged events are ignored.
/// - Esc twice within 1 s: `.killAll` (NACK scope "escape").
/// - Any other user key or mouse button/scroll while commands are in flight:
///   `.interrupt` (NACK scope "user-input").
/// - A `flagsChanged` event whose modifier state equals the last known one
///   changes nothing and is ignored. Keyboard remappers such as
///   Karabiner-Elements post such untagged events when the frontmost app
///   changes (#371). A real modifier press or release changes the state and
///   interrupts like any other key.
/// - Plain mouse motion interrupts only past `moveThreshold` events inside
///   `moveWindow` seconds, so a bumped trackpad does not stop a task, and,
///   when `minTravel` is above 0, only once that motion covers `minTravel`
///   points in a straight line (the pointer tolerance, `PointerTolerance`).
public struct InputArbiter: Sendable {
    public enum Decision: Equatable, Sendable { case ignore, interrupt, killAll }

    public var killSwitch = KillSwitch()
    public var moveThreshold = 3
    public var moveWindow = 0.25
    /// Straight-line travel (points) from the oldest motion event inside the
    /// window to the newest one before motion counts; 0 = any distance.
    /// Without locations on the events the count alone decides.
    public var minTravel = 0.0
    private var moves: [(time: Double, x: Double?, y: Double?)] = []
    public private(set) var lastUserInput: Double?
    /// Modifier state from the last untagged `flagsChanged` event that
    /// carried one; nothing held at start.
    public private(set) var lastFlags: UInt64 = 0

    public init() {}

    public init(tolerance: PointerTolerance) {
        apply(tolerance)
    }

    /// Use the motion rule of `t`. `.standard` is the rule above with its
    /// defaults (3 events in 0.25 s, any distance).
    public mutating func apply(_ t: PointerTolerance) {
        moveThreshold = t.moveThreshold
        moveWindow = t.moveWindow
        minTravel = t.minTravel
        moves.removeAll()
    }

    /// Drops earlier pointer-motion samples so motion before a new task starts
    /// cannot combine with a stray event afterwards.
    public mutating func clearMoves() { moves.removeAll() }

    public mutating func observe(_ e: ObservedInput, agentBusy: Bool) -> Decision {
        observeEvent(e, agentBusy: agentBusy, trackActivity: false).decision
    }

    /// Observe one event and report both its takeover decision and whether it
    /// counts as deliberate user activity (used while paused/yielding so minor
    /// drift and key releases do not starve quiet detection).
    public mutating func observeEvent(_ e: ObservedInput, agentBusy: Bool, trackActivity: Bool) -> (decision: Decision, activity: Bool) {
        if e.isOurs { return (.ignore, false) }
        if e.kind == .flagsChanged, let f = e.flags {
            let unchanged = f == lastFlags
            lastFlags = f
            if unchanged { return (.ignore, false) }
        }
        if e.kind == .keyDown, e.keyCode == Keys.escapeKeyCode {
            lastUserInput = e.time
            if killSwitch.onEscape(at: e.time) { return (.killAll, true) }
            return (agentBusy ? .interrupt : .ignore, true)
        }
        lastUserInput = e.time
        if !agentBusy && !trackActivity { return (.ignore, false) }
        switch e.kind {
        case .keyDown, .mouseDown, .scroll, .mouseDrag, .flagsChanged:
            return (agentBusy ? .interrupt : .ignore, true)
        case .mouseMove:
            moves = moves.filter { e.time - $0.time <= moveWindow } + [(e.time, e.x, e.y)]
            guard moves.count >= moveThreshold else { return (.ignore, false) }
            if minTravel > 0, let a = moves.first, let ax = a.x, let ay = a.y, let bx = e.x, let by = e.y {
                guard hypot(bx - ax, by - ay) >= minTravel else { return (.ignore, false) }
            }
            if !agentBusy {
                moves.removeAll()
                return (.ignore, true)
            }
            return (.interrupt, true)
        case .keyUp, .mouseUp:
            return (.ignore, false)
        }
    }

    public func idleFor(now: Double) -> Double { lastUserInput.map { now - $0 } ?? .infinity }
}

/// How much pointer motion counts as "you took control" (Settings > Safety).
/// Gamepad and assistive pointers (head pointers, joysticks, eye trackers)
/// drift and jitter by themselves, which Standard can read as a takeover.
///
/// - `standard` (default): 3 motion events within 0.25 s, any distance:
///   exactly the rule before this setting existed.
/// - `sensitive`: 2 motion events within 0.25 s.
/// - `assistive`: 3 motion events within 0.5 s that also travel at least
///   48 points in a straight line, so drift and jitter in place never stop a
///   task while a deliberate move (about 100 points a second or faster) does.
///
/// Only motion changes: a click, key, scroll or drag by the user interrupts
/// in every tolerance, and Esc twice always stops everything. Drive and
/// Dry-run use the chosen tolerance; Background keeps Standard
/// (`effective(for:)`).
public enum PointerTolerance: String, CaseIterable, Codable, Sendable {
    case sensitive, standard, assistive

    public var moveThreshold: Int { self == .sensitive ? 2 : 3 }
    public var moveWindow: Double { self == .assistive ? 0.5 : 0.25 }
    public var minTravel: Double { self == .assistive ? 48 : 0 }

    public var title: String {
        switch self {
        case .sensitive: return "Sensitive"
        case .standard: return "Standard"
        case .assistive: return "Assistive"
        }
    }

    public var note: String {
        switch self {
        case .sensitive: return "The smallest pointer move stops a task."
        case .standard: return "A short pointer move stops a task."
        case .assistive: return "For gamepad, head and other assistive pointers: drift is ignored, a deliberate move still stops a task."
        }
    }

    /// The tolerance takeover detection uses in `mode`: the chosen one in
    /// Drive and Dry-run, Standard in Background.
    public func effective(for mode: InputMode) -> PointerTolerance {
        mode == .background ? .standard : self
    }
}

/// Stale-target check (PROTOCOL.md "Ordering and freshness"): drop a command
/// whose frame is older than `staleMs` when the screen changed since.
public struct FrameHistory: Sendable {
    public struct Entry: Equatable, Sendable {
        public var seq: UInt32
        public var ts: Double
        public var changedRect: [Int]?
        public var display: UInt32?
        public var width: Int?
        public var height: Int?
        public var region: [Double]?
        /// Local-only downsampled luma grid for target-area freshness checks (never sent on the wire).
        public var grid: [UInt8]?
        public var gridCols: Int
        public var gridRows: Int

        public init(seq: UInt32, ts: Double, changedRect: [Int]?, display: UInt32? = nil,
                    width: Int? = nil, height: Int? = nil, region: [Double]? = nil,
                    grid: [UInt8]? = nil, gridCols: Int = 0, gridRows: Int = 0) {
            self.seq = seq
            self.ts = ts
            self.changedRect = changedRect
            self.display = display
            self.width = width
            self.height = height
            self.region = region
            self.grid = grid
            self.gridCols = gridCols
            self.gridRows = gridRows
        }
    }

    public var staleMs: Double
    public var capacity: Int
    public private(set) var entries: [Entry] = []

    public init(staleMs: Double = 1500, capacity: Int = 64) {
        self.staleMs = staleMs
        self.capacity = capacity
    }

    public mutating func record(seq: UInt32, ts: Double, changedRect: [Int]?, display: UInt32? = nil,
                                size: (Int, Int)? = nil, region: [Double]? = nil,
                                grid: [UInt8]? = nil, gridCols: Int = 0, gridRows: Int = 0) {
        entries.append(Entry(seq: seq, ts: ts, changedRect: changedRect, display: display,
                             width: size?.0, height: size?.1, region: region,
                             grid: grid, gridCols: gridCols, gridRows: gridRows))
        if entries.count > 16 { entries[entries.count - 17].grid = nil }
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }

    public var latest: Entry? { entries.last }

    /// True when the command written against `seq` should be dropped. Structural
    /// changes (display, frame dimensions, or capture region) invalidate the
    /// command immediately, even within `staleMs`. Otherwise, only changes past
    /// `staleMs` that affect the local target area count. When local luma grids
    /// are available for both the base and latest frames, compare cells inside a
    /// small box around `point` directly so unrelated changes on opposite corners
    /// (which bloat a single global bounding `changedRect`) do not cause false
    /// `stale_target` rejections.
    public func isStale(seq: UInt32?, now: Double, point: (x: Int, y: Int)? = nil, radius: Int = 48) -> Bool {
        guard let seq, let base = entries.first(where: { $0.seq == seq }) else { return false }
        if let latest = entries.last, latest.seq > seq,
           (base.display != latest.display || base.width != latest.width
               || base.height != latest.height || base.region != latest.region) {
            return true
        }
        guard (now - base.ts) * 1000 > staleMs else { return false }
        let later = entries.filter { $0.seq > seq }
        guard !later.isEmpty else { return false }
        guard let p = point else { return true }
        if let latest = entries.last,
           let g0 = base.grid, let g1 = latest.grid,
           base.gridCols > 0, base.gridRows > 0,
           base.gridCols == latest.gridCols, base.gridRows == latest.gridRows,
           g0.count == g1.count, g0.count == base.gridCols * base.gridRows,
           let fw = base.width, let fh = base.height, fw > 0, fh > 0 {
            let cols = base.gridCols, rows = base.gridRows
            let localRadius = min(radius, 18)
            let c0 = max(0, Int(Double(p.x - localRadius) * Double(cols) / Double(fw)))
            let c1 = min(cols - 1, Int(Double(p.x + localRadius) * Double(cols) / Double(fw)))
            let r0 = max(0, Int(Double(p.y - localRadius) * Double(rows) / Double(fh)))
            let r1 = min(rows - 1, Int(Double(p.y + localRadius) * Double(rows) / Double(fh)))
            if c0 <= c1 && r0 <= r1 {
                var total = 0
                var changed = 0
                for r in r0...r1 {
                    let rowBase = r * cols
                    for c in c0...c1 {
                        total += 1
                        if abs(Int(g1[rowBase + c]) - Int(g0[rowBase + c])) > 10 {
                            changed += 1
                        }
                    }
                }
                return changed >= 2 && Double(changed) / Double(max(1, total)) >= 0.10
            }
        }
        for e in later {
            guard let r = e.changedRect else { return true }  // unknown region: assume it changed
            if r.isEmpty { continue }  // heartbeat: nothing changed since the previous frame
            guard r.count == 4 else { return true }
            let hit = p.x + radius >= r[0] && p.x - radius <= r[0] + r[2] && p.y + radius >= r[1] && p.y - radius <= r[1] + r[3]
            if hit { return true }
        }
        return false
    }
}
