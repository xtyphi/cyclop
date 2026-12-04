import AppKit

/// Physical description of the notch (or a synthetic one on Macs without it)
/// plus every derived rect the panel needs, all in screen coordinates.
struct NotchGeometry {
    let screen: NSScreen
    /// Size of the physical notch in points.
    let notchSize: CGSize
    /// Horizontal centre of the notch, in global screen coordinates.
    let notchCenterX: CGFloat
    /// True when the display actually has a notch cut into it.
    let isPhysical: Bool
    /// True when menu bar icons lie under the notch we drew.
    ///
    /// This, and not the absence of a real notch, is what the collapsed target
    /// is narrowed for. A synthetic notch on a narrow display lands in the
    /// middle of the bar where the icons pile up; on a wide one the same notch
    /// sits hundreds of points clear of them, and the caution then costs
    /// everything and buys nothing — a notch drawn 25 pt tall that answers the
    /// pointer in the top 8 of it. Measured per display, because it is a fact
    /// about that display and not about this Mac.
    let guardsIcons: Bool

    /// Gap between the content and the bottom edge of the body.
    static let bodyBottomPadding: CGFloat = 14

    /// Size of the fully expanded panel body. Held constant across every Mac:
    /// letting it follow the header made two people on the very same model
    /// see two different heights, just from different display-scaling
    /// settings — 38 pt against 32 for the same physical notch, an 11 pt
    /// spread from one slider (#27).
    ///
    /// 532 wide since the tab rails left the body for the round buttons
    /// beside it: the panes keep exactly the width they had between the two
    /// rails, so none of them had to be laid out again.
    let expandedSize = CGSize(width: 532, height: 236)

    /// Body for the teleprompter, the one tab that asks for more.
    ///
    /// Same width, so the panel does not change shape sideways — only the
    /// bottom edge moves, and it moves away from the notch rather than around
    /// it. The height is the smallest that fits a paragraph at a size readable
    /// without focusing: below this the tab shows the current line and the next
    /// one, which is a countdown, not a script.
    static let tallBodyHeight: CGFloat = 400
    var tallExpandedSize: CGSize {
        CGSize(width: expandedSize.width, height: Self.tallBodyHeight)
    }
    /// Body for the player: cut to it, so the island ends where the volume
    /// row does instead of leaving a band of black under it. Cover and its
    /// column, the volume row, and the gaps between.
    var mediaExpandedSize: CGSize {
        CGSize(width: expandedSize.width, height: notchSize.height + 2 + 112 + 12 + 26 + Self.bodyBottomPadding)
    }

    /// Body for the limits: the row of three subscriptions and the Antigravity
    /// band under it, cut to their height. 228 is what the two take together.
    var limitsExpandedSize: CGSize {
        CGSize(width: expandedSize.width, height: notchSize.height + 2 + 228 + Self.bodyBottomPadding)
    }

    /// Body for the clipboard history: 40 % of the screen down — a third
    /// first, then a fifth more on request — so a week of copies shows a
    /// dozen lines at a time. Same width as the rest, for the same reason as
    /// the teleprompter.
    var clipboardExpandedSize: CGSize {
        CGSize(width: expandedSize.width, height: max(expandedSize.height, (screen.frame.height * 0.4).rounded()))
    }

    /// Tallest body any tab can ask for. The window is cut to this once and
    /// never resized: it is transparent outside the visible panel, and what is
    /// clickable is decided separately by the active rect.
    var maxBodyHeight: CGFloat {
        max(expandedSize.height, Self.tallBodyHeight, clipboardExpandedSize.height,
            sectionsBodySize(tabs: NotchViewModel.Tab.allCases.count).height)
    }

    // MARK: - Sections

    /// Tiles of the sections grid: as wide as the row allows, never narrower.
    static let tileMinWidth: CGFloat = 92
    static let tileHeight: CGFloat = 86
    static let tileSpacing: CGFloat = 8
    /// Gap between the header and the first row of tiles.
    static let sectionsTopGap: CGFloat = 6

