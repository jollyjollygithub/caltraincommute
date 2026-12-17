import SwiftUI
import Combine   // provides Timer.publish (the 30-second ticker below)

// A SwiftUI View is a *description* of UI, not the UI itself. You don't mutate
// widgets imperatively (no `label.setText(...)`). Instead you declare what the
// screen should look like *given the current state*, and when state changes
// SwiftUI re-runs `body` and diffs the result against what's on screen. Views
// are structs (cheap value types) created and thrown away constantly.
// Which timetable to search from, and whether to depart "now" or at a set time.
// `String` raw values let it round-trip through JSON (Commute is Codable) and
// drive SwiftUI pickers. Promoted to the top level (it used to be nested in
// ContentView) so the Commute model below can store it.
enum DepartMode: String, Codable { case now, at }

// MARK: - Commute (one tab)

/// One saved search — i.e. one tab. Everything that makes a commute distinct
/// (name, route, look-ahead window, departure mode/time) lives here and is
/// persisted. The weekday/weekend "service" is deliberately NOT per-tab: it
/// tracks the day you're planning for, not the route, so it's shared across tabs
/// and lives on ContentView.
struct Commute: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var origin: String
    var dest: String
    var window: Double
    var departMode: DepartMode
    var pickedMinutes: Int

    /// The app's original single-commute defaults, for a brand-new install.
    static let fallback = Commute(name: "AM", origin: "Blossom Hill",
                                  dest: "Sunnyvale", window: 45,
                                  departMode: .now, pickedMinutes: 8 * 60)
}

// MARK: - Commute store (the list of tabs, persisted)

/// Owns the tabs and which one is selected, persisting both to UserDefaults.
/// `@Published` re-renders observers on change; the `didSet` hooks save. It's a
/// reference type (class) because it's a single shared source of truth, like
/// ScheduleStore.
final class CommuteStore: ObservableObject {
    @Published var commutes: [Commute] { didSet { save() } }
    @Published var selectedID: UUID {
        didSet { UserDefaults.standard.set(selectedID.uuidString, forKey: Self.selectionKey) }
    }

    private static let listKey = "commutes.v1"
    private static let selectionKey = "commutes.selectedID"
    private static let migratedAMPMKey = "commutes.migratedToAMPM"

    // Compute both into locals first: Swift forbids touching `self` (e.g. reading
    // `commutes`) until every stored property is initialized. `didSet` also does
    // not fire during init, so the only write-back is the explicit one at the
    // end, when a migration actually changed something.
    init() {
        let defaults = UserDefaults.standard
        let loaded: [Commute]
        let needsSave: Bool
        if let data = defaults.data(forKey: Self.listKey),
           let saved = try? JSONDecoder().decode([Commute].self, from: data),
           !saved.isEmpty {
            (loaded, needsSave) = Self.migratedToAMPM(saved, defaults)
        } else {
            loaded = Self.seedTabs(defaults)
            needsSave = true
        }
        let selection: UUID
        if let raw = defaults.string(forKey: Self.selectionKey),
           let id = UUID(uuidString: raw),
           loaded.contains(where: { $0.id == id }) {
            selection = id
        } else {
            selection = loaded[0].id
        }
        self.commutes = loaded
        self.selectedID = selection
        // `didSet` doesn't fire during init, so a seed or migration has to
        // persist itself here or it would be redone on every launch — and the
        // migrated name would appear to "not stick".
        if needsSave { save() }
    }

    /// Brings an install made before the AM/PM default up to it: renames the
    /// original lone "Commute" tab to "AM", and gives it the matching "PM" tab.
    /// Changing the seed below only reaches brand-new installs — an existing
    /// one has its tab list sitting in `commutes.v1` and would keep showing a
    /// single "Commute" forever. The flag makes this run exactly once, so a
    /// rider who deletes the PM tab (or renames one back) keeps their choice.
    /// Returns the list plus whether anything changed.
    private static func migratedToAMPM(_ saved: [Commute],
                                       _ d: UserDefaults) -> ([Commute], Bool) {
        guard !d.bool(forKey: migratedAMPMKey) else { return (saved, false) }
        d.set(true, forKey: migratedAMPMKey)
        var tabs = saved
        var changed = false
        if tabs[0].name == "Commute" {
            tabs[0].name = "AM"
            changed = true
        }
        // Only for someone still on a single tab. Anyone who already built
        // their own set of tabs gets left alone.
        if tabs.count == 1 {
            tabs.append(eveningCounterpart(of: tabs[0]))
            changed = true
        }
        return (tabs, changed)
    }

