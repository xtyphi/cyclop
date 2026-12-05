import AppKit

/// Drives hover state by sampling the pointer position on a timer.
///
/// Event monitors are not usable here. A global `NSEvent` monitor never sees
/// events delivered to this app's own windows, and a local monitor only fires
/// while the app is active — which an `.accessory` app never is. That makes
/// hover depend on which window happens to sit under the pointer. Sampling
/// `NSEvent.mouseLocation` is independent of event routing, so it behaves
/// identically everywhere, at the cost of one cursor-position read per frame.
@MainActor
final class PointerWatcher {
    /// Entering this opens the panel, in screen coordinates.
    var openRect: CGRect = .zero
    /// Leaving this closes the panel, in screen coordinates.
    var closeRect: CGRect = .zero
    /// Where the panel takes clicks. Everywhere else the window must let them
    /// through, so this doubles as the `ignoresMouseEvents` trigger.
    var interactiveRects: [CGRect] = []
    /// Keeps the panel interactive while a drag is being tracked, even if the
    /// pointer wanders outside `interactiveRects` mid-session.
    var isDragging: () -> Bool = { false }
    /// Whether the panel is expanded right now. Read, not assumed: this watcher
    /// tracks where the pointer is, and the panel is opened and closed by other
    /// things too — a drag, the menu bar, a tab that wants the keyboard.
    var isPanelOpen: () -> Bool = { false }

    /// Short enough to feel immediate, long enough that a pointer sweeping
    /// across the top of the screen does not trigger the panel.
    var openDelay: TimeInterval = 0.05
    var closeDelay: TimeInterval = 0.05

    /// Band along the top of the screen that switches sampling to full rate.
    /// The pointer has to cross it to reach the notch, so the fast rate is
    /// always already running by the time hovering matters.
    var warmZone: CGRect = .zero
    /// Hysteresis: how far below the band the pointer must fall to cool down.
    var coolMargin: CGFloat = 80
    /// How long the pointer may stand still before sampling drops to the idle
    /// rate wherever it stands. Movement re-warms on the next idle tick.
    var restThreshold: TimeInterval = 3

    private let fastInterval: TimeInterval = 1.0 / 60
    private let idleInterval: TimeInterval = 1.0 / 8

    var onChange: ((Bool) -> Void)?
    var onInteractiveChange: ((Bool) -> Void)?

    private(set) var isInside = false
    /// Where the panel stood before it was re-cut from under the pointer. A tab
    /// shorter than the last one pulls the bottom buttons up, away from the
    /// click that chose it, so that spot goes on counting as the panel until
    /// the pointer is back on the panel as it is now, or leaves the old one too.
    private var formerRect: CGRect?
    private var timer: Timer?
    private var awaitingSince: Date?
    private var wasInteractive: Bool?
    private var isWarm = false
    private var lastPoint = CGPoint(x: -1, y: -1)
    private var lastMovedAt = Date.distantPast

    func start() {
        schedule(warm: false)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        awaitingSince = nil
        isSuppressed = false
        formerRect = nil
        // The last sent interactivity dies with the panel it was sent to. The
        // watcher outlives a rebuild, and a fresh panel starts click-through;
        // holding on to the old "already interactive" would swallow the first
        // callback and leave the new panel deaf to clicks until the pointer
        // wandered out and back (#6).
        wasInteractive = nil
    }