    /// Width the content gets inside the body.
    var contentWidth: CGFloat { expandedSize.width - 2 * 14 }

    var sectionsColumns: Int {
        max(1, Int((contentWidth + Self.tileSpacing) / (Self.tileMinWidth + Self.tileSpacing)))
    }

    /// Body for the sections grid: as many rows as the tabs take, so every
    /// one is in sight without scrolling.
    func sectionsBodySize(tabs: Int) -> CGSize {
        let rows = CGFloat(max(1, (tabs + sectionsColumns - 1) / sectionsColumns))
        let grid = rows * Self.tileHeight + (rows - 1) * Self.tileSpacing
        return CGSize(
            width: expandedSize.width,
            height: notchSize.height + Self.sectionsTopGap + grid + Self.bodyBottomPadding
        )
    }

    // MARK: - Round buttons beside the island

    static let buttonDiameter: CGFloat = 44
    /// From the island's wall to the near edge of a button.
    static let buttonGap: CGFloat = 12
    /// Centre to centre, down a side or across the bottom.
    static let buttonPitch: CGFloat = 54

    /// Where the island's buttons sit, in SwiftUI's coordinates for the
    /// window: origin at the top left, y growing down. The first button on
    /// each side clears the menu bar rather than standing in it, where menu
    /// bar utilities would hear its clicks too.
    func buttonCenters(for body: CGSize, left: Int, right: Int, bottom: Int) -> (left: [CGPoint], right: [CGPoint], bottom: [CGPoint]) {
        let bodyMinX = (windowSize.width - body.width) / 2
        let bodyMaxX = bodyMinX + body.width
        let radius = Self.buttonDiameter / 2
        let top = notchSize.height + 6 + radius
        func column(_ x: CGFloat, _ count: Int) -> [CGPoint] {
            (0..<count).map { CGPoint(x: x, y: top + CGFloat($0) * Self.buttonPitch) }
        }
        let span = CGFloat(max(bottom - 1, 0)) * Self.buttonPitch
        let row = (0..<bottom).map {
            CGPoint(x: windowSize.width / 2 - span / 2 + CGFloat($0) * Self.buttonPitch,
                    y: body.height + Self.buttonGap + radius)
        }
        return (
            column(bodyMinX - Self.buttonGap - radius, left),
            column(bodyMaxX + Self.buttonGap + radius, right),
            row
        )
    }

    /// The same buttons as click targets, in AppKit window coordinates.
    func buttonRects(for body: CGSize, left: Int, right: Int, bottom: Int) -> [CGRect] {
        let centers = buttonCenters(for: body, left: left, right: right, bottom: bottom)
        let radius = Self.buttonDiameter / 2
        return (centers.left + centers.right + centers.bottom).map {
            CGRect(x: $0.x - radius, y: windowSize.height - $0.y - radius,
                   width: Self.buttonDiameter, height: Self.buttonDiameter)
        }
    }

    /// Window rect to screen rect.
    func screenRect(_ rect: CGRect) -> CGRect {
        rect.offsetBy(dx: windowFrame.minX, dy: windowFrame.minY)
    }

    /// Room around the body for the shoulders, the spring's swing past its
    /// size, and the round buttons beside and below the island.
    let windowPadding = NSEdgeInsets(top: 0, left: 72, bottom: 72, right: 72)

    /// Stable name for the display this geometry was cut from. AppKit hands
    /// out a fresh `NSScreen` for the same monitor on every reconfiguration,
    /// so this is the one thing worth keying a panel on — an index into
    /// `NSScreen.screens` is not, because that array reorders too.
    var displayID: CGDirectDisplayID? { screen.displayID }

    /// Persisted switch for every display past the first. Defaults to on: the
    /// panel is meant to be wherever the pointer is, so this is the way to
    /// pull it back to one screen, not the way to ask for the rest.
    static let allDisplaysKey = "showOnAllDisplays"
    /// Posted when that switch changes, so the panels are rebuilt at once
    /// rather than at the next relaunch.
    static let allDisplaysChanged = Notification.Name("CyclopShowOnAllDisplaysChanged")