    /// The ride home for a given morning commute: the same route reversed, with
    /// the "At time" picker pre-set to 5 PM for planning the evening ahead.
    /// Departure stays on "Now", which is what you want when you open the app
    /// standing on the platform.
    private static func eveningCounterpart(of morning: Commute) -> Commute {
        Commute(name: "PM", origin: morning.dest, dest: morning.origin,
                window: morning.window, departMode: .now, pickedMinutes: 17 * 60)
    }

    /// The starting pair of tabs: a morning commute and its evening reverse.
    /// The AM tab carries over the user's previous single-commute settings (the
    /// old `@AppStorage` keys) so nothing is lost on upgrade; a fresh install
    /// falls back to the app defaults. Each field falls back on its own:
    /// `@AppStorage` only wrote a key once the rider changed that setting, so any
    /// one of them can be missing while the others hold real choices.
    private static func seedTabs(_ d: UserDefaults) -> [Commute] {
        let morning = Commute(
            name: "AM",
            origin: d.string(forKey: "originStation") ?? Commute.fallback.origin,
            dest:   d.string(forKey: "destStation")   ?? Commute.fallback.dest,
            window: d.object(forKey: "lookAheadMinutes") as? Double ?? Commute.fallback.window,
            departMode: DepartMode(rawValue: d.string(forKey: "departMode") ?? "now") ?? .now,
            pickedMinutes: d.object(forKey: "pickedMinutes") as? Int ?? Commute.fallback.pickedMinutes
        )
        return [morning, eveningCounterpart(of: morning)]
    }

    private func save() {
        if let data = try? JSONEncoder().encode(commutes) {
            UserDefaults.standard.set(data, forKey: Self.listKey)
        }
    }

    var selectedIndex: Int { commutes.firstIndex { $0.id == selectedID } ?? 0 }

    /// Add a tab that copies the current one and selects it — handy for the
    /// morning/evening case: duplicate, rename, then hit the swap button.
    func addTab(named name: String) {
        var copy = commutes[selectedIndex]
        copy.id = UUID()
        copy.name = name
        commutes.append(copy)
        selectedID = copy.id
    }

    func rename(_ id: UUID, to name: String) {
        guard let i = commutes.firstIndex(where: { $0.id == id }) else { return }
        commutes[i].name = name
    }

    /// Remove a tab, keeping at least one. If the removed tab was selected, move
    /// selection to a neighbour.
    func delete(_ id: UUID) {
        guard commutes.count > 1, let i = commutes.firstIndex(where: { $0.id == id }) else { return }
        let wasSelected = commutes[i].id == selectedID
        commutes.remove(at: i)
        if wasSelected { selectedID = commutes[min(i, commutes.count - 1)].id }
    }
}

// MARK: - Root view (tab bar + the selected commute)

struct ContentView: View {
    // `@EnvironmentObject` pulls a shared object that an ancestor injected via
    // `.environmentObject(...)` (see CaltrainUpcomingApp).
    @EnvironmentObject var store: ScheduleStore
    // `@StateObject` creates and owns the tab store for the life of the view.
    @StateObject private var tabs = CommuteStore()

    // Shared across all tabs: the live clock and the weekday/weekend day.
    @State private var nowMin = TimeFmt.nowMinutes()
    @State private var service = ServiceDay.forDate(Date())
    // Whether the rider has overridden the service day this session. Until they do,
    // the default keeps following the calendar — so an app left open across
    // midnight into the weekend switches instead of showing stale weekday service.
    @State private var userChoseService = false

    // Tab naming: a text-field alert handles both "add" and "rename".
    @State private var showNameAlert = false
    @State private var nameMode: NameMode = .add
    @State private var draftName = ""
    private enum NameMode: Equatable { case add; case rename(UUID) }

    // refresh the relative times every 30s
    private let ticker = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    /// A binding to the currently selected commute, so the cards edit it in place;
    /// writes flow back into the store, which persists them.
    private var selected: Binding<Commute> {
        Binding(
            get: { tabs.commutes.first { $0.id == tabs.selectedID } ?? tabs.commutes[0] },
            set: { newValue in
                if let i = tabs.commutes.firstIndex(where: { $0.id == newValue.id }) {
                    tabs.commutes[i] = newValue
                }
            }
        )
    }

    /// Service binding that also records a manual override, so the ticker stops
    /// auto-following the calendar once the rider picks a day themselves.
    private var serviceBinding: Binding<ServiceDay> {
        Binding(get: { service }, set: { service = $0; userChoseService = true })
    }

