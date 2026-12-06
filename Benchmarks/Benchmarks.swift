#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import Foundation
import ListViewKit

private struct BenchmarkItem: Identifiable, Hashable {
    let id: Int
    var revision = 0
}

@MainActor
private struct Context {
    let listView: ListView<BenchmarkItem>
    /// Overrides let a benchmark change one row's height without touching the
    /// registration.
    static var heightOverrides: [Int: CGFloat] = [:]

    init(itemCount: Int) {
        listView = ListView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        listView.rows {
            ListRow(ListRowView.self)
                .height { item, _ in Context.heightOverrides[item.id, default: 44] }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< itemCount).map { BenchmarkItem(id: $0) })
        listView.needsLayout = true
        listView.layoutSubtreeIfNeeded()
    }
}

/// One timed path. Every sample runs against a freshly built `Context`, so no
/// benchmark can be contaminated by a previous one's mutations.
@MainActor
private struct Benchmark {
    let key: String
    let label: String
    let iterations: Int
    let body: (Context, Int) -> Void
}

@main
@MainActor
private enum ListViewKitBenchmarks {
    private static let sampleCount = 3

    private static let benchmarks: [Benchmark] = [
        // Visible-range resolution alone. The offset is written once so the
        // number reflects the binary search and nothing else.
        Benchmark(key: "query", label: "20k visible queries", iterations: 20_000) { context, count in
            let listView = context.listView
            listView.contentOffset.y = listView.maximumContentOffset.y / 2
            for _ in 0 ..< count {
                blackHole(listView.indicesForVisibleRows.count)
            }
        },
        // Content-offset writes alone: what a scroll gesture costs before the
        // list does any row work.
        Benchmark(key: "offset", label: "20k offset writes", iterations: 20_000) { context, count in
            let listView = context.listView
            let maximumOffset = listView.maximumContentOffset.y
            for iteration in 0 ..< count {
                listView.contentOffset.y = maximumOffset * CGFloat(iteration % 997) / 996
            }
        },
        Benchmark(key: "layout", label: "1k scroll layouts", iterations: 1_000) { context, count in
            let listView = context.listView
            let maximumOffset = listView.maximumContentOffset.y
            for iteration in 0 ..< count {
                listView.contentOffset.y = maximumOffset * CGFloat(iteration) / CGFloat(max(1, count - 1))
                listView.layoutSubtreeIfNeeded()
            }
        },
        // A growing streaming response: one item changes height repeatedly
        // without diffing a snapshot.
        Benchmark(key: "update", label: "1k tail item updates", iterations: 1_000) { context, count in
            let itemID = max(0, context.listView.content.count - 1)
            context.listView.setContentOffset(context.listView.minimumContentOffset, animated: false)
            for iteration in 0 ..< count {
                Context.heightOverrides[itemID] = 44 + CGFloat(iteration % 120)
                context.listView.update(BenchmarkItem(id: itemID, revision: iteration + 1))
                context.listView.layoutSubtreeIfNeeded()
            }
        },
        // One new message at a time, the path a chat client takes.
        Benchmark(key: "append", label: "200 appends", iterations: 200) { context, count in
            let listView = context.listView
            for _ in 0 ..< count {
                listView.append(BenchmarkItem(id: listView.content.count))
            }
        },
        // The same growth expressed as a whole-array replacement, which has to
        // diff everything to discover the one new row.
        Benchmark(key: "reapply", label: "200 whole-array applies", iterations: 200) { context, count in
            var items = context.listView.content
            for _ in 0 ..< count {
                items.append(BenchmarkItem(id: items.count))
                context.listView.apply(items)
            }
        },
        // Alternating widths, each invalidating every cached height.
        Benchmark(key: "reflow", label: "20 width reflows", iterations: 20) { context, count in
            let listView = context.listView
            for iteration in 0 ..< count {
                listView.frame.size.width = iteration.isMultiple(of: 2) ? 640 : 800
                listView.needsLayout = true
                listView.layoutSubtreeIfNeeded()
            }
        },
    ]

