import UIKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import PeerInfoCommon
import Display
import SwiftSignalKit
import LegacyMediaPickerUI
import ZipArchive
import ChatPresentationInterfaceState

extension ChatControllerImpl: ConversationExportSource {
    public func canExportConversation(context: AccountContext, peerId: EnginePeer.Id) -> Bool {
        return self.context.account === context.account && self.chatLocation.peerId == peerId
            && self.presentationInterfaceState.renderedPeer?.peer?.id == peerId && self.canExportConversation
    }

    var canExportConversation: Bool {
        guard case let .peer(id) = chatLocation, id != context.account.peerId, id.namespace != Namespaces.Peer.SecretChat,
              context.account.jerkgramArchiveAccessAllowed,
              !presentationInterfaceState.copyProtectionEnabled, !presentationInterfaceState.myCopyProtectionEnabled,
              presentationInterfaceState.subject == nil else { return false }
        return true
    }

    public func exportConversation(from profile: ViewController) {
        guard let peer = presentationInterfaceState.renderedPeer?.peer, canExportConversation(context: context, peerId: peer.id) else { return }
        let peerId = peer.id
        JGChatExport.open(context: context, peer: EnginePeer(peer), from: profile) { [weak self] in
            guard let self else { return false }
            return self.canExportConversation(context: self.context, peerId: peerId)
        }
    }
}

private final class JGChatExport: UIViewController {
    private let context: AccountContext
    private let peer: EnginePeer
    private let sourceAvailable: () -> Bool
    private let protection = MetaDisposable()
    private let ru: Bool
    private var saved = false
    private var allowed = false
    private var ready: PreparedDocumentExport?
    private var presentation: PreparedExportPresentation?
    private let owner = MetaDisposable()

    private init(context: AccountContext, peer: EnginePeer, sourceAvailable: @escaping () -> Bool) {
        self.context = context
        self.ru = context.sharedContext.currentPresentationData.with { $0.strings.jerkgram.languageCode.hasPrefix("ru") }
        self.peer = peer
        self.sourceAvailable = sourceAvailable
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { return nil }

    static func open(context: AccountContext, peer: EnginePeer, from profile: ViewController, sourceAvailable: @escaping () -> Bool) {
        guard let revision = context.account.jerkgramArchiveRevision, sourceAvailable(), let window = profile.viewIfLoaded?.window,
              let root = window.rootViewController, root.viewIfLoaded?.window === window,
              root.presentedViewController == nil, !root.isBeingDismissed else { return }
        let controller = JGChatExport(context: context, peer: peer) {
            context.account.jerkgramArchiveRevision == revision && sourceAvailable()
        }
        (profile as? ProfileDecorationSource)?.configureDecorationBackground(controller.surface)
        controller.isModalInPresentation = true
        root.present(controller, animated: true)
    }

    private var available: Bool { allowed && sourceAvailable() }

    private let format = UISegmentedControl(items: ["HTML", "JSON"])
    private let start = UIDatePicker(), end = UIDatePicker()
    private let download = UISwitch()
    private let media = [UISwitch(), UISwitch(), UISwitch(), UISwitch()]
    private let status = UILabel(), run = UIButton(type: .system)
    private let cancel = UIButton(type: .system)
    private let activity = UIActivityIndicatorView(style: .medium)
    private let progress = UIProgressView(progressViewStyle: .default)
    private let task = MetaDisposable()
    private var writer: JGConversationWriter?
    private let queue = DispatchQueue(label: "Jerkgram.ChatExport", qos: .utility)

    // UIKit sheet, outside Telegram's navigation inheritance. It borrows
    // the profile's material while attached. No export state is rebuilt.
    private lazy var surface = JerkgramSettingsNodeSurface(container: { [weak self] in
        self?.viewIfLoaded
    }, updateContent: { [weak self] in
        self?.refreshMaterial()
    })
    private var rowLabels: [UILabel] = []
    private let appearance = MetaDisposable()
    private let scroll = UIScrollView()

    // Take Dynamic Type's nominal size first. A fitted custom face must
    // never become the input of another metrics pass.
    @objc private func refreshFonts() {
        func font(_ style: UIFont.TextStyle) -> UIFont {
            let preferred = UIFont.preferredFont(forTextStyle: style, compatibleWith: traitCollection)
            return Font.jerkgramReplacement(preferred.pointSize, weight: .regular) ?? preferred
        }
        let body = font(.body)
        for label in rowLabels { label.font = body }
        for button in [run, cancel] { button.titleLabel?.font = body }
        status.font = font(.subheadline)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if isViewLoaded, previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            refreshFonts()
        }
    }