    /// When the schedule was last downloaded, or a note that the built-in copy
    /// is in use because no download has succeeded yet.
    private var scheduleStatusText: String {
        guard let d = store.lastUpdated else { return "Using built-in schedule" }
        let f = DateFormatter()
        // Absolute time of the last reload: just the clock time when it happened
        // today, with the date prepended otherwise. The date branch carries its
        // own "at" before the time, so the lead-in drops the one it would
        // otherwise duplicate.
        f.dateFormat = Calendar.current.isDateInToday(d)
            ? "'Downloaded local schedule at' h:mm a"        // "…schedule at 6:01 PM"
            : "'Downloaded local schedule' MMM d 'at' h:mm a"  // "…schedule Aug 29 at 5:30 PM"
        return f.string(from: d)
    }

    /// The author's "schedule last updated" date, from the file's `generatedAt`
    /// stamp, formatted for display. nil if the file predates the field.
    private var scheduleDataDateText: String? {
        guard let iso = store.schedule.generatedAt else { return nil }
        let parser = DateFormatter()
        parser.dateFormat = "yyyy-MM-dd"
        parser.timeZone = CaltrainClock.timeZone
        guard let date = parser.date(from: iso) else { return nil }
        let out = DateFormatter()
        out.dateStyle = .medium   // e.g. "Aug 30, 2026"
        return out.string(from: date)
    }

