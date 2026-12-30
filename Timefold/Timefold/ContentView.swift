import SwiftUI
import Photos
import PhotosUI
import Combine
import UIKit
import UserNotifications
import WidgetKit
import AVKit
import CoreImage
import os

// MARK: - Theme
// Single source of truth for Latent's visual identity: warm, tactile,
// scrapbook-y. Every branded surface (reveal, loading, empty, permission)
// shares one "sky" that follows the time of day, so opening the app at dawn
// feels different from opening it at midnight — but always cozy.
enum Theme {
    // Brand palette
    static let pink   = Color(red: 1.00, green: 0.18, blue: 0.33)
    static let orange = Color(red: 1.00, green: 0.58, blue: 0.00)
    static let cream  = Color(red: 0.99, green: 0.96, blue: 0.90)
    static let mat    = Color(red: 1.00, green: 0.99, blue: 0.96) // polaroid card stock
    static let ink    = Color(red: 0.27, green: 0.17, blue: 0.19) // warm near-black
    static let inkSoft = Color(red: 0.48, green: 0.35, blue: 0.37)

    static let brandGradient = LinearGradient(
        colors: [orange, pink],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    enum Daypart { case sunrise, day, dusk, night }

    static func daypart(for date: Date = Date()) -> Daypart {
        switch Calendar.current.component(.hour, from: date) {
        case 5..<11:  return .sunrise
        case 11..<17: return .day
        case 17..<21: return .dusk
        default:      return .night
        }
    }

    /// Warm backdrop that follows the time of day. Night is a cozy plum, not
    /// a void — the app should feel like a lit room, never a server rack.
    static func sky(for date: Date = Date()) -> LinearGradient {
        let colors: [Color]
        switch daypart(for: date) {
        case .sunrise:
            colors = [Color(red: 1.00, green: 0.95, blue: 0.86),
                      Color(red: 1.00, green: 0.87, blue: 0.80),
                      Color(red: 0.98, green: 0.80, blue: 0.82)]
        case .day:
            colors = [Color(red: 1.00, green: 0.97, blue: 0.88),
                      Color(red: 1.00, green: 0.91, blue: 0.79),
                      Color(red: 0.99, green: 0.84, blue: 0.78)]
        case .dusk:
            colors = [Color(red: 0.99, green: 0.87, blue: 0.76),
                      Color(red: 0.98, green: 0.75, blue: 0.72),
                      Color(red: 0.87, green: 0.68, blue: 0.82)]
        case .night:
            colors = [Color(red: 0.20, green: 0.13, blue: 0.26),
                      Color(red: 0.28, green: 0.15, blue: 0.28),
                      Color(red: 0.36, green: 0.21, blue: 0.30)]
        }
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }

    static func isNightSky(for date: Date = Date()) -> Bool {
        daypart(for: date) == .night
    }

    /// Primary / secondary text colors that read on the current sky.
    static func skyInk(for date: Date = Date()) -> Color {
        isNightSky(for: date) ? cream : ink
    }
    static func skyInkSoft(for date: Date = Date()) -> Color {
        isNightSky(for: date) ? cream.opacity(0.72) : inkSoft
    }
}

/// Date formatters cost roughly 50µs each to build, and these were being
/// allocated *inside view bodies* that re-evaluate on every animation beat —
/// the daily reveal alone rebuilt one a dozen times per opening. Built once,
/// never mutated afterwards, which also makes them safe to read from any
/// thread.
/// Marked `nonisolated` because the share-card renderer formats dates from a
/// detached task; `DateFormatter` is safe to read from any thread as long as
/// nobody mutates it, and nothing does after `fixed(_:)` returns.
enum Fmt {
    nonisolated static let weekday          = fixed("EEEE")
    nonisolated static let monthDay         = fixed("MMMM d")
    nonisolated static let weekdayMonthDay  = fixed("EEEE · MMMM d")
    nonisolated static let mediumDate       = fixed("MMM d, yyyy")
    nonisolated static let longDate         = fixed("MMMM d, yyyy")

    nonisolated private static func fixed(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = format
        return f
    }
}

/// One GPU-backed context for the whole app. Building a `CIContext` per call
/// is one of the most expensive things you can do in Core Image.
/// `CIContext` is documented as thread-safe.
nonisolated let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

extension Font {
    /// Serif face for dates & headlines — the "memory" voice.
    static func latentSerif(_ size: CGFloat, weight: Font.Weight = .bold) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }
    /// Rounded face for meta labels, hints, and companion dialogue.
    static func latentRounded(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

extension Text {
    /// Kerned, small-caps-feeling meta label in the brand voice.
    func metaLabel(_ size: CGFloat = 12, color: Color = Theme.inkSoft) -> some View {
        self.font(.latentRounded(size))
            .kerning(2.4)
            .foregroundStyle(color)
    }
}

/// Lightweight haptics helper for the reveal beats & interactions.
enum Haptics {
    static func tap(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

/// Animated skeleton placeholder shown while a thumbnail loads.
struct ShimmerView: View {
    @State private var phase: CGFloat = -1
    var body: some View {
        Rectangle()
            .fill(Color(uiColor: .secondarySystemFill))
            .overlay {
                GeometryReader { geo in
                    let w = geo.size.width
                    LinearGradient(
                        colors: [.clear, Color.white.opacity(0.35), .clear],
                        startPoint: .leading, endPoint: .trailing
                    )
                    .frame(width: w * 0.6)
                    .offset(x: phase * w * 1.6)
                }
            }
            .clipped()
            .onAppear {
                withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
                    phase = 1
                }
            }
    }
}

// MARK: - Hero zoom transition
// Both modifiers are iOS 18+; the deployment target is well past that, so
// there is no fallback branch to carry.
extension View {
    func heroSource(_ id: String, _ ns: Namespace.ID) -> some View {
        matchedTransitionSource(id: id, in: ns)
    }
    func heroDestination(_ id: String, _ ns: Namespace.ID) -> some View {
        navigationTransition(.zoom(sourceID: id, in: ns))
    }
}

/// The zoom transition brings its own interactive dismiss: pinch in, or pull
/// down, and the photo shrinks back into the grid. At 1x that's lovely. On a
/// zoomed-in photo it fought our own pinch — zooming back out read as "go
/// back to the grid". SwiftUI offers no switch for it, so while the photo is
/// zoomed this turns off the transition's dismiss recognizers above the
/// pager, and turns back on exactly the ones it turned off.
struct ZoomDismissGate: UIViewRepresentable {
    let blocked: Bool

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        // A runloop later: on first mount the view isn't in the window yet.
        DispatchQueue.main.async {
            if blocked { coordinator.block(above: view) } else { coordinator.restore() }
        }
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.restore()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        private var disabled: [WeakRecognizer] = []

        func block(above view: UIView) {
            guard disabled.isEmpty else { return }
            var ancestor = view.superview
            while let current = ancestor {
                for recognizer in current.gestureRecognizers ?? []
                where Self.isSystemDismiss(recognizer) && recognizer.isEnabled {
                    recognizer.isEnabled = false
                    disabled.append(WeakRecognizer(recognizer))
                }
                ancestor = current.superview
            }
        }

        func restore() {
            disabled.forEach { $0.recognizer?.isEnabled = true }
            disabled.removeAll()
        }

        /// UIKit names them: `…ZoomInteractiveDismissPinch`, `…SwipeDown` and
        /// `…LeadingEdgePan`, on the pushed page's hosting view (dumped from
        /// a probe app on iOS 26.5). Matched by name because the pinch isn't a
        /// UIPinchGestureRecognizer at all — build 69 filtered on type and
        /// missed it.
        private static func isSystemDismiss(_ recognizer: UIGestureRecognizer) -> Bool {
            recognizer.name?.hasPrefix("com.apple.UIKit.ZoomInteractiveDismiss") == true
        }
    }

    struct WeakRecognizer {
        weak var recognizer: UIGestureRecognizer?
        init(_ recognizer: UIGestureRecognizer) { self.recognizer = recognizer }
    }
}

struct ContentView: View {
    @StateObject private var model = MemoriesViewModel()
    @StateObject private var notificationManager = NotificationManager()
    @State private var showingSettings = false
    @State private var showingDatePicker = false
    @State private var selectedDate = Date()
    @State private var isSelecting = false
    @State private var selectedAssets: Set<String> = []
    @State private var showingDeleteConfirmation = false
    @State private var showingReveal = false

    /// "Best of" — one cell per moment instead of one per file. See MomentCuration.swift.
    @AppStorage("bestOfMode") private var bestOf = false
    @State private var moments: [Moment] = []
    /// Curated fan for the daily reveal. Empty until curation lands, at which
    /// point DailyRevealView falls back to the old prefix(5).
    @State private var revealFan: [PHAsset] = []
    /// Year -> the localIdentifier that leads that year's chapter.
    @State private var yearLeads: [Int: String] = [:]
    /// A year the grid should scroll to once it's on screen — set by a widget
    /// or notification tap, or by choosing a nearby day.
    @State private var pendingYear: Int?
    @State private var momentsAreTrustworthy = false
    /// The day the held grouping belongs to. Only a *different day* holds the
    /// grid back; a change within the day (a delete, an iCloud arrival — now
    /// delivered live by the Photos change observer) keeps the current
    /// grouping on screen while it re-curates, instead of flashing the
    /// loading state and throwing away the reader's scroll position.
    @State private var curatedDayKey: String?
    /// Set the instant we know a reveal is coming, before the curation it waits
    /// on. Without it there is an ~800ms window where the data has landed but
    /// the reveal has not, and the grid shows through it.
    @State private var revealPending = false
    /// Which release's "what's new" this person has already seen. Empty for
    /// anyone who has never seen one — including brand-new installs, which is
    /// what makes this the introduction to Best of as well as the upgrade note.
    @AppStorage("seenWhatsNewVersion") private var seenWhatsNewVersion = ""
    @State private var showingWhatsNew = false
    @State private var showingChaptersNews = false
    /// When Latent last went to the background, and the identity of the main
    /// screen. Coming back on a later day replaces the identity, which throws
    /// away the old visit's navigation, scroll position and selection.
    @State private var leftAt: Date?
    @State private var visit = UUID()

    private var isCompact: Bool {
        (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen.bounds.width ?? 375) < 375
    }

    /// Whether the toolbar chrome (wordmark, gear, calendar…) has anything to
    /// act on. Branded full-screen states carry their own identity.
    private var hasContent: Bool {
        // A masthead over the loading state announces the day before the reveal
        // does, which is the reveal's job.
        if isSettling { return false }
        switch model.state {
        case .loaded, .empty: return true
        default: return false
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch model.state {
                case .needsPermission:
                    PermissionView {
                        model.requestPermission()
                    }

                case .denied:
                    DeniedAccessView()

                case .loading:
                    BrandedLoadingView()

                case .empty:
                    EmptyMemoriesView(
                        date: selectedDate,
                        nearby: model.nearby,
                        onExplore: { showingDatePicker = true },
                        onOpenNearby: { asset in openNearby(asset) }
                    )

                case .loaded(let assets):
                    if isSettling {
                        // Hold the branded loading state rather than showing a
                        // grid we are about to replace. Only bites the first
                        // time a day is curated; after that the grouping is
                        // read from disk and this is never true long enough
                        // to see.
                        BrandedLoadingView()
                    } else {
                    MemoriesGridView(
                        assets: displayed(assets),
                        stacks: stacks,
                        leads: yearLeads,
                        favoriteIDs: favoriteIDs(in: assets),
                        itemNoun: bestOf && canShowBestOf ? "MOMENT" : "MEMORY",
                        jumpToYear: $pendingYear,
                        isRevealActive: showingReveal,
                        onRefresh: { await model.reloadQuietly(for: selectedDate) },
                        isSelecting: $isSelecting,
                        selectedAssets: $selectedAssets,
                        showingDeleteConfirmation: $showingDeleteConfirmation
                    )
                    }

                case .error(let message):
                    ContentUnavailableView(
                        "Something went wrong",
                        systemImage: "exclamationmark.triangle",
                        description: Text(message)
                    )
                }
            }
            // While the daily reveal is up, the app waits out of focus behind
            // it; when the reveal lifts, everything settles sharp. One scene,
            // not two screens.
            .scaleEffect(showingReveal ? 1.06 : 1)
            .blur(radius: showingReveal ? 14 : 0)
            .animation(.easeInOut(duration: 0.55), value: showingReveal)
            .navigationBarTitleDisplayMode(.inline)
            // The system toolbar refuses to center a principal item inside
            // an asymmetric gap, so the main screen draws its own floating
            // header: gear | wordmark (centered in the gap) | actions.
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                floatingHeader
            }
        }
        .id(visit)
        .task {
            VisitTracker.recordVisit()
            if let forced = DebugOverrides.forcedToday { selectedDate = forced }
            model.start()
        }
        .task(id: curationToken) {
            await curate()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            // Refresh on foreground only when the day rolled or the data is
            // stale — hopping between apps shouldn't reload every time.
            VisitTracker.recordVisit()
            // Back on a later day: start over from the top of today, not from
            // wherever the last visit left off. Moving the date first also
            // keeps the rollover reload from fetching yesterday, which raced
            // the notification's load of today.
            if DebugOverrides.forcedToday == nil, let left = leftAt,
               !Calendar.current.isDateInToday(left) {
                startNewVisit()
            }
            model.refreshIfNeeded(for: selectedDate)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            leftAt = Date()
        }
        .onReceive(DeepLinkRouter.shared.$pending) { link in
            guard let link else { return }
            // Cleared on the next turn: @Published delivers in willSet, so a
            // nil written from inside this handler is overwritten by the very
            // assignment being delivered, and the link would linger.
            DispatchQueue.main.async { DeepLinkRouter.shared.pending = nil }
            open(link)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            // Reload when system time/date changes (like manual date change)
            selectedDate = Date()
            model.loadMemoriesFor(date: Date())
        }
        .sheet(isPresented: $showingWhatsNew, onDismiss: {
            promptNotificationsIfNeeded()
        }) {
            WhatsNewView(
                momentCount: moments.count,
                assetCount: totalAssetCount,
                isIntro: !isReturningUser,
                onEnable: {
                    bestOf = true
                    seenWhatsNewVersion = Self.whatsNewVersion
                    showingWhatsNew = false
                },
                onDismiss: {
                    seenWhatsNewVersion = Self.whatsNewVersion
                    showingWhatsNew = false
                }
            )
            // A fixed height, not a fraction: the content is a known size, and a
            // fraction leaves a lake of empty space on a large phone while
            // crowding a small one.
            .presentationDetents([.height(530)])
            .presentationDragIndicator(.hidden)
        }
        .sheet(isPresented: $showingChaptersNews, onDismiss: {
            seenWhatsNewVersion = Self.whatsNewVersion
            promptNotificationsIfNeeded()
        }) {
            ChaptersNewsView { showingChaptersNews = false }
                .presentationDetents([.height(510)])
                .presentationDragIndicator(.hidden)
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView(notificationManager: notificationManager)
        }
        .sheet(isPresented: $showingDatePicker) {
            DatePickerView(selectedDate: $selectedDate, onDateSelected: {
                model.loadMemoriesFor(date: selectedDate)
                showingDatePicker = false
            })
            .presentationDetents([.large, .medium])
        }
        .confirmationDialog(
            "Delete \(selectedAssets.count) \(selectedAssets.count == 1 ? "item" : "items")?",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if case .loaded(let assets) = model.state {
                    deleteSelectedPhotos(from: assets)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This action cannot be undone.")
        }
        .onChange(of: model.state) { newState in
            switch newState {
            case .loaded:
                if shouldShowReveal() {
                    // Curate before raising the reveal, so its fan is the five
                    // best moments rather than the five newest files. Flag the
                    // reveal *synchronously* first: the curation is awaited, and
                    // anything that waits leaves a window for the grid to paint
                    // through — which is exactly what a fresh install showed.
                    revealPending = true
                    Task {
                        await curate()
                        showingReveal = true
                        revealPending = false
                    }
                } else {
                    // Curation has to land before we can know whether Best of
                    // is worth pitching — presentFollowUps() reads
                    // canShowBestOf, which is false until the pass completes.
                    Task {
                        await curate()
                        presentFollowUps()
                    }
                }
            case .empty:
                promptNotificationsIfNeeded()
            default:
                break
            }
        }
        .overlay {
            if showingReveal, case .loaded(let assets) = model.state {
                DailyRevealView(assets: assets, fan: revealFan,
                                milestone: milestoneLead(in: assets), date: selectedDate) {
                    markRevealShown()
                    withAnimation(.easeInOut(duration: 0.55)) {
                        showingReveal = false
                    }
                    // First launch only: once the reveal has landed, ask about
                    // the daily reminder — after the moment, never during it.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                        presentFollowUps()
                    }
                }
                .ignoresSafeArea()
                .transition(.opacity)
            }
        }
    }

    /// Uppercased weekday plus a live summary of what's on screen.
    private var mastheadMeta: String {
        let weekday = Fmt.weekday.string(from: selectedDate).uppercased()
        switch model.state {
        case .loaded(let assets):
            if isSelecting {
                return selectedAssets.isEmpty
                    ? "SELECT MEMORIES TO DELETE"
                    : "\(selectedAssets.count) SELECTED"
            }
            // Don't announce a count we are about to revise. The grid is on the
            // loading state here anyway, and "76 MEMORIES" flipping to
            // "51 MOMENTS" is the same flicker one line up.
            if isSettling { return weekday }
            let shown = displayed(assets)
            let mem: String
            if bestOf, canShowBestOf {
                mem = shown.count == 1 ? "1 MOMENT" : "\(shown.count) MOMENTS"
            } else {
                mem = assets.count == 1 ? "1 MEMORY" : "\(assets.count) MEMORIES"
            }
            let years = Set(shown.compactMap { $0.creationDate }.map {
                Calendar.current.component(.year, from: $0)
            }).count
            return years > 1 ? "\(weekday) · \(mem) · ACROSS \(years) YEARS" : "\(weekday) · \(mem)"
        case .empty:
            return "\(weekday) · NO MEMORIES THIS DAY"
        default:
            return weekday
        }
    }