    @objc private func refreshMaterial() {
        let theme = context.sharedContext.currentPresentationData.with { $0.theme }
        overrideUserInterfaceStyle = theme.overallDarkAppearance ? .dark : .light
        view.backgroundColor = theme.list.itemBlocksBackgroundColor
        view.tintColor = theme.list.itemAccentColor
        for label in rowLabels + [status] { label.textColor = theme.list.itemPrimaryTextColor }
        for item in media + [download] { item.onTintColor = theme.list.itemCheckColors.fillColor }
        activity.color = theme.list.itemAccentColor
        progress.progressTintColor = theme.list.itemAccentColor
        scroll.backgroundColor = surface.mountedTheme(for: theme)?.list.itemBlocksBackgroundColor ?? .clear
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        surface.willAppear()
        refreshMaterial()
        appearance.set((context.sharedContext.presentationData |> deliverOnMainQueue).start(next: { [weak self] _ in
            self?.refreshMaterial()
        }))
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        appearance.set(nil)
        surface.didDisappear()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let theme = context.sharedContext.currentPresentationData.with { $0.theme }
        overrideUserInterfaceStyle = theme.overallDarkAppearance ? .dark : .light
        view.backgroundColor = theme.list.itemBlocksBackgroundColor
        view.tintColor = theme.list.itemAccentColor
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20)
        ])
        func label(_ text: String) -> UILabel {
            let item = UILabel()
            item.numberOfLines = 0
            item.text = text
            item.textColor = theme.list.itemPrimaryTextColor
            rowLabels.append(item)
            return item
        }
        func row(_ title: String, _ control: UIControl) {
            let text = label(title)
            text.isAccessibilityElement = false
            control.accessibilityLabel = title
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
            let line = UIStackView(arrangedSubviews: [text, control])
            line.alignment = .center
            line.distribution = .equalSpacing
            line.spacing = 8
            stack.addArrangedSubview(line)
        }
        format.selectedSegmentIndex = 0
        row(ru ? "Экспорт чата" : "Export Chat", format)
        for picker in [start, end] {
            picker.datePickerMode = .date
            picker.preferredDatePickerStyle = .compact
            picker.locale = Locale(identifier: ru ? "ru" : "en")
            picker.maximumDate = Date()
        }
        start.date = Date(timeIntervalSince1970: 1375315200)
        row(ru ? "С" : "From", start)
        row(ru ? "По" : "Through", end)
        let names = ru ? ["Фото", "Видео и кружки", "Аудио и голосовые", "Другие файлы"] : ["Photos", "Videos and video messages", "Audio and voice messages", "Other files"]
        for (name, item) in zip(names, media) {
            row(name, item)
            item.onTintColor = theme.list.itemCheckColors.fillColor
            item.addTarget(self, action: #selector(selectionChanged), for: .valueChanged)
        }
        row(ru ? "Загрузить недостающие" : "Download missing files", download)
        download.onTintColor = theme.list.itemCheckColors.fillColor
        selectionChanged()
        status.text = ru
            ? "Локальная копия облачной истории. По умолчанию вложения из кэша. Загрузка может потребовать много трафика. Защищённые и исчезающие сообщения пропускаются. ZIP без пароля."
            : "Local copy of cloud history. Attachments come from the cache by default. Downloads may use substantial data. Protected and disappearing messages are skipped. The ZIP has no password."
        activity.color = theme.list.itemAccentColor
        activity.hidesWhenStopped = true
        progress.progressTintColor = theme.list.itemAccentColor
        progress.isHidden = true
        stack.addArrangedSubview(progress)
        status.numberOfLines = 0
        status.textColor = theme.list.itemPrimaryTextColor
        let statusLine = UIStackView(arrangedSubviews: [activity, status])
        statusLine.spacing = 8
        statusLine.alignment = .center
        stack.addArrangedSubview(statusLine)
        for button in [run, cancel] {
            button.titleLabel?.numberOfLines = 0
        }
        cancel.setTitle(ru ? "Отмена" : "Cancel", for: .normal)
        cancel.addTarget(self, action: #selector(stop), for: .touchUpInside)
        run.setTitle(ru ? "Подготовить архив" : "Prepare archive", for: .normal)
        run.addTarget(self, action: #selector(begin), for: .touchUpInside)
        stack.addArrangedSubview(run)
        stack.addArrangedSubview(cancel)
        refreshFonts()
        for name in [Font.jerkgramDidChange, UIAccessibility.boldTextStatusDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(self.refreshFonts), name: name, object: nil)
        }
        run.isEnabled = false
        owner.set((context.sharedContext.activeAccountContexts
        |> deliverOnMainQueue).start(next: { [weak self] state in
            guard let self, !self.saved else { return }
            if state.primary?.account !== self.context.account || !self.sourceAvailable() {
                self.stop()
            }
        }))
        protection.set((context.account.jerkgramArchiveCopyAccess(chats: [peer.id.toInt64()])
        |> deliverOnMainQueue).start(next: { [weak self] permitted in
            guard let self else { return }
            self.allowed = permitted
            if self.saved { return }
            if !self.allowed {
                self.writer?.cancelled.cancel()
                self.task.set(nil)
                self.fail(self.ru ? "Копирование запрещено." : "Copying is restricted.")
            }
            self.run.isEnabled = self.available && (self.writer == nil || self.ready != nil)
        }))
    }
    deinit {
        if let presentation { DispatchQueue.main.async { presentation.revoke() } }
        appearance.dispose()
        protection.dispose()
        owner.dispose()
        writer?.cancelled.cancel()
        task.dispose()
    }

    @objc private func stop() {
        presentation?.revoke()
        presentation = nil
        writer?.cancelled.cancel()
        writer = nil
        ready = nil
        task.dispose()
        protection.dispose()
        owner.dispose()
        if let parent = presentingViewController, parent.presentedViewController === self {
            parent.dismiss(animated: true)
        } else {
            dismiss(animated: true)
        }
    }

    @objc private func selectionChanged() {
        download.isEnabled = writer == nil && media.contains(where: { $0.isOn })
    }

    private func showDownload(_ completed: Int, total: Int) {
        guard total > 0 else { return }
        progress.isHidden = false
        progress.setProgress(Float(completed) / Float(total), animated: false)
    }

    @objc private func begin() {
        if saved { stop(); return }
        guard available else { fail(ru ? "Чат недоступен для экспорта." : "This chat is unavailable for export."); return }
        if let ready, let job = writer {
            // Present directly from this attached form. A system alert followed
            // by dismiss() could dismiss only the alert, leaving the form on top.
            let presentation = PreparedExportPresentation(interrupted: { [weak self, weak job] attempt in
                guard let self, let job, self.writer === job, self.presentation === attempt, !self.saved else { return }
                guard self.available else { self.stop(); return }
                self.resetPreparation()
                self.status.text = self.ru
                    ? "«Файлы» не подтвердили сохранение. Проверьте папку назначения перед повторной подготовкой."
                    : "Files did not confirm the save. Check the destination before preparing another archive."
            })
            self.presentation = presentation
            self.ready = nil
            self.run.isEnabled = false
            if !ready.requestPresentation(from: self, dark: overrideUserInterfaceStyle == .dark, presentation: presentation, completion: { [weak self] urls in
                guard let self, self.writer === job, self.presentation === presentation else { return }
                self.presentation = nil
                guard self.available else { self.stop(); return }
                // Files owns the single-use directory even on cancellation.
                guard !urls.isEmpty else {
                    self.resetPreparation()
                    self.status.text = self.ru ? "Сохранение отменено." : "Saving cancelled."
                    return
                }
                self.run.isEnabled = true
                self.saved = true
                self.status.text = (self.ru ? "Архив сохранён\n" : "Archive saved\n") + job.report
                self.run.setTitle(self.ru ? "Готово" : "Done", for: .normal)
                self.cancel.isHidden = true
            }) {
                self.presentation = nil
                guard ready.isReadyForExport else {
                    self.fail(self.ru ? "Подготовьте архив заново." : "Prepare the archive again.")
                    return
                }
                self.ready = ready
                self.run.isEnabled = self.available
                status.text = (ru ? "Не удалось открыть «Файлы». Повторите сохранение.\n" : "Could not open Files. Try saving again.\n") + job.report
            }
            return
        }
        guard self.writer == nil else { return }
        let calendar = Calendar.current
        let lower = calendar.startOfDay(for: start.date)
        guard let upper = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: end.date)), upper > lower else { status.text = ru ? "Дата начала позже даты окончания." : "The start date is after the end date."; return }
        for item: UIControl in (media as [UIControl]) + [format, start, end, download, run] { item.isEnabled = false }
        let job = JGConversationWriter(context: context, peer: peer.id, name: peer.compactDisplayTitle, lower: Int32(clamping: Int(lower.timeIntervalSince1970)), upper: Int32(clamping: Int(upper.timeIntervalSince1970)), html: format.selectedSegmentIndex == 0, selection: media.map { $0.isOn }, ru: ru)
        self.writer = job
        job.phase = { [weak self, weak job] text in
            DispatchQueue.main.async {
                guard let self, let job, self.writer === job, !job.cancelled.isCancelled else { return }
                self.status.text = text
            }
        }
        job.download = download.isOn && job.selection.contains(true)
        activity.startAnimating()
        page(job, cursor: 0, text: ru ? "Запрашиваем историю…" : "Requesting history…")
    }

    private func fail(_ reason: String? = nil) {
        resetPreparation()
        let detail = reason ?? (ru ? "Проверьте соединение и свободное место." : "Check your connection and free storage.")
        status.text = (ru ? "Экспорт не завершён. " : "Export failed. ") + detail
    }

    private func resetPreparation() {
        presentation?.revoke()
        presentation = nil
        task.set(nil)
        activity.stopAnimating()
        progress.isHidden = true
        writer?.cancelled.cancel()
        writer = nil
        ready = nil
        for item: UIControl in (media as [UIControl]) + [format, start, end, download] { item.isEnabled = true }
        selectionChanged()
        run.isEnabled = available
        run.setTitle(ru ? "Подготовить архив" : "Prepare archive", for: .normal)
    }

    private func page(_ job: JGConversationWriter, cursor: Int32, text: String) {
        guard !job.cancelled.isCancelled, available else { fail(); return }
        status.text = text
        task.set((job.context.engine.messages.exportHistoryPage(peerId: job.peer, offset: cursor, until: TimeInterval(job.upper) > Date().timeIntervalSince1970 ? 0 : job.upper)
        |> timeout(90, queue: .mainQueue(), alternate: .single(nil))
        |> deliverOnMainQueue).start(next: { [weak self] page in
            guard let self, !job.cancelled.isCancelled else { return }
            guard let (messages, next) = page else { self.fail(self.ru ? "Не удалось получить историю чата." : "Could not load chat history."); return }
            guard self.writer === job, self.available, next == 0 || (next > 0 && (cursor == 0 || next < cursor)) else {
                self.fail()
                return
            }
            self.queue.async { [weak self] in
                guard !job.cancelled.isCancelled else { return }
                do {
                    try job.append(messages)
                    // Dates can be out of order within a page. An isolated
                    // old row cannot terminate the rest of the selection.
                    let more = next != 0 && (messages.isEmpty || messages.contains { $0.timestamp >= job.lower })
                    DispatchQueue.main.async {
                        guard let self, self.writer === job, !job.cancelled.isCancelled else { return }
                        self.prepare(job, cursor: more ? next : 0)
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard let self, self.writer === job else { return }
                        self.fail(self.ru ? "Проверьте свободное место." : "Check your free storage.")
                    }
                }
            }
        }))
    }

    private func prepare(_ job: JGConversationWriter, cursor: Int32) {
        let pool = DisposableSet()
        task.set(pool)
        let total = job.requests.count
        let ru = self.ru
        var next = 0, finished = 0
        let controller = { [weak self] in self }
        func schedule() {
            guard let self = controller(), !job.cancelled.isCancelled else { pool.dispose(); return }
            guard self.available else { job.cancelled.cancel(); pool.dispose(); self.fail(); return }
            if finished == total {
                pool.dispose()
                self.write(job, cursor: cursor)
                return
            }
            self.showDownload(finished, total: total)
            self.status.text = ru
                ? "Загрузка · \(finished) из \(total)\nВыбрано вложений · \(job.plans.count)"
                : "Downloading · \(finished) of \(total)\nSelected attachments · \(job.plans.count)"
            guard next < total else { return }
            let (id, signal) = job.requests[next]
            next += 1
            pool.add((signal |> take(1) |> deliverOnMainQueue).start(next: { reason in
                DispatchQueue.main.async {
                    guard !job.cancelled.isCancelled else { return }
                    if !reason.isEmpty { job.failures[id] = reason }
                    finished += 1
                    schedule()
                }
            }))
        }
        for _ in 0 ..< max(1, min(3, total)) { schedule() }
    }

    private func write(_ job: JGConversationWriter, cursor: Int32) {
        progress.isHidden = true
        queue.async { [weak self] in
            do {
                guard !job.cancelled.isCancelled else { return }
                try job.renderPage()
                if cursor != 0 {
                    let text = job.ru ? "Сообщения · \(job.count)   Вложения · \(job.attachments)" : "Messages · \(job.count)   Attachments · \(job.attachments)"
                    DispatchQueue.main.async {
                        guard let self, self.writer === job, !job.cancelled.isCancelled else { return }
                        self.page(job, cursor: cursor, text: text)
                    }
                    return
                }
                job.phase(job.ru ? "Запись сообщений и вложений…" : "Writing messages and attachments…")
                let url = try job.finish()
                let result = job.report
                DispatchQueue.main.async {
                    guard let self, !job.cancelled.isCancelled, self.writer === job else { return }
                    guard self.available else { self.fail(self.ru ? "Чат недоступен для экспорта." : "This chat is unavailable for export."); return }
                    self.activity.stopAnimating()
                    let summary = job.missing + job.reducedCount + job.skipped > 0
                        ? (self.ru ? "Есть пропуски или замены" : "Some items were skipped or replaced")
                        : (self.ru ? "Архив проверен" : "Archive verified")
                    self.status.text = summary + "\n" + result
                    self.ready = url
                    self.run.setTitle(self.ru ? "Сохранить в «Файлы»" : "Save to Files", for: .normal)
                    self.run.isEnabled = true
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.writer === job else { return }
                    self.fail(self.ru ? "Проверьте свободное место." : "Check your free storage.")
                }
            }
        }
    }
}