    /// Footer at the bottom of the screen: any update error, the schedule status,
    /// and the app version.
    @ViewBuilder private var scheduleFooter: some View {
        VStack(spacing: 2) {
            if let error = store.updateError {
                Text(error).foregroundStyle(.orange)
            }
            if let dataDate = scheduleDataDateText {
                Text("Schedule built by author on \(dataDate)")
            }
            Text(scheduleStatusText)
            Text("v\(AppInfo.version)")
        }
        .font(.caption2)
        .foregroundStyle(.tertiary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    /// Nav-bar button that pulls the latest schedule; shows a spinner while it runs.
    @ViewBuilder private var refreshButton: some View {
        Button {
            Task { await store.reload() }
        } label: {
            if store.isUpdating {
                ProgressView()
            } else {
                Image(systemName: "arrow.clockwise")
            }
        }
        .disabled(store.isUpdating)
        .accessibilityLabel("Update schedule")
    }

    // `body` describes the whole screen. It's recomputed on every state change.
    var body: some View {
        NavigationStack {
            // The tab strip sits above a scroll view of the selected commute.
            VStack(spacing: 0) {
                CommuteTabBar(tabs: tabs,
                              onAdd: { startAdd() },
                              onRename: { startRename($0) })
                ScrollView {
                    VStack(spacing: 16) {
                        // The cards edit a binding to the selected commute. `.id`
                        // ties this subtree to the selected tab, so switching tabs
                        // gives fresh view state (closed sheet, collapsed cards)
                        // instead of carrying the previous tab's over.
                        CommuteCards(commute: selected, service: serviceBinding, nowMin: nowMin)
                            .id(tabs.selectedID)
                        scheduleFooter
                    }
                    .padding()
                }
                // Pull down to fetch the latest schedule (touch only; the Mac uses
                // the toolbar button below).
                .refreshable { await store.reload() }
            }
            .background(Color.groupedBackground)
            .inlineNavigationBar()
            // A visible refresh control too, for discoverability.
            .toolbar {
                ToolbarItem(placement: .primaryAction) { refreshButton }
            }
            // One alert serves both naming actions; `nameMode` picks the title and
            // what Save does.
            .alert(nameMode == .add ? "New tab" : "Rename tab", isPresented: $showNameAlert) {
                TextField("Tab name", text: $draftName)
                Button("Cancel", role: .cancel) {}
                Button("Save") { commitName() }
            }
        }
        // Subscribe to the ticker; each tick updates nowMin, refreshing countdowns,
        // and re-follows the calendar's service day unless the rider overrode it.
        .onReceive(ticker) { _ in
            nowMin = TimeFmt.nowMinutes()
            if !userChoseService {
                let today = ServiceDay.forDate(Date())
                if service != today { service = today }
            }
        }
        .onAppear { nowMin = TimeFmt.nowMinutes() }                 // runs when the view appears
    }

    // MARK: tab naming

    private func startAdd() {
        nameMode = .add
        draftName = ""
        showNameAlert = true
    }
    private func startRename(_ id: UUID) {
        nameMode = .rename(id)
        draftName = tabs.commutes.first { $0.id == id }?.name ?? ""
        showNameAlert = true
    }
    private func commitName() {
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        switch nameMode {
        case .add:
            tabs.addTab(named: trimmed.isEmpty ? "Commute \(tabs.commutes.count + 1)" : trimmed)
        case .rename(let id):
            if !trimmed.isEmpty { tabs.rename(id, to: trimmed) }
        }
    }

}

// MARK: - Tab bar

/// The horizontal strip of commute tabs plus a "+" to add one. Tapping a tab
/// selects it; a context menu (long-press on iOS, right-click on Mac) renames or
/// deletes. `@ObservedObject` watches the shared store so the strip re-renders as
/// tabs change.
struct CommuteTabBar: View {
    @ObservedObject var tabs: CommuteStore
    let onAdd: () -> Void
    let onRename: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(tabs.commutes) { commute in
                    let isSelected = commute.id == tabs.selectedID
                    Button {
                        tabs.selectedID = commute.id
                    } label: {
                        Text(commute.name)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .lineLimit(1)
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(isSelected ? Color.accentColor : Color.cardBackground,
                                        in: Capsule())
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button { onRename(commute.id) } label: { Label("Rename", systemImage: "pencil") }
                        Button(role: .destructive) { tabs.delete(commute.id) } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        // Can't delete the last remaining tab.
                        .disabled(tabs.commutes.count == 1)
                    }
                }
                Button(action: onAdd) {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Color.cardBackground, in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add tab")
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .background(Color.groupedBackground)
    }
}

// MARK: - Commute cards (one tab's search UI)

/// The search UI for a single commute. It edits a `Binding<Commute>` (so changes
/// persist via the store) and reads the shared `service`/`nowMin`. This is the
/// old single-screen ContentView, now parameterized per tab.
struct CommuteCards: View {
    @EnvironmentObject var store: ScheduleStore
    @Binding var commute: Commute
    @Binding var service: ServiceDay
    let nowMin: Int

    // `picking` is this tab's open station-picker sheet, if any. View-local, so
    // it resets when the tab changes (the parent re-creates this view by id).
    @State private var picking: StationField?
    enum StationField: Int, Identifiable { case origin, destination; var id: Int { rawValue } }

    // Fresh finder each access; cheap (just wraps the store).
    private var finder: TripFinder { TripFinder(store: store) }
    /// minute-of-day the search starts from
    private var baseMin: Int { commute.departMode == .now ? nowMin : commute.pickedMinutes }

    /// Bridges this tab's stored minutes-of-day to the DatePicker's Date binding,
    /// snapping to the 15-minute step and interpreting in Caltrain's timezone.
    private var pickedTimeBinding: Binding<Date> {
        Binding(
            get: {
                let snapped = TimeStep.snap(commute.pickedMinutes)
                return CaltrainClock.calendar.date(bySettingHour: snapped / 60,
                                                   minute: snapped % 60, second: 0, of: Date()) ?? Date()
            },
            set: { commute.pickedMinutes = TimeStep.snap(TimeFmt.minutes(from: $0)) }
        )
    }

    private var trips: [Trip] {
        finder.find(origin: commute.origin, dest: commute.dest, nowMin: baseMin,
                    windowMin: Int(commute.window), service: service)
    }

    /// Stations in this route that have no service on the chosen timetable (the
    /// Gilroy branch is weekday-only), so we can explain an empty result.
    private var unservedOnThisDay: [String] {
        let served = Set(store.stations(for: service))
        return [commute.origin, commute.dest].filter { !served.contains($0) }
    }

    var body: some View {
        VStack(spacing: 16) {
            routeCard
            serviceCard
            departCard
            windowCard
            resultsSection
            linksCard
        }
        // Station picker, scoped to this tab's `picking` state.
        .sheet(item: $picking) { field in
            StationPicker(
                title: field == .origin ? "From" : "To",
                stations: store.stations(for: service),
                selected: field == .origin ? commute.origin : commute.dest
            ) { chosen in
                if field == .origin { commute.origin = chosen } else { commute.dest = chosen }
                picking = nil
            }
        }
    }

    // MARK: route selector

    private var routeCard: some View {
        HStack(spacing: 12) {
            stationButton(label: "From", value: commute.origin) { picking = .origin }
            Button {
                let o = commute.origin; commute.origin = commute.dest; commute.dest = o
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.headline)
                    .frame(width: 40, height: 40)
                    .background(Color.accentColor.opacity(0.15), in: Circle())
            }
            .accessibilityLabel("Swap start and destination")
            stationButton(label: "To", value: commute.dest) { picking = .destination }
        }
        .padding()
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 16))
    }

    private func stationButton(label: String, value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(value).font(.headline).foregroundStyle(.primary)
                    .lineLimit(2).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: service day

    private var serviceCard: some View {
        HStack(spacing: 10) {
            Text("Service").font(.subheadline.weight(.medium))
            // `$service` is the shared binding from the root view; writing it there
            // records the manual override that stops the ticker auto-following.
            Picker("Service", selection: $service) {
                ForEach(ServiceDay.allCases) { day in
                    Text(day.label).tag(day)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()   // macOS draws a segmented picker's title; iOS doesn't
            .fixedSize()
            Spacer(minLength: 0)
        }
        .padding()
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: departure time

    private var departCard: some View {
        HStack(spacing: 10) {
            Text("Depart").font(.subheadline.weight(.medium))
            Picker("Depart", selection: $commute.departMode) {
                Text("Now").tag(DepartMode.now)
                Text("At time").tag(DepartMode.at)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if commute.departMode == .at {
                DatePicker("Departure time", selection: pickedTimeBinding,
                           displayedComponents: .hourAndMinute)
                    .labelsHidden()
            }
            Spacer(minLength: 0)
        }
        .padding()
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: window slider

    private var windowCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Look ahead").font(.subheadline.weight(.medium))
                Spacer()
                Text(commute.window == 0 ? "now"
                     : commute.window > 0 ? "next \(Int(commute.window)) min"
                     : "last \(Int(-commute.window)) min")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            // Two hours either way: negative looks back, positive looks ahead.
            Slider(value: $commute.window, in: -120...120, step: 5)
        }
        .padding()
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: results

    @ViewBuilder private var resultsSection: some View {
        if trips.isEmpty {
            emptyState
        } else {
            let durations = trips.map { finder.minutesUntil($0.arriveMin, from: $0.departMin) }
            let fastest = durations.min() ?? 0
            let slowest = durations.max() ?? 0
            VStack(spacing: 12) {
                ForEach(trips) { trip in
                    TripCard(trip: trip, nowMin: baseMin, showCountdown: commute.departMode == .now,
                             finder: finder, origin: commute.origin, dest: commute.dest,
                             fastestMin: fastest, slowestMin: slowest)
                }
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tram").font(.largeTitle).foregroundStyle(.secondary)
            if !unservedOnThisDay.isEmpty {
                let names = unservedOnThisDay.joined(separator: " and ")
                Text("\(names) has no \(service.label.lowercased()) service")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text("The Gilroy branch runs weekdays only. Switch to \(ServiceDay.weekday.label) or pick another station.")
                    .font(.caption).foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            } else {
                let span = Int(commute.window)
                Text(span < 0
                     ? "No trains from \(commute.origin) to \(commute.dest) in the last \(-span) min"
                     : "No trains from \(commute.origin) to \(commute.dest) in the next \(span) min")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text("Try widening the time window or swapping stations.")
                    .font(.caption).foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: caltrain.com links

    private var linksCard: some View {
        HStack(spacing: 12) {
            linkButton(title: "Schedules",
                       systemImage: "tablecells",
                       url: "https://www.caltrain.com/schedules/pdfs?active_tab=route_explorer_tab")
            linkButton(title: "Service Alerts",
                       systemImage: "exclamationmark.triangle",
                       url: "https://www.caltrain.com/schedules/pdfs?active_tab=service_alerts_tab")
        }
    }

    private func linkButton(title: String, systemImage: String, url: String) -> some View {
        Link(destination: URL(string: url)!) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                Text(title).font(.subheadline.weight(.semibold))
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding()
            .frame(maxWidth: .infinity)
            .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 16))
        }
        .tint(.primary)
    }
}

// MARK: - Trip card

// A reusable child view. It receives its data through stored properties; SwiftUI
// re-initializes it (cheap) whenever the parent re-renders with new values.
struct TripCard: View {
    // `let` properties with no default are required init parameters. Swift
    // auto-generates the memberwise initializer for structs — no constructor to
    // write by hand. Callers pass them by label: TripCard(trip:, nowMin:, ...).
    let trip: Trip
    let nowMin: Int
    var showCountdown: Bool = true   // `var` + default value = optional argument
    let finder: TripFinder
    let origin: String
    let dest: String
    /// fastest / slowest ride length across all shown trips, for color-coding
    var fastestMin: Int = 0
    var slowestMin: Int = 0
    // Per-card local state: whether the stop list is expanded. @State persists
    // across re-renders of this card (SwiftUI keeps it tied to the card's identity).
    @State private var expanded = false

    // Signed minutes until departure: negative means the train already left.
    private var minsAway: Int {
        var d = finder.minutesUntil(trip.departMin, from: nowMin)
        if d > 720 { d -= 1440 }   // negative = already departed
        return d
    }
    private var rideMin: Int { finder.minutesUntil(trip.arriveMin, from: trip.departMin) }
    /// The countdown split into three stacked lines: a small word above the
    /// number and the unit below it ("In" / "8" / "mins"). For a train that
    /// already left, the word moves underneath ("3" / "mins" / "ago"), so the
    /// number stays on the middle line in both cases and cards line up.
    /// A tuple return — Swift's built-in way to hand back several values.
    private var countdownParts: (above: String?, value: String, below: String?) {
        if minsAway == 0 { return (nil, "Now", nil) }
        let m = abs(minsAway)
        let unit = m == 1 ? "min" : "mins"
        return minsAway < 0 ? (nil, "\(m)", "\(unit) ago") : ("In", "\(m)", unit)
    }
    /// green for the fastest trip, red for the slowest, blended in between
    private var durationColor: Color {
        // If all trips are the same length (no spread), just show green.
        guard slowestMin > fastestMin else {
            return Color(hue: 0.33, saturation: 0.85, brightness: 0.75)
        }
        // `t` is 0 for the fastest trip, 1 for the slowest. We then interpolate
        // hue from 0.33 (green) down to 0.0 (red) — passing through yellow/orange.
        let t = Double(rideMin - fastestMin) / Double(slowestMin - fastestMin)
        return Color(hue: 0.33 * (1 - t), saturation: 0.85, brightness: 0.75)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Tapping the header toggles `expanded`. `withAnimation` animates any
            // view changes caused by the state change inside its closure.
            Button { withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() } } label: {
                header
            }
            // Only build the detail section when expanded.
            if expanded {
                Divider().padding(.vertical, 10)
                // `.enumerated()` gives (index, leg); `Array(...)` makes it indexable
                // for ForEach. `id: \.offset` is a key path telling ForEach to use
                // the tuple's `offset` (the index) as the identity.
                ForEach(Array(trip.legs.enumerated()), id: \.offset) { idx, leg in
                    if idx > 0 { transferRow(before: trip.legs[idx-1], after: leg) }
                    LegStopsView(leg: leg, origin: origin, dest: dest)
                }
            }
        }
        .padding()
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 16))
    }

    // The collapsed row: countdown/clock on the left, times + train badges right.
    private var header: some View {
        HStack(spacing: 12) {
            // departure: live countdown, or clock time when searching a set time
            VStack(alignment: .leading, spacing: 1) {
                if showCountdown {
                    // Three stacked lines; the optional ones are omitted when nil.
                    // `if let` unwraps an Optional — the body runs only when it
                    // has a value, and `word` is the unwrapped String inside.
                    if let word = countdownParts.above {
                        Text(word).font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(countdownParts.value)
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        // grey out trips that already departed (minsAway < 0)
                        .foregroundStyle(minsAway < 0 ? Color.secondary : Color.accentColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if let word = countdownParts.below {
                        Text(word).font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    // "At time" mode has no countdown to show, and the departure
                    // clock time is already in the depart → arrive row beside
                    // this column — so show ride length here instead of
                    // repeating it. Colored like the badge it replaces: green
                    // for the fastest trip on screen, red for the slowest.
                    Text(TimeFmt.duration(rideMin))
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(durationColor)
                        .lineLimit(1)                                   // never wrap the duration...
                        .fixedSize(horizontal: true, vertical: false)   // ...size to fit it on one line
                    Text("ride").font(.caption2).foregroundStyle(.secondary)
                }
            }
            // Fixed column so cards align. The countdown stacks vertically now,
            // so this only has to fit "mins ago" and the "51 min" duration.
            .frame(width: 68, alignment: .leading)

            // A thin vertical divider line drawn as a 1pt-wide rectangle.
            Rectangle()
                .fill(Color.secondary.opacity(0.18))
                .frame(width: 1, height: 40)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    // depart → arrive clock times. `.monospacedDigit()` keeps digit
                    // widths equal; lineLimit+fixedSize keep each time on one line.
                    Text(TimeFmt.clock(trip.departMin))
                        .font(.subheadline.weight(.semibold)).monospacedDigit()
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    Text(TimeFmt.clock(trip.arriveMin))
                        .font(.subheadline.weight(.semibold)).monospacedDigit()
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    // The color-coded duration badge (green=fast … red=slow).
                    // Only in countdown mode: otherwise the left column is
                    // already showing the duration and this would duplicate it.
                    if showCountdown {
                        Text(TimeFmt.duration(rideMin))
                            .font(.subheadline.weight(.bold)).monospacedDigit()
                            .foregroundStyle(durationColor)
                            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(durationColor.opacity(0.15), in: Capsule())  // pill behind the text
                    }
                }
                // train badges; an arrow between them denotes the transfer
                HStack(spacing: 6) {
                    ForEach(Array(trip.legs.enumerated()), id: \.offset) { i, leg in
                        if i > 0 {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        TypeBadge(type: leg.type, id: leg.trainID)
                    }
                }
            }
            Spacer(minLength: 4)
            // Chevron rotates 180° when expanded — `.rotationEffect` animates
            // because the toggle happened inside `withAnimation`.
            Image(systemName: "chevron.down")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .rotationEffect(.degrees(expanded ? 180 : 0))
        }
        // Makes the whole row (including empty areas) tappable, not just the text.
        .contentShape(Rectangle())
    }

    // A helper returning the "Transfer at X · N min wait" row between two legs.
    // Note it's a function (takes params) rather than a computed property.
    private func transferRow(before: TripLeg, after: TripLeg) -> some View {
        // Positive-modulo wait time across midnight.
        let wait = ((after.depart.min - before.arrive.min) % 1440 + 1440) % 1440
        // `return` is required here because the body has a statement (the `let`)
        // before the view — so it's not a single-expression body.
        return HStack(spacing: 8) {
            Image(systemName: "figure.walk").font(.caption)
            Text("Transfer at \(before.arrive.station) · \(wait) min wait")
                .font(.caption)
            Spacer()
        }
        .foregroundStyle(.orange)
        .padding(.vertical, 6)
    }
}

// A small reusable badge showing a train's type (color + 3-letter code) and number.
struct TypeBadge: View {
    let type: String
    let id: String

    // Computed property mapping the type string to a color. `switch` in Swift
    // must be exhaustive; `default` covers the rest (here, "Local").
    private var color: Color {
        switch type {
        case "Express": return .red
        case "Limited": return .indigo
        case "South County Connector": return .teal
        default: return .blue            // Local
        }
    }
    /// fixed-width 3-letter code so every badge is the same size
    private var code: String {
        switch type {
        case "Express": return "EXP"
        case "Limited": return "LTD"
        case "South County Connector": return "SCC"
        default: return "LOC"
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Text(code)
                .font(.system(size: 10, weight: .heavy))
                .foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(color, in: RoundedRectangle(cornerRadius: 4))
            Text("#\(id)")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)
        }
        .padding(.leading, 3).padding(.trailing, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.10), in: Capsule())
        // `.overlay` draws another view on top; here a faint outline stroke.
        .overlay(Capsule().strokeBorder(color.opacity(0.22), lineWidth: 0.5))
        .fixedSize()
    }
}

// MARK: - All stops for a leg

// The expanded detail: lists each stop on one leg with a dot + time.
struct LegStopsView: View {
    let leg: TripLeg
    let origin: String
    let dest: String

    // Index of the boarding stop within the train's full stop list. `firstIndex`
    // returns Int?; `?? 0` falls back to the start if not found.
    private var fromIdx: Int { leg.allStops.firstIndex { $0.station == leg.depart.station } ?? 0 }
    private var toIdx: Int { leg.allStops.firstIndex { $0.station == leg.arrive.station } ?? leg.allStops.count - 1 }
    /// only the stops actually travelled on this leg (boarding → alighting)
    private var routeStops: [Stop] {
        // Validate the range before slicing to avoid an out-of-bounds crash.
        guard fromIdx <= toIdx, toIdx < leg.allStops.count else { return leg.allStops }
        // `a[x...y]` is a range subscript (inclusive). It yields an ArraySlice,
        // so we wrap it in `Array(...)` to get a fresh [Stop].
        return Array(leg.allStops[fromIdx...toIdx])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                TypeBadge(type: leg.type, id: leg.trainID)
                Text(leg.direction == "NB" ? "Northbound" : "Southbound")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.bottom, 6)

            ForEach(Array(routeStops.enumerated()), id: \.offset) { idx, stop in
                // First and last stops are emphasized (bigger dot, bold text).
                let isEnd = idx == 0 || idx == routeStops.count - 1
                HStack(spacing: 10) {
                    Circle()
                        .fill(isEnd ? Color.accentColor : Color.accentColor.opacity(0.45))
                        .frame(width: isEnd ? 10 : 7, height: isEnd ? 10 : 7)
                        .frame(width: 14)   // outer fixed width keeps dots aligned
                    Text(stop.station)
                        .font(.subheadline)
                        .fontWeight(isEnd ? .semibold : .regular)
                    Spacer()
                    Text(TimeFmt.clock(stop.min))
                        .font(.subheadline.monospacedDigit())
                        .fontWeight(isEnd ? .semibold : .regular)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
                .padding(.vertical, 3)
            }
        }
        .padding(.top, 2)
    }
}