    /// Quiet 40pt utility glyph for the brand bar.
    private func mastheadGlyph(_ systemName: String, label: String, tint: Color = .secondary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 40, height: 40)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Editorial masthead: a tiny nameplate flanked by quiet utilities,
    /// then the date as the hero — tap it to travel. Each day the grid
    /// reads like that day's issue.
    @ViewBuilder
    private var floatingHeader: some View {
        if hasContent {
            VStack(alignment: .leading, spacing: 2) {
                // Nameplate row
                ZStack {
                    BrandWordmark(isCompact: isCompact)

                    HStack {
                        mastheadGlyph("gearshape", label: "Settings") { showingSettings = true }
                        Spacer()
                        if case .loaded = model.state {
                            if isSelecting {
                                mastheadGlyph("trash", label: "Delete selected",
                                              tint: selectedAssets.isEmpty ? Color.secondary.opacity(0.5) : .red) {
                                    showingDeleteConfirmation = true
                                }
                                .disabled(selectedAssets.isEmpty)
                                mastheadGlyph("xmark", label: "Cancel selection") {
                                    withAnimation {
                                        isSelecting = false
                                        selectedAssets.removeAll()
                                    }
                                }
                            } else {
                                mastheadGlyph("checkmark.circle", label: "Select photos") {
                                    withAnimation { isSelecting = true }
                                }
                            }
                        }
                    }
                }

                // The date is the calendar: tap to travel
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Button {
                        showingDatePicker = true
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(formatDateString(selectedDate))
                                .font(.latentSerif(32))
                                .foregroundStyle(.primary)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Change date")
                    .accessibilityValue(formatDateString(selectedDate))

                    if !Calendar.current.isDateInToday(selectedDate) {
                        Button {
                            selectedDate = Date()
                            model.loadMemoriesFor(date: Date())
                        } label: {
                            Text("Today")
                                .font(.latentRounded(12, weight: .semibold))
                                .foregroundStyle(Theme.pink)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Theme.pink.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()
                }

                Text(mastheadMeta)
                    .font(.latentRounded(10))
                    .kerning(1.6)
                    .foregroundStyle(.secondary)
                    .padding(.top, 3)
                    .animation(.easeInOut(duration: 0.2), value: mastheadMeta)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                // Content scrolls beneath; fade it out softly under the type.
                Rectangle()
                    .fill(.regularMaterial)
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.82),
                            .init(color: .clear, location: 1),
                        ], startPoint: .top, endPoint: .bottom)
                    }
                    .padding(.bottom, -16)
                    .ignoresSafeArea(edges: .top)
            }
        }
    }

    /// The release this build wants to introduce. Bump alongside a feature
    /// worth a note; anyone whose stored value differs sees it once.
    private static let whatsNewVersion = "2.2"

    /// Someone who used Latent before this release. Decided once, on the
    /// first launch of this build, so a brand-new user isn't told on their
    /// second day that everything they saw on their first is "new".
    /// (`recordVisit` has already counted today by the time this is read.)
    private var isReturningUser: Bool {
        let key = "returningAt\(Self.whatsNewVersion)"
        if UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(VisitTracker.dayCount > 1, forKey: key)
        }
        return UserDefaults.standard.bool(forKey: key)
    }

    /// After the reveal has landed (or when there was none): introduce the
    /// feature if it is new to this person, and only then ask about
    /// notifications. Never both at once.
    private func presentFollowUps() {
        guard !showingWhatsNew, !showingChaptersNews else { return }
        // Returning: tell them what changed. New: nothing has "changed" for
        // them, so skip straight to the one tip worth giving.
        if isReturningUser, seenWhatsNewVersion != Self.whatsNewVersion {
            showingChaptersNews = true
            return
        }
        // Only pitch Best of when it would actually do something here — the
        // day has duplicates to collapse and Vision really ran.
        // Don't pitch "Turn it on" at someone who already has. Nobody upgrading
        // to 2.1 will, but the flag is user-settable and the copy is wrong if so.
        let worthShowing = canShowBestOf && !bestOf && moments.count < totalAssetCount
        if seenWhatsNewVersion != Self.whatsNewVersion, worthShowing {
            showingWhatsNew = true
        } else {
            promptNotificationsIfNeeded()
        }
    }

    /// One-shot, first-session notification ask. If granted, the daily
    /// reminder turns itself on with sensible defaults (9 AM, 3+ photos) —
    /// permission without a scheduled reminder would be a no-op.
    private func promptNotificationsIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: "didPromptForNotifications") else { return }
        UserDefaults.standard.set(true, forKey: "didPromptForNotifications")
        notificationManager.promptInitialPermission()
    }

    private func shouldShowReveal() -> Bool {
        #if DEBUG
        // LATENT_NO_REVEAL=1 skips it, for looking at the grid in a simulator.
        return ProcessInfo.processInfo.environment["LATENT_NO_REVEAL"] == nil
        #else
        guard Calendar.current.isDateInToday(selectedDate) else { return false }
        let today = Calendar.current.startOfDay(for: Date())
        guard let last = UserDefaults.standard.object(forKey: "lastRevealDate") as? Date else { return true }
        return Calendar.current.startOfDay(for: last) < today
        #endif
    }

    /// Re-curate when the day changes or the asset set changes size.
    private var curationToken: String {
        guard case .loaded(let assets) = model.state else { return "none" }
        return "\(MomentCurator.dayKey(for: selectedDate))-\(assets.count)"
    }

    private func curate() async {
        let isToday = Calendar.current.isDate(selectedDate,
                                              inSameDayAs: DebugOverrides.forcedToday ?? Date())
        guard case .loaded(let assets) = model.state else {
            moments = []
            momentsAreTrustworthy = false
            yearLeads = [:]
            curatedDayKey = nil
            if isToday, model.state == .empty { MemoriesViewModel.refreshWidget(todayCount: 0) }
            return
        }
        let dayKey = MomentCurator.dayKey(for: selectedDate)
        let result = await MomentCurator.shared.moments(for: assets, dayKey: dayKey)
        let trustworthy = await MomentCurator.shared.visionAvailable
        let fan = await MomentCurator.shared.revealFan(for: assets, dayKey: dayKey)
        let leads = await MomentCurator.shared.yearLeads(for: assets, dayKey: dayKey)
        // The day or its photos changed while this ran (the task was
        // replaced). Writing anyway filed one day's picks under another, and
        // `displayed()` then matched none of them: an empty grid.
        guard !Task.isCancelled, case .loaded(let now) = model.state, now.count == assets.count,
              dayKey == MomentCurator.dayKey(for: selectedDate) else { return }
        moments = result
        momentsAreTrustworthy = trustworthy
        revealFan = fan
        yearLeads = leads
        curatedDayKey = dayKey
        // After today's own pass, so the forecast replays it from cache
        // rather than competing with it.
        if isToday { MemoriesViewModel.refreshWidget(todayCount: assets.count) }
    }

    /// Hearts as Photos knows them *now*. The assets inside `moments` are
    /// snapshots from when the day was curated; the model's are refreshed on
    /// every library change, so the grid's badges follow a heart immediately
    /// without re-curating (and reshuffling) the day under the reader's finger.
    private func favoriteIDs(in assets: [PHAsset]) -> Set<String> {
        Set(assets.lazy.filter(\.isFavorite).map(\.localIdentifier))
    }

    /// A fresh screen on today: no pushed photo, no sheets, no selection, the
    /// grid back at the top. A year asked for by a notification tap
    /// (`pendingYear`) survives — the new grid scrolls to it on appear.
    private func startNewVisit() {
        showingSettings = false
        showingDatePicker = false
        showingDeleteConfirmation = false
        isSelecting = false
        selectedAssets.removeAll()
        selectedDate = Date()
        visit = UUID()
    }

    /// Show a day from outside — widget, notification, or a nearby suggestion.
    private func open(_ link: DayLink) {
        let calendar = Calendar.current
        // "On this day" is a month and a day, shown against this year.
        var comps = calendar.dateComponents([.month, .day], from: link.date)
        comps.year = calendar.component(.year, from: Date())
        let target = calendar.date(from: comps) ?? link.date
        if !calendar.isDate(target, inSameDayAs: selectedDate) || model.state == .empty {
            selectedDate = target
            model.loadMemoriesFor(date: target)
        }
        pendingYear = link.year
    }

    /// The lead frame of the day's biggest anniversary year, five years or
    /// more ago — what the reveal turns itself over to.
    private func milestoneLead(in assets: [PHAsset]) -> PHAsset? {
        let thisYear = Calendar.current.component(.year, from: selectedDate)
        let years = Set(assets.compactMap { $0.creationDate.map { Calendar.current.component(.year, from: $0) } })
        guard let year = years
            .filter({ YearsAgo.milestones.contains(thisYear - $0) && thisYear - $0 >= 5 })
            .min() else { return nil }
        let id = yearLeads[year]
        return assets.first { $0.localIdentifier == id }
            ?? assets.first { $0.creationDate.map { Calendar.current.component(.year, from: $0) } == year }
    }

    private func openNearby(_ asset: PHAsset) {
        guard let created = asset.creationDate else { return }
        Haptics.tap(.light)
        open(DayLink(date: created, year: Calendar.current.component(.year, from: created)))
    }

    /// True while Best of is on and the grouping for what is on screen has not
    /// arrived yet. Derived rather than a flag, so there is no window between
    /// the state landing and the task starting in which the raw grid shows.
    private var awaitingCuration: Bool {
        bestOf && curatedDayKey != MomentCurator.dayKey(for: selectedDate)
    }

    /// The day's data has arrived but the app is not ready to show it: either
    /// the grouping is still being computed, or a reveal is about to take the
    /// screen. The branded loading state stands in for both.
    private var isSettling: Bool {
        awaitingCuration || revealPending
    }

    /// What the grid should actually show.
    private func displayed(_ assets: [PHAsset]) -> [PHAsset] {
        guard bestOf, canShowBestOf else { return assets }
        // Between a delete landing and the re-curation finishing, the held
        // grouping can name a photo that no longer exists. Don't draw it.
        let present = Set(assets.map(\.localIdentifier))
        return moments.map(\.pick).filter { present.contains($0.localIdentifier) }
    }

    /// pick localIdentifier -> every frame of that moment. Drives the grid
    /// badge, the pager's indicator, and the filmstrip behind it.
    private var stacks: [String: [PHAsset]] {
        guard bestOf, canShowBestOf else { return [:] }
        return Dictionary(
            moments.filter(\.isStack).map { ($0.pick.localIdentifier, $0.members) },
            uniquingKeysWith: { first, _ in first })
    }

    /// Only offer the toggle once curation has produced something we believe.
    /// Without Vision the moment count is a floor, not an answer — see
    /// `MomentCurator.visionAvailable`.
    private var totalAssetCount: Int {
        if case .loaded(let assets) = model.state { return assets.count }
        return 0
    }

    private var canShowBestOf: Bool {
        momentsAreTrustworthy && !moments.isEmpty
    }

    private func markRevealShown() {
        UserDefaults.standard.set(Date(), forKey: "lastRevealDate")
    }

    private func formatDateString(_ date: Date) -> String {
        Fmt.monthDay.string(from: date)
    }
    
    private func deleteSelectedPhotos(from assets: [PHAsset]) {
        let assetsToDelete = assets.filter { selectedAssets.contains($0.localIdentifier) }
        
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets(assetsToDelete as NSArray)
        }) { success, error in
            DispatchQueue.main.async {
                if success {
                    withAnimation {
                        // Clear selection and exit selection mode
                        selectedAssets.removeAll()
                        isSelecting = false
                        // Update in place — no loading flash for a delete
                        model.loadMemoriesFor(date: selectedDate, quietly: true)
                    }
                } else if let error = error {
                    print("Error deleting photos: \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: - What's New

/// Introduces a release's headline feature, once. Doubles as the onboarding for
/// Best of: the app has no onboarding flow beyond the permission screen, so a
/// brand-new install meets this the same way an upgrading one does.
private struct WhatsNewView: View {
    let momentCount: Int
    let assetCount: Int
    /// A brand-new install: nothing is "new" to them yet, so the card is a
    /// tip, not news.
    var isIntro: Bool = false
    let onEnable: () -> Void
    let onDismiss: () -> Void

    @AppStorage(mascotStorageKey) private var mascotRaw = MascotKind.foldy.rawValue
    @AppStorage(hatStorageKey) private var hatRaw = HatKind.none.rawValue
    @State private var appeared = false

    private var ink: Color { Theme.skyInk() }
    private var inkSoft: Color { Theme.skyInkSoft() }
    private var kind: MascotKind { MascotKind(rawValue: mascotRaw) ?? .foldy }
    private var hat: HatKind { HatKind(rawValue: hatRaw) ?? .none }

    /// Pitch it with this person's own numbers rather than a generic blurb —
    /// "76 today, really 51 things" lands harder than "hides duplicates".
    private var pitch: String {
        let hidden = max(0, assetCount - momentCount)
        guard hidden > 0 else {
            return "Latent can tuck near-identical shots behind a single card, so a day reads as moments instead of files."
        }
        return "Today you have \(assetCount) photos — but really about \(momentCount) things that happened. Latent can tuck the \(hidden) near-identical shots behind a single card, and show you the best one."
    }

    var body: some View {
        ZStack {
            Theme.sky().ignoresSafeArea()
            SunGlow()

            VStack(spacing: 0) {
                Spacer(minLength: 4)

                Text(isIntro ? "A LITTLE TRICK" : "NEW")
                    .metaLabel(11, color: Theme.pink)
                    .padding(.bottom, 10)

                Text("Best of")
                    .font(.latentSerif(38))
                    .foregroundStyle(ink)

                // A stack of cards, which is the idea in one picture.
                ZStack {
                    // Three cards fanned behind one, with the same badge the
                    // grid uses — so the idiom is learned here, not discovered.
                    ForEach(0..<3, id: \.self) { i in
                        let depth = Double(2 - i)
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Theme.mat)
                            .frame(width: 92, height: 92)
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Theme.ink.opacity(0.07), lineWidth: 1)
                            }
                            .shadow(color: .black.opacity(0.14), radius: 7, y: 4)
                            .rotationEffect(.degrees(depth * -11))
                            .offset(x: depth * -17, y: depth * -3)
                            .opacity(i == 2 ? 1 : 0.7)
                    }
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Theme.brandGradient.opacity(0.14))
                        .frame(width: 92, height: 92)
                        .overlay(alignment: .bottomTrailing) {
                            HStack(spacing: 2) {
                                Image(systemName: "square.stack.3d.up.fill")
                                    .font(.system(size: 8, weight: .semibold))
                                Text("4")
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(.black.opacity(0.45)))
                            .padding(6)
                        }
                }
                .frame(height: 118)
                .scaleEffect(appeared ? 1 : 0.9)
                .opacity(appeared ? 1 : 0)

                Text(pitch)
                    .font(.latentRounded(15, weight: .regular))
                    .foregroundStyle(inkSoft)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .padding(.horizontal, 32)

                HStack(spacing: 8) {
                    TimeSprite(mood: .happy, kind: kind, hat: hat)
                        .scaleEffect(0.20)
                        .frame(width: 40, height: 44)
                    Text("nothing gets deleted, promise")
                        .font(.latentRounded(12, weight: .medium))
                        .foregroundStyle(inkSoft.opacity(0.85))
                }
                .padding(.top, 12)

                Spacer(minLength: 4)

                VStack(spacing: 10) {
                    Button(action: onEnable) {
                        Text("Turn it on")
                            .font(.latentRounded(17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(Theme.brandGradient, in: Capsule())
                            .shadow(color: Theme.pink.opacity(0.3), radius: 12, y: 5)
                    }
                    .buttonStyle(.plain)

                    Button(action: onDismiss) {
                        Text("Not now")
                            .font(.latentRounded(14, weight: .medium))
                            .foregroundStyle(inkSoft)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 28)

                Text("You can change this any time in Settings.")
                    .font(.latentRounded(11, weight: .regular))
                    .foregroundStyle(inkSoft.opacity(0.7))
                    .padding(.top, 4)
                    .padding(.bottom, 10)
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.55, dampingFraction: 0.78).delay(0.1)) {
                appeared = true
            }
        }
        .interactiveDismissDisabled()
    }
}

// MARK: - What's New in 2.2

/// Shown once to returning users. Four things they will notice, said in the
/// app's own voice — and their companion, in whatever hat it's wearing.
private struct ChaptersNewsView: View {
    let onDone: () -> Void

    @AppStorage(mascotStorageKey) private var mascotRaw = MascotKind.foldy.rawValue
    @AppStorage(hatStorageKey) private var hatRaw = HatKind.none.rawValue
    @State private var appeared = false

    private var ink: Color { Theme.skyInk() }
    private var inkSoft: Color { Theme.skyInkSoft() }

    private let rows: [(icon: String, title: String, detail: String)] = [
        ("books.vertical.fill", "Every year is a chapter",
         "Each year gets its own heading, led by its best photo."),
        ("livephoto", "Live Photos move again",
         "Press and hold a photo to see the moment around it."),
        ("heart.fill", "Hearts win",
         "Heart a photo and Latent picks it to stand for its year."),
        ("square.grid.2x2.fill", "A widget that keeps up",
         "It turns the page at midnight, even if you don't open the app."),
    ]

    var body: some View {
        ZStack {
            Theme.sky().ignoresSafeArea()
            SunGlow()

            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("NEW IN 2.2")
                            .metaLabel(11, color: Theme.pink)
                        Text("Chapters")
                            .font(.latentSerif(38))
                            .foregroundStyle(ink)
                    }
                    Spacer()
                    TimeSprite(mood: .happy, kind: MascotKind(rawValue: mascotRaw) ?? .foldy,
                               hat: HatKind(rawValue: hatRaw) ?? .none)
                        .scaleEffect(0.34)
                        .frame(width: 80, height: 80)
                }
                .padding(.horizontal, 28)
                .padding(.top, 30)

                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                        HStack(alignment: .top, spacing: 14) {
                            Image(systemName: row.icon)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Theme.brandGradient)
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.title)
                                    .font(.latentRounded(15, weight: .semibold))
                                    .foregroundStyle(ink)
                                Text(row.detail)
                                    .font(.latentRounded(13, weight: .regular))
                                    .foregroundStyle(inkSoft)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .opacity(appeared ? 1 : 0)
                        .offset(y: appeared ? 0 : 10)
                        .animation(.spring(response: 0.5, dampingFraction: 0.85)
                            .delay(0.08 * Double(i) + 0.1), value: appeared)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.top, 22)

                Spacer(minLength: 8)

                Button(action: onDone) {
                    Text("Lovely")
                        .font(.latentRounded(17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                        .background(Theme.brandGradient, in: Capsule())
                        .shadow(color: Theme.pink.opacity(0.3), radius: 12, y: 5)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 28)
                .padding(.bottom, 18)
            }
        }
        .onAppear { appeared = true }
    }
}

// MARK: - Brand Wordmark (animated)
private struct BrandWordmark: View {
    let isCompact: Bool

    private var tracking: CGFloat { isCompact ? 5 : 7 }
    @State private var shimmer = false

    private var glyphs: some View {
        HStack(spacing: isCompact ? 9 : 12) {
            LatentMark()
                .frame(height: isCompact ? 19 : 24)
            Text("LATENT")
                // Geometric caps to match the logotype. Avenir Next ships with
                // iOS, so the lockup needs no bundled font to stay on-brand.
                .font(.custom("AvenirNext-Medium", size: isCompact ? 14 : 17))
                .tracking(tracking)
                // .tracking also pads after the final letter, which drags a
                // centered wordmark half a letter-space to the left. Take it
                // back so the mark sits optically centered in the nameplate.
                .padding(.trailing, -tracking)
                .foregroundStyle(.primary)
        }
        .fixedSize()
    }

    var body: some View {
        glyphs
            .overlay {
                GeometryReader { geo in
                    let w = max(geo.size.width, 1)
                    LinearGradient(
                        colors: [.clear, .white.opacity(0.85), .clear],
                        startPoint: .leading, endPoint: .trailing
                    )
                    .frame(width: w * 0.45)
                    .offset(x: shimmer ? w * 1.1 : -w * 0.55)
                    .blendMode(.plusLighter)
                }
                .mask(glyphs)
                .allowsHitTesting(false)
            }
            .task {
                // A rare glint, not a metronome: one pass shortly after
                // appearing, then roughly every 25 seconds.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                while !Task.isCancelled {
                    withAnimation(.easeInOut(duration: 2.8)) { shimmer = true }
                    try? await Task.sleep(nanoseconds: 2_900_000_000)
                    shimmer = false  // snap back off-glyph, invisible at rest
                    try? await Task.sleep(nanoseconds: 22_000_000_000)
                }
            }
    }
}

private struct PermissionView: View {
    let onRequest: () -> Void
    @State private var appeared = false
    @AppStorage(mascotStorageKey) private var mascotRaw = MascotKind.foldy.rawValue
    @AppStorage(hatStorageKey) private var hatRaw = HatKind.none.rawValue

    private var ink: Color { Theme.skyInk() }
    private var inkSoft: Color { Theme.skyInkSoft() }