private final class JGConversationWriter {
    let context: AccountContext
    let peer: EnginePeer.Id
    let name: String
    let lower: Int32, upper: Int32
    let html: Bool
    let selection: [Bool]
    let ru: Bool
    let cancelled = Progress(totalUnitCount: 1)
    private var workspace: JGMediaWorkspace?
    private var pageCount = 0
    private var rows: [[String: Any]] = []
    private(set) var attachments = 0
    private(set) var count = 0, skipped = 0, missing = 0
    private let iso = ISO8601DateFormatter()

    init(context: AccountContext, peer: EnginePeer.Id, name: String, lower: Int32, upper: Int32, html: Bool, selection: [Bool], ru: Bool = true) {
        self.ru = ru
        self.context = context; self.peer = peer; self.name = name
        self.lower = lower; self.upper = upper; self.html = html; self.selection = selection
    }
    // Raw nested timers are flagged on the private export projection in
    // TelegramCore. Apply the same gate before any MediaBox lookup or fetch.
    private func eligible(_ message: EngineRawMessage) -> Bool {
        message.id.peerId == peer && message.isEligibleForConversationExport
    }

    private func kind(_ file: TelegramMediaFile) -> Int {
        file.isVideo || file.isInstantVideo ? 1 : (file.isVoice || file.isMusic ? 2 : 3)
    }

