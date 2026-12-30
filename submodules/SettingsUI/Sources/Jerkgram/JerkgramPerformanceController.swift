import Foundation
import UIKit
import Darwin
import Display
import SwiftSignalKit
import AccountContext
import ItemListUI
import TelegramPresentationData
import PresentationDataUtils

struct DiagnosticReport: Equatable {
    enum Status: Equatable {
        case idle, waiting, active, stopped, background, timeout
    }
    var status: Status = .idle
    var clientSession = false
    var duration = 0
    var statistics = JerkgramPerformanceStatistics()

    func text(russian: Bool) -> String {
        let caption: String
        switch self.status {
        case .idle:
            return russian ? "Измерения отключены." : "Measurements are off."
        case .waiting:
            return russian ? "Ожидание подтверждения активности приложения. Измерения ещё не начались." : "Waiting for the app to be active. Measurements have not started."
        case .active:
            caption = self.clientSession ? (russian ? "Измерение приложения" : "Recording app") : (russian ? "Измерение экрана" : "Recording screen")
        case .stopped:
            caption = russian ? "Остановлено" : "Stopped"
        case .background:
            caption = russian ? "Остановлено при переходе в фон" : "Stopped on entering background"
        case .timeout:
            caption = russian ? "Достигнут лимит" : "Time limit reached"
        }
        let locale = Locale(identifier: russian ? "ru_RU" : "en_US")
        func number(_ value: Double?, _ unit: String) -> String {
            guard let value else { return russian ? "нет данных" : "unavailable" }
            return String(format: "%.1f", locale: locale, value) + unit
        }
        let ms = russian ? " мс" : " ms"
        let cpu = number(self.statistics.maxCPUPercent, "%")
        let mean = number(self.statistics.averageCPUPercent, "%")
        let power = "\(self.statistics.lowPowerSamples)/\(self.statistics.powerSamples)"
        let rss = number(self.statistics.peakRSSBytes.map { Double($0) / 1048576.0 }, russian ? " МиБ" : " MiB")
        let latency = number(self.statistics.maxWait.map { $0 * 1000.0 }, ms)
        let interval = number(self.statistics.maxFrameInterval.map { $0 * 1000.0 }, ms)
        let count = self.statistics.intervals
        if russian {
            return "\(caption) · \(self.duration) с\nМакс. CPU (100% = одно ядро) — \(cpu)\nСреднее CPU за сеанс — \(mean)\nЗамеры в режиме энергосбережения — \(power)\nПик RSS с запуска процесса — \(rss)\nМакс. ожидание главной очереди — \(latency)\nМакс. интервал DisplayLink — \(interval)\nЧисло интервалов — \(count)"
        }
        return "\(caption) · \(self.duration) s\nPeak CPU (100% = one core) — \(cpu)\nSession mean CPU — \(mean)\nLow power samples — \(power)\nPeak RSS since process launch — \(rss)\nMax main queue wait — \(latency)\nMax display link interval — \(interval)\nIntervals — \(count)"
    }
}

private final class FrameProbe: NSObject {
    let start = CACurrentMediaTime()
    var statistics = JerkgramPerformanceStatistics()

    @objc func tick(_ link: CADisplayLink) {
        if link.timestamp >= self.start && link.timestamp - self.start < JerkgramPerformanceStatistics.limit {
            self.statistics.recordFrame(link.timestamp)
        }
    }
}

/// One instance per explicit start. The main run loop retains the probe,
/// never this owner. Identity rejects late deliveries from earlier sessions.
private final class DiagnosticRun {
    let page: UUID?
    init(page: UUID?) {
        self.page = page
    }

    let probe = FrameProbe()
    var waitingDeadline: SwiftSignalKit.Timer?
    var timer: DispatchSourceTimer?
    var link: CADisplayLink?
    var foreground: Disposable?

    func invalidate() {
        self.waitingDeadline?.invalidate()
        self.waitingDeadline = nil
        self.timer?.cancel()
        self.timer = nil
        self.foreground?.dispose()
        self.foreground = nil
        self.link?.invalidate()
        self.link = nil
    }
}

// Process metrics have one explicit session across diagnostic page instances.
// No account, controller, content or persistent identifier is retained.
final class DiagnosticActions {
    static let shared = DiagnosticActions()
    let report = ValuePromise(DiagnosticReport(), ignoreRepeated: true)
    private var run: DiagnosticRun?

    func leave(_ page: UUID) {
        if self.run?.page == page { self.stop(.stopped) }
    }

    func clear() {
        guard self.run == nil else { return }
        self.report.set(DiagnosticReport())
    }

    deinit {
        self.run?.invalidate()
    }

    func start(page: UUID?, foreground: Signal<Bool, NoError>) {
        precondition(Thread.isMainThread)
        guard self.run == nil else { return }
        let run = DiagnosticRun(page: page)
        self.run = run
        let subscription = (foreground |> deliverOnMainQueue).startStrict(next: { [weak self, weak run] visible in
            guard let self, let run, self.run === run else { return }
            if visible {
                self.beginSampling(run)
            } else {
                self.stop(.background)
            }
        })
        if self.run === run {
            run.foreground = subscription
            // Normally the foreground value is synchronous. If delayed, the
            // request must still be cancellable and expire without sampling.
            if run.timer == nil {
                let elapsed = CACurrentMediaTime() - run.probe.start
                let remaining = max(0, JerkgramPerformanceStatistics.limit - elapsed)
                let deadline = SwiftSignalKit.Timer(timeout: remaining, repeat: false, completion: { [weak self, weak run] in
                    guard let self, let run, self.run === run, run.timer == nil else { return }
                    self.stop(.timeout)
                }, queue: .mainQueue())
                run.waitingDeadline = deadline
                deadline.start()
                self.report.set(DiagnosticReport(status: .waiting, clientSession: run.page == nil))
            }
        } else {
            // The foreground signal may have synchronously emitted false.
            subscription.dispose()
        }
    }