    var body: some View {
        ZStack {
            Theme.sky().ignoresSafeArea()
            SunGlow()

            VStack(spacing: 0) {
                Spacer()

                // Your companion says hello before asking for anything.
                TimeSprite(mood: .happy, kind: MascotKind(rawValue: mascotRaw) ?? .foldy,
                           hat: HatKind(rawValue: hatRaw) ?? .none)
                    .scaleEffect(0.85, anchor: .bottom)
                    .frame(height: 190)
                    .opacity(appeared ? 1 : 0)
                    .scaleEffect(appeared ? 1 : 0.7, anchor: .bottom)
                    .animation(.spring(response: 0.55, dampingFraction: 0.62).delay(0.1), value: appeared)

                VStack(spacing: 12) {
                    Text("Remember this")
                        .multilineTextAlignment(.center)
                        .font(.latentSerif(40))
                        .foregroundStyle(ink)
                    Text("PHOTOS FROM THIS DAY,\nEVERY PAST YEAR")
                        .metaLabel(11, color: inkSoft)
                        .multilineTextAlignment(.center)
                        .lineSpacing(4)
                }
                .padding(.top, 30)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 14)
                .animation(.easeOut(duration: 0.5).delay(0.05), value: appeared)

                Spacer()

                VStack(spacing: 18) {
                    Button(action: onRequest) {
                        Text("Open My Memories")
                            .font(.latentRounded(17, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Theme.brandGradient)
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                            .shadow(color: Theme.pink.opacity(0.35), radius: 16, y: 8)
                    }

                    VStack(spacing: 4) {
                        Label("100% Private", systemImage: "lock.shield.fill")
                            .font(.latentRounded(12))
                            .foregroundStyle(inkSoft)
                        Text("No accounts • No ads • Nothing leaves your device")
                            .font(.system(size: 11))
                            .foregroundStyle(inkSoft.opacity(0.75))
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: 380)
                .padding(.horizontal, 32)
                .padding(.bottom, 40)
                .opacity(appeared ? 1 : 0)
                .animation(.easeOut(duration: 0.5).delay(0.45), value: appeared)
            }
            .frame(maxWidth: .infinity)
        }
        .onAppear { appeared = true }
    }
}

// MARK: - Shared warm ornaments

/// A soft radial "sun" hanging in the sky behind hero content.
/// A plain RadialGradient fills whatever space exists: no oversized child
/// to inflate the layout, no GeometryReader whose zero-size first pass
/// once made the glow slide in from the corner on cold launch.
private struct SunGlow: View {
    var body: some View {
        RadialGradient(
            colors: [Color.white.opacity(Theme.isNightSky() ? 0.14 : 0.55), .clear],
            center: UnitPoint(x: 0.5, y: 0.34),
            startRadius: 10, endRadius: 260
        )
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// Classic polaroid: white mat, square photo window, handwritten-ish caption.
private struct PolaroidFrame<Photo: View>: View {
    var caption: String?
    var photoSize: CGFloat = 114
    var captionColor: Color = Theme.ink.opacity(0.7)
    @ViewBuilder let photo: Photo

    var body: some View {
        VStack(spacing: 0) {
            photo
                .frame(width: photoSize, height: photoSize)
                .clipShape(Rectangle())
            ZStack {
                if let caption {
                    Text(caption)
                        .font(.latentSerif(photoSize * 0.13, weight: .semibold))
                        .italic()
                        .foregroundStyle(captionColor)
                }
            }
            .frame(width: photoSize, height: photoSize * 0.28)
        }
        .padding([.top, .horizontal], photoSize * 0.075)
        .background(Theme.mat)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 12, y: 8)
        .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
    }
}

// MARK: - Branded States
private struct BrandedLoadingView: View {
    @State private var breathe = false
    @State private var pulse = false

    /// Warm placeholder "photos" inside the stacked polaroids.
    private let windows: [[Color]] = [
        [Color(red: 0.55, green: 0.72, blue: 0.95), Color(red: 0.80, green: 0.62, blue: 0.92)],
        [Color(red: 1.00, green: 0.80, blue: 0.45), Color(red: 0.98, green: 0.52, blue: 0.45)],
        [Theme.orange, Theme.pink],
    ]

    @State private var ready = false

    var body: some View {
        ZStack {
            Theme.sky().ignoresSafeArea()
            SunGlow()

            VStack(spacing: 26) {
                // A held stack of polaroids, breathing apart — the hand the
                // reveal is about to deal. The fan starts at its mid pose so
                // a sub-second glimpse still looks composed.
                ZStack {
                    ForEach(0..<3, id: \.self) { i in
                        let t = Double(i - 1)
                        PolaroidFrame(caption: nil, photoSize: 104) {
                            LinearGradient(colors: windows[i],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                        }
                        .rotationEffect(.degrees(t * (breathe ? 10 : 7.5)), anchor: .bottom)
                        .offset(x: t * (breathe ? 14 : 10.5), y: abs(t) * 3)
                        .animation(
                            .easeInOut(duration: 1.5).repeatForever(autoreverses: true).delay(Double(i) * 0.08),
                            value: breathe
                        )
                        .zIndex(Double(i))
                    }

                }
                .frame(height: 190)
                .overlay(alignment: .bottom) {
                    // Brand badge tucked onto the stack's lower-right corner
                    ZStack {
                        Circle()
                            .fill(Theme.mat)
                            .frame(width: 46, height: 46)
                            .shadow(color: .black.opacity(0.16), radius: 8, y: 4)
                        LatentMark()
                            .frame(height: 17)
                    }
                    .offset(x: 62, y: -26)
                }

                Text("GATHERING YOUR MEMORIES")
                    .metaLabel(11, color: Theme.skyInkSoft())
                    .opacity(pulse ? 1 : 0.45)
                    .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: pulse)
            }
            // A deliberate quick fade-in: catching this screen for 200ms now
            // reads as intent, not as half-finished layout.
            .opacity(ready ? 1 : 0)
            .scaleEffect(ready ? 1 : 0.985)
        }
        .task {
            withAnimation(.easeOut(duration: 0.22)) { ready = true }
            // Let the first layout pass fully settle before the repeat-
            // forever animations begin, so they can't capture initial
            // positions mid-flight.
            try? await Task.sleep(nanoseconds: 250_000_000)
            breathe = true
            pulse = true
        }
    }
}

private struct EmptyMemoriesView: View {
    let date: Date
    /// Photos from the days either side, in past years. See
    /// `MemoriesViewModel.fetchNearby`.
    var nearby: [PHAsset] = []
    var onExplore: (() -> Void)? = nil
    var onOpenNearby: ((PHAsset) -> Void)? = nil
    @State private var appeared = false
    @AppStorage(mascotStorageKey) private var mascotRaw = MascotKind.foldy.rawValue
    @AppStorage(hatStorageKey) private var hatRaw = HatKind.none.rawValue

    private var dateString: String {
        Fmt.monthDay.string(from: date)
    }

    var body: some View {
        ZStack {
            Theme.sky(for: Date()).ignoresSafeArea()
            SunGlow()
            VStack(spacing: 10) {
                TimeSprite(mood: .sleepy, kind: MascotKind(rawValue: mascotRaw) ?? .foldy,
                           hat: HatKind(rawValue: hatRaw) ?? .none)
                    .scaleEffect(nearby.isEmpty ? 0.62 : 0.5)
                    .frame(height: nearby.isEmpty ? 150 : 120)
                Text(dateString)
                    .font(.latentSerif(38))
                    .foregroundStyle(Theme.skyInk())
                Text("NO MEMORIES ON THIS DAY YET")
                    .metaLabel(11, color: Theme.skyInkSoft())

                if nearby.isEmpty {
                    Text("Today's photos become next year's memories.\nGo make one worth keeping.")
                        .font(.latentRounded(14, weight: .medium))
                        .foregroundStyle(Theme.skyInkSoft().opacity(0.9))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 44)
                        .padding(.top, 6)
                } else {
                    nearbyStrip
                }

                if let onExplore {
                    Button(action: onExplore) {
                        Label("Explore another day", systemImage: "calendar")
                            .font(.latentRounded(14, weight: .semibold))
                            .foregroundStyle(Theme.skyInk())
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(Theme.skyInk().opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, nearby.isEmpty ? 18 : 8)
                }
            }
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 16)
            .animation(.easeOut(duration: 0.5), value: appeared)
        }
        .onAppear { appeared = true }
    }

    /// "This day was quiet — but the week wasn't." A row of polaroids from
    /// nearby days, each one a door to that day.
    private var nearbyStrip: some View {
        VStack(spacing: 12) {
            Text("But this week, years ago…")
                .font(.latentSerif(17, weight: .regular))
                .italic()
                .foregroundStyle(Theme.skyInkSoft())
                .padding(.top, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(Array(nearby.enumerated()), id: \.element.localIdentifier) { i, asset in
                        Button {
                            onOpenNearby?(asset)
                        } label: {
                            PolaroidFrame(caption: caption(for: asset), photoSize: 96) {
                                AssetThumbnailView(asset: asset, targetSize: CGSize(width: 300, height: 300))
                            }
                            .rotationEffect(.degrees(i.isMultiple(of: 2) ? -3 : 2.5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open \(caption(for: asset))")
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 14)
            }
            // Let the tilted cards' shadows breathe instead of being cut off
            // in a hard band at the scroll view's edge.
            .scrollClipDisabled()
        }
    }

    private func caption(for asset: PHAsset) -> String {
        guard let d = asset.creationDate else { return "" }
        return Fmt.mediumDate.string(from: d)
    }
}

/// Photo access was refused — don't strand the user in an error string;
/// walk them straight to the switch that fixes it.
private struct DeniedAccessView: View {
    @AppStorage(mascotStorageKey) private var mascotRaw = MascotKind.foldy.rawValue

    var body: some View {
        ZStack {
            Theme.sky().ignoresSafeArea()
            SunGlow()
            VStack(spacing: 10) {
                TimeSprite(mood: .sleepy, kind: MascotKind(rawValue: mascotRaw) ?? .foldy)
                    .scaleEffect(0.62)
                    .frame(height: 150)
                Text("No peeking allowed")
                    .font(.latentSerif(32))
                    .foregroundStyle(Theme.skyInk())
                Text("LATENT CAN'T SEE YOUR PHOTOS")
                    .metaLabel(11, color: Theme.skyInkSoft())
                Text("Everything stays on your device — Latent just needs permission to show your own memories back to you.")
                    .font(.latentRounded(14, weight: .medium))
                    .foregroundStyle(Theme.skyInkSoft().opacity(0.9))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 44)
                    .padding(.top, 6)

                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Text("Open Settings")
                        .font(.latentRounded(16, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 12)
                        .background(Theme.brandGradient, in: Capsule())
                        .shadow(color: Theme.pink.opacity(0.3), radius: 12, y: 6)
                }
                .padding(.top, 20)
            }
        }
    }
}

/// The day, read as chapters: one per year, newest first, each led by that
/// year's strongest frame. Before this the grid was one undifferentiated
/// stream of files, and the only sign of which year you were in was a large
/// number that faded in while scrolling.
private struct MemoriesGridView: View {
    let assets: [PHAsset]
    /// localIdentifier -> every frame of that moment, when "Best of" is on.
    /// Empty otherwise.
    var stacks: [String: [PHAsset]] = [:]
    /// Year -> the frame that leads its chapter.
    var leads: [Int: String] = [:]
    /// Which of these Photos currently has a heart on.
    var favoriteIDs: Set<String> = []
    /// "MEMORY" or "MOMENT", singular — chapter headers pluralise it.
    var itemNoun: String = "MEMORY"
    @Binding var jumpToYear: Int?
    var isRevealActive: Bool = false
    var onRefresh: (() async -> Void)? = nil
    @Binding var isSelecting: Bool
    @Binding var selectedAssets: Set<String>
    @Binding var showingDeleteConfirmation: Bool

    private let spacing: CGFloat = 2

    @AppStorage(mascotStorageKey) private var mascotRaw = MascotKind.foldy.rawValue
    @AppStorage(hatStorageKey) private var hatRaw = HatKind.none.rawValue

    // Hidden-pictures easter egg: once a day the companion tucks itself
    // into one photo in the grid. Deterministic per day, so it stays put
    // while you hunt for it.
    private var daySeed: Int {
        Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0
    }
    private var hiddenIndex: Int? {
        guard assets.count > 1 else { return nil }
        #if DEBUG
        // Testing hook: force the hiding spot with LATENT_EGG_INDEX.
        if let forced = ProcessInfo.processInfo.environment["LATENT_EGG_INDEX"],
           let i = Int(forced) {
            return i % assets.count
        }
        #endif
        return (daySeed &* 7919) % assets.count
    }

    @Namespace private var heroNS
    @Environment(\.displayScale) private var displayScale
    @State private var entered = false
    @State private var deletedAssets: Set<String> = []

    var body: some View {
        ZStack {
            gridContent

            // Selection mode toolbar at bottom
            if isSelecting {
                VStack {
                    Spacer()
                    
                    HStack {
                        Spacer()
                        
                        Text("\(selectedAssets.count) Selected")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        
                        Spacer()
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 12)
                    .background(.regularMaterial)
                }
                .ignoresSafeArea(edges: .bottom)
            }
        }
    }

    private var gridContent: some View {
        GeometryReader { geo in
            let cell = (geo.size.width - spacing * 2) / 3
            // Ask PhotoKit for exactly the pixels this screen will show.
            let thumbPixels = CGSize(width: (cell * displayScale).rounded(),
                                     height: (cell * displayScale).rounded())
            let chapters = Chapter.build(from: assets, leads: leads)
            // Reading order — what the pager swipes through, and what the
            // prefetcher warms. Leads come first within their year.
            let ordered = chapters.flatMap(\.items)
            // Not uniqueKeysWithValues: that traps on a repeated asset, and a
            // grid is no reason to crash.
            let position = Dictionary(
                ordered.enumerated().map { ($0.element.localIdentifier, $0.offset) },
                uniquingKeysWith: { first, _ in first })

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(chapters) { chapter in
                            Section {
                                if let hero = chapter.hero {
                                    let heroHeight = (geo.size.width * 0.68).rounded()
                                    cellView(hero, ordered: ordered, index: position[hero.localIdentifier] ?? 0,
                                             width: geo.size.width, height: heroHeight,
                                             thumbPixels: CGSize(width: (geo.size.width * displayScale).rounded(),
                                                                 height: (heroHeight * displayScale).rounded()))
                                        .padding(.bottom, spacing)
                                }
                                // Plain fixed-height rows, not a LazyVGrid. A lazy grid
                                // nested in this lazy stack only ever reported an
                                // estimate of its height, short by a row or two, so
                                // the scroll view sprang back before the last photos
                                // of the day could be reached.
                                let rows = Self.rows(of: chapter.rest.filter { !deletedAssets.contains($0.localIdentifier) })
                                ForEach(rows, id: \.first!.localIdentifier) { row in
                                    HStack(spacing: spacing) {
                                        ForEach(row, id: \.localIdentifier) { asset in
                                            cellView(asset, ordered: ordered, index: position[asset.localIdentifier] ?? 0,
                                                     width: cell, height: cell, thumbPixels: thumbPixels)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .frame(height: cell)
                                    .padding(.bottom, row.first === rows.last?.first ? 6 : spacing)
                                }
                            } header: {
                                ChapterHeader(year: chapter.year, count: chapter.items.count, noun: itemNoun)
                                    .id(Chapter.anchor(chapter.year))
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .refreshable { await onRefresh?() }
                .ignoresSafeArea(edges: .bottom)
                .task(id: ordered.count) {
                    ThumbnailPrefetcher.shared.reset(assets: ordered, targetSize: thumbPixels)
                }
                .onAppear {
                    if !isRevealActive { entered = true }
                    jump(proxy, chapters: chapters)
                }
                .onChange(of: isRevealActive) {
                    if !isRevealActive { entered = true }
                }
                .onChange(of: jumpToYear) {
                    jump(proxy, chapters: chapters)
                }
            }
        }
    }

    @ViewBuilder
    private func cellView(_ asset: PHAsset, ordered: [PHAsset], index: Int,
                          width: CGFloat, height: CGFloat, thumbPixels: CGSize) -> some View {
        if !deletedAssets.contains(asset.localIdentifier) {
            GridCellView(
                assets: ordered,
                asset: asset,
                cellSize: width,
                cellHeight: height,
                thumbnailSize: thumbPixels,
                isSelecting: isSelecting,
                isSelected: selectedAssets.contains(asset.localIdentifier),
                isFavorite: favoriteIDs.contains(asset.localIdentifier),
                stackCount: stacks[asset.localIdentifier]?.count ?? 0,
                stacks: stacks,
                namespace: heroNS,
                onToggleSelection: { toggleSelection(for: asset) },
                onDelete: { deletePhoto(asset: asset) }
            )
            // Cascade the first screenful in when the reveal
            // lifts; cells created later mount already-entered.
            .opacity(entered ? 1 : 0)
            .scaleEffect(entered ? 1 : 0.88)
            .animation(
                .spring(response: 0.5, dampingFraction: 0.8)
                    .delay(min(Double(index) * 0.025, 0.45)),
                value: entered
            )
            .overlay {
                if index == hiddenIndex {
                    HiddenCompanion(
                        corner: daySeed % 4,
                        kind: MascotKind(rawValue: mascotRaw) ?? .foldy,
                        hat: HatKind(rawValue: hatRaw) ?? .none
                    )
                }
            }
            // Cells are created as they scroll into view, which makes their
            // appearance the cheapest possible "where is the reader" signal
            // for decoding the next screenful ahead of them.
            .onAppear { ThumbnailPrefetcher.shared.update(center: index) }
        }
    }

    /// Three to a row, the last row left-aligned and possibly short.
    private static func rows(of assets: [PHAsset]) -> [[PHAsset]] {
        stride(from: 0, to: assets.count, by: 3).map { Array(assets[$0..<min($0 + 3, assets.count)]) }
    }

    private func jump(_ proxy: ScrollViewProxy, chapters: [Chapter]) {
        guard let year = jumpToYear else { return }
        // Clear it whether or not the year exists, so a stale request can't
        // yank the grid around later.
        DispatchQueue.main.async { jumpToYear = nil }
        guard chapters.contains(where: { $0.year == year }) else { return }
        withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) {
            proxy.scrollTo(Chapter.anchor(year), anchor: .top)
        }
    }
    
    private func toggleSelection(for asset: PHAsset) {
        if selectedAssets.contains(asset.localIdentifier) {
            selectedAssets.remove(asset.localIdentifier)
        } else {
            selectedAssets.insert(asset.localIdentifier)
        }
    }

    private func deletePhoto(asset: PHAsset) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets([asset] as NSArray)
        }) { success, error in
            DispatchQueue.main.async {
                if success {
                    _ = withAnimation {
                        deletedAssets.insert(asset.localIdentifier)
                    }
                }
            }
        }
    }
}

/// The daily hidden companion — small enough to miss at a glance,
/// waving from a corner of one photo. Highlights-magazine energy.
private struct HiddenCompanion: View {
    let corner: Int
    let kind: MascotKind
    let hat: HatKind

    private static let corners: [Alignment] = [.bottomTrailing, .bottomLeading, .topTrailing, .topLeading]

    var body: some View {
        ZStack(alignment: Self.corners[corner % 4]) {
            Color.clear
            TimeSprite(mood: .happy, kind: kind, hat: hat)
                .scaleEffect(0.13)
                .frame(width: 26, height: 30)
                .padding(2)
        }
        .clipped()
        .allowsHitTesting(false)
    }
}

private struct GridCellView: View {
    let assets: [PHAsset]
    let asset: PHAsset
    let cellSize: CGFloat
    /// Chapter leads are wider than tall; everything else is square.
    var cellHeight: CGFloat? = nil
    let thumbnailSize: CGSize
    let isSelecting: Bool
    let isSelected: Bool
    var isFavorite: Bool = false
    /// Frames hidden behind this one in "Best of". 0 when it stands alone.
    var stackCount: Int = 0
    /// Forwarded to the pager so it can say the same thing full-screen.
    var stacks: [String: [PHAsset]] = [:]
    let namespace: Namespace.ID
    let onToggleSelection: () -> Void
    let onDelete: () -> Void

    var body: some View {
        ZStack {
            if isSelecting {
                // In selection mode, use a button for selection
                Button {
                    onToggleSelection()
                } label: {
                    cellContent
                }
                .buttonStyle(.plain)
            } else {
                // In normal mode, use NavigationLink
                NavigationLink {
                    MemoryPagerView(assets: assets, startAsset: asset, stacks: stacks)
                        .heroDestination(asset.localIdentifier, namespace)
                } label: {
                    cellContent
                }
                .buttonStyle(.plain)
                .heroSource(asset.localIdentifier, namespace)
                .contextMenu {
                    Button(role: .destructive, action: onDelete) {
                        Label(asset.mediaType == .video ? "Delete Video" : "Delete Photo", systemImage: "trash")
                    }
                }
            }

            // Selection overlay
            if isSelecting {
                VStack {
                    HStack {
                        Spacer()
                        ZStack {
                            Circle()
                                .fill(isSelected ? Theme.pink : Color.white.opacity(0.3))
                                .frame(width: 28, height: 28)

                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(.white)
                            } else {
                                Circle()
                                    .strokeBorder(Color.white, lineWidth: 2)
                                    .frame(width: 24, height: 24)
                            }
                        }
                        .shadow(color: .black.opacity(0.2), radius: 2)
                        .padding(8)
                    }
                    Spacer()
                }
            }
        }
        // Pin the cell to its slot. The badge and selection layers are built
        // from Spacers, which make the ZStack as wide as it is offered. Grid
        // rows are plain HStacks (not LazyVGrid columns), so a hearted or
        // stacked cell would swallow the row's spare width and draw its photo
        // centred in a black gap, shoving the next photo along.
        .frame(width: cellSize, height: cellHeight ?? cellSize)
    }