    var download = false
    var failures: [EngineRawMediaResourceId: String] = [:]
    var phase: (String) -> Void = { _ in }
    private var reasons: [String: Int] = [:]
    private(set) var reducedCount = 0
    var report: String {
        let detail = reasons.keys.sorted().map { "\($0) · \(reasons[$0] ?? 0)" }
        let totals = ru
            ? ["Сообщения · \(count)   Пропущено · \(skipped)", "Нет файлов · \(missing)   Уменьшено · \(reducedCount)"]
            : ["Messages · \(count)   Skipped · \(skipped)", "Missing files · \(missing)   Reduced · \(reducedCount)"]
        return (totals + detail).joined(separator: "\n")
    }
    struct Plan {
        let resources: [EngineRawMediaResource]
        let relative: String
        let filename: String
        let expectedSize: Int64?
    }
    var plans: [Plan] = []
    var requests: [(EngineRawMediaResourceId, Signal<String, NoError>)] = []
    private var seen = Set<EngineRawMediaResourceId>()
    private static func photoResources(_ image: TelegramMediaImage) -> [EngineRawMediaResource] {
        return image.representations.enumerated().sorted { lhs, rhs in
            let a = lhs.element.dimensions
            let b = rhs.element.dimensions
            let left = Int64(max(0, a.width)) * Int64(max(0, a.height))
            let right = Int64(max(0, b.width)) * Int64(max(0, b.height))
            return left == right ? lhs.offset < rhs.offset : left > right
        }.map { $0.element.resource }
    }