    static func main() {
        let itemCounts = environmentList("LVK_ITEMS").map { $0.compactMap(Int.init) } ?? [1_000, 10_000, 100_000]
        var selectedKeys = environmentList("LVK_BENCH").map(Set.init)
        // Not a column: tables of their own, printed after the others.
        let reportsFrames = selectedKeys?.remove(framesKey) != nil || selectedKeys == nil
        let reportsAirBuild = selectedKeys?.remove(airbuildKey) != nil || selectedKeys == nil
        if (reportsFrames || reportsAirBuild), selectedKeys?.isEmpty == true {
            if reportsFrames { reportFrames() }
            if reportsAirBuild { reportAirBuild() }
            return
        }
        let selected = benchmarks.filter { selectedKeys?.contains($0.key) ?? true }
        let unknownKeys = (selectedKeys ?? []).subtracting(benchmarks.map(\.key))
        guard unknownKeys.isEmpty, !selected.isEmpty else {
            let known = (benchmarks.map(\.key) + [framesKey, airbuildKey]).joined(separator: ", ")
            let unknown = unknownKeys.sorted().joined(separator: ", ")
            FileHandle.standardError.write(Data("Unknown LVK_BENCH key: \(unknown). Known keys: \(known).\n".utf8))
            exit(1)
        }

        warmUp()

        print("ListViewKit runtime benchmark")
        print("Release configuration; fixed 44pt rows; 800×600 viewport")
        print("")
        print("| Items | Initial layout | " + selected.map(\.label).joined(separator: " | ") + " |")
        print(String(repeating: "| ---: ", count: selected.count + 2) + "|")

        for itemCount in itemCounts {
            var setupSamples: [Double] = []
            var columns: [String] = []
            for benchmark in selected {
                var samples: [Double] = []
                for _ in 0 ..< sampleCount {
                    let (context, setupMilliseconds) = measure { Context(itemCount: itemCount) }
                    setupSamples.append(setupMilliseconds)
                    samples.append(measure { benchmark.body(context, benchmark.iterations) }.1)
                    withExtendedLifetime(context) {}
                }
                columns.append(format(median(samples)))
            }
            print("| \(itemCount) | \(format(median(setupSamples))) ms | " + columns.joined(separator: " ms | ") + " ms |")
        }
        if reportsFrames {
            reportFrames()
        }
        if reportsAirBuild {
            reportAirBuild()
        }
    }

    // MARK: - AirBuild Workloads

    private static let airbuildKey = "airbuild"

    private struct AirBuildItem: Identifiable, Hashable {
        let id: Int
        let kind: Int
        var revision: Int = 0
    }

    /// Representative multi-subview row similar to AirBuild's roster & transcript rows.
    @MainActor
    private final class MultiSubviewRow: ListRowView {
        let titleView = NSView(frame: .zero)
        let subtitleView = NSView(frame: .zero)
        let badgeView = NSView(frame: .zero)
        let dividerView = NSView(frame: .zero)
        var itemID: Int = -1
        var hasBadge: Bool = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            for child in [titleView, subtitleView, badgeView, dividerView] {
                child.wantsLayer = true
                addSubview(child)
            }
        }

        override func prepareForReuse() {
            super.prepareForReuse()
            itemID = -1
            hasBadge = false
            badgeView.isHidden = true
        }

        func configure(id: Int, hasBadge: Bool) {
            itemID = id
            self.hasBadge = hasBadge
            badgeView.isHidden = !hasBadge
        }