    private var cellContent: some View {
        ZStack {
            AssetThumbnailView(asset: asset, targetSize: thumbnailSize)
                .frame(width: cellSize, height: cellHeight ?? cellSize)
                .clipped()
                // `clipped()` trims the drawing, not the touch area: a
                // scaled-to-fill thumbnail still answered taps out past its
                // cell, over its neighbours — and over the chapter headers.
                .contentShape(Rectangle())
                .opacity(isSelecting && !isSelected ? 0.6 : 1.0)

            // "N more like this" — the frames this pick stands in for.
            if stackCount > 1 {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        HStack(spacing: 2) {
                            Image(systemName: "square.stack.3d.up.fill")
                                .font(.system(size: 8, weight: .semibold))
                            Text("\(stackCount)")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(.black.opacity(0.45)))
                        .padding(5)
                    }
                }
                .allowsHitTesting(false)
            }

            // Heart and video length share the bottom-left corner, as in Photos.
            if isFavorite || asset.mediaType == .video {
                VStack {
                    Spacer()
                    HStack(spacing: 4) {
                        if isFavorite {
                            Image(systemName: "heart.fill")
                                .font(.system(size: 12, weight: .bold))
                        }
                        if asset.mediaType == .video {
                            Image(systemName: "play.fill")
                                .font(.system(size: 14, weight: .bold))
                            Text(formatDuration(asset.duration))
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Spacer()
                    }
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 2)
                    .padding(6)
                }
                .allowsHitTesting(false)
            }
        }
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Shared caching manager: PhotoKit keeps recently decoded grid thumbnails
/// warm across scrolls instead of re-decoding on every pass.
let thumbnailManager = PHCachingImageManager()

/// One options object, shared by the prefetcher and by every cell. This is
/// not tidiness — `PHCachingImageManager` only serves a cached rendition when
/// the request's target size, content mode *and* options match what was
/// cached. Two separately-built option objects miss the cache every time.
let gridThumbnailOptions: PHImageRequestOptions = {
    let o = PHImageRequestOptions()
    o.deliveryMode = .opportunistic
    o.resizeMode = .fast
    o.isNetworkAccessAllowed = true
    return o
}()

/// Warms PhotoKit's cache for the cells just past the bottom of the screen,
/// so a scroll runs into images that are already decoded instead of into
/// shimmer placeholders.
///
/// The app has always allocated a `PHCachingImageManager`, but never called
/// `startCachingImages` — which is the only thing that makes it a *caching*
/// manager. Without it, it behaved exactly like `PHImageManager.default()`.
@MainActor
final class ThumbnailPrefetcher {
    static let shared = ThumbnailPrefetcher()

    private var assets: [PHAsset] = []
    private var targetSize: CGSize = .zero
    private var warm: Range<Int> = 0..<0

    /// Point the prefetcher at a new grid, dropping whatever it held before.
    func reset(assets: [PHAsset], targetSize: CGSize) {
        guard targetSize != .zero else { return }
        let sameGrid = self.targetSize == targetSize
            && self.assets.count == assets.count
            && self.assets.first?.localIdentifier == assets.first?.localIdentifier
            && self.assets.last?.localIdentifier == assets.last?.localIdentifier
        guard !sameGrid else { return }

        thumbnailManager.stopCachingImagesForAllAssets()
        self.assets = assets
        self.targetSize = targetSize
        self.warm = 0..<0
        update(center: 0)
    }

    /// Keep a window around `center` decoded. Weighted forward, because
    /// people scroll down far more than they scroll back up.
    func update(center: Int, ahead: Int = 36, behind: Int = 12) {
        guard !assets.isEmpty, targetSize != .zero else { return }
        let lower = max(0, center - behind)
        let upper = min(assets.count, center + ahead)
        let wanted = lower..<max(lower, upper)
        guard wanted != warm else { return }

        let cool = warm.filter { !wanted.contains($0) }
        let heat = wanted.filter { !warm.contains($0) }
        if !cool.isEmpty {
            thumbnailManager.stopCachingImages(
                for: cool.map { assets[$0] },
                targetSize: targetSize, contentMode: .aspectFill,
                options: gridThumbnailOptions
            )
        }
        if !heat.isEmpty {
            thumbnailManager.startCachingImages(
                for: heat.map { assets[$0] },
                targetSize: targetSize, contentMode: .aspectFill,
                options: gridThumbnailOptions
            )
        }
        warm = wanted
    }

    func stopAll() {
        thumbnailManager.stopCachingImagesForAllAssets()
        assets = []
        targetSize = .zero
        warm = 0..<0
    }
}

private struct AssetThumbnailView: View {
    let asset: PHAsset
    /// In pixels, sized to the cell on *this* screen. The old hard-coded
    /// 420x420 over-fetched by ~2.8x on a 2x phone and under-fetched (i.e.
    /// rendered visibly soft) in the much larger cells on iPad.
    var targetSize: CGSize
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity.combined(with: .scale(scale: 1.04)))
            } else {
                ShimmerView()
            }
        }
        .animation(.easeOut(duration: 0.35), value: image == nil)
        // Keyed on the asset: SwiftUI recycles cells, and an un-keyed `.task`
        // would leave a recycled cell showing the previous photo forever.
        .task(id: asset.localIdentifier) {
            load()
        }
        .onDisappear {
            // Fast flicks queue dozens of requests; cancel work for cells
            // that scrolled away before their image arrived.
            if image == nil, let requestID {
                thumbnailManager.cancelImageRequest(requestID)
            }
        }
    }

    private func load() {
        requestID = thumbnailManager.requestImage(
            for: asset,
            targetSize: targetSize,
            contentMode: .aspectFill,
            options: gridThumbnailOptions
        ) { img, _ in
            if let img {
                DispatchQueue.main.async { self.image = img }
            }
        }
    }
}

private struct MemoryPagerView: View {
    let assets: [PHAsset]
    let startAsset: PHAsset
    /// localIdentifier -> every frame of this moment, when "Best of" is on.
    var stacks: [String: [PHAsset]] = [:]
    var onDismiss: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @AppStorage("shareWithFrame") private var shareWithFrame: Bool = true

    @State private var selection: Int = 0
    /// Set once there is something to share; setting it opens the sheet.
    @State private var shareItem: ShareItem?
    @State private var shareTask: Task<Void, Never>?
    /// iCloud download of the video being shared, 0...1.
    @State private var shareProgress: Double?
    @State private var showingShareError = false
    @State private var loadedImages: [String: UIImage] = [:]
    @State private var dragOffset: CGFloat = 0
    @State private var opacity: Double = 1.0
    @State private var isZoomed = false
    @GestureState private var dragState: CGFloat = 0
    /// pick localIdentifier -> the frame of that moment currently on screen.
    /// Substituting inside the page means swiping still moves between moments
    /// and nobody loses their place.
    @State private var frameOverride: [String: PHAsset] = [:]
    @State private var showingStrip = false
    /// Whether the photo on screen has a heart in Photos. Read fresh per page:
    /// the assets handed in can be snapshots from when the day was curated.
    @State private var isFavorite = false
    
    struct ShareItem: Identifiable {
        let id = UUID()
        let content: Any
    }

    private var isPreparingShare: Bool { shareTask != nil }
    
    private var currentImage: UIImage? {
        guard let asset = currentAsset else { return nil }
        return loadedImages[asset.localIdentifier]
    }

    private var currentAsset: PHAsset? {
        assets[safe: selection].map { displayed($0) }
    }

    private var currentAssetIsVideo: Bool {
        currentAsset?.mediaType == .video
    }

    /// The pick occupying the current page — not necessarily what is on screen,
    /// since the filmstrip can substitute another frame of the same moment.
    private var currentPick: PHAsset? { assets[safe: selection] }

    /// Every frame of the current moment.
    private var currentStackMembers: [PHAsset] {
        guard let id = currentPick?.localIdentifier else { return [] }
        return stacks[id] ?? []
    }

    private var currentStackCount: Int { currentStackMembers.count }

    /// Which frame of the moment is actually being shown, 1-based.
    private var currentFrameOrdinal: Int {
        guard let shown = currentAsset else { return 1 }
        let i = currentStackMembers.firstIndex { $0.localIdentifier == shown.localIdentifier }
        return (i ?? 0) + 1
    }

    /// The photo a given page should display: the substituted frame if the
    /// filmstrip picked one, otherwise the moment's pick.
    private func displayed(_ pick: PHAsset) -> PHAsset {
        frameOverride[pick.localIdentifier] ?? pick
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
                .background(ZoomDismissGate(blocked: isZoomed))

            TabView(selection: $selection) {
                ForEach(Array(assets.enumerated()), id: \.element.localIdentifier) { index, asset in
                    pagerPage(index: index, asset: asset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: currentAssetIsVideo ? .never : .automatic))
            .indexViewStyle(.page(backgroundDisplayMode: .always))
            .offset(y: dragOffset)
            .opacity(opacity)
            .onChange(of: selection) {
                isZoomed = false
                if showingStrip {
                    withAnimation(.easeOut(duration: 0.2)) { showingStrip = false }
                }
                pruneImageCache()
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 20)
                    .onChanged { value in
                        // While a photo is zoomed in, the child owns all panning —
                        // stand down so dragging the photo doesn't trigger dismiss.
                        guard !isZoomed else { return }
                        // Only respond to primarily vertical downward drags
                        let verticalAmount = value.translation.height
                        let horizontalAmount = abs(value.translation.width)

                        // If it's more horizontal than vertical, let TabView handle it
                        guard verticalAmount > horizontalAmount else { return }
                        guard verticalAmount > 0 else { return }

                        dragOffset = verticalAmount
                        opacity = max(0.5, 1.0 - (verticalAmount / 500))
                    }
                    .onEnded { value in
                        guard !isZoomed else { return }
                        let verticalAmount = value.translation.height
                        let horizontalAmount = abs(value.translation.width)

                        // Only dismiss if it was a vertical drag
                        guard verticalAmount > horizontalAmount else {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                dragOffset = 0
                                opacity = 1.0
                            }
                            return
                        }
                        
                        let shouldDismiss = verticalAmount > 120 || value.velocity.height > 800
                        if shouldDismiss {
                            withAnimation(.easeOut(duration: 0.2)) {
                                dragOffset = 500
                                opacity = 0
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                if let onDismiss {
                                    onDismiss()
                                } else {
                                    dismiss()
                                }
                            }
                        } else {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                dragOffset = 0
                                opacity = 1.0
                            }
                        }
                    }
            )
            
            if showingStrip, currentStackCount > 1 {
                momentStrip
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(2)
            }

            if isPreparingShare, currentAssetIsVideo {
                // Late in, quick out: a video already on the phone is ready
                // before this would have finished appearing.
                sharePreparingPill
                    .transition(.asymmetric(
                        insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.3)),
                        removal: .opacity.animation(.easeOut(duration: 0.2))))
                    .zIndex(3)
            }

            // Year badge overlay
            VStack {
                if let date = assets[safe: selection]?.creationDate {
                    VStack(alignment: .trailing, spacing: 6) {
                        HStack {
                            Spacer()
                            Text(yearsAgoText(from: date))
                                .font(.subheadline)
                                .fontWeight(.semibold)
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
                                .shadow(color: .black.opacity(0.25), radius: 1)
                        }
                        // Becca: "I'd want an indicator when I open a duped photo
                        // that it's duped." Without this, a photo standing in for
                        // six others looks exactly like one that stands alone.
                        if currentStackCount > 1 {
                            Button {
                                Haptics.tap(.light)
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                    showingStrip.toggle()
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "square.stack.3d.up.fill")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text("\(currentFrameOrdinal) of \(currentStackCount) like this")
                                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    Image(systemName: showingStrip ? "chevron.down" : "chevron.up")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(.black.opacity(0.4)))
                                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
                                .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                            }
                            .buttonStyle(.plain)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .padding(.trailing)
                    .padding(.top, 60)
                    .animation(.easeOut(duration: 0.25), value: currentStackCount)
                }
                Spacer()
            }
            .opacity(dragOffset > 20 ? 0 : 1)
            .animation(.easeInOut(duration: 0.2), value: dragOffset)
        }
        .navigationBarBackButtonHidden(false)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                // Empty - just to maintain spacing
                Text("")
            }
            
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(action: toggleFavorite) {
                    Image(systemName: isFavorite ? "heart.fill" : "heart")
                        .fontWeight(.semibold)
                        .foregroundStyle(isFavorite ? AnyShapeStyle(Theme.pink) : AnyShapeStyle(.primary))
                        .symbolEffect(.bounce, value: isFavorite)
                        .contentTransition(.symbolEffect(.replace))
                }
                .disabled(currentAsset == nil)
                .opacity(dragOffset > 20 ? 0 : 1)
                .accessibilityLabel(isFavorite ? "Unfavorite" : "Favorite")

                // Share button
                Button(action: prepareShare) {
                    Image(systemName: "square.and.arrow.up")
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                }
                .disabled(currentImage == nil || isPreparingShare)
                .opacity(dragOffset > 20 ? 0 : 1)
                .overlay {
                    if isPreparingShare {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
        }
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        .task(id: currentAsset?.localIdentifier) {
            guard let id = currentAsset?.localIdentifier else { return }
            isFavorite = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
                .firstObject?.isFavorite ?? false
        }
        .onAppear {
            if let i = assets.firstIndex(where: { $0.localIdentifier == startAsset.localIdentifier }) {
                selection = i
            }
        }
        .sheet(item: $shareItem) { item in
            ActivityView(activityItems: [item.content])
        }
        .alert("Couldn't share this video", isPresented: $showingShareError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("If it's stored in iCloud, check your connection and try again.")
        }
        // The share was for the photo that was on screen when it was asked for.
        .onChange(of: currentAsset?.localIdentifier) { cancelShare() }
        .onDisappear { cancelShare() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // Dismiss share sheet when returning from Instagram
            if shareItem != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    shareItem = nil
                }
            }
        }
    }
    
    /// Get the photo or video ready, then open the share sheet. In that order:
    /// a sheet opened first is a blank white card until there's something in it.
    private func prepareShare() {
        guard shareTask == nil, let asset = currentAsset else { return }
        let image = currentImage
        shareProgress = nil

        shareTask = Task {
            var content: Any?
            if asset.mediaType == .video {
                do {
                    content = try await VideoShare.file(for: asset) { progress in
                        Task { @MainActor in shareProgress = progress }
                    }
                } catch {
                    // A cancelled share has already been cleaned up.
                    guard !Task.isCancelled else { return }
                    showingShareError = true
                }
            } else if let image {
                // Photos: render the branded story frame on demand —
                // eagerly rendering one per swiped page burned CPU
                // and memory for shares that never happened.
                content = shareWithFrame
                    ? await Task.detached(priority: .userInitiated) {
                        createStoryImage(from: image, asset: asset) ?? image
                    }.value
                    : image
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { shareTask = nil }
            if let content { shareItem = ShareItem(content: content) }
        }
    }

    private func cancelShare() {
        shareTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) { shareTask = nil }
    }

    /// Says why nothing has opened yet, and offers a way out of a long download.
    private var sharePreparingPill: some View {
        VStack {
            Spacer()
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text(shareProgress.map { "Getting video from iCloud… \(Int($0 * 100))%" } ?? "Preparing video…")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Button(action: cancelShare) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel sharing")
            }
            .foregroundStyle(.white)
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .background(Capsule().fill(.black.opacity(0.65)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            // Clear of the video player's own controls.
            .padding(.bottom, 90)
        }
    }

    /// One page of the pager, factored out to keep the type-checker happy.
    private func pagerPage(index: Int, asset: PHAsset) -> some View {
        let shown = displayed(asset)
        return PagedPhotoView(
            asset: shown,
            // Full-res bitmaps are ~20MB each; only the current page and its
            // neighbors keep theirs in memory.
            isNearSelection: abs(index - selection) <= 2,
            isCurrent: index == selection,
            prefersSharp: frameOverride[asset.localIdentifier] != nil,
            onImageReady: { img in
                loadedImages[shown.localIdentifier] = img
            },
            dragOffset: dragOffset,
            onZoomChanged: { isZoomed = $0 }
        )
        .tag(index)
    }

    /// The frames of the current moment, as a strip along the bottom. Tapping
    /// one substitutes it into the page in place, so a swipe still means "next
    /// moment" and the reading position never moves.
    private var momentStrip: some View {
        VStack {
            Spacer()
            VStack(spacing: 8) {
                Text("EVERY SHOT OF THIS MOMENT")
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .kerning(1.4)
                    .foregroundStyle(.white.opacity(0.7))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(currentStackMembers, id: \.localIdentifier) { member in
                            let isShown = currentAsset?.localIdentifier == member.localIdentifier
                            AssetThumbnailView(
                                asset: member,
                                targetSize: CGSize(width: 150, height: 150)
                            )
                            .frame(width: 62, height: 62)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(isShown ? .white : .white.opacity(0.22),
                                                  lineWidth: isShown ? 2.5 : 1)
                            }
                            .overlay(alignment: .topTrailing) {
                                // Mark the one the app would have chosen, so the
                                // pick is legible rather than mysterious.
                                if member.localIdentifier == currentPick?.localIdentifier {
                                    Image(systemName: "star.fill")
                                        .font(.system(size: 8))
                                        .foregroundStyle(.white)
                                        .padding(3)
                                        .background(Circle().fill(Theme.pink))
                                        .offset(x: 4, y: -4)
                                }
                            }
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .onTapGesture {
                                guard let pick = currentPick else { return }
                                Haptics.tap(.light)
                                withAnimation(.easeOut(duration: 0.2)) {
                                    if member.localIdentifier == pick.localIdentifier {
                                        frameOverride.removeValue(forKey: pick.localIdentifier)
                                    } else {
                                        frameOverride[pick.localIdentifier] = member
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .frame(height: 70)
            }
            .padding(.top, 10)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity)
            // The material bleeds to the screen edge; the thumbnails must not.
            // ignoresSafeArea on the whole strip ran them under the home
            // indicator and clipped them.
            .background {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea(edges: .bottom)
            }
        }
    }

    /// Heart it in Photos itself — so it shows up in the Favorites album, on
    /// every device, and from then on this frame wins whenever Latent has to
    /// choose one photo to stand for its moment or its year.
    private func toggleFavorite() {
        guard let asset = currentAsset else { return }
        let newValue = !isFavorite
        isFavorite = newValue   // optimistic; reverted if Photos refuses
        Haptics.tap(newValue ? .medium : .light)
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest(for: asset).isFavorite = newValue
        }) { success, _ in
            if !success {
                DispatchQueue.main.async { isFavorite = !newValue }
            }
        }
    }

    /// Drop cached full-res images for pages far from the current one.
    private func pruneImageCache() {
        let keep = Set(((selection - 2)...(selection + 2)).compactMap {
            assets[safe: $0].map { displayed($0).localIdentifier }
        })
        loadedImages = loadedImages.filter { keep.contains($0.key) }
    }

    nonisolated private func createStoryImage(from image: UIImage, asset: PHAsset) -> UIImage? {
        makeStoryImage(from: image, asset: asset, canvasSize: CGSize(width: 1080, height: 1920))
    }

    private func yearsAgoText(from date: Date?) -> String {
        guard let date else { return "" }
        
        // Calculate actual years elapsed, not just calendar year difference
        let calendar = Calendar.current
        let now = Date()
        
        // Get the year components
        let dateYear = calendar.component(.year, from: date)
        let nowYear = calendar.component(.year, from: now)
        
        // Calculate if we've passed the anniversary this year
        let dateMonthDay = calendar.dateComponents([.month, .day], from: date)
        let nowMonthDay = calendar.dateComponents([.month, .day], from: now)
        
        var yearsAgo = nowYear - dateYear
        
        // If we haven't reached the anniversary yet this year, subtract 1
        if let dateMonth = dateMonthDay.month, let dateDay = dateMonthDay.day,
           let nowMonth = nowMonthDay.month, let nowDay = nowMonthDay.day {
            if nowMonth < dateMonth || (nowMonth == dateMonth && nowDay < dateDay) {
                yearsAgo -= 1
            }
        }
        
        let dateStr = Fmt.mediumDate.string(from: date)
        
        if yearsAgo <= 0 {
            return dateStr
        } else if yearsAgo == 1 {
            return "\(dateStr) • 1 year ago"
        } else {
            return "\(dateStr) • \(yearsAgo) years ago"
        }
    }
    
    private func shareCaption(from date: Date?) -> String {
        guard let date else { return "A memory from Latent" }
        let years = Calendar.current.dateComponents([.year], from: date, to: Date()).year ?? 0
        if years <= 0 {
            return "Today"
        } else if years == 1 {
            return "1 year ago today"
        } else {
            return "\(years) years ago today"
        }
    }
}