    static var showsOnAllDisplays: Bool {
        get {
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: allDisplaysKey) != nil else { return true }
            return defaults.bool(forKey: allDisplaysKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: allDisplaysKey)
            NotificationCenter.default.post(name: allDisplaysChanged, object: nil)
        }
    }

    /// Every display the panel should stand on.
    ///
    /// Switched off, that is the screen with a physical notch if one is
    /// attached and the main display otherwise — the rule from before there
    /// was more than one screen to choose between.
    static func all() -> [NotchGeometry] {
        // A mirrored display repeats another one's picture, so a panel of its
        // own would be a second copy of the same notch, drawn in the same
        // place, with a second pointer timer behind it.
        let screens = NSScreen.screens.filter { !$0.isMirroring }
        // Read once for all of them: it is one round trip to the window server,
        // and every screen asks the same question of the same answer.
        let icons = statusItemFrames()
        guard showsOnAllDisplays else {
            let primary = screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? screens.first
            return primary.map { [current(on: $0, icons: icons)] } ?? []
        }
        return screens.map { current(on: $0, icons: icons) }
    }

    static func current(on screen: NSScreen, icons: [CGRect] = statusItemFrames()) -> NotchGeometry {
        if screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            let width = screen.frame.width - left.width - right.width
            return NotchGeometry(
                screen: screen,
                notchSize: CGSize(width: width, height: screen.safeAreaInsets.top),
                notchCenterX: screen.frame.minX + left.width + width / 2,
                isPhysical: true,
                guardsIcons: false
            )
        }

        // No notch: pretend there is one the size of a typical MacBook cutout so
        // the app still works on external displays and pre-2021 machines.
        //
        // The height has to be the menu bar's own, not `NSStatusBar.thickness`:
        // the two disagree by several points (22 against 30 on a 13" M1 running
        // macOS 26), and the shape is drawn filled black, so anything short of
        // the bar's height reads as a tab stuck onto the menu bar rather than a
        // cutout of it. `visibleFrame` is what the menu bar actually took —
        // measured, not assumed. It collapses to zero when the bar auto-hides,
        // which is what the floor is for.
        let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
        // Zero height means either of two things, and they want opposite
        // treatment: a display that carries no menu bar at all — a second
        // monitor without separate Spaces — or one whose bar is merely hidden
        // and comes back the moment the pointer arrives. The display that owns
        // the menu bar is `screens.first`, the one marked primary in
        // Arrangement, and it carries one whether it is showing or not.
        let hasMenuBar = menuBarHeight > 0 || screen.displayID == NSScreen.screens.first?.displayID
        // Only the icons in *this* display's menu bar count. A status-level
        // window is not necessarily one of them — anything can ask for that
        // level, and a floating utility panel in the middle of the screen
        // would otherwise read as an icon reaching all the way there.
        let bar = CGRect(
            x: screen.frame.minX,
            y: screen.frame.maxY - max(menuBarHeight, NSStatusBar.system.thickness),
            width: screen.frame.width,
            height: max(menuBarHeight, NSStatusBar.system.thickness)
        )
        let leftmost = icons.filter(bar.intersects).map(\.minX).min()
        // The right edge of the collapsed target, icons permitting.
        let reach = screen.frame.midX + 90 + 6
        // No icon measured on *this* bar reads as "could not measure",
        // whatever the reason: a globally empty scan (Control Center alone
        // puts several windows up there), or — with Spaces on — macOS drawing
        // status items only on the bar of the display currently focused, so
        // an external display sampled while focus sits elsewhere sees none of
        // its own icons even though it carries them the moment focus lands
        // there (#66). `icons.isEmpty` used to stand for the first case only;
        // checking `leftmost` instead covers both, because a globally empty
        // scan leaves it `nil` too. Either way, the cautious strip is what
        // "could not measure" falls back to.
        let crowded = leftmost.map { $0 < reach } ?? true
        return NotchGeometry(
            screen: screen,
            notchSize: CGSize(width: 180, height: max(menuBarHeight, NSStatusBar.system.thickness, 24)),
            notchCenterX: screen.frame.midX,
            isPhysical: false,
            guardsIcons: hasMenuBar && crowded
        )
    }

    /// Frames of every menu bar icon on this Mac, in screen coordinates.
    ///
    /// Status items are windows at the status level, and a window's frame is
    /// public even though its picture is not — so this is a measurement, and
    /// it needs no permission to take. Measured rather than guessed from the
    /// width of the display, because how far left the icons reach is a fact
    /// about how many the person has: they start at x≈757 on one 13" Mac and
    /// at x≈1158 on another.
    static func statusItemFrames() -> [CGRect] {
        guard let primaryTop = NSScreen.screens.first?.frame.maxY else { return [] }
        let level = Int(CGWindowLevelForKey(.statusWindow))
        let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []
        return windows.compactMap { window in
            guard window[kCGWindowLayer as String] as? Int == level,
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"],
                  let width = bounds["Width"], let height = bounds["Height"]
            else { return nil }
            // Quartz counts downward from the top of the primary display,
            // screens upward from its bottom.
            return CGRect(x: x, y: primaryTop - y - height, width: width, height: height)
        }
    }

    /// True when nothing that affects the panel has moved. Screen-parameter
    /// notifications fire for plenty of reasons that leave the notch exactly
    /// where it was, and rebuilding on those would throw away the open state
    /// and the selected tab.
    func matches(_ other: NotchGeometry) -> Bool {
        screen.frame == other.screen.frame
            && notchSize == other.notchSize
            && notchCenterX == other.notchCenterX
            && isPhysical == other.isPhysical
            && guardsIcons == other.guardsIcons
    }

    // MARK: - Derived frames

    var windowSize: CGSize {
        CGSize(
            width: expandedSize.width + windowPadding.left + windowPadding.right,
            height: maxBodyHeight + windowPadding.bottom
        )
    }

    /// Panel frame in global screen coordinates, flush with the top of the display.
    var windowFrame: CGRect {
        CGRect(
            x: notchCenterX - windowSize.width / 2,
            y: screen.frame.maxY - windowSize.height,
            width: windowSize.width,
            height: windowSize.height
        )
    }

    /// `CGRect.contains` treats `maxY` as exclusive, and the pointer parks on
    /// exactly `screen.frame.maxY` whenever it is thrown at the top of the
    /// display — which is precisely how one reaches the notch. Every rect that
    /// touches the top edge is grown past it so that position counts as inside.
    private func includingTopEdge(_ rect: CGRect) -> CGRect {
        guard rect.maxY >= screen.frame.maxY else { return rect }
        return CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + 2)
    }

    /// Rect the content occupies inside the window, in screen coordinates.
    func contentScreenRect(for size: CGSize) -> CGRect {
        includingTopEdge(contentRect(for: size).offsetBy(dx: windowFrame.minX, dy: windowFrame.minY))
    }

    /// Rect the content occupies inside the window, in AppKit window coordinates.
    func contentRect(for size: CGSize) -> CGRect {
        CGRect(
            x: (windowSize.width - size.width) / 2,
            y: windowSize.height - size.height,
            width: size.width,
            height: size.height
        )
    }

    /// Depth of the collapsed target, measured down from the top edge.
    ///
    /// A real notch is a hole: the whole of it can be claimed, because there is
    /// nothing underneath to claim it from. A synthetic one cut out of a
    /// working menu bar is the opposite — the middle of the bar is where status
    /// items pile up once there are a few (measured on a 13" M1: they start at
    /// x≈757 while the synthetic notch spans 630…810), and claiming the full
    /// bar height there puts the panel in front of icons the user is aiming at.
    /// A strip along the very top edge is reached by throwing the pointer up —
    /// the same gesture as ever — while a pointer travelling to an icon stays
    /// below it.
    ///
    /// A notch the icons do not reach has neither problem, so it is treated
    /// like the hole: it answers everywhere it is drawn.
    var collapsedDepth: CGFloat { guardsIcons ? 8 : notchSize.height }

    /// Size of the collapsed target: the notch itself, or the strip above.
    var collapsedSize: CGSize { CGSize(width: notchSize.width, height: collapsedDepth) }

    /// How far the end-of-sprint notice reaches out on each side of the notch.
    /// Fits "Back to work", the longer of the two labels: at 104 it was cut
    /// to "Back to wo…".
    static let alertWing: CGFloat = 128

    /// The notch grown sideways for the five seconds of that notice: as deep
    /// as the notch, wide enough for a word on the left and a close button on
    /// the right.
    var alertSize: CGSize {
        CGSize(width: notchSize.width + 2 * Self.alertWing, height: notchSize.height)
    }

    /// How far the timer or the song reaches out on each side of the folded
    /// notch: fitted to what it shows, and no more — this stays up for as
    /// long as the music plays, over menu bar space that is somebody's. The
    /// song needs a cover on one side and the bars on the other; the timer
    /// needs "89:59" in digits large enough to read in passing.
    static func activityWing(for kind: LiveActivity.Kind) -> CGFloat {
        kind == .media ? 40 : 64
    }

    func activitySize(for kind: LiveActivity.Kind) -> CGSize {
        CGSize(width: notchSize.width + 2 * Self.activityWing(for: kind), height: notchSize.height)
    }

    /// Hover target while collapsed, in global screen coordinates. Slightly
    /// taller than the notch so the panel opens just before the pointer lands.
    var hoverRect: CGRect { hoverRect(folded: notchSize.width) }

    /// The same for a folded notch wider than the notch itself: with the timer
    /// or the song on its sides, the whole black shape is what the pointer
    /// aims at, and a target cut to the notch alone left the sides dead.
    func hoverRect(folded width: CGFloat) -> CGRect {
        // The slack goes wherever the full depth does: it is what makes the
        // panel open just before the pointer lands, and it is only withheld
        // where a menu bar underneath would feel it.
        let slack: CGFloat = guardsIcons ? 0 : 4
        return includingTopEdge(CGRect(
            x: notchCenterX - width / 2 - 6,
            y: screen.frame.maxY - collapsedDepth - slack,
            width: width + 12,
            height: collapsedDepth + slack
        ))
    }

    /// Band along the top of the display in which pointer sampling runs at
    /// full rate. Deep enough that a pointer heading for the notch is always
    /// noticed before it arrives.
    var warmZone: CGRect {
        includingTopEdge(CGRect(
            x: screen.frame.minX,
            y: screen.frame.maxY - 260,
            width: screen.frame.width,
            height: 260
        ))
    }

    /// Area that keeps the panel open while expanded, in global screen coordinates.
    var expandedHoverRect: CGRect { hoverRect(for: expandedSize) }

    /// Taken for the body actually on screen, not for the standard one: on the
    /// teleprompter the panel reaches 400 pt down, and a rect cut for 208 would
    /// call the pointer "away" halfway through the tab it is resting on.
    func hoverRect(for body: CGSize) -> CGRect {
        includingTopEdge(CGRect(
            x: notchCenterX - body.width / 2 - 12,
            y: screen.frame.maxY - body.height - 12,
            width: body.width + 24,
            height: body.height + 12
        ))
    }
}

extension NSScreen {
    /// The display behind this screen, named the way the window server names
    /// it — the same number across every reconfiguration.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// True when this screen only repeats what another display already shows.
    var isMirroring: Bool {
        guard let displayID else { return false }
        return CGDisplayMirrorsDisplay(displayID) != kCGNullDirectDisplay
    }
}