// MARK: - Station picker

// The modal sheet for choosing a station, with a search field.
struct StationPicker: View {
    let title: String
    let stations: [String]
    let selected: String
    // `(String) -> Void` is a callback the parent passes in: "call me with the
    // chosen station". This is how a child communicates results upward.
    let onPick: (String) -> Void
    @State private var query = ""
    // `@Environment(\.dismiss)` reads a built-in action from the environment that
    // closes the sheet. `\.dismiss` is a key path into the environment values.
    @Environment(\.dismiss) private var dismiss

    // Starred stations, persisted across launches and shared by both pickers
    // (From and To) because they read the same @AppStorage key. @AppStorage only
    // stores plain values, not a Set, so we keep one newline-joined string and
    // convert at the edges — station names never contain newlines.
    @AppStorage("favoriteStations") private var favoritesRaw = ""

    private var favorites: Set<String> {
        Set(favoritesRaw.split(separator: "\n").map(String.init))
    }
    private func toggleFavorite(_ s: String) {
        var f = favorites
        // `insert`/`remove` on a Set are the same idea as std::set's.
        if f.contains(s) { f.remove(s) } else { f.insert(s) }
        // Writing favoritesRaw republishes it, so the list re-sorts immediately.
        favoritesRaw = f.sorted().joined(separator: "\n")
    }