/// What decides whether a page should be fetching its Live Photo.
private struct LiveLoadKey: Equatable {
    let asset: String
    let isCurrent: Bool
    let isSharp: Bool
    let isWanted: Bool
}

private struct PagedPhotoView: View {
    let asset: PHAsset
    var isNearSelection: Bool = true
    /// The page actually on screen — the only one allowed to move.
    var isCurrent: Bool = false
    /// True when this page is showing a frame the reader deliberately chose from
    /// the moment strip. Arriving at a photo by tapping its thumbnail is a
    /// different promise than swiping past one, and wants a sharp result rather
    /// than a fast one.
    var prefersSharp: Bool = false
    let onImageReady: (UIImage?) -> Void
    let dragOffset: CGFloat
    var onZoomChanged: (Bool) -> Void = { _ in }

    @State private var image: UIImage?
    /// Pre-blurred, postage-stamp copy of `image` — see `ambientBackdrop`.
    @State private var backdrop: UIImage?
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var player: AVPlayer?
    @State private var isPlaying = false
    /// Which asset the currently-held bitmap belongs to.
    @State private var shownIdentifier: String?
    @State private var livePhoto: PHLivePhoto?
    /// Which asset `livePhoto` was loaded for. The page view outlives the
    /// asset it shows — choosing another frame from the moment strip swaps
    /// `asset` in place — so the motion has to be keyed, or the strip's pick
    /// plays the original frame's Live Photo.
    @State private var livePhotoID: String?
    @State private var isPlayingLive = false
    /// The asset whose Live Photo was asked for before it had loaded. It
    /// plays as soon as it lands.
    @State private var wantsLive: String?
    /// Which asset's full-quality bitmap has landed.
    @State private var sharpID: String?
    /// The soft first rendition, fading out over the sharp one.
    @State private var outgoing: UIImage?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if asset.mediaType == .video {
                    // VIDEO VIEW
                    if let player {
                        VideoPlayer(player: player)
                            .onAppear {
                                // Load thumbnail for sharing
                                onImageReady(image)
                            }
                    } else if let image {
                        // Show thumbnail while video loads
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                        
                        // Big play button
                        Button {
                            loadAndPlayVideo()
                        } label: {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 80))
                                .foregroundStyle(.white.opacity(0.9))
                                .shadow(color: .black.opacity(0.5), radius: 10)
                        }
                    } else {
                        ProgressView("Loading…")
                            .foregroundStyle(.white)
                    }
                } else {
                    // PHOTO VIEW with zoom and pan support
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            // Before the zoom, so the motion scales with the
                            // still. Laid on top of it afterwards, the player
                            // stayed at 1x while the pinch zoomed the photo
                            // behind it — it looked like the pinch was zooming
                            // the backdrop, until playback ended.
                            .overlay {
                                if let outgoing {
                                    Image(uiImage: outgoing)
                                        .resizable()
                                        .scaledToFit()
                                        .allowsHitTesting(false)
                                        .transition(.opacity)
                                }
                                if let livePhoto, isPlayingLive {
                                    LivePhotoPlayer(livePhoto: livePhoto) {
                                        withAnimation(.easeOut(duration: 0.25)) { isPlayingLive = false }
                                    }
                                    .allowsHitTesting(false)
                                    .transition(.opacity)
                                }
                            }
                            .scaleEffect(scale)
                            .offset(offset)
                            // Pan takes priority over the TabView's paging swipe, but
                            // only while zoomed in (otherwise paging works normally).
                            .highPriorityGesture(
                                DragGesture()
                                    .onChanged { value in
                                        guard dragOffset == 0 else { return }
                                        let newOffset = CGSize(
                                            width: lastOffset.width + value.translation.width,
                                            height: lastOffset.height + value.translation.height
                                        )
                                        offset = constrainOffset(newOffset, scale: scale, geo: geo)
                                    }
                                    .onEnded { _ in lastOffset = offset },
                                including: scale > 1.0 ? .all : .none
                            )
                            .gesture(
                                MagnifyGesture()
                                    .onChanged { value in
                                        guard dragOffset == 0 else { return }
                                        // A pinch is a request to look closer
                                        // at the still; stop the motion.
                                        if isPlayingLive { isPlayingLive = false }
                                        wantsLive = nil
                                        let newScale = lastScale * value.magnification
                                        scale = min(max(newScale, 1.0), 4.0)
                                        // Keep the pan inside bounds as we zoom out.
                                        offset = constrainOffset(offset, scale: scale, geo: geo)
                                    }
                                    .onEnded { _ in
                                        if scale <= 1.0 {
                                            withAnimation(.spring(response: 0.3)) {
                                                scale = 1.0; lastScale = 1.0; offset = .zero; lastOffset = .zero
                                            }
                                        } else {
                                            lastScale = scale
                                            lastOffset = offset
                                        }
                                        reportZoom()
                                    }
                            )
                            .onTapGesture(count: 2) { location in
                                guard dragOffset == 0 else { return }
                                isPlayingLive = false
                                wantsLive = nil
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                                    if scale > 1.0 {
                                        scale = 1.0; lastScale = 1.0; offset = .zero; lastOffset = .zero
                                    } else {
                                        let targetScale: CGFloat = 2.5
                                        scale = targetScale; lastScale = targetScale
                                        // Center the tapped point, then clamp to valid bounds.
                                        let tapPoint = CGPoint(
                                            x: location.x - geo.size.width / 2,
                                            y: location.y - geo.size.height / 2
                                        )
                                        let raw = CGSize(width: -tapPoint.x * (targetScale - 1),
                                                         height: -tapPoint.y * (targetScale - 1))
                                        offset = constrainOffset(raw, scale: targetScale, geo: geo)
                                        lastOffset = offset
                                    }
                                }
                                reportZoom()
                            }
                            // Press and hold, as in Photos. Simultaneous, and only
                            // switched on for Live Photos: an exclusive long press
                            // on every photo made the double-tap and the swipe
                            // wait to find out whether a hold was coming.
                            .simultaneousGesture(
                                LongPressGesture(minimumDuration: 0.3, maximumDistance: 12)
                                    .onEnded { _ in playLive() },
                                including: asset.isLivePhoto ? .all : .none
                            )
                            .onChange(of: dragOffset) {
                                if dragOffset > 0 && scale != 1.0 {
                                    withAnimation(.spring(response: 0.2)) {
                                        scale = 1.0; lastScale = 1.0; offset = .zero; lastOffset = .zero
                                    }
                                    reportZoom()
                                }
                            }
                    } else {
                        ProgressView("Loading…")
                            .foregroundStyle(.white)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background(ambientBackdrop)
            .overlay(alignment: .topLeading) {
                if asset.isLivePhoto, isCurrent, scale == 1, dragOffset == 0 {
                    Button { playLive() } label: {
                        LiveBadge(isPlaying: isPlayingLive || wantsLive == asset.localIdentifier)
                    }
                    .buttonStyle(.plain)
                    .padding(.leading)
                    .padding(.top, 60)
                    .transition(.opacity)
                    .accessibilityLabel("Play Live Photo")
                }
            }
        }
        // Live Photos play when asked — a hold, or the LIVE badge — and never
        // by themselves: motion on every tap got in the way of looking. The
        // motion is fetched quietly once the still is sharp and the reader has
        // settled on it, so it neither competes with the photo nor downloads
        // for every page swiped past. Asking sooner fetches it at once.
        .task(id: LiveLoadKey(asset: asset.localIdentifier, isCurrent: isCurrent,
                              isSharp: sharpID == asset.localIdentifier,
                              isWanted: wantsLive == asset.localIdentifier)) {
            let id = asset.localIdentifier
            if livePhotoID != id {
                isPlayingLive = false
                livePhoto = nil
                livePhotoID = nil
            }
            guard isCurrent, asset.isLivePhoto else {
                isPlayingLive = false
                wantsLive = nil
                return
            }
            if livePhoto == nil {
                if wantsLive != id {
                    guard sharpID == id else { return }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !Task.isCancelled else { return }
                }
                let loaded = await LivePhotoLoader.load(asset, targetSize: CGSize(width: 2000, height: 2000))
                // The frame may have changed again while this loaded.
                guard !Task.isCancelled, asset.localIdentifier == id else { return }
                guard let loaded else {
                    wantsLive = nil
                    return
                }
                livePhoto = loaded
                livePhotoID = id
            }
            if wantsLive == id {
                wantsLive = nil
                playLive()
            }
        }
        // Keyed on the asset as well as proximity: the filmstrip can swap which
        // frame a page shows without the page moving, and an id of proximity
        // alone would leave the previous photo on screen forever.
        .task(id: "\(asset.localIdentifier)|\(isNearSelection)") {
            guard isNearSelection else {
                // TabView keeps far pages alive — don't let them each pin a
                // full-resolution bitmap.
                image = nil
                backdrop = nil
                outgoing = nil
                sharpID = nil
                shownIdentifier = nil
                return
            }
            if shownIdentifier != asset.localIdentifier {
                // On a deliberate pick, hold the previous frame on screen until
                // the new one is ready: swapping to a spinner and back is worse
                // than a beat of the old photo, and both beat showing a blur.
                if !prefersSharp {
                    image = nil
                    backdrop = nil
                }
                outgoing = nil
                shownIdentifier = asset.localIdentifier
                await loadFull()
            } else if image == nil {
                await loadFull()
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            onZoomChanged(false)
        }
    }
    
    // Ambient backdrop: a heavily blurred, darkened copy of the current photo
    // instead of a flat black void — the Apple Music / Photos full-screen feel.
    //
    // This used to be `.blur(radius: 60)` over a full-bleed copy of the
    // full-resolution photo, which makes Core Animation run a 60pt Gaussian
    // across the entire screen layer — ~3.2M pixels on a 17 Pro — at the
    // exact moment the photo lands and the zoom transition is still running.
    // A 60pt blur is indistinguishable from the same blur computed on a 96pt
    // thumbnail and scaled back up, so that is what we do now: the blur runs
    // once, off the main thread, over ~7K pixels.
    @ViewBuilder
    private var ambientBackdrop: some View {
        ZStack {
            Color.black
            if let backdrop {
                Image(uiImage: backdrop)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .overlay(Color.black.opacity(0.45))
            }
        }
        .ignoresSafeArea()
        .animation(.easeOut(duration: 0.4), value: backdrop == nil)
    }

    private func reportZoom() {
        onZoomChanged(scale > 1.0)
    }

    private func playLive() {
        guard asset.isLivePhoto, scale == 1, dragOffset == 0 else { return }
        guard livePhoto != nil, livePhotoID == asset.localIdentifier else {
            // Still on its way: fetch now, play on arrival.
            wantsLive = asset.localIdentifier
            return
        }
        // Same as video: the moment's sound plays even on silent.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        Haptics.tap(.soft)
        // Remount for every play — PHLivePhotoView starts in makeUIView.
        isPlayingLive = false
        DispatchQueue.main.async {
            withAnimation(.easeIn(duration: 0.12)) { isPlayingLive = true }
        }
    }

    /// The size the (aspect-fit) image actually occupies on screen before scaling.
    private func fittedImageSize(in container: CGSize) -> CGSize {
        guard let image, image.size.width > 0, image.size.height > 0 else { return container }
        let fit = min(container.width / image.size.width, container.height / image.size.height)
        return CGSize(width: image.size.width * fit, height: image.size.height * fit)
    }

    private func constrainOffset(_ offset: CGSize, scale: CGFloat, geo: GeometryProxy) -> CGSize {
        guard scale > 1.0 else { return .zero }
        // Bound to the *actual* scaled photo, not the full screen, so you can't
        // drag the image off into the letterboxed dead-space.
        let fitted = fittedImageSize(in: geo.size)
        let maxOffsetX = max(0, (fitted.width * scale - geo.size.width) / 2)
        let maxOffsetY = max(0, (fitted.height * scale - geo.size.height) / 2)
        return CGSize(
            width: min(max(offset.width, -maxOffsetX), maxOffsetX),
            height: min(max(offset.height, -maxOffsetY), maxOffsetY)
        )
    }

    private func loadAndPlayVideo() {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        
        PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { playerItem, _ in
            DispatchQueue.main.async {
                if let playerItem {
                    // Override the ringer/silent switch so video audio always plays.
                    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                    try? AVAudioSession.sharedInstance().setActive(true)

                    self.player = AVPlayer(playerItem: playerItem)
                    self.player?.play()
                    self.isPlaying = true
                }
            }
        }
    }

    private func loadFull() async {
        let opts = PHImageRequestOptions()
        // `.highQualityFormat` fires exactly once — at the *end* of a
        // full-resolution decode — so tapping a photo used to mean staring at
        // a spinner on black until the whole thing was ready.
        // `.opportunistic` hands back PhotoKit's already-on-disk small
        // rendition first (typically within a frame), then upgrades in place.
        opts.deliveryMode = prefersSharp ? .highQualityFormat : .opportunistic
        // `.none` meant "give me whatever rendition exists", which for a
        // modern 48MP capture is the untouched original — ~190MB of RGBA
        // once decoded, and up to five pages are alive at a time.
        opts.resizeMode = prefersSharp ? .exact : .fast
        opts.isNetworkAccessAllowed = true

        let target = CGSize(width: 2500, height: 2500)
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: target,
            contentMode: .aspectFit,
            options: opts
        ) { img, info in
            guard let img else { return }
            let isPlaceholder = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            DispatchQueue.main.async {
                // A request in flight when the frame changed must not paint over
                // the frame that replaced it.
                guard self.shownIdentifier == asset.localIdentifier else { return }
                // Soft to sharp as a short dissolve rather than a snap. Only
                // between renditions of one photo: a frame chosen from the
                // strip replaces a different picture.
                if !isPlaceholder, !prefersSharp, let soft = self.image,
                   self.sharpID != asset.localIdentifier {
                    self.outgoing = soft
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.2)) { self.outgoing = nil }
                    }
                }
                self.image = img
                if !isPlaceholder {
                    self.sharpID = asset.localIdentifier
                    // The share sheet renders from this bitmap — only ever
                    // publish the real one, never the placeholder.
                    self.onImageReady(img)
                }
                self.makeBackdrop(from: img, placeholder: isPlaceholder)
            }
        }
    }

    /// Build the blurred backdrop once, off the main thread, at 96pt on the
    /// long edge. See `ambientBackdrop` for why.
    private func makeBackdrop(from img: UIImage, placeholder: Bool) {
        guard backdrop == nil || !placeholder else { return }
        Task.detached(priority: .userInitiated) {
            let small = Self.blurredMiniature(of: img)
            await MainActor.run { self.backdrop = small }
        }
    }

    nonisolated private static func blurredMiniature(of image: UIImage) -> UIImage? {
        let longEdge: CGFloat = 96
        let w = image.size.width, h = image.size.height
        guard w > 0, h > 0 else { return nil }
        let k = longEdge / max(w, h)
        let size = CGSize(width: max(1, (w * k).rounded()), height: max(1, (h * k).rounded()))

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let tiny = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }

        guard let ci = CIImage(image: tiny) else { return tiny }
        // Radius 5 at 96px reads as ~radius 60 once it is scaled up to fill
        // the screen, which is what the old full-size blur used.
        let blurred = ci.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 5])
            .cropped(to: ci.extent)
        guard let cg = sharedCIContext.createCGImage(blurred, from: blurred.extent) else { return tiny }
        return UIImage(cgImage: cg)
    }

}

final class MemoriesViewModel: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    enum State: Equatable {
        case needsPermission
        case denied
        case loading
        case empty
        case loaded([PHAsset])
        case error(String)