    private func schedule(warm: Bool) {
        timer?.invalidate()
        isWarm = warm
        let interval = warm ? fastInterval : idleInterval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // The idle timer may drift by half its beat: nothing it watches for
        // resolves faster than that, and the slack lets the system fold the
        // wake-up into others it was making anyway. The fast timer keeps its
        // precision — it is the one measuring dwell.
        timer.tolerance = warm ? interval / 4 : interval / 2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Full rate only for a pointer that is actually going somewhere near the
    /// top; eight samples a second otherwise.
    ///
    /// Two conditions, both required. Place: the top band, or anywhere while
    /// the panel is open — with the same hysteresis as ever. Motion: the
    /// pointer must have moved recently, because a parked pointer is not on
    /// its way anywhere, however close to the notch it is parked. The menu
    /// bar, where cursors spend half their lives, lies entirely inside the
    /// band — place alone used to mean full rate for as long as one rested
    /// there. Movement is noticed on the next idle tick, 125 ms at worst,
    /// which is less than the dwell a hover has to survive anyway — so
    /// warming up is never the thing anybody is waiting on.
    private func updateRate(for point: CGPoint) {
        if point != lastPoint {
            lastPoint = point
            lastMovedAt = Date()
        }
        let moving = Date().timeIntervalSince(lastMovedAt) < restThreshold
        let near: Bool
        if isInside {
            near = true
        } else if isWarm {
            near = point.y >= warmZone.minY - coolMargin
        } else {
            near = warmZone.contains(point)
        }
        let warm = near && moving
        guard warm != isWarm else { return }
        schedule(warm: warm)
    }

    /// Force the state, e.g. when the panel is toggled from the menu bar.
    func setInside(_ value: Bool) {
        awaitingSince = nil
        isInside = value
        if !value { formerRect = nil }
    }

    /// Moves the closing rect of a panel that is already open.
    func recut(closeRect new: CGRect) {
        let old = formerRect.map { $0.union(closeRect) } ?? closeRect
        closeRect = new
        let point = NSEvent.mouseLocation
        formerRect = isInside && old.contains(point) && !new.contains(point) ? old : nil
    }

    /// Whether a point still counts as on the open panel.
    func isOnPanel(_ point: CGPoint) -> Bool {
        closeRect.contains(point) || formerRect?.contains(point) == true
    }

    /// Stop treating the pointer as a request to open until it has left.
    ///
    /// For the one gesture that means "I am going elsewhere": clicking the
    /// cover to be taken to the player raises another app, and the pointer is
    /// left sitting on a panel the user is done with. Without this it reads as
    /// a fresh hover the moment the panel folds, and the notch springs back
    /// open under a pointer already on its way somewhere else.
    func suppressUntilExit() {
        awaitingSince = nil
        isInside = false
        formerRect = nil
        isSuppressed = true
    }

    private var isSuppressed = false

    private func tick() {
        let point = NSEvent.mouseLocation
        updateRate(for: point)

        let interactive = isDragging() || interactiveRects.contains { $0.contains(point) }
        if wasInteractive != interactive {
            wasInteractive = interactive
            onInteractiveChange?(interactive)
        }

        if let former = formerRect, closeRect.contains(point) || !former.contains(point) {
            formerRect = nil
        }
        var inside = isInside ? isOnPanel(point) : openRect.contains(point)

        // Held down until the pointer is genuinely away, and then forgotten:
        // the next arrival is a new hover like any other. Away is measured
        // against the panel as it stood open, not against the folded notch —
        // the cover just clicked lies in the body, well below the strip that
        // opens the panel, so the collapsed rect would call the pointer gone
        // while it is still sitting on the artwork.
        if isSuppressed {
            if closeRect.contains(point) {
                inside = false
            } else {
                isSuppressed = false
            }
        }

        // Whether the panel is open and where the pointer is are two separate
        // facts, and only one of them is tracked here. They are supposed to
        // agree, but every path that opens the panel without the pointer —
        // a drop, the menu bar, a tab claiming the keyboard — is a chance for
        // them to come apart, and the shape that costs the user something is
        // always the same: a panel standing open with the mouse nowhere near
        // it, waiting for a hover that already happened. Whatever led there,
        // the pointer is the authority, so say so again.
        // A drag is the one time the panel is meant to stand open with the
        // pointer off it: it was opened to be dropped onto.
        if !inside, !isInside, !isDragging(), isPanelOpen() {
            guard let start = awaitingSince else {
                awaitingSince = Date()
                return
            }
            guard Date().timeIntervalSince(start) >= closeDelay else { return }
            awaitingSince = nil
            onChange?(false)
            return
        }

        guard inside != isInside else {
            awaitingSince = nil
            return
        }
        guard let start = awaitingSince else {
            awaitingSince = Date()
            return
        }
        guard Date().timeIntervalSince(start) >= (inside ? openDelay : closeDelay) else { return }
        awaitingSince = nil
        isInside = inside
        onChange?(inside)
    }
}