        override func layout() {
            super.layout()
            let w = bounds.width
            let h = bounds.height
            titleView.frame = CGRect(x: 16, y: 10, width: max(0, w - 72), height: 18)
            subtitleView.frame = CGRect(x: 16, y: 32, width: max(0, w - 72), height: 16)
            badgeView.frame = CGRect(x: max(0, w - 44), y: 16, width: 28, height: 20)
            dividerView.frame = CGRect(x: 16, y: max(0, h - 1), width: max(0, w - 32), height: 1)
        }
    }

    private struct FrameStats {
        let totalWallMs: Double
        let totalCPUMs: Double
        let frameCount: Int
        let p50Ms: Double
        let p95Ms: Double
        let maxMs: Double
    }

    private static func makeRosterList(showsIndicator: Bool) -> ListView<AirBuildItem> {
        let listView = ListView<AirBuildItem>(frame: CGRect(x: 0, y: 0, width: 420, height: 800))
        listView.showsVerticalScrollIndicator = showsIndicator
        listView.estimatedRowHeight = 64
        listView.rows {
            ListRow(MultiSubviewRow.self)
                .when { $0.kind == 0 }
                .height { _, _ in 32 }
                .configure { row, item, _ in
                    row.configure(id: item.id, hasBadge: false)
                }
            ListRow(MultiSubviewRow.self)
                .when { $0.kind != 0 }
                .height { item, _ in item.id.isMultiple(of: 5) ? 76 : 64 }
                .configure { row, item, _ in
                    row.configure(id: item.id, hasBadge: item.id.isMultiple(of: 3))
                }
        }
        return listView
    }

    private static func makeTranscriptList(registrationCount: Int = 40) -> ListView<AirBuildItem> {
        let listView = ListView<AirBuildItem>(frame: CGRect(x: 0, y: 0, width: 760, height: 800))
        listView.showsVerticalScrollIndicator = false
        listView.estimatedRowHeight = 64
        listView.preparationRange = .viewports(ahead: 0.75, behind: 0.25)
        listView.rowAnimator = ListBouncyAnimator()
        listView.rows {
            for kind in 0 ..< (registrationCount - 1) {
                ListRow(MultiSubviewRow.self)
                    .when { $0.kind == kind }
                    .height { item, _ in CGFloat(48 + (item.id % 5) * 16) }
                    .configure { row, item, _ in
                        row.configure(id: item.id, hasBadge: item.id.isMultiple(of: 4))
                    }
            }
            ListRow(MultiSubviewRow.self)
                .height { item, _ in CGFloat(56 + (item.id % 4) * 18) }
                .configure { row, item, _ in
                    row.configure(id: item.id, hasBadge: false)
                }
        }
        return listView
    }

    private static func runSweep(
        listView: ListView<AirBuildItem>,
        step: CGFloat,
        useSetContentOffset: Bool,
        runLoopTick: Bool
    ) -> FrameStats {
        let maxY = listView.maximumContentOffset.y
        var frameTimes: [Double] = []
        frameTimes.reserveCapacity(Int(ceil(maxY / step)) + 2)
        let wallStart = DispatchTime.now().uptimeNanoseconds
        let cpuStart = threadCPUNanoseconds()
        var y: CGFloat = 0
        while y < maxY {
            y = min(maxY, y + step)
            let frameStart = DispatchTime.now().uptimeNanoseconds
            if useSetContentOffset {
                listView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            } else {
                listView.contentOffset.y = y
            }
            listView.layoutSubtreeIfNeeded()
            if runLoopTick {
                RunLoop.main.run(mode: .default, before: Date())
            }
            let frameEnd = DispatchTime.now().uptimeNanoseconds
            frameTimes.append(Double(frameEnd - frameStart) / 1_000_000)
        }
        let cpuEnd = threadCPUNanoseconds()
        let wallEnd = DispatchTime.now().uptimeNanoseconds
        let sorted = frameTimes.sorted()
        let count = sorted.count
        return FrameStats(
            totalWallMs: Double(wallEnd - wallStart) / 1_000_000,
            totalCPUMs: Double(cpuEnd - cpuStart) / 1_000_000,
            frameCount: count,
            p50Ms: count > 0 ? sorted[count / 2] : 0,
            p95Ms: count > 0 ? sorted[min(count - 1, Int(Double(count) * 0.95))] : 0,
            maxMs: sorted.last ?? 0
        )
    }

    private static func reportAirBuild() {
        let rosterItems = (0 ..< 309).map { AirBuildItem(id: $0, kind: $0.isMultiple(of: 40) ? 0 : 1) }
        let transcript500 = (0 ..< 500).map { AirBuildItem(id: $0, kind: $0 % 40) }
        let transcript2000 = (0 ..< 2_000).map { AirBuildItem(id: $0, kind: $0 % 40) }

        // Warm up once
        do {
            let warm = makeRosterList(showsIndicator: false)
            warm.apply(rosterItems, animated: false)
            warm.layoutSubtreeIfNeeded()
            _ = runSweep(listView: warm, step: 50, useSetContentOffset: true, runLoopTick: false)
        }

        print("")
        print("AirBuild workload microbenchmarks (median of 5 runs)")
        print("")
        print("| Workload | Wall (ms) | CPU (ms) | Frames | p50 (ms) | p95 (ms) | Max (ms) |")
        print("| :--- | ---: | ---: | ---: | ---: | ---: | ---: |")

        let airbuildFilter = ProcessInfo.processInfo.environment["LVK_AIRBUILD_FILTER"]
        let repeatRuns = ProcessInfo.processInfo.environment["LVK_AIRBUILD_RUNS"].flatMap(Int.init) ?? 5

        func measureSingleOp(name: String, runs: Int = repeatRuns, setup: () -> () -> Void) {
            if let airbuildFilter, !name.contains(airbuildFilter) { return }
            var walls: [Double] = []
            var cpus: [Double] = []
            for _ in 0 ..< runs {
                let op = setup()
                let wallStart = DispatchTime.now().uptimeNanoseconds
                let cpuStart = threadCPUNanoseconds()
                op()
                let cpuEnd = threadCPUNanoseconds()
                let wallEnd = DispatchTime.now().uptimeNanoseconds
                walls.append(Double(wallEnd - wallStart) / 1_000_000)
                cpus.append(Double(cpuEnd - cpuStart) / 1_000_000)
            }
            print("| \(name) | \(format(median(walls))) | \(format(median(cpus))) | 1 | \(format(median(walls))) | \(format(median(walls))) | \(format(walls.max() ?? 0)) |")
        }

        func measureSweep(name: String, runs: Int = repeatRuns, run: () -> FrameStats) {
            if let airbuildFilter, !name.contains(airbuildFilter) { return }
            var results: [FrameStats] = []
            for _ in 0 ..< runs {
                results.append(run())
            }
            results.sort { $0.totalWallMs < $1.totalWallMs }
            let m = results[results.count / 2]
            print(
                "| \(name) | \(format(m.totalWallMs)) | \(format(m.totalCPUMs)) | \(m.frameCount) "
                    + "| \(format(m.p50Ms)) | \(format(m.p95Ms)) | \(format(m.maxMs)) |"
            )
        }

        // 1. 309-row cold arrive (apply from empty + layout)
        measureSingleOp(name: "roster-arrive (309 rows, indicator off)") {
            let list = makeRosterList(showsIndicator: false)
            return {
                list.apply(rosterItems, animated: false)
                list.layoutSubtreeIfNeeded()
            }
        }
        measureSingleOp(name: "roster-arrive (309 rows, indicator on)") {
            let list = makeRosterList(showsIndicator: true)
            return {
                list.apply(rosterItems, animated: false)
                list.layoutSubtreeIfNeeded()
            }
        }

        // 2. 309-row high-speed sweep (19k pt end-to-end at 3000pt/s: 120Hz=25pt, 60Hz=50pt)
        measureSweep(name: "roster-sweep 120Hz (309 rows, indicator off)") {
            let list = makeRosterList(showsIndicator: false)
            list.apply(rosterItems, animated: false)
            list.layoutSubtreeIfNeeded()
            return runSweep(listView: list, step: 25, useSetContentOffset: true, runLoopTick: false)
        }
        measureSweep(name: "roster-sweep 120Hz (309 rows, in NSWindow, off)") {
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 420, height: 800),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            let list = makeRosterList(showsIndicator: false)
            window.contentView = list
            list.apply(rosterItems, animated: false)
            list.layoutSubtreeIfNeeded()
            let stats = runSweep(listView: list, step: 25, useSetContentOffset: true, runLoopTick: false)
            withExtendedLifetime(window) {}
            return stats
        }
        measureSweep(name: "roster-sweep 120Hz (309 rows, in NSWindow, on)") {
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 420, height: 800),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            let list = makeRosterList(showsIndicator: true)
            window.contentView = list
            list.apply(rosterItems, animated: false)
            list.layoutSubtreeIfNeeded()
            let stats = runSweep(listView: list, step: 25, useSetContentOffset: true, runLoopTick: false)
            withExtendedLifetime(window) {}
            return stats
        }
        measureSweep(name: "roster-sweep 120Hz (309 rows, indicator on)") {
            let list = makeRosterList(showsIndicator: true)
            list.apply(rosterItems, animated: false)
            list.layoutSubtreeIfNeeded()
            return runSweep(listView: list, step: 25, useSetContentOffset: true, runLoopTick: false)
        }
        measureSweep(name: "roster-sweep 60Hz (309 rows, indicator off)") {
            let list = makeRosterList(showsIndicator: false)
            list.apply(rosterItems, animated: false)
            list.layoutSubtreeIfNeeded()
            return runSweep(listView: list, step: 50, useSetContentOffset: true, runLoopTick: false)
        }
        measureSweep(name: "roster-wheel 120Hz (309 rows, in NSWindow, off)") {
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 420, height: 800),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            let list = makeRosterList(showsIndicator: false)
            window.contentView = list
            list.apply(rosterItems, animated: false)
            list.layoutSubtreeIfNeeded()
            let stats = runWheelSweep(listView: list, step: 25, frames: 750)
            withExtendedLifetime(window) {}
            return stats
        }

        // 3. Transcript arrive & scroll (40 registrations + prepRange + BouncyAnimator)
        measureSingleOp(name: "transcript-arrive (500 rows, 40 regs)") {
            let list = makeTranscriptList()
            return {
                list.apply(transcript500, animated: false)
                list.layoutSubtreeIfNeeded()
            }
        }
        measureSingleOp(name: "transcript-arrive (2000 rows, 40 regs)") {
            let list = makeTranscriptList()
            return {
                list.apply(transcript2000, animated: false)
                list.layoutSubtreeIfNeeded()
            }
        }
        measureSweep(name: "transcript-scroll 120Hz (500 rows, 40 regs + prep + bouncy)") {
            let list = makeTranscriptList()
            list.apply(transcript500, animated: false)
            list.layoutSubtreeIfNeeded()
            return runSweep(listView: list, step: 50, useSetContentOffset: false, runLoopTick: true)
        }
        measureSweep(name: "transcript-scroll 120Hz (2000 rows, 40 regs + prep + bouncy)") {
            let list = makeTranscriptList()
            list.apply(transcript2000, animated: false)
            list.layoutSubtreeIfNeeded()
            return runSweep(listView: list, step: 200, useSetContentOffset: false, runLoopTick: true)
        }

        // 4. Transcript backfill (prepend 50 rows while scrolled mid-list)
        let prepend50 = (-50 ..< 0).map { AirBuildItem(id: $0, kind: abs($0) % 40) }
        measureSingleOp(name: "transcript-backfill (+50 prepend on 500 rows)") {
            let list = makeTranscriptList()
            list.apply(transcript500, animated: false)
            list.layoutSubtreeIfNeeded()
            list.contentOffset.y = list.maximumContentOffset.y / 2
            list.layoutSubtreeIfNeeded()
            let updated = prepend50 + transcript500
            return {
                list.apply(updated, animated: false)
                list.layoutSubtreeIfNeeded()
            }
        }
        measureSingleOp(name: "transcript-backfill (+50 prepend on 2000 rows)") {
            let list = makeTranscriptList()
            list.apply(transcript2000, animated: false)
            list.layoutSubtreeIfNeeded()
            list.contentOffset.y = list.maximumContentOffset.y / 2
            list.layoutSubtreeIfNeeded()
            let updated = prepend50 + transcript2000
            return {
                list.apply(updated, animated: false)
                list.layoutSubtreeIfNeeded()
            }
        }

        // 5. Single-row move-to-top in 309-row list
        var movedRoster = rosterItems
        let lastItem = movedRoster.removeLast()
        movedRoster.insert(lastItem, at: 0)
        measureSingleOp(name: "roster-move-to-top (309 rows, unanimated)") {
            let list = makeRosterList(showsIndicator: false)
            list.apply(rosterItems, animated: false)
            list.layoutSubtreeIfNeeded()
            return {
                list.apply(movedRoster, animated: false)
                list.layoutSubtreeIfNeeded()
            }
        }
        measureSingleOp(name: "roster-move-to-top (309 rows, animated)") {
            let list = makeRosterList(showsIndicator: false)
            list.apply(rosterItems, animated: false)
            list.layoutSubtreeIfNeeded()
            return {
                list.apply(movedRoster, animated: true)
                list.layoutSubtreeIfNeeded()
            }
        }
    }

    private static func runWheelSweep(
        listView: ListView<AirBuildItem>,
        step: Int32,
        frames: Int
    ) -> FrameStats {
        func makeEvent(deltaY: Int32, phase: CGScrollPhase, timestamp: CGEventTimestamp) -> NSEvent? {
            guard let cgEvent = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 1,
                wheel1: deltaY,
                wheel2: 0,
                wheel3: 0
            ) else { return nil }
            cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            cgEvent.timestamp = timestamp
            return NSEvent(cgEvent: cgEvent)
        }
        var frameTimes: [Double] = []
        frameTimes.reserveCapacity(frames)
        var ts: CGEventTimestamp = 1_000_000_000
        let wallStart = DispatchTime.now().uptimeNanoseconds
        let cpuStart = threadCPUNanoseconds()
        if let began = makeEvent(deltaY: 0, phase: .began, timestamp: ts) {
            listView.scrollWheel(with: began)
        }
        for _ in 0 ..< frames {
            ts += 8_333_333
            let frameStart = DispatchTime.now().uptimeNanoseconds
            if let ev = makeEvent(deltaY: -step, phase: .changed, timestamp: ts) {
                listView.scrollWheel(with: ev)
            }
            listView.layoutSubtreeIfNeeded()
            let frameEnd = DispatchTime.now().uptimeNanoseconds
            frameTimes.append(Double(frameEnd - frameStart) / 1_000_000)
        }
        ts += 8_333_333
        if let ended = makeEvent(deltaY: 0, phase: .ended, timestamp: ts) {
            listView.scrollWheel(with: ended)
        }
        listView.cancelCurrentScrolling()
        let cpuEnd = threadCPUNanoseconds()
        let wallEnd = DispatchTime.now().uptimeNanoseconds
        let sorted = frameTimes.sorted()
        let count = sorted.count
        return FrameStats(
            totalWallMs: Double(wallEnd - wallStart) / 1_000_000,
            totalCPUMs: Double(cpuEnd - cpuStart) / 1_000_000,
            frameCount: count,
            p50Ms: count > 0 ? sorted[count / 2] : 0,
            p95Ms: count > 0 ? sorted[min(count - 1, Int(Double(count) * 0.95))] : 0,
            maxMs: sorted.last ?? 0
        )
    }

    private static func threadCPUNanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    }

    // MARK: - Frames

    private static let framesKey = "frames"

    /// What a scroll onto rows that are expensive to measure and to build
    /// costs frame by frame, with and without a preparation range.
    ///
    /// The other columns are totals. This one is about the worst frame: a
    /// row that takes a few milliseconds to measure and a few more to fill
    /// in pays for both in the frame that uncovers it, and two of them
    /// arriving together are a dropped frame however fast the list is.
    private static func reportFrames() {
        print("")
        print("Scrolling onto rows nobody has measured; 3 ms to measure, 4 ms to fill in; 120pt rows, 800×600 viewport")
        print("")
        print("| Scroll | Range | Frames | Mean | Worst | Over 8.3 ms | Rows filled in during layout |")
        print("| ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
        for step in [30, 60, 120, 240] as [CGFloat] {
            for range in [ListPreparationRange.none, .viewports(1.5)] {
                let report = frames(step: step, range: range)
                let name = range == .none ? "none" : "1.5 viewports"
                print(
                    "| \(Int(step)) pt/frame | \(name) | \(report.frames.count) "
                        + "| \(format(report.frames.reduce(0, +) / Double(report.frames.count))) ms "
                        + "| \(format(report.frames.max() ?? 0)) ms "
                        + "| \(report.frames.count(where: { $0 > 8.3 })) | \(report.filledInLayout) |"
                )
            }
        }
    }

    private static func frames(step: CGFloat, range: ListPreparationRange) -> (frames: [Double], filledInLayout: Int) {
        var isInLayout = false
        var filledInLayout = 0
        let listView = ListView<BenchmarkItem>(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        listView.estimatedRowHeight = 120
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in
                    spin(milliseconds: 3)
                    return 120
                }
                .configure { _, _, _ in
                    spin(milliseconds: 4)
                    if isInLayout { filledInLayout += 1 }
                }
        }
        listView.preparationRange = range
        listView.apply((0 ..< 400).map { BenchmarkItem(id: $0) })
        listView.needsLayout = true
        listView.layoutSubtreeIfNeeded()
        // A hand on the list from the start, as there is through any real
        // scroll: deferred measurement waits for it to lift, so every row is
        // still to be measured and what is compared is the layout pass and
        // the range.
        sendWheel(.began, to: listView)
        defer { sendWheel(.ended, to: listView) }
        // It rests there for a moment before the first swipe.
        let rested = Date().addingTimeInterval(0.5)
        while Date() < rested {
            RunLoop.main.run(mode: .default, before: rested)
        }

        filledInLayout = 0
        var frames: [Double] = []
        var offset: CGFloat = 0
        while offset < 24_000 {
            offset += step
            frames.append(measure {
                // The frame: the offset moves and the list lays out.
                isInLayout = true
                listView.contentOffset.y = offset
                listView.layoutSubtreeIfNeeded()
                isInLayout = false
                // What is left of it: the run loop comes round once.
                RunLoop.main.run(mode: .default, before: Date())
            }.1)
        }
        return (frames, filledInLayout)
    }

    private static func sendWheel(_ phase: CGScrollPhase, to listView: ListView<BenchmarkItem>) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0
        ) else { return }
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        guard let wheel = NSEvent(cgEvent: event) else { return }
        listView.scrollWheel(with: wheel)
    }

    private static func spin(milliseconds: Double) {
        let end = DispatchTime.now().uptimeNanoseconds + UInt64(milliseconds * 1_000_000)
        while DispatchTime.now().uptimeNanoseconds < end {}
    }

    private static func warmUp() {
        let context = Context(itemCount: 100)
        for benchmark in benchmarks {
            benchmark.body(context, min(benchmark.iterations, 20))
        }
    }

    private static func environmentList(_ name: String) -> [String]? {
        ProcessInfo.processInfo.environment[name]?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func measure<Result>(_ operation: () -> Result) -> (Result, Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = operation()
        let end = DispatchTime.now().uptimeNanoseconds
        return (result, Double(end - start) / 1_000_000)
    }

    private static func median(_ samples: [Double]) -> Double {
        let sortedSamples = samples.sorted()
        return sortedSamples[sortedSamples.count / 2]
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.3f", value)
    }
}

/// Keeps a measured result from being optimized away without the cost of a
/// running checksum in the timed loop.
@inline(never)
private func blackHole(_ value: some Any) {
    withExtendedLifetime(value) {}
}
#else
// Xcode builds every package product for the test destination, so this
// target has to compile on UIKit platforms even though it only runs on macOS.
@main
enum Benchmarks {
    static func main() {
        print("ListViewKitBenchmarks requires AppKit; run it on macOS.")
    }
}
#endif