        static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.needsPermission, .needsPermission),
                 (.denied, .denied),
                 (.loading, .loading),
                 (.empty, .empty):
                return true
            case (.loaded(let a), .loaded(let b)):
                // This runs on every `onChange(of: model.state)` evaluation.
                // Mapping to `[String]` allocated two arrays and touched
                // PhotoKit once per asset every single time; `elementsEqual`
                // short-circuits on the first mismatch and allocates nothing.
                guard a.count == b.count else { return false }
                return a.elementsEqual(b) {
                    $0 === $1 || $0.localIdentifier == $1.localIdentifier
                }
            case (.error(let a), .error(let b)):
                return a == b
            default:
                return false
            }
        }
    }

    @Published var state: State = .loading

    /// When a day is empty: a handful of photos from the days either side of
    /// it in past years. Offered as somewhere to go, never mixed into the
    /// day itself — "on this day" stays honest.
    @Published var nearby: [PHAsset] = []

    /// The day currently loaded, so a library change can reload the right one.
    private var currentDate = Date()
    /// What the published day looked like, so a reload that changes nothing
    /// publishes nothing. See `reloadQuietly`.
    private var lastSignature: [String] = []
    /// Bumped by every load. Loads run off the main thread and can overlap —
    /// resuming on a new day starts one for the stale date and another for
    /// today — so only the newest is allowed to publish.
    private var generation = 0

    /// Everything about a day the screen can show: which assets, in what
    /// order, and their hearts. Not `modificationDate` — Photos bumps it for
    /// its own bookkeeping (analysis, sync) on photos nobody touched.
    nonisolated static func signature(of assets: [PHAsset]) -> [String] {
        assets.map { "\($0.localIdentifier)|\($0.isFavorite)" }
    }

    /// The fetch behind the day on screen. A library change that doesn't
    /// touch it — which, mid-sync, is nearly all of them — is dropped before
    /// it costs a refetch.
    private nonisolated let watched = OSAllocatedUnfairLock<PHFetchResult<PHAsset>?>(uncheckedState: nil)
    private var observing = false
    private var changeReload: Task<Void, Never>?

    func start() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        handle(status)
    }

    /// Photos changed underneath us — a delete or a heart in Photos.app, an
    /// iCloud download, or our own favourite toggle. Debounced: a sync can
    /// deliver dozens of these in a second.
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        if let fetch = watched.withLockUnchecked({ $0 }),
           changeInstance.changeDetails(for: fetch) == nil { return }
        Task { @MainActor in
            self.changeReload?.cancel()
            self.changeReload = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled else { return }
                await self.reloadQuietly(for: self.currentDate)
            }
        }
    }

    func requestPermission() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
            DispatchQueue.main.async {
                self?.handle(status)
            }
        }
    }

    func reload() {
        guard state != .loading else { return }
        start()
    }

    private func handle(_ status: PHAuthorizationStatus) {
        switch status {
        case .authorized, .limited:
            if !observing {
                observing = true
                PHPhotoLibrary.shared().register(self)
            }
            loadOnThisDay()
        case .notDetermined:
            state = .needsPermission
        case .denied, .restricted:
            state = .denied
        @unknown default:
            state = .error("Unknown authorization status.")
        }
    }

    private func loadOnThisDay() {
        loadMemoriesFor(date: DebugOverrides.forcedToday ?? Date())
    }
    
    /// Wall-clock of the last load kick-off — powers the foreground throttle.
    private(set) var lastLoadAt: Date?

    /// Foreground refresh. A full reload blows the UI away, so rapid app
    /// switching shouldn't trigger one: only reload when the calendar day
    /// has rolled (the reason this hook exists) or the data has gone stale.
    func refreshIfNeeded(for date: Date, maxAge: TimeInterval = 15 * 60) {
        guard let last = lastLoadAt else {
            loadMemoriesFor(date: date)
            return
        }
        let dayRolled = !Calendar.current.isDate(last, inSameDayAs: Date())
        guard dayRolled || Date().timeIntervalSince(last) > maxAge else { return }
        // Day rollover deserves the full branded moment (and a new reveal);
        // a mere staleness pass shouldn't blow the UI away.
        loadMemoriesFor(date: date, quietly: !dayRolled)
    }

    /// quietly: update data in place without flashing the branded loading
    /// screen — for deletes, pull-to-refresh, and stale-data refreshes.
    func loadMemoriesFor(date: Date, quietly: Bool = false) {
        lastLoadAt = Date()
        currentDate = date
        generation += 1
        let ticket = generation
        if !quietly { state = .loading }
        Task.detached(priority: .userInitiated) { [weak self] in
            let (fetch, assets) = Self.fetchWatched(for: date)
            let nearby = assets.isEmpty ? Self.fetchNearby(for: date) : []
            let signature = Self.signature(of: assets)
            await MainActor.run { [weak self] in
                guard let self, ticket == self.generation else { return }
                self.watched.withLockUnchecked { $0 = fetch }
                self.lastSignature = signature
                self.nearby = nearby
                self.state = assets.isEmpty ? .empty : .loaded(assets)
            }
        }
    }

    /// Async twin of the quiet reload, for `.refreshable`.
    @MainActor
    func reloadQuietly(for date: Date) async {
        lastLoadAt = Date()
        currentDate = date
        generation += 1
        let ticket = generation
        let (fetch, assets, nearby, signature) = await Task.detached(priority: .userInitiated) {
            let (fetch, assets) = Self.fetchWatched(for: date)
            return (fetch, assets, assets.isEmpty ? Self.fetchNearby(for: date) : [], Self.signature(of: assets))
        }.value
        guard ticket == generation else { return }
        watched.withLockUnchecked { $0 = fetch }
        // Photos reports changes almost continuously while iCloud syncs — and
        // the app's own iCloud downloads (scoring, the widget) cause more.
        // Publishing each one redrew the whole grid every half second, which
        // is what made taps feel unresponsive. Only publish a real change.
        guard signature != lastSignature || state == .loading else { return }
        lastSignature = signature
        self.nearby = nearby
        state = assets.isEmpty ? .empty : .loaded(assets)
    }

    /// Keep the widget's next few days current. Only ever about *today* —
    /// this used to run for whatever day was on screen, so jumping to March 3
    /// in the date picker told the widget March 3 was today.
    nonisolated static func refreshWidget(todayCount: Int) {
        Task.detached(priority: .utility) {
            await WidgetForecaster.refresh(todayCount: todayCount)
        }
    }

    /// Up to `limit` photos from within three days of `date` in past years,
    /// at most one per day, favourites first. Metadata only — this runs on
    /// the empty-day path and must be instant.
    nonisolated static func fetchNearby(for date: Date, limit: Int = 6) -> [PHAsset] {
        let calendar = Calendar.current
        var byDay: [String: [PHAsset]] = [:]
        var order: [String] = []
        for offset in [-1, 1, -2, 2, -3, 3] {
            guard let near = calendar.date(byAdding: .day, value: offset, to: date) else { continue }
            for asset in fetchMemories(for: near) where asset.mediaType == .image
                && !asset.mediaSubtypes.contains(.photoScreenshot) {
                guard let created = asset.creationDate else { continue }
                let key = DayLink.dayFormatter.string(from: created)
                if byDay[key] == nil { order.append(key) }
                byDay[key, default: []].append(asset)
            }
        }
        // One photo per day, so six suggestions are six places to go.
        let picks = order.compactMap { key -> PHAsset? in
            guard let day = byDay[key] else { return nil }
            return day.first(where: \.isFavorite) ?? day[day.count / 2]
        }
        return Array(picks.sorted { $0.isFavorite && !$1.isFavorite }.prefix(limit))
    }

    /// Year of the oldest photo or video in the library.
    ///
    /// "On this day" is expressed to PhotoKit as one date-range predicate per
    /// candidate year, OR'd together. Starting at 1970 means handing the
    /// Photos database ~56 ranges to compile and evaluate on every load, the
    /// large majority of which cannot possibly match — a library that starts
    /// in 2012 only needs 14. Resolved with a single indexed `fetchLimit: 1`
    /// query, and re-resolved once a day so an import of old scans is picked
    /// up by the next day-rollover reload.
    nonisolated static func earliestLibraryYear(fallback: Int) -> Int {
        let ud = UserDefaults.standard
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        if let stamped = ud.object(forKey: "libraryEarliestYearDay") as? Date,
           calendar.isDate(stamped, inSameDayAs: today),
           let cached = ud.object(forKey: "libraryEarliestYear") as? Int,
           cached > 0 {
            return cached
        }

        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        opts.fetchLimit = 1
        opts.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                     PHAssetMediaType.image.rawValue,
                                     PHAssetMediaType.video.rawValue)
        guard let oldest = PHAsset.fetchAssets(with: opts).firstObject,
              let created = oldest.creationDate else { return fallback }

        // A year of slack absorbs assets whose creationDate is off by a
        // timezone at the boundary.
        let year = max(fallback, calendar.component(.year, from: created) - 1)
        ud.set(year, forKey: "libraryEarliestYear")
        ud.set(today, forKey: "libraryEarliestYearDay")
        return year
    }

    /// `fetchMemories`, remembering the fetch so changes can be checked
    /// against it.
    private nonisolated static func fetchWatched(for date: Date) -> (PHFetchResult<PHAsset>?, [PHAsset]) {
        let results = fetchResult(for: date)
        guard let results, results.count > 0 else { return (results, []) }
        return (results, results.objects(at: IndexSet(integersIn: 0..<results.count)))
    }

    nonisolated static func fetchMemories(for date: Date) -> [PHAsset] {
        guard let results = fetchResult(for: date), results.count > 0 else { return [] }
        // One batched trip across the PhotoKit boundary instead of `count`
        // individual `object(at:)` calls.
        return results.objects(at: IndexSet(integersIn: 0..<results.count))
    }

    nonisolated static func fetchResult(for date: Date) -> PHFetchResult<PHAsset>? {
        let calendar = Calendar.current
        let day = calendar.component(.day, from: date)
        let month = calendar.component(.month, from: date)
        let selectedYear = calendar.component(.year, from: date)
        let firstYear = min(earliestLibraryYear(fallback: 1970), selectedYear)

        var datePredicates: [NSPredicate] = []
        datePredicates.reserveCapacity(max(0, selectedYear - firstYear))
        for year in firstYear..<selectedYear {
            var comps = DateComponents()
            comps.year = year; comps.month = month; comps.day = day
            comps.hour = 0; comps.minute = 0; comps.second = 0
            guard let start = calendar.date(from: comps),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { continue }
            datePredicates.append(
                NSPredicate(format: "creationDate >= %@ AND creationDate < %@", start as NSDate, end as NSDate)
            )
        }
        guard !datePredicates.isEmpty else { return nil }

        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "mediaType == %d OR mediaType == %d",
                        PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue),
            NSCompoundPredicate(orPredicateWithSubpredicates: datePredicates)
        ])

        return PHAsset.fetchAssets(with: opts)
    }
}

private struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]
    let applicationActivities: [UIActivity]? = nil
    let excludedActivityTypes: [UIActivity.ActivityType]? = nil
    @Environment(\.presentationMode) private var presentationMode

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: activityItems,
            applicationActivities: applicationActivities
        )
        controller.excludedActivityTypes = excludedActivityTypes
        controller.completionWithItemsHandler = { activityType, completed, returnedItems, error in
            // Always dismiss the sheet, regardless of outcome
            DispatchQueue.main.async {
                presentationMode.wrappedValue.dismiss()
            }
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Notification Manager
class NotificationManager: ObservableObject {
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "notificationsEnabled")
            if isEnabled {
                requestPermission()
            } else {
                cancelNotifications()
            }
        }
    }
    
    @Published var notificationTime: Date {
        didSet {
            UserDefaults.standard.set(notificationTime, forKey: "notificationTime")
            if isEnabled {
                scheduleNotificationCheck()
            }
        }
    }
    
    @Published var minimumPhotos: Int {
        didSet {
            UserDefaults.standard.set(minimumPhotos, forKey: "minimumPhotos")
            if isEnabled {
                scheduleNotificationCheck()
            }
        }
    }
    
    init() {
        self.isEnabled = UserDefaults.standard.bool(forKey: "notificationsEnabled")
        
        if let savedTime = UserDefaults.standard.object(forKey: "notificationTime") as? Date {
            self.notificationTime = savedTime
        } else {
            // Default to 9:00 AM
            var components = DateComponents()
            components.hour = 9
            components.minute = 0
            self.notificationTime = Calendar.current.date(from: components) ?? Date()
        }
        
        let savedMinimum = UserDefaults.standard.integer(forKey: "minimumPhotos")
        self.minimumPhotos = savedMinimum > 0 ? savedMinimum : 3
        
        if isEnabled {
            scheduleNotificationCheck()
        }
    }
    
    func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            DispatchQueue.main.async {
                if granted {
                    self.scheduleNotificationCheck()
                } else {
                    self.isEnabled = false
                }
            }
        }
    }

    /// First-launch ask: request the system permission and, if granted,
    /// switch the daily reminder on (its didSet persists and schedules).
    func promptInitialPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                if granted {
                    self.isEnabled = true
                }
            }
        }
    }
    
    func scheduleNotificationCheck() {
        cancelNotifications()
        guard isEnabled else { return }

        let notifHour = Calendar.current.component(.hour, from: notificationTime)
        let notifMinute = Calendar.current.component(.minute, from: notificationTime)
        let minPhotos = minimumPhotos
        let companion = (MascotKind(rawValue: UserDefaults.standard.string(forKey: "selectedMascot") ?? "") ?? .foldy).displayName

        Task.detached(priority: .utility) {
            let calendar = Calendar.current
            let now = Date()
            var requests: [UNNotificationRequest] = []

            for daysAhead in 1...30 {
                guard let targetDate = calendar.date(byAdding: .day, value: daysAhead, to: now) else { continue }
                let month = calendar.component(.month, from: targetDate)
                let day = calendar.component(.day, from: targetDate)
                let year = calendar.component(.year, from: targetDate)

                let assets = MemoriesViewModel.fetchMemories(for: targetDate)
                guard !assets.isEmpty else { continue }
                // Count *moments*, not files. "Notify me when there are at
                // least 3" used to be satisfied by a single burst — one thing
                // that happened, photographed eight times.
                let moments = MomentCurator.approximateMomentCount(of: assets)
                guard moments >= minPhotos else { continue }

                let story = await NotificationManager.story(
                    for: assets, moments: moments, on: targetDate, companion: companion)

                var trigger = DateComponents()
                trigger.year = year; trigger.month = month; trigger.day = day
                trigger.hour = notifHour; trigger.minute = notifMinute

                let content = UNMutableNotificationContent()
                content.title = story.title
                content.body = story.body
                content.sound = .default
                content.userInfo = ["day": DayLink.dayFormatter.string(from: targetDate), "year": story.year]
                content.threadIdentifier = "latent-daily"
                if let attachment = story.attachment { content.attachments = [attachment] }

                let id = "memoriesCheck_\(year)_\(String(format: "%02d", month))_\(String(format: "%02d", day))"
                requests.append(UNNotificationRequest(
                    identifier: id,
                    content: content,
                    trigger: UNCalendarNotificationTrigger(dateMatching: trigger, repeats: false)
                ))
            }

            let center = UNUserNotificationCenter.current()
            for request in requests { center.add(request) { _ in } }
        }
    }

    func cancelNotifications() {
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["dailyMemoriesCheck"])
    }

    struct Story {
        let title: String
        let body: String
        /// The year the notification is about, and the chapter a tap opens.
        let year: Int
        let attachment: UNNotificationAttachment?
    }

    /// What a day's notification says, and which photo it carries. It used to
    /// be one of eight generic lines picked at random — "Your past awaits" —
    /// with nothing that said *which* past.
    ///
    /// Leads with an anniversary when the day has one (five, ten, fifteen
    /// years…), otherwise the oldest year: the further back, the more a
    /// photo from it is worth stopping for.
    nonisolated static func story(for assets: [PHAsset], moments: Int, on date: Date,
                                  companion: String) async -> Story {
        let calendar = Calendar.current
        let thisYear = calendar.component(.year, from: date)
        var byYear: [Int: [PHAsset]] = [:]
        for asset in assets {
            guard let created = asset.creationDate else { continue }
            byYear[calendar.component(.year, from: created), default: []].append(asset)
        }
        let years = byYear.keys.sorted()
        let milestone = years
            .filter { YearsAgo.milestones.contains(thisYear - $0) && thisYear - $0 >= 5 }
            .min()
        let year = milestone ?? years.first ?? thisYear
        let ago = thisYear - year
        let phrase = YearsAgo.phrase(ago, capitalized: true)

        // Stable per day, so rescheduling doesn't reword a notification.
        let seed = calendar.ordinality(of: .day, in: .year, for: date) ?? 0
        let title: String
        if milestone != nil {
            title = "\(phrase) today"
        } else {
            let options = [
                "\(phrase) today",
                "\(Fmt.longDate.string(from: calendar.date(byAdding: .year, value: -ago, to: date) ?? date))",
                "\(companion) found something from \(year)",
            ]
            title = options[seed % options.count]
        }

        let momentsText = moments == 1 ? "1 moment" : "\(moments) moments"
        let body = years.count > 1
            ? "\(momentsText) from this day, across \(years.count) years."
            : "\(momentsText) from this day in \(year)."

        var attachment: UNNotificationAttachment?
        if let pick = await MomentCurator.shared.quickPick(from: byYear[year] ?? assets) {
            attachment = notificationAttachment(for: pick)
        }
        return Story(title: title, body: body, year: year, attachment: attachment)
    }

    /// A thumbnail the system copies into its own store when the request is
    /// added. Local-only: a notification is not worth an iCloud download, and
    /// one without a photo is still a good notification.
    nonisolated private static func notificationAttachment(for asset: PHAsset) -> UNNotificationAttachment? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isSynchronous = true
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = false

        var data: Data?
        PHImageManager.default().requestImage(
            for: asset, targetSize: CGSize(width: 600, height: 600),
            contentMode: .aspectFill, options: options
        ) { image, _ in
            data = image?.jpegData(compressionQuality: 0.8)
        }
        guard let data else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("latent-\(UUID().uuidString).jpg")
        guard (try? data.write(to: url)) != nil else { return nil }
        return try? UNNotificationAttachment(identifier: "photo", url: url, options: nil)
    }
}

// MARK: - Date Picker View
struct DatePickerView: View {
    @Binding var selectedDate: Date
    let onDateSelected: () -> Void
    @Environment(\.dismiss) private var dismiss

    /// The calendar edits a draft; the real date only commits when a day is
    /// tapped. Swiping the sheet away can no longer change the masthead
    /// date without loading its photos.
    @State private var draft: Date

    init(selectedDate: Binding<Date>, onDateSelected: @escaping () -> Void) {
        self._selectedDate = selectedDate
        self.onDateSelected = onDateSelected
        // Seed the draft up front — assigning it in onAppear tripped
        // onChange immediately and self-dismissed the sheet.
        self._draft = State(initialValue: selectedDate.wrappedValue)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                Text("Jump to a date")
                    .font(.latentSerif(24))
                    .padding(.top, 20)

                Text("Tap a day to open it")
                    .font(.latentRounded(13, weight: .medium))
                    .foregroundStyle(.secondary)

                DatePicker(
                    "Select Date",
                    selection: $draft,
                    in: ...Date(),   // the future has no memories yet
                    displayedComponents: [.date]
                )
                .datePickerStyle(.graphical)
                .padding(.horizontal)
                .onChange(of: draft) {
                    // Tap = commit: load immediately, no confirm step.
                    // Same-day taps are a no-op.
                    guard !Calendar.current.isDate(draft, inSameDayAs: selectedDate) else { return }
                    selectedDate = draft
                    onDateSelected()
                }

                Spacer(minLength: 0)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Settings View
struct SettingsView: View {
    @ObservedObject var notificationManager: NotificationManager
    @Environment(\.dismiss) private var dismiss
    @AppStorage("shareWithFrame") private var shareWithFrame: Bool = true
    @AppStorage("bestOfMode") private var bestOf: Bool = false
    @AppStorage(mascotStorageKey) private var mascotRaw = MascotKind.foldy.rawValue
    @AppStorage(hatStorageKey) private var hatRaw = HatKind.none.rawValue

    private var wardrobeFooter: String {
        let day = VisitTracker.dayCount
        let days = day == 1 ? "1 day" : "\(day) days"
        if let next = HatKind.allCases.filter({ !$0.isSeasonal && !$0.isUnlocked })
            .min(by: { $0.unlockDay < $1.unlockDay }) {
            return "You've opened Latent on \(days). Next hat unlocks on day \(next.unlockDay)."
        }
        return "You've opened Latent on \(days). Seasonal hats turn up around the holidays — open Latent while they're out to keep one."
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    MascotPicker(selectedRaw: $mascotRaw)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                } header: {
                    Text("Companion")
                        .frame(maxWidth: .infinity)
                } footer: {
                    Text("Pick the little friend who greets you each day.")
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                }

                Section {
                    HatPicker(selectedRaw: $hatRaw)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                } header: {
                    Text("Wardrobe")
                        .frame(maxWidth: .infinity)
                } footer: {
                    Text(wardrobeFooter)
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                }

                Section {
                    Toggle("Daily Reminder", isOn: $notificationManager.isEnabled)
                    
                    if notificationManager.isEnabled {
                        DatePicker(
                            "Time",
                            selection: $notificationManager.notificationTime,
                            displayedComponents: .hourAndMinute
                        )
                        
                        Picker("Minimum Moments", selection: $notificationManager.minimumPhotos) {
                            Text("1 moment").tag(1)
                            Text("3 moments").tag(3)
                            Text("5 moments").tag(5)
                            Text("10 moments").tag(10)
                        }
                    }
                } header: {
                    Text("Notifications")
                } footer: {
                    Text("Get a daily notification only on days when you have enough memories. A burst of eight shots of the same thing counts as one moment, not eight. Scheduled up to 30 days ahead each time you open the app.")
                }

                Section {
                    Toggle("Best of", isOn: $bestOf)
                } header: {
                    Text("Your Grid")
                } footer: {
                    Text("Tuck near-identical shots behind a single card, so a day reads as moments instead of files. Nothing is ever deleted — turn this off any time to see every photo again.")
                }

                Section {
                    Toggle("Include Latent Frame", isOn: $shareWithFrame)
                } header: {
                    Text("Sharing")
                } footer: {
                    Text("When on, shared photos include a branded card with the date. Turn off to share the original photo only.")
                }

                Section {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("About")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Daily Reveal

// MARK: - Mascot picker (Settings)

private struct MascotPicker: View {
    @Binding var selectedRaw: String
    @AppStorage(hatStorageKey) private var hatRaw = HatKind.none.rawValue

    var body: some View {
        // Three companions fit on every screen — no scroll, just centered.
        HStack(spacing: 12) {
            ForEach(MascotKind.allCases) { kind in
                    let isSelected = kind.rawValue == selectedRaw
                    VStack(spacing: 4) {
                        TimeSprite(mood: .happy, kind: kind, hat: HatKind(rawValue: hatRaw) ?? .none)
                            .scaleEffect(0.42)
                            .frame(width: 80, height: 90)
                        Text(kind.displayName)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(isSelected ? Color.primary : .secondary)
                        Text(kind.blurb)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 10)
                    .frame(width: 106)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(isSelected ? Theme.pink.opacity(0.12) : Color(uiColor: .secondarySystemGroupedBackground))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(isSelected ? Theme.pink : Color.clear, lineWidth: 2)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .onTapGesture {
                        Haptics.tap(.light)
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                            selectedRaw = kind.rawValue
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

// MARK: - Hat picker (Settings)

private struct HatPicker: View {
    @Binding var selectedRaw: String
    @AppStorage(mascotStorageKey) private var mascotRaw = MascotKind.foldy.rawValue

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(HatKind.allCases) { hat in
                    let unlocked = hat.isUnlocked
                    let isSelected = hat.rawValue == selectedRaw
                    VStack(spacing: 6) {
                        ZStack {
                            if hat == .none {
                                Image(systemName: "circle.slash")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.secondary)
                            } else {
                                HatGlyph(kind: hat)
                                    .grayscale(unlocked ? 0 : 1)
                                    .opacity(unlocked ? 1 : 0.35)
                            }
                        }
                        .frame(width: 52, height: 42)

                        Text(hat.displayName)
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(unlocked && isSelected ? Color.primary : .secondary)

                        if unlocked {
                            Text(" ")
                                .font(.system(size: 9, weight: .semibold))
                        } else {
                            Label(hat.season?.label ?? "Day \(hat.unlockDay)",
                                  systemImage: hat.isSeasonal ? "leaf.fill" : "lock.fill")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 10)
                    .frame(width: 78)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(isSelected ? Theme.pink.opacity(0.12) : Color(uiColor: .secondarySystemGroupedBackground))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(isSelected ? Theme.pink : Color.clear, lineWidth: 2)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .onTapGesture {
                        guard unlocked else {
                            Haptics.tap(.light)
                            return
                        }
                        Haptics.tap(.light)
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                            selectedRaw = hat.rawValue
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }
}

// MARK: - Daily Reveal — a little time sprite who greets you each day.

private enum SpriteMood: Equatable {
    case sleepy, happy, delighted
    static func forCount(_ n: Int) -> SpriteMood {
        if n >= 10 { return .delighted }
        if n >= 4 { return .happy }
        return .sleepy
    }
}

/// The three companions the user can choose between. Each shares the same
/// face/mood machinery but has a distinct silhouette, palette and topper.
enum MascotKind: String, CaseIterable, Identifiable {
    case foldy, luna, mochi
    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .foldy: return "Foldy"
        case .luna:  return "Luna"
        case .mochi: return "Mochi"
        }
    }

    var blurb: String {
        switch self {
        case .foldy: return "the timekeeper"
        case .luna:  return "the dreamer"
        case .mochi: return "the kitty"
        }
    }
}

private let mascotStorageKey = "selectedMascot"
private let hatStorageKey = "selectedHat"

// MARK: - Wardrobe

/// Hats unlock as the app is opened on more distinct days (non-consecutive).
/// Not money — time. The currency of a memories app.
enum HatKind: String, CaseIterable, Identifiable {
    case none, party, propeller, cowboy, crown, wizard
    /// Seasonal: collected by opening the app during their season, then
    /// yours for good. The day-count hats run out at day 30; these keep
    /// giving people a reason to come back every year after.
    case pumpkin, beanie, flowerCrown
    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none:      return "None"
        case .party:     return "Party"
        case .propeller: return "Propeller"
        case .cowboy:    return "Cowboy"
        case .crown:     return "Crown"
        case .wizard:    return "Wizard"
        case .pumpkin:   return "Pumpkin"
        case .beanie:    return "Beanie"
        case .flowerCrown: return "Flowers"
        }
    }

    /// When a seasonal hat can be collected, as (month, day) bounds inclusive.
    /// A season that crosses New Year wraps.
    var season: (start: (Int, Int), end: (Int, Int), label: String)? {
        switch self {
        case .pumpkin:     return ((10, 1), (11, 2), "October")
        case .beanie:      return ((12, 1), (1, 7), "December")
        case .flowerCrown: return ((3, 20), (4, 30), "Spring")
        default:           return nil
        }
    }

    var isSeasonal: Bool { season != nil }

    func isInSeason(on date: Date = Date()) -> Bool {
        guard let season else { return false }
        let c = Calendar.current.dateComponents([.month, .day], from: date)
        let today = (c.month ?? 0) * 100 + (c.day ?? 0)
        let start = season.start.0 * 100 + season.start.1
        let end = season.end.0 * 100 + season.end.1
        return start <= end ? (start...end).contains(today) : (today >= start || today <= end)
    }

    /// The visit-day count at which this hat unlocks. Seasonal hats don't
    /// unlock by count at all.
    var unlockDay: Int {
        switch self {
        case .none, .party: return 1
        case .propeller:    return 3
        case .cowboy:       return 7
        case .crown:        return 14
        case .wizard:       return 30
        case .pumpkin, .beanie, .flowerCrown: return .max
        }
    }

    var isUnlocked: Bool {
        isSeasonal ? VisitTracker.collected.contains(rawValue) : VisitTracker.dayCount >= unlockDay
    }
}

/// Counts distinct days the app has been opened; consecutive not required.
enum VisitTracker {
    private static let dayCountKey = "visitDayCount"
    private static let lastVisitKey = "lastVisitDay"
    private static let celebrateKey = "hatCelebrationDay"
    private static let celebrateHatKey = "hatCelebrationHat"
    private static let collectedKey = "collectedSeasonalHats"

    /// Seasonal hats this person has collected.
    static var collected: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: collectedKey) ?? [])
    }

    /// The hat being celebrated today, if any.
    static var celebratedHat: HatKind? {
        guard celebrationIsToday,
              let raw = UserDefaults.standard.string(forKey: celebrateHatKey) else { return nil }
        return HatKind(rawValue: raw)
    }

    /// Call once per launch/foreground. Increments the day count on the
    /// first open of a calendar day; auto-wears and flags any newly
    /// unlocked hat so the reveal can celebrate it.
    @discardableResult
    static func recordVisit(now: Date = Date()) -> Int {
        let ud = UserDefaults.standard
        let today = Calendar.current.startOfDay(for: now)
        let count = ud.integer(forKey: dayCountKey)
        if let last = ud.object(forKey: lastVisitKey) as? Date,
           Calendar.current.isDate(last, inSameDayAs: today) {
            // Not only on a new day: someone updating mid-afternoon in
            // October should meet the pumpkin today, not tomorrow.
            collectSeasonalHat(now: now)
            return count
        }
        let newCount = count + 1
        ud.set(today, forKey: lastVisitKey)
        ud.set(newCount, forKey: dayCountKey)
        if let newHat = HatKind.allCases.first(where: { $0 != .none && $0.unlockDay == newCount }) {
            celebrate(newHat, on: today)
        }
        collectSeasonalHat(now: now)
        return newCount
    }

    /// In season and not yet collected: it's yours, and you're wearing it.
    /// Runs after any count hat, so a seasonal arrival wins the day.
    private static func collectSeasonalHat(now: Date) {
        guard let seasonal = HatKind.allCases.first(where: {
            $0.isInSeason(on: now) && !collected.contains($0.rawValue)
        }) else { return }
        UserDefaults.standard.set(Array(collected.union([seasonal.rawValue])), forKey: collectedKey)
        celebrate(seasonal, on: Calendar.current.startOfDay(for: now))
    }

    private static func celebrate(_ hat: HatKind, on day: Date) {
        let ud = UserDefaults.standard
        ud.set(day, forKey: celebrateKey)
        ud.set(hat.rawValue, forKey: celebrateHatKey)
        ud.set(hat.rawValue, forKey: hatStorageKey)
    }

    static var dayCount: Int {
        max(UserDefaults.standard.integer(forKey: dayCountKey), 1)
    }

    /// True only on the day a hat was unlocked — powers the reveal bubble.
    static var celebrationIsToday: Bool {
        guard let d = UserDefaults.standard.object(forKey: celebrateKey) as? Date else { return false }
        return Calendar.current.isDateInToday(d)
    }
}

// MARK: - Hat drawings

private struct Dome: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.maxY),
                       control: CGPoint(x: rect.midX, y: rect.minY - rect.height * 0.6))
        p.closeSubpath()
        return p
    }
}