    private func enqueue(_ resource: EngineRawMediaResource, message: EngineRawMessage, media: EngineRawMedia) {
        guard download, !cancelled.isCancelled, seen.insert(resource.id).inserted else { return }
        let storage = context.engine.resources
        let ru = self.ru
        if storage.completedResourceStoragePath(id: EngineMediaResource.Id(resource.id)) != nil {
            // MediaBox treats this path as complete. Never remove a user's
            // cache entry to force a fetch. renderPage verifies actual bytes.
            failures[resource.id] = ru ? "Файл в кэше неполный или недоступен" : "Cached file incomplete or unavailable"
            return
        }
        let content: MediaResourceUserContentType
        if let file = media as? TelegramMediaFile {
            content = MediaResourceUserContentType(file: file)
        } else {
            content = .image
        }
        let reference = AnyMediaReference.message(message: MessageReference(message), media: media)
        let transfer: Signal<String, NoError> = storage.fetch(reference: reference.resourceReference(resource), userLocation: .other, userContentType: content)
        |> filter { _ in false }
        |> map { _ in "" }
        |> `catch` { _ -> Signal<String, NoError> in .single(ru ? "Ошибка загрузки" : "Download failed") }
        |> then(.single(""))
        |> timeout(180, queue: .mainQueue(), alternate: .single(ru ? "Истекло время загрузки" : "Download timed out"))
        requests.append((resource.id, transfer))
    }