    private func beginSampling(_ run: DiagnosticRun) {
        guard run.timer == nil else { return }
        run.waitingDeadline?.invalidate()
        run.waitingDeadline = nil
        let start = run.probe.start
        guard CACurrentMediaTime() - start < JerkgramPerformanceStatistics.limit else {
            self.stop(.timeout)
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        run.timer = timer
        let pulse = DispatchSemaphore(value: 1)
        timer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self, weak run] in
            // Do not queue more probes if the main thread is blocked.
            guard run != nil, pulse.wait(timeout: .now()) == .success else { return }
            var usage = rusage()
            let success = CACurrentMediaTime() - start < JerkgramPerformanceStatistics.limit && getrusage(RUSAGE_SELF, &usage) == 0
            let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000.0
            let rss = Int64(usage.ru_maxrss)
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            let sent = CACurrentMediaTime()
            DispatchQueue.main.async { [weak self, weak run] in
                defer { pulse.signal() }
                guard let self, let run, self.run === run else { return }
                let now = CACurrentMediaTime()
                if now - start >= JerkgramPerformanceStatistics.limit {
                    self.stop(.timeout)
                    return
                }
                run.probe.statistics.recordSample(time: sent, cpuSeconds: success ? cpu : nil, peakRSS: success ? rss : nil, delivered: now, lowPower: lowPower)
                self.report.set(DiagnosticReport(status: .active, clientSession: run.page == nil, duration: Int(now - start), statistics: run.probe.statistics))
            }
        }
        timer.resume()
        let link = CADisplayLink(target: run.probe, selector: #selector(FrameProbe.tick(_:)))
        run.link = link
        link.add(to: .main, forMode: .common)
        self.report.set(DiagnosticReport(status: .active, clientSession: run.page == nil))
    }

    func stop(_ status: DiagnosticReport.Status) {
        guard let run = self.run else { return }
        self.run = nil
        run.invalidate()
        let duration = min(JerkgramPerformanceStatistics.limit, CACurrentMediaTime() - run.probe.start)
        self.report.set(DiagnosticReport(status: status, clientSession: run.page == nil, duration: Int(duration), statistics: run.probe.statistics))
    }
}

#if DEBUG || JERKGRAM_PERF_AUDIT
private struct DiagnosticEntry: ItemListNodeEntry {
    let stableId: Int32
    let section: ItemListSectionId
    let text: String
    enum Action: Equatable { case screen, client, stop, clear }
    let action: Action?

    static func < (lhs: Self, rhs: Self) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        guard let action = self.action else {
            return ItemListTextItem(presentationData: presentationData, text: .plain(self.text), sectionId: self.section)
        }
        let perform = arguments as! (Action) -> Void
        return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: self.text, kind: action == .stop || action == .clear ? .destructive : .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
            perform(action)
        })
    }
}

func jerkgramPerformanceController(context: AccountContext) -> JerkgramPageController {
    let actions = DiagnosticActions.shared
    let page = UUID()
    let foreground = context.sharedContext.applicationBindings.applicationInForeground
    let perform: (DiagnosticEntry.Action) -> Void = { action in
        switch action {
        case .screen: actions.start(page: page, foreground: foreground)
        case .client: actions.start(page: nil, foreground: foreground)
        case .stop: actions.stop(.stopped)
        case .clear: actions.clear()
        }
    }
    let signal = combineLatest(context.sharedContext.presentationData, actions.report.get())
    |> deliverOnMainQueue
    |> map { data, report -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let strings = JerkgramSettingsStrings(language: data.strings.baseLanguageCode)
        let russian = strings.russian
        let presentation = ItemListPresentationData(data)
        let title = strings.diagnostics
        let explanation = russian
            ? "До 10 минут. Сеанс приложения продолжается после выхода с этого экрана. Вернитесь сюда, чтобы остановить его или посмотреть отчёт. При переходе в фон замеры прекращаются. Последний отчёт хранится только в памяти. Содержимое не собирается, данные не отправляются. Интервалы DisplayLink не измеряют фактический FPS."
            : "Up to 10 minutes. An app session continues after leaving this screen. Return here to stop it or view the report. Backgrounding stops measurement. Only the latest report stays in memory. No content is collected and no data is sent. Display link intervals do not measure rendered FPS."
        var entries = [DiagnosticEntry(stableId: 0, section: 0, text: explanation, action: nil)]
        let canStop = report.status == .active || report.status == .waiting
        if canStop {
            entries.append(DiagnosticEntry(stableId: 1, section: 0, text: russian ? "Остановить" : "Stop", action: .stop))
        } else {
            entries.append(DiagnosticEntry(stableId: 2, section: 0, text: russian ? "Измерять только этот экран" : "Measure this screen only", action: .screen))
            entries.append(DiagnosticEntry(stableId: 3, section: 0, text: russian ? "Начать сеанс для всего приложения" : "Start app session", action: .client))
        }
        entries.append(DiagnosticEntry(stableId: 4, section: 0, text: report.text(russian: russian), action: nil))
        if report.status != .idle && !canStop {
            entries.append(DiagnosticEntry(stableId: 5, section: 0, text: russian ? "Удалить отчёт" : "Clear report", action: .clear))
        }
        let state = ItemListControllerState(presentationData: presentation, title: .text(title), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back))
        let list = ItemListNodeState(presentationData: presentation, entries: entries, style: .blocks, animateChanges: false)
        return (state, (list, perform))
    }
    let controller = JerkgramPageController(context: context, state: signal)
    controller.didDisappear = { _ in
        actions.leave(page)
    }
    return controller
}
#endif