private struct CrownShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var p = Path()
        p.move(to: CGPoint(x: 0, y: h))
        p.addLine(to: CGPoint(x: 0, y: h * 0.35))
        p.addLine(to: CGPoint(x: w * 0.25, y: h * 0.60))
        p.addLine(to: CGPoint(x: w * 0.50, y: 0))
        p.addLine(to: CGPoint(x: w * 0.75, y: h * 0.60))
        p.addLine(to: CGPoint(x: w, y: h * 0.35))
        p.addLine(to: CGPoint(x: w, y: h))
        p.closeSubpath()
        return p
    }
}

/// A hat, drawn alone — worn by TimeSprite and previewed in the picker.
struct HatGlyph: View {
    let kind: HatKind

    var body: some View {
        switch kind {
        case .none:
            EmptyView()

        case .party:
            VStack(spacing: -3) {
                Circle().fill(Theme.cream).frame(width: 11, height: 11)
                Triangle()
                    .fill(LinearGradient(colors: [Theme.orange, Theme.pink],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: 32, height: 30)
            }
            .rotationEffect(.degrees(10))

        case .propeller:
            VStack(spacing: -1) {
                ZStack {
                    Capsule().fill(Color(red: 0.55, green: 0.75, blue: 0.95)).frame(width: 34, height: 7)
                    Circle().fill(Color(red: 0.95, green: 0.65, blue: 0.35)).frame(width: 8, height: 8)
                }
                Capsule().fill(Color(red: 0.30, green: 0.25, blue: 0.28)).frame(width: 3, height: 5)
                Dome()
                    .fill(LinearGradient(colors: [Color(red: 0.95, green: 0.45, blue: 0.40),
                                                  Color(red: 0.82, green: 0.28, blue: 0.30)],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: 34, height: 16)
            }

        case .cowboy:
            ZStack {
                Ellipse().fill(Color(red: 0.60, green: 0.43, blue: 0.28)).frame(width: 48, height: 13)
                Dome().fill(Color(red: 0.52, green: 0.36, blue: 0.23))
                    .frame(width: 25, height: 17)
                    .offset(y: -11)
            }
            .rotationEffect(.degrees(-6))
            .padding(.top, 10)

        case .crown:
            CrownShape()
                .fill(LinearGradient(colors: [Color(red: 0.98, green: 0.83, blue: 0.35),
                                              Color(red: 0.90, green: 0.68, blue: 0.22)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 32, height: 20)

        case .wizard:
            VStack(spacing: -3) {
                Triangle()
                    .fill(LinearGradient(colors: [Color(red: 0.62, green: 0.52, blue: 0.95),
                                                  Color(red: 0.45, green: 0.35, blue: 0.80)],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: 28, height: 30)
                    .overlay {
                        Image(systemName: "sparkle")
                            .font(.system(size: 8))
                            .foregroundStyle(Theme.cream)
                            .offset(y: 4)
                    }
                Ellipse().fill(Color(red: 0.45, green: 0.35, blue: 0.80)).frame(width: 40, height: 9)
            }
            .rotationEffect(.degrees(7))

        case .pumpkin:
            ZStack(alignment: .top) {
                // Three lobes, the middle one forward.
                // Deeper than Foldy's own orange, with darker ridges, so it
                // reads as a hat rather than a bump on an orange head.
                let rind = Color(red: 0.86, green: 0.38, blue: 0.06)
                let ridge = Color(red: 0.62, green: 0.24, blue: 0.04)
                HStack(spacing: -12) {
                    Ellipse().fill(rind).frame(width: 24, height: 27)
                        .overlay(Ellipse().strokeBorder(ridge, lineWidth: 1.5))
                    Ellipse().fill(Color(red: 0.95, green: 0.47, blue: 0.08)).frame(width: 26, height: 29)
                        .overlay(Ellipse().strokeBorder(ridge, lineWidth: 1.5))
                        .zIndex(1)
                    Ellipse().fill(rind).frame(width: 24, height: 27)
                        .overlay(Ellipse().strokeBorder(ridge, lineWidth: 1.5))
                }
                .padding(.top, 8)
                Capsule().fill(Color(red: 0.36, green: 0.28, blue: 0.16))
                    .frame(width: 5, height: 11)
                    .rotationEffect(.degrees(12))
                Ellipse().fill(Color(red: 0.42, green: 0.66, blue: 0.30))
                    .frame(width: 13, height: 6)
                    .rotationEffect(.degrees(-25))
                    .offset(x: 9, y: 3)
            }
            .rotationEffect(.degrees(-5))

        case .beanie:
            VStack(spacing: -4) {
                Circle().fill(Theme.cream).frame(width: 12, height: 12)
                    .zIndex(1)
                ZStack(alignment: .bottom) {
                    Dome()
                        .fill(LinearGradient(colors: [Color(red: 0.86, green: 0.25, blue: 0.30),
                                                      Color(red: 0.72, green: 0.16, blue: 0.24)],
                                             startPoint: .top, endPoint: .bottom))
                        .frame(width: 36, height: 20)
                    Capsule().fill(Theme.cream).frame(width: 40, height: 8)
                        .offset(y: 3)
                }
            }
            .rotationEffect(.degrees(6))

        case .flowerCrown:
            ZStack {
                Capsule().fill(Color(red: 0.42, green: 0.62, blue: 0.32)).frame(width: 40, height: 3)
                    .offset(y: 4)
                HStack(spacing: 1) {
                    ForEach(Array([Theme.pink, Color(red: 1.0, green: 0.82, blue: 0.35),
                                   Color(red: 0.70, green: 0.62, blue: 0.98), Theme.pink,
                                   Color(red: 1.0, green: 0.82, blue: 0.35)].enumerated()), id: \.offset) { i, color in
                        ZStack {
                            Circle().fill(color).frame(width: 9, height: 9)
                            Circle().fill(Theme.cream).frame(width: 3, height: 3)
                        }
                        .offset(y: i == 2 ? -2 : (i == 1 || i == 3 ? -1 : 0))
                    }
                }
            }
        }
    }
}

private struct DailyRevealView: View {
    let assets: [PHAsset]
    /// Curated frames to deal, best moment of each year. Empty means curation
    /// was unavailable, and the old newest-first behaviour stands in.
    var fan: [PHAsset] = []
    /// The lead photo of an anniversary year (five, ten, fifteen years ago…)
    /// when the day has one. Turns the reveal into that anniversary.
    var milestone: PHAsset? = nil
    let date: Date
    let onComplete: () -> Void
    /// Precomputed at init. This walks every asset in the day, and it used to
    /// be a computed property read from `body` — so it re-ran on all dozen-odd
    /// animation beats of the reveal, which is the one moment in the app where
    /// a dropped frame is most visible.
    private let yearSpan: Int
    private let years: Set<Int>

    init(assets: [PHAsset], fan: [PHAsset] = [], milestone: PHAsset? = nil,
         date: Date, onComplete: @escaping () -> Void) {
        self.assets = assets
        self.fan = fan
        self.milestone = milestone
        self.date = date
        self.onComplete = onComplete
        let calendar = Calendar.current
        var years = Set<Int>()
        years.reserveCapacity(32)
        for asset in assets {
            if let created = asset.creationDate {
                years.insert(calendar.component(.year, from: created))
            }
        }
        self.years = years
        self.yearSpan = years.count
    }

    // Sequence beats
    @State private var showMeta = false
    @State private var showHeadline = false
    @State private var dealt = 0              // how many cards are on the table
    @State private var spriteUp = false
    @State private var showBubble = false
    @State private var showHint = false
    @State private var flungAway = false      // dismissal: cards fly off the top
    @State private var isDismissing = false

    @AppStorage(mascotStorageKey) private var mascotRaw = MascotKind.foldy.rawValue
    @AppStorage(hatStorageKey) private var hatRaw = HatKind.none.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var kind: MascotKind { MascotKind(rawValue: mascotRaw) ?? .foldy }
    private var hat: HatKind { HatKind(rawValue: hatRaw) ?? .none }

    private var count: Int { assets.count }
    private var mood: SpriteMood { SpriteMood.forCount(count) }

    private var fanAssets: [PHAsset] {
        let base = fan.isEmpty ? Array(assets.prefix(5)) : fan
        guard let milestone, let year = milestoneYear else { return Array(base.prefix(5)) }
        // The anniversary card is dealt last, so it lands on top of the hand.
        let others = base.filter {
            $0.creationDate.map { Calendar.current.component(.year, from: $0) } != year
        }
        return Array(others.prefix(4)) + [milestone]
    }

    private var milestoneYear: Int? {
        milestone?.creationDate.map { Calendar.current.component(.year, from: $0) }
    }

    private var milestoneAgo: Int? {
        milestoneYear.map { YearsAgo.count(from: $0, to: date) }
    }

    private var metaString: String {
        Fmt.weekdayMonthDay.string(from: date).uppercased()
    }

    private var memoriesString: String {
        count == 1 ? "1 memory" : "\(count) memories"
    }

    private var headlineString: String {
        if let ago = milestoneAgo { return YearsAgo.phrase(ago, capitalized: true) }
        return memoriesString
    }

    private var subtitleString: String {
        if milestoneAgo != nil {
            let mem = memoriesString.uppercased()
            return yearSpan > 1 ? "\(mem) · ACROSS \(yearSpan) YEARS" : mem
        }
        return yearSpan > 1 ? "ACROSS \(yearSpan) YEARS" : "FROM THIS DAY"
    }

    /// A tiny bit of companion personality, stable for the whole day.
    ///
    /// Greetings used to be twelve lines chosen by time of day alone, so a
    /// month in, the companion had nothing left to say. Now it reacts to
    /// what's actually in the day, and only falls back to small talk when
    /// the day gives it nothing to remark on.
    private var bubbleText: String {
        if let hat = VisitTracker.celebratedHat {
            return hat.isSeasonal ? "ooh — a \(hat.displayName.lowercased()) hat!!" : "ooh — a new hat!!"
        }
        if let ago = milestoneAgo, let word = YearsAgo.spelled(ago) {
            return "\(word) whole years!!"
        }

        let calendar = Calendar.current
        let seed = calendar.ordinality(of: .day, in: .year, for: date) ?? 0
        var remarks: [String] = []

        // Same weekday then as now — the kind of thing a friend would notice.
        let weekday = calendar.component(.weekday, from: date)
        if let match = years.sorted(by: >).first(where: { year in
            var c = calendar.dateComponents([.month, .day], from: date)
            c.year = year
            return calendar.date(from: c).map { calendar.component(.weekday, from: $0) } == weekday
                && year != calendar.component(.year, from: date)
        }) {
            remarks.append("\(String(match)) was a \(Fmt.weekday.string(from: date)) too!")
        }
        if count >= 40 { remarks.append("big day back then!") }
        if yearSpan >= 8 { remarks.append("\(yearSpan) years of this day!") }
        if yearSpan == 1, let only = years.first { remarks.append("just \(String(only))… a time capsule") }
        if fanAssets.contains(where: \.isFavorite) { remarks.append("one of your favorites!") }

        // Remarks most days, small talk sometimes, so it never feels scripted.
        if !remarks.isEmpty, seed % 3 != 0 {
            return remarks[seed % remarks.count]
        }
        let lines: [String]
        switch Theme.daypart() {
        case .sunrise: lines = ["good morning!", "rise and shine!", "morning, you!"]
        case .day:     lines = ["welcome back!", "hi again!", "there you are!"]
        case .dusk:    lines = ["good evening!", "hey, you made it!", "evening!"]
        case .night:   lines = ["up late? me too", "psst… look!", "night owl club"]
        }
        return lines[seed % lines.count]
    }

    private var ink: Color { Theme.skyInk(for: Date()) }
    private var inkSoft: Color { Theme.skyInkSoft(for: Date()) }

    /// Where each card rests in the fan — spread *across*, left to right,
    /// each card landing on top of the previous one (dealt across a table),
    /// following a gentle arc.
    private func slot(_ i: Int, of n: Int) -> (offset: CGSize, rotation: Double) {
        let t = Double(i) - Double(n - 1) / 2
        let jitter: [Double] = [-1.5, 1.0, -0.5, 1.5, -1.0]
        return (
            CGSize(width: t * 43, height: pow(abs(t), 1.6) * 9),
            t * 7 + jitter[i % jitter.count]
        )
    }

    var body: some View {
        ZStack {
            Theme.sky().ignoresSafeArea()
            SunGlow()

            VStack(spacing: 0) {
                // Date + count header
                VStack(spacing: 10) {
                    Text(metaString)
                        .metaLabel(12, color: inkSoft)
                        .opacity(showMeta ? 1 : 0)
                        .offset(y: showMeta ? 0 : -8)

                    Text(headlineString)
                        .font(.latentSerif(44))
                        .foregroundStyle(ink)
                        .opacity(showHeadline ? 1 : 0)
                        .scaleEffect(showHeadline ? 1 : 0.92)
                        .blur(radius: showHeadline ? 0 : 6)

                    Text(subtitleString)
                        .metaLabel(11, color: inkSoft.opacity(0.85))
                        .opacity(showHeadline ? 1 : 0)
                }
                .padding(.top, 96)

                Spacer()

                // The hand of memories, dealt one by one
                ZStack {
                    ForEach(Array(fanAssets.enumerated()), id: \.element.localIdentifier) { i, asset in
                        let n = fanAssets.count
                        let s = slot(i, of: n)
                        let onTable = i < dealt

                        RevealPolaroid(asset: asset,
                                       highlight: asset.localIdentifier == milestone?.localIdentifier)
                            .rotationEffect(.degrees(
                                flungAway ? s.rotation * 3 : (onTable ? s.rotation : 0)
                            ))
                            .offset(
                                x: onTable ? s.offset.width : 0,
                                y: flungAway
                                    ? s.offset.height - 720
                                    : (onTable ? s.offset.height : 240)
                            )
                            .scaleEffect(onTable ? 1 : 0.55)
                            .opacity(onTable ? 1 : 0)
                            .zIndex(Double(i)) // dealt across: each card lands on the last
                            .animation(
                                flungAway
                                    ? .easeIn(duration: 0.32).delay(Double(i) * 0.04)
                                    : .spring(response: 0.55, dampingFraction: 0.72),
                                value: flungAway
                            )
                            .animation(.spring(response: 0.55, dampingFraction: 0.72), value: dealt)
                    }
                }
                .frame(height: 280)

                Spacer()

                // The companion, peeking up from the bottom to greet you
                ZStack(alignment: .top) {
                    TimeSprite(mood: mood, kind: kind, hat: hat)
                        .scaleEffect(0.72, anchor: .bottom)
                        .offset(y: spriteUp && !flungAway ? 0 : 190)
                        .animation(.spring(response: 0.5, dampingFraction: 0.62), value: spriteUp)
                        .animation(.easeIn(duration: 0.25), value: flungAway)

                    SpeechBubbleView(text: bubbleText)
                        .scaleEffect(showBubble && !flungAway ? 1 : 0, anchor: .bottom)
                        .offset(y: -46)
                        .animation(.spring(response: 0.38, dampingFraction: 0.6), value: showBubble)
                        .animation(.easeIn(duration: 0.18), value: flungAway)
                }
                .frame(height: 190)

                Text("tap to open")
                    .font(.latentRounded(13, weight: .medium))
                    .foregroundStyle(inkSoft.opacity(0.7))
                    .padding(.top, 12)
                    .padding(.bottom, 46)
                    .opacity(showHint && !flungAway ? 1 : 0)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { completeDismiss() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(headlineString) from \(metaString)")
        .accessibilityHint("Double tap to open your memories")
        .accessibilityAddTraits(.isButton)
        .task { await runSequence() }
    }

    private func runSequence() async {
        // Reduce Motion: land everything gently, skip the choreography.
        if reduceMotion {
            withAnimation(.easeIn(duration: 0.3)) {
                showMeta = true; showHeadline = true
                dealt = fanAssets.count
                spriteUp = true; showBubble = true; showHint = true
            }
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            completeDismiss()
            return
        }

        withAnimation(.easeOut(duration: 0.45)) { showMeta = true }
        try? await Task.sleep(nanoseconds: 150_000_000)
        withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) { showHeadline = true }
        try? await Task.sleep(nanoseconds: 280_000_000)

        for i in 0..<fanAssets.count {
            dealt = i + 1
            Haptics.tap(.light)
            try? await Task.sleep(nanoseconds: 110_000_000)
        }

        try? await Task.sleep(nanoseconds: 120_000_000)
        spriteUp = true
        Haptics.tap(.medium)
        try? await Task.sleep(nanoseconds: 380_000_000)
        showBubble = true
        Haptics.tap(.soft)
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        withAnimation(.easeIn(duration: 0.5)) { showHint = true }

        // Linger, then let the user in. Their moment — no rush.
        try? await Task.sleep(nanoseconds: 7_000_000_000)
        completeDismiss()
    }

    private func completeDismiss() {
        guard !isDismissing else { return }
        isDismissing = true
        Haptics.tap(.soft)
        // Cards fling off the top, companion ducks away, then the scene lifts.
        flungAway = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
            onComplete()
        }
    }
}

/// One dealt memory in the reveal fan.
private struct RevealPolaroid: View {
    let asset: PHAsset
    /// The anniversary card: its year written in the brand's pink.
    var highlight: Bool = false
    @State private var image: UIImage?

    private var yearCaption: String {
        guard let d = asset.creationDate else { return "" }
        return String(Calendar.current.component(.year, from: d))
    }

    var body: some View {
        PolaroidFrame(caption: yearCaption, photoSize: 148,
                      captionColor: highlight ? Theme.pink : Theme.ink.opacity(0.7)) {
            ZStack {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Theme.pink.opacity(0.15)
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .opportunistic
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = true
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 400, height: 400),
            contentMode: .aspectFill,
            options: opts
        ) { img, _ in
            DispatchQueue.main.async { self.image = img }
        }
    }
}

// MARK: - The sprite

private struct TimeSprite: View {
    let mood: SpriteMood
    var kind: MascotKind = .foldy
    var hat: HatKind = .none

    @State private var eyeOpen: CGFloat = 1
    @State private var bob: CGFloat = 0
    @State private var waveAngle: Double = 0
    @State private var twinkle = false

    private let bodySize: CGFloat = 150
    private let inkColor = Color(red: 0.20, green: 0.13, blue: 0.16)

    private var eyeHeight: CGFloat {
        switch mood { case .sleepy: return 11; case .happy: return 18; case .delighted: return 21 }
    }

    private let sparkleOffsets: [CGSize] = [
        CGSize(width: -86, height: -72),
        CGSize(width:  90, height: -54),
        CGSize(width: -98, height:  12),
        CGSize(width:  96, height:  32),
        CGSize(width:   0, height: -98),
    ]

    // MARK: per-mascot styling

    private var gradient: LinearGradient {
        let c: [Color]
        switch kind {
        case .foldy: c = [Theme.orange, Theme.pink]
        case .luna:  c = [Color(red: 0.74, green: 0.72, blue: 0.97), Color(red: 0.55, green: 0.53, blue: 0.86)]
        case .mochi: c = [Color(red: 0.62, green: 0.92, blue: 0.82), Color(red: 0.34, green: 0.78, blue: 0.74)]
        }
        return LinearGradient(colors: c, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var accent: Color {
        switch kind {
        case .foldy: return Theme.pink
        case .luna:  return Color(red: 0.60, green: 0.55, blue: 0.95)
        case .mochi: return Color(red: 0.95, green: 0.55, blue: 0.60)
        }
    }

    // Distinct silhouettes per mascot.
    @ViewBuilder private var bodyBlob: some View {
        switch kind {
        case .foldy, .luna:
            Circle().fill(gradient).frame(width: bodySize, height: bodySize)
        case .mochi:
            RoundedRectangle(cornerRadius: bodySize * 0.40, style: .continuous)
                .fill(gradient).frame(width: bodySize, height: bodySize * 0.94)        // squishy
        }
    }

    @ViewBuilder private var topper: some View {
        switch kind {
        case .foldy: clockTopknot
        case .luna:  starTopper
        case .mochi: EmptyView()      // mochi wears ears instead
        }
    }

    var body: some View {
        ZStack {
            // Soft ground shadow
            Ellipse()
                .fill(Color.black.opacity(0.12))
                .frame(width: bodySize * 0.7, height: 18)
                .offset(y: bodySize * 0.62)
                .blur(radius: 6)

            // Sparkles when delighted
            if mood == .delighted {
                ForEach(0..<5, id: \.self) { i in
                    Image(systemName: "sparkle")
                        .font(.system(size: [14, 10, 12, 9, 11][i]))
                        .foregroundStyle(accent)
                        .offset(sparkleOffsets[i])
                        .opacity(twinkle ? 1 : 0.3)
                        .scaleEffect(twinkle ? 1 : 0.7)
                        .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true).delay(Double(i) * 0.12), value: twinkle)
                }
            }

            // The character
            ZStack {
                // A hat replaces the natural topper (mochi keeps its ears).
                Group {
                    if hat == .none {
                        topper
                    } else {
                        HatGlyph(kind: hat).scaleEffect(1.2)
                    }
                }
                .offset(y: -bodySize * 0.54)

                // Cat ears for mochi (behind the body so they tuck in)
                if kind == .mochi {
                    HStack(spacing: bodySize * 0.46) {
                        Triangle().fill(gradient).frame(width: 36, height: 30)
                        Triangle().fill(gradient).frame(width: 36, height: 30)
                    }
                    .offset(y: -bodySize * 0.48)
                }

                bodyBlob
                    .overlay(
                        Circle().fill(.white.opacity(0.18))
                            .frame(width: bodySize * 0.42, height: bodySize * 0.30)
                            .offset(x: -bodySize * 0.18, y: -bodySize * 0.20)
                            .blur(radius: 6)
                    )
                    .shadow(color: accent.opacity(0.4), radius: 18, y: 8)

                // Blush cheeks
                HStack(spacing: bodySize * 0.40) {
                    cheek; cheek
                }
                .offset(y: bodySize * 0.09)

                // Face
                VStack(spacing: bodySize * 0.07) {
                    HStack(spacing: bodySize * 0.16) { eye; eye }
                    mouth
                }
                .offset(y: -bodySize * 0.02)

                // Waving arm
                Capsule()
                    .fill(gradient)
                    .frame(width: 18, height: 40)
                    .rotationEffect(.degrees(waveAngle), anchor: .bottom)
                    .offset(x: bodySize * 0.5, y: 4)
                    .shadow(color: accent.opacity(0.3), radius: 6, y: 3)
            }
            // A quiet breathing squash — alive, but firmly on the ground.
            .scaleEffect(x: 1 + bob * 0.006, y: 1 - bob * 0.008, anchor: .bottom)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 2.0).repeatForever(autoreverses: true)) { bob = -4 }
            twinkle = true
        }
        .task { await animateLoop() }
        .accessibilityHidden(true)  // decorative companion
    }

    private var cheek: some View {
        Ellipse().fill(accent.opacity(0.35)).frame(width: 20, height: 12)
    }

    private var eye: some View {
        ZStack {
            Capsule().fill(inkColor).frame(width: 15, height: eyeHeight)
            Circle().fill(.white).frame(width: 5, height: 5)
                .offset(x: 2.5, y: -eyeHeight * 0.22)
        }
        .scaleEffect(x: 1, y: eyeOpen, anchor: .center)
    }

    @ViewBuilder private var mouth: some View {
        switch mood {
        case .sleepy:
            SmileArc(curve: 0.45)
                .stroke(inkColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .frame(width: 24, height: 12)
        case .happy:
            SmileArc(curve: 0.85)
                .stroke(inkColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .frame(width: 30, height: 16)
        case .delighted:
            OpenSmile()
                .fill(inkColor)
                .frame(width: 30, height: 20)
        }
    }

    // MARK: toppers

    // Foldy — a little ticking clock. Predates the Latent rename; kept so
    // existing users don't lose the mascot they've been unlocking hats for.
    private var clockTopknot: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle().fill(Theme.cream).frame(width: 22, height: 22)
                    .overlay(Circle().stroke(Theme.orange, lineWidth: 2))
                Capsule().fill(Theme.pink).frame(width: 2, height: 7).offset(y: -3)
                Capsule().fill(Theme.pink).frame(width: 2, height: 5)
                    .rotationEffect(.degrees(80)).offset(x: 2, y: 0)
            }
            Capsule().fill(Theme.orange).frame(width: 3, height: 12)
        }
    }

    // Luna — a star on a wand.
    private var starTopper: some View {
        VStack(spacing: 0) {
            Image(systemName: "star.fill")
                .font(.system(size: 16))
                .foregroundStyle(Theme.cream)
                .shadow(color: .white.opacity(0.8), radius: 4)
            Capsule().fill(Color.white.opacity(0.85)).frame(width: 3, height: 9)
        }
    }

    private func animateLoop() async {
        // Wave hello a few times
        for _ in 0..<3 {
            withAnimation(.easeInOut(duration: 0.22)) { waveAngle = 24 }
            try? await Task.sleep(nanoseconds: 230_000_000)
            withAnimation(.easeInOut(duration: 0.22)) { waveAngle = -4 }
            try? await Task.sleep(nanoseconds: 230_000_000)
        }
        withAnimation(.easeInOut(duration: 0.3)) { waveAngle = 0 }

        // Idle blinking
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64.random(in: 2_200_000_000...4_200_000_000))
            withAnimation(.easeInOut(duration: 0.08)) { eyeOpen = 0.12 }
            try? await Task.sleep(nanoseconds: 110_000_000)
            withAnimation(.easeInOut(duration: 0.10)) { eyeOpen = 1 }
        }
    }
}

private struct SmileArc: Shape {
    var curve: CGFloat
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addQuadCurve(to: CGPoint(x: rect.width, y: 0),
                       control: CGPoint(x: rect.width / 2, y: rect.height * 2 * curve))
        return p
    }
}