    // Filter the list by the search text. `localizedCaseInsensitiveContains`
    // does a user-friendly substring match.
    private var filtered: [String] {
        query.isEmpty ? stations
            : stations.filter { $0.localizedCaseInsensitiveContains(query) }
    }
    // Split the matches into the two sections. Each `filter` keeps the original
    // station order, so within a section the list stays in line order.
    private var favoriteMatches: [String] { filtered.filter { favorites.contains($0) } }
    private var otherMatches: [String] { filtered.filter { !favorites.contains($0) } }

    var body: some View {
        NavigationStack {
            // `List` is a scrollable, styled list (like UITableView). Here it
            // builds a row per filtered station; `id: \.self` uses the string
            // itself as the identity (fine because station names are unique).
            List {
                // Starred stations float to their own section at the top. The
                // section only exists when something matches, so an empty header
                // never shows up.
                if !favoriteMatches.isEmpty {
                    Section("Favorites") {
                        ForEach(favoriteMatches, id: \.self) { row($0) }
                    }
                }
                if !otherMatches.isEmpty {
                    // Unlabeled section when there are no favorites, so the
                    // plain list looks exactly as it did before.
                    Section(favoriteMatches.isEmpty ? "" : "All stations") {
                        ForEach(otherMatches, id: \.self) { row($0) }
                    }
                }
            }
            // Adds the search bar bound to `query`; editing it refilters the list.
            .stationSearchable(text: $query)
            .navigationTitle(title)
            .inlineNavigationBar()
            // Toolbar with a Done button that dismisses the sheet.
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        // Gives the Mac sheet a usable size; no-op on iOS. See Platform.swift.
        .sheetSizing(width: 360, height: 520)
    }

    // One station row: tapping the name picks the station, tapping the star
    // toggles the favorite. Two buttons in a single List row need an explicit
    // button style — the default makes the whole row one tap target, so the
    // star would also trigger the pick.
    private func row(_ s: String) -> some View {
        let isFavorite = favorites.contains(s)
        return HStack(spacing: 12) {
            Button {
                onPick(s)
            } label: {
                HStack {
                    Text(s).foregroundStyle(.primary)
                    Spacer()
                    // Checkmark next to the currently selected station.
                    if s == selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                }
                .contentShape(Rectangle())   // whole width stays tappable
            }
            .buttonStyle(.plain)

            Button {
                toggleFavorite(s)
            } label: {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .foregroundStyle(isFavorite ? Color.yellow : Color.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isFavorite ? "Remove \(s) from favorites" : "Add \(s) to favorites")
        }
    }
}

// `#Preview` renders this view live in Xcode's canvas without running the full
// app. We hand it a fresh ScheduleStore via environmentObject, matching what the
// real app injects. Great for iterating on UI quickly.
#Preview {
    ContentView().environmentObject(ScheduleStore())
}