    func append(_ messages: [EngineRawMessage]) throws {
        if workspace == nil {
            guard let lease = JGMediaWorkspace() else { throw CocoaError(.fileWriteUnknown) }
            try FileManager.default.createDirectory(at: lease.directory.appendingPathComponent("chat/media"), withIntermediateDirectories: true)
            workspace = lease
        }
        for message in messages.reversed() where message.timestamp >= lower && message.timestamp < upper {
            guard !cancelled.isCancelled else { throw CocoaError(.userCancelled) }
            guard eligible(message) else { skipped += 1; continue }
            let author = message.author.map { EnginePeer($0).compactDisplayTitle } ?? ""
            let date = iso.string(from: Date(timeIntervalSince1970: Double(message.timestamp)))
            let id = message.id.id
            var row: [String: Any] = ["id": id, "type": message.media.contains(where: { $0 is TelegramMediaAction }) ? "service" : "message", "date": date, "date_unixtime": String(message.timestamp), "from": author, "text": message.text]
            if let from = message.author { row["from_id"] = String(from.id.toInt64()) }
            if let group = message.groupingKey { row["grouped_id"] = String(group) }
            if let thread = message.threadId { row["thread_id"] = String(thread) }
            if let forward = message.forwardInfo {
                row["forwarded_from"] = forward.author.map { EnginePeer($0).compactDisplayTitle } ?? forward.authorSignature
            }
            var body = "<article id=\"message\(id)\"><time>\(date)</time> <b>\(escape(author))</b>"
            if let reply = message.attributes.compactMap({ $0 as? ReplyMessageAttribute }).first {
                row["reply_to_message_id"] = reply.messageId.id
                row["reply_to_peer_id"] = String(reply.messageId.peerId.toInt64())
                if reply.messageId.peerId == peer { body += " <a href=\"#message\(reply.messageId.id)\">↩ \(reply.messageId.id)</a>" }
            }
            body += "<p>\(escape(message.text))</p>"
            let firstPlan = plans.count
            for (index, media) in message.media.enumerated() {
                let resources: [EngineRawMediaResource]
                let filename: String
                let expectedSize: Int64?
                if selection[0], let image = media as? TelegramMediaImage {
                    resources = Self.photoResources(image)
                    filename = "photo.jpg"
                    expectedSize = nil
                } else if let file = media as? TelegramMediaFile, selection[kind(file)] {
                    resources = [file.resource]
                    expectedSize = file.size
                    filename = file.fileName ?? (kind(file) == 1 ? "video.mp4" : "file")
                } else { continue }
                if let best = resources.first { enqueue(best, message: message, media: media) }
                let ext = (filename as NSString).pathExtension.lowercased()
                let suffix = ["mp4","mov","jpg","jpeg","png","pdf","mp3","ogg","m4a","webp"].contains(ext) ? ext : "bin"
                let relative = "media/\(id)_\(index).\(suffix)"
                plans.append(Plan(resources: resources, relative: relative, filename: filename, expectedSize: expectedSize))
            }
            row["_start"] = firstPlan
            row["_end"] = plans.count
            if html { row["_body"] = body }
            rows.append(row)
            count += 1
        }
        attachments += plans.count
    }