private struct OpenSmile: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: rect.width, y: 0))
        p.addQuadCurve(to: CGPoint(x: 0, y: 0),
                       control: CGPoint(x: rect.width / 2, y: rect.height * 2))
        p.closeSubpath()
        return p
    }
}

private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

// MARK: - Speech bubble

private struct SpeechBubbleView: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 17, weight: .bold, design: .rounded))
            .foregroundStyle(Color(red: 0.30, green: 0.20, blue: 0.24))
            .padding(.horizontal, 18)
            .padding(.top, 11)
            .padding(.bottom, 11 + 8) // extra 8pt = the tail zone below the bubble body
            .background(
                BubbleShape()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
            )
    }
}

private struct BubbleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let bodyRect = CGRect(x: 0, y: 0, width: rect.width, height: max(0, rect.height - 8))
        let r = min(bodyRect.height / 2, 18)
        var p = Path(roundedRect: bodyRect, cornerRadius: r)
        let cx = rect.width / 2
        var tail = Path()
        tail.move(to: CGPoint(x: cx - 9, y: bodyRect.maxY - 2))
        tail.addLine(to: CGPoint(x: cx, y: rect.maxY))
        tail.addLine(to: CGPoint(x: cx + 9, y: bodyRect.maxY - 2))
        tail.closeSubpath()
        p.addPath(tail)
        return p
    }
}

// Safe array subscript extension
extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - Shared Story Image Renderer

nonisolated private func makeStoryImage(from image: UIImage, asset: PHAsset, canvasSize: CGSize) -> UIImage? {
    let scale = canvasSize.width / 1080.0

    let format = UIGraphicsImageRendererFormat()
    format.scale = 1.0
    let renderer = UIGraphicsImageRenderer(size: canvasSize, format: format)

    return renderer.image { context in
        let ctx = context.cgContext

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let colors = [
            UIColor(red: 1.0, green: 0.58, blue: 0.0, alpha: 1.0).cgColor,
            UIColor(red: 1.0, green: 0.18, blue: 0.33, alpha: 1.0).cgColor
        ] as CFArray
        guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) else { return }
        ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: canvasSize.width, y: canvasSize.height), options: [])

        let logoY = 120 * scale
        let badgeCornerRadius = 32 * scale
        let badgePadding = 32 * scale
        let markHeight = 58 * scale
        let markWidth = markHeight * LatentMarkGeometry.aspect
        let dividerSpacing = 32 * scale
        let dividerWidth = 4 * scale
        let fontSize = 58 * scale
        // Same tracking-to-size ratio the masthead lockup uses.
        let kern = 24 * scale
        let brandFont = UIFont(name: "AvenirNext-Medium", size: fontSize)
            ?? .systemFont(ofSize: fontSize, weight: .medium)

        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: brandFont,
            .foregroundColor: UIColor.white,
            .kern: kern
        ]
        let text = "LATENT" as NSString
        let textSize = text.size(withAttributes: textAttrs)

        let badgeContentWidth = markWidth + dividerSpacing + dividerWidth + dividerSpacing + textSize.width
        let badgeContentHeight = max(markHeight, textSize.height)
        let badgeWidth = badgeContentWidth + badgePadding * 2
        let badgeHeight = badgeContentHeight + badgePadding * 2
        let badgeX = (canvasSize.width - badgeWidth) / 2
        let badgeRect = CGRect(x: badgeX, y: logoY, width: badgeWidth, height: badgeHeight)

        let dateText = storyFormattedDate(asset.creationDate) as NSString
        let yearsText = storyYearsAgo(asset.creationDate) as NSString
        let dateAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 72 * scale, weight: .bold),
            .foregroundColor: UIColor.white
        ]
        let yearsAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 54 * scale, weight: .medium),
            .foregroundColor: UIColor.white.withAlphaComponent(0.9)
        ]
        let dateSize = dateText.size(withAttributes: dateAttrs)
        let yearsSize = yearsText.size(withAttributes: yearsAttrs)

        let maxPhotoWidth = 900 * scale
        let maxPhotoHeight = 1200 * scale
        let imageAspect = image.size.width / image.size.height
        let photoWidth: CGFloat
        let photoHeight: CGFloat
        if imageAspect > maxPhotoWidth / maxPhotoHeight {
            photoWidth = maxPhotoWidth
            photoHeight = maxPhotoWidth / imageAspect
        } else {
            photoHeight = maxPhotoHeight
            photoWidth = maxPhotoHeight * imageAspect
        }

        let textBlockHeight = 165 * scale + yearsSize.height
        let logoBottom = logoY + badgeHeight
        let availableHeight = canvasSize.height - logoBottom
        let photoY = logoBottom + max(50 * scale, (availableHeight - photoHeight - textBlockHeight) / 2)

        let photoRect = CGRect(x: (canvasSize.width - photoWidth) / 2, y: photoY, width: photoWidth, height: photoHeight)

        ctx.setShadow(offset: CGSize(width: 0, height: 3 * scale), blur: 10 * scale, color: UIColor.black.withAlphaComponent(0.15).cgColor)
        UIColor(red: 1.0, green: 0.58, blue: 0.0, alpha: 0.35).setFill()
        UIBezierPath(roundedRect: badgeRect, cornerRadius: badgeCornerRadius).fill()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)

        let markCY = logoY + badgeHeight / 2
        let markRect = CGRect(x: badgeX + badgePadding,
                              y: markCY - markHeight / 2,
                              width: markWidth, height: markHeight)

        // The card's ground is the brand gradient, so a full-colour mark would
        // sink into it — this one goes white, like the rest of the badge.
        // Both peaks are drawn at the same alpha and left to composite: where
        // they cross, 0.55 over 0.55 lifts to 0.80 on its own, so the overlap
        // still reads as the brighter core it is in the full-colour mark.
        ctx.setFillColor(UIColor.white.withAlphaComponent(0.55).cgColor)
        ctx.addPath(LatentPeak().cgPath(in: markRect))
        ctx.fillPath()
        ctx.addPath(LatentPeak(apexOffset: LatentMarkGeometry.apexGap).cgPath(in: markRect))
        ctx.fillPath()

        let dividerX = markRect.maxX + dividerSpacing
        let dividerHeight = badgeContentHeight * 0.6
        let divPath = UIBezierPath()
        divPath.move(to: CGPoint(x: dividerX, y: markCY - dividerHeight / 2))
        divPath.addLine(to: CGPoint(x: dividerX, y: markCY + dividerHeight / 2))
        divPath.lineWidth = dividerWidth
        UIColor.white.withAlphaComponent(0.65).setStroke()
        divPath.stroke()

        let subtleAttrs: [NSAttributedString.Key: Any] = [
            .font: brandFont,
            .foregroundColor: UIColor.white.withAlphaComponent(0.65),
            .kern: kern
        ]
        text.draw(at: CGPoint(x: dividerX + dividerSpacing, y: markCY - textSize.height / 2), withAttributes: subtleAttrs)

        let borderRect = photoRect.insetBy(dx: -30 * scale, dy: -30 * scale)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.setShadow(offset: CGSize(width: 0, height: 15 * scale), blur: 45 * scale, color: UIColor.black.withAlphaComponent(0.3).cgColor)
        UIBezierPath(roundedRect: borderRect, cornerRadius: 24 * scale).fill()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)

        ctx.saveGState()
        UIBezierPath(roundedRect: photoRect, cornerRadius: 18 * scale).addClip()
        image.draw(in: photoRect)
        ctx.restoreGState()

        ctx.setShadow(offset: CGSize(width: 0, height: 4 * scale), blur: 12 * scale, color: UIColor.black.withAlphaComponent(0.3).cgColor)
        dateText.draw(at: CGPoint(x: (canvasSize.width - dateSize.width) / 2, y: photoRect.maxY + 75 * scale), withAttributes: dateAttrs)
        yearsText.draw(at: CGPoint(x: (canvasSize.width - yearsSize.width) / 2, y: photoRect.maxY + 165 * scale), withAttributes: yearsAttrs)
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
    }
}

nonisolated private func storyFormattedDate(_ date: Date?) -> String {
    guard let date else { return "" }
    return Fmt.longDate.string(from: date)
}

nonisolated private func storyYearsAgo(_ date: Date?) -> String {
    guard let date else { return "" }
    let calendar = Calendar.current
    let now = Date()
    let dateYear = calendar.component(.year, from: date)
    let nowYear = calendar.component(.year, from: now)
    let dateMonthDay = calendar.dateComponents([.month, .day], from: date)
    let nowMonthDay = calendar.dateComponents([.month, .day], from: now)
    var years = nowYear - dateYear
    if let dateMonth = dateMonthDay.month, let dateDay = dateMonthDay.day,
       let nowMonth = nowMonthDay.month, let nowDay = nowMonthDay.day {
        if nowMonth < dateMonth || (nowMonth == dateMonth && nowDay < dateDay) {
            years -= 1
        }
    }
    if years <= 0 { return "Today" }
    if years == 1 { return "1 year ago today" }
    return "\(years) years ago today"
}