    // One RPC page and at most three active downloads. No archive-wide
    // arrays of EngineRawMessage, EngineRawMediaResource, signal, file path or serialized row.
    func renderPage() throws {
        guard let root = workspace?.directory else { throw CocoaError(.fileWriteUnknown) }
        let output = root.appendingPathComponent("chat")
        let part = root.appendingPathComponent("part-\(pageCount)")
        requests.removeAll()
        var encoded: [Data] = []
        let storage = context.engine.resources
        for var row in rows {
            guard let start = row.removeValue(forKey: "_start") as? Int, let end = row.removeValue(forKey: "_end") as? Int,
                  start >= 0, start <= end, end <= plans.count else { throw CocoaError(.fileReadCorruptFile) }
            var body = row.removeValue(forKey: "_body") as? String ?? ""
            var attachments: [[String: String]] = []
            for plan in plans[start ..< end] {
                guard !cancelled.isCancelled else { throw CocoaError(.userCancelled) }
                var item = ["file_name": plan.filename]
                let destination = output.appendingPathComponent(plan.relative)
                let cached = try plan.resources.first { resource in
                    try storage.exportCompletedResource(resource, expected: plan.expectedSize, to: destination,
                                                        isCancelled: { self.cancelled.isCancelled })
                }
                if let resource = cached {
                    if resource.id != plan.resources.first?.id {
                        reducedCount += 1
                        item["quality"] = "reduced"
                        body += ru ? "<span>Уменьшенная копия</span> " : "<span>Reduced copy</span> "
                    }
                    item["file"] = plan.relative
                    body += "<a href=\"\(plan.relative)\">\(escape(plan.filename))</a> "
                } else {
                    let unavailable = download
                        ? (ru ? "Нет файла после загрузки" : "File missing after download")
                        : (ru ? "В кэше нет полного файла, загрузка выключена" : "No complete cached file, download disabled")
                    let reason = plan.resources.first.map { failures[$0.id] ?? unavailable } ?? (ru ? "Нет ресурса" : "Resource unavailable")
                    missing += 1
                    reasons[reason, default: 0] += 1
                    item["unavailable"] = reason
                    body += "<span>\(escape(plan.filename)) (\(reason))</span>"
                }
                attachments.append(item)
            }
            row["attachments"] = attachments
            encoded.append(html ? Data((body + "</article>\n").utf8) : try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
        }
        try Data(encoded.joined(separator: html ? Data() : Data([44]))).write(to: part)
        pageCount += 1
        rows.removeAll(keepingCapacity: true)
        plans.removeAll(keepingCapacity: true)
        failures.removeAll(keepingCapacity: true)
        seen.removeAll(keepingCapacity: true)
    }
    private func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
    func finish() throws -> PreparedDocumentExport {
        guard let root = workspace?.directory, pageCount > 0 else { throw CocoaError(.fileWriteUnknown) }
        let output = root.appendingPathComponent("chat")
        let file = output.appendingPathComponent(html ? "messages.html" : "result.json")
        let title = ru ? "Локальный архив" : "Local archive"
        let summary = ru ? "Пропущено \(skipped) · Нет файлов \(missing)" : "Skipped \(skipped) · Missing files \(missing)"
        var header = Data("<!doctype html><meta charset=utf-8><title>\(title)</title><style>article{border-bottom:1px solid #ccc}p{white-space:pre-wrap}</style><h1>\(escape(name))</h1><p>\(title) · \(summary)</p>".utf8)
        if !html {
            header = try JSONSerialization.data(withJSONObject: ["id": String(peer.toInt64()), "name": name, "local_archive": true, "skipped": skipped, "missing_files": missing] as [String: Any])
            header.removeLast()
            header.append(Data(",\"messages\":[".utf8))
        }
        try header.write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        var closed = false
        defer { if !closed { try? handle.close() } }
        try handle.seekToEnd()
        var first = true
        for index in (0 ..< pageCount).reversed() {
            let part = root.appendingPathComponent("part-\(index)")
            guard !cancelled.isCancelled else { throw CocoaError(.userCancelled) }
            let data = try Data(contentsOf: part)
            try FileManager.default.removeItem(at: part)
            guard !data.isEmpty else { continue }
            if !first && !html { try handle.write(contentsOf: Data([44])) }
            try handle.write(contentsOf: data)
            first = false
        }
        if !html { try handle.write(contentsOf: Data("]}".utf8)) }
        try handle.synchronize()
        try handle.close()
        closed = true
        try Data(report.utf8).write(to: output.appendingPathComponent("report.txt"))
        phase(ru ? "Упаковка…" : "Packing archive…")
        let timestamp = DateFormatter()
        timestamp.locale = Locale(identifier: "en_US_POSIX")
        timestamp.calendar = Calendar(identifier: .gregorian)
        timestamp.timeZone = .current
        timestamp.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let zip = root.appendingPathComponent("Chat-\(peer.toInt64())-\(timestamp.string(from: Date())).zip")
        guard !cancelled.isCancelled else { throw CocoaError(.userCancelled) }
        cancelled.becomeCurrent(withPendingUnitCount: 1)
        let created = SSZipArchive.jgChatArchive(zip.path, directory: output.path)
        cancelled.resignCurrent()
        phase(ru ? "Проверка содержимого ZIP…" : "Verifying ZIP contents…")
        guard created, !cancelled.isCancelled, zip.path.withCString({ archive in
            output.path.withCString { source in
                JerkgramVerifyZip(archive, source, { pointer in
                    guard let pointer else { return 1 }
                    return Unmanaged<Progress>.fromOpaque(pointer).takeUnretainedValue().isCancelled ? 1 : 0
                }, Unmanaged.passUnretained(cancelled).toOpaque()) == 0
            }
        }), !cancelled.isCancelled else {
            try? FileManager.default.removeItem(at: zip)
            throw CocoaError(cancelled.isCancelled ? .userCancelled : .fileWriteUnknown)
        }
        guard let size = try zip.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              let picker = JGMediaWorkspace(),
              let copy = PreparedDocumentExport(directory: picker.directory, fileExtension: "zip", expectedSize: Int64(size),
                releaseDirectory: { withExtendedLifetime(picker) {} },
                isCancelled: { self.cancelled.isCancelled },
                write: { destination in
                    do {
                        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: zip.path)
                        try FileManager.default.moveItem(at: zip, to: destination)
                        return true
                    } catch { return false }
                }, suggestedName: { _ in zip.deletingPathExtension().lastPathComponent }) else { throw CocoaError(.fileWriteUnknown) }
        workspace = nil
        return copy
    }
}
