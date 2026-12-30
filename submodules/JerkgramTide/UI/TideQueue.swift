import AccountContext
import Display
import PeerMessagesMediaPlaylist
import SwiftSignalKit
import TelegramCore
import TelegramUIPreferences
import UIKit

@MainActor
final class TideQueue: UIView, UITableViewDelegate, UITableViewDataSource {
    private let session: TelegramSession
    private let table = UITableView(frame: .zero, style: .plain)
    private let heading = UIView()
    private let source = UIButton(type: .system)
    private let title = UILabel()
    private var labels = TideLanguage("en")
    private enum Heading { case loading, single, queue, shuffle, empty }
    private var caption: Heading = .loading { didSet { updateTitle() } }
    private var compactTitle = false
    private var reveal: Double = 1
    private let feedback = UISelectionFeedbackGenerator()
    private let viewport = UIView()
    private let fade = CAGradientLayer()
    private var anchored = false
    private var publishedPages: [Bool] = []
    private let refresh = symbol("scope", "", 17)
    private let stream = MetaDisposable()
    private let policy = MetaDisposable()
    private var pageRevision = 0
    private let holder = Atomic<ChatLocationContextHolder?>(value: nil)
    private var version = -1
    private var generation = 0
    private var order: MusicPlaybackSettingsOrder?
    private var messages: [EngineRawMessage] = []
    private var previousPage: (() -> Void)?
    private var nextPage: (() -> Void)?
    private var touched: (Int, EngineMessage.Id)?
    private var selected: EngineMessage.Id?

    init(session: TelegramSession) {
        self.session = session
        super.init(frame: .zero)
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.contentInsetAdjustmentBehavior = .never
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 68
        table.showsVerticalScrollIndicator = false
        table.contentInset = UIEdgeInsets(top: 8, left: 0, bottom: 48, right: 0)
        table.register(TideSongCell.self, forCellReuseIdentifier: "track")
        viewport.layer.mask = fade
        fade.colors = [UIColor.clear.cgColor, UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        fade.locations = [0, 0.045, 0.88, 1]
        title.font = Font.jerkgram(ofSize: 25, weight: .bold)
        title.adjustsFontSizeToFitWidth = true
        title.minimumScaleFactor = 0.65
        title.accessibilityTraits = .header
        refresh.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.feedback.selectionChanged()
            self.show(force: true)
        }, for: .touchUpInside)
        addSubview(viewport)
        viewport.addSubview(table)
        addSubview(heading)
        heading.addSubview(refresh)
        heading.addSubview(title)
        source.setTitle("LRC.RED ⓘ", for: .normal)
        source.titleLabel?.font = Font.jerkgram(ofSize: 11, weight: .semibold)
        source.titleLabel?.adjustsFontSizeToFitWidth = true
        source.tintColor = .secondaryLabel
        source.isHidden = true
        source.showsMenuAsPrimaryAction = true
        heading.addSubview(source)
        isHidden = true
    }

    func setLanguage(_ language: TideLanguage) {
        labels = language
        refresh.accessibilityLabel = labels("К текущей записи", "Go to current track")
        source.accessibilityLabel = labels("Обложки из LRC.RED", "Cover art from LRC.RED")
        source.menu = tideSourceMenu(.red, labels: labels, cover: true) { [weak self] in
            guard let self else { return false }
            return !self.isHidden && !self.source.isHidden && self.session.mayReadLyrics && self.version == self.session.version
        }
        updateTitle()
        if !isHidden && session.mayReadLyrics && version == session.version {
            for path in table.indexPathsForVisibleRows ?? [] where path.section != 1 {
                table.cellForRow(at: path)?.textLabel?.text = pageTitle(path)
            }
        }
    }

    private func updateTitle() {
        switch caption {
        case .loading: title.text = labels("Загрузка очереди…", "Loading queue…")
        case .single: title.text = labels("Одна запись", "One track")
        case .queue: title.text = labels.queue
        case .shuffle: title.text = labels("Случайный порядок", "Shuffle")
        case .empty: title.text = labels("Нет доступных записей", "No tracks available")
        }
    }

    private func pageTitle(_ path: IndexPath) -> String {
        path.section == 0 ? labels("Предыдущие записи", "Previous tracks") : labels("Следующие записи", "Next tracks")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = TideStage.QueueHeader(size: bounds.size, credit: !source.isHidden)
        heading.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: layout.rows.minY - 2)
        heading.center = CGPoint(x: bounds.midX, y: heading.bounds.midY)
        let compact = layout.title.width < 160
        if compact != compactTitle {
            compactTitle = compact
            title.numberOfLines = compact ? 2 : 1
            title.font = Font.jerkgram(ofSize: compact ? 16 : 25, weight: .bold)
        }
        title.frame = layout.title
        source.frame = layout.source
        refresh.frame = layout.refresh
        viewport.frame = layout.rows
        table.frame = viewport.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = viewport.bounds
        CATransaction.commit()
    }

    /// Scrub the same trajectory in either direction. No delayed animations
    /// survive if the user reverses or cancels an unfinished gesture.
    func setReveal(_ progress: Double) {
        let value = UIAccessibility.isReduceMotionEnabled ? 1 : min(1, max(0, progress))
        guard reveal != value else { return }
        reveal = value
        isUserInteractionEnabled = reveal >= 1
        accessibilityElementsHidden = reveal < 1
        apply(to: heading, row: -1)
        for cell in table.visibleCells { revealCell(cell) }
    }

    private func revealCell(_ cell: UITableViewCell) {
        // Stagger by visible position, never by playlist or page index.
        let y = cell.frame.minY - table.contentOffset.y - table.contentInset.top
        let slot = max(0, Int((y / table.rowHeight).rounded()))
        apply(to: cell.contentView, row: slot)
    }

    private func apply(to view: UIView, row: Int) {
        let pose = TideList.pose(reveal, row: row)
        view.transform = CGAffineTransform(translationX: pose.x, y: pose.y)
            .scaledBy(x: pose.scale, y: pose.scale)
        view.alpha = CGFloat(pose.opacity)
    }

    private var interrupted: (version: Int, anchor: EngineMessage.Index, delta: CGFloat)?
    private var coversPaused = false

    func pauseCovers() {
        guard !isHidden, !coversPaused else { return }
        coversPaused = true
        touched = nil
        for case let cell as TideSongCell in table.visibleCells { cell.stopLoading() }
    }

    func suspend() {
        guard !isHidden else { return }
        interrupted = nil
        if version == session.version, let path = table.indexPathsForVisibleRows?.first(where: { $0.section == 1 && messages.indices.contains($0.row) }) {
            interrupted = (version, messages[path.row].index, table.contentOffset.y - table.rectForRow(at: path).minY)
        }
        hide()
    }

    func hide() {
        guard !isHidden || version != -1 else { return }
        coversPaused = false
        isHidden = true
        source.isHidden = true
        setNeedsLayout()
        version = -1
        generation &+= 1
        stream.set(nil)
        pageRevision &+= 1
        policy.set(nil)
        cancelImages()
        messages.removeAll()
        nextPage = nil
        previousPage = nil
        touched = nil
        table.reloadData()
    }

    private func cancelImages() {
        for case let cell as TideSongCell in table.visibleCells { cell.cancel() }
    }

    func refreshFont() {
        source.titleLabel?.font = Font.jerkgram(ofSize: 11, weight: .semibold)
        title.font = Font.jerkgram(ofSize: compactTitle ? 16 : 25, weight: .bold)
        for cell in table.visibleCells {
            if let song = cell as? TideSongCell { song.refreshFont() }
            else { cell.textLabel?.font = Font.jerkgram(ofSize: 15, weight: .medium) }
        }
        setNeedsLayout()
    }

    func show(force: Bool = false) {
        guard session.mayReadLyrics, let state = session.state, let current = state.item as? MessageMediaPlaylistItem else { hide(); return }
        isHidden = false
        let resumeCovers = coversPaused
        coversPaused = false
        if !force && version == session.version && order == state.order {
            if resumeCovers {
                for case let cell as TideSongCell in table.visibleCells where cell.needsCover {
                    loadCover(cell)
                }
            }
            if let index = messages.firstIndex(where: { $0.id == selected }),
               let cell = table.cellForRow(at: IndexPath(row: index, section: 1)) as? TideSongCell {
                cell.updatePlayback(session)
            }
            return
        }
        version = session.version
        order = state.order
        selected = current.message.id
        if force || interrupted?.version != version { interrupted = nil }
        load(around: interrupted?.anchor ?? current.message.index)
    }

    private func load(around anchor: EngineMessage.Index) {
        guard version == session.version, let state = session.state,
              let current = state.item as? MessageMediaPlaylistItem else { hide(); return }
        generation &+= 1
        let token = generation
        stream.set(nil)
        pageRevision &+= 1
        policy.set(nil)
        nextPage = nil
        previousPage = nil
        touched = nil
        anchored = false
        publishedPages = []
        cancelImages()
        messages = [current.message]
        table.reloadData()
        caption = .loading
        guard let location = state.playlistLocation as? PeerMessagesPlaylistLocation else {
            caption = .single
            return
        }
        let reverse = state.order == .reversed
        switch location.effectiveLocation(context: session.context) {
        case let .messages(chat, tag, _):
            let namespaces: EngineMessageIdNamespaces
            if Namespaces.Message.allScheduled.contains(anchor.id.namespace) {
                namespaces = .just(Namespaces.Message.allScheduled)
            } else if Namespaces.Message.allQuickReply.contains(anchor.id.namespace) {
                namespaces = .just(Namespaces.Message.allQuickReply)
            } else {
                namespaces = .not(Namespaces.Message.allNonRegular)
            }
            let context = session.context
            let history = context.engine.messages.jerkgramTideHistory(
                context.chatLocationInput(for: chat, contextHolder: holder), anchor: anchor,
                tag: tag, namespaces: namespaces)
            stream.set((history |> deliverOnMainQueue).startStrict(next: { [weak self] result in
                guard let self, self.generation == token, self.version == self.session.version else { return }
                let view = result.0
                let earlier = view.earlierId ?? (view.holeEarlier ? view.entries.first?.index : nil)
                let later = view.laterId ?? (view.holeLater ? view.entries.last?.index : nil)
                self.previousPage = self.page(reverse ? earlier : later, anchor)
                self.nextPage = self.page(reverse ? later : earlier, anchor)
                let items = view.entries.map(\.message)
                let order = TideQueueOrder.history(items.map(\.groupingKey), reversed: reverse)
                self.install(order.map { items[$0] }, anchor: anchor.id)
            }))
        case let .custom(signal, _, _, more, _):
            stream.set((signal |> deliverOnMainQueue).startStrict(next: { [weak self] result in
                guard let self, self.generation == token, self.version == self.session.version else { return }
                let items = result.0
                let center = items.firstIndex(where: { $0.id == anchor.id }) ?? 0
                let range = max(0, center - 40)..<min(items.count, center + 41)
                let before = range.lowerBound > 0 ? self.page(items[range.lowerBound - 1].index, anchor) : nil
                let after = range.upperBound < items.count ? self.page(items[range.upperBound].index, anchor) : (result.2 ? more : nil)
                self.previousPage = reverse ? after : before
                self.nextPage = reverse ? before : after
                self.install(reverse ? Array(items[range].reversed()) : Array(items[range]), anchor: anchor.id)
            }))
        default:
            caption = .single
        }
    }

    private func page(_ index: EngineMessage.Index?, _ current: EngineMessage.Index) -> (() -> Void)? {
        guard let index, index != current else { return nil }
        return { [weak self] in self?.load(around: index) }
    }

    private func install(_ list: [EngineRawMessage], anchor: EngineMessage.Id) {
        pageRevision &+= 1
        let stamp = pageRevision
        if session.isProfileMusic {
            policy.set(nil)
            publish(list.filter { session.acceptsProfileMessage($0) }, anchor: anchor)
            return
        }
        let ids = Set(list.map(\.id))
        guard !ids.isEmpty else { policy.set(nil); publish([], anchor: anchor); return }
        policy.set((session.context.engine.messages.jerkgramTideSnapshot(ids: ids)
        |> deliverOnMainQueue).startStrict(next: { [weak self] snapshot in
            guard let self, self.pageRevision == stamp, self.version == self.session.version else { return }
            let visible = list.filter {
                let item = MessageMediaPlaylistItem(message: $0, isSavedMusic: false)
                return TelegramSession.accessFor(item, snapshot: snapshot) == .allowed
            }
            self.publish(visible, anchor: anchor)
        }))
    }

    private func publish(_ visible: [EngineRawMessage], anchor: EngineMessage.Id) {
        let pages = [previousPage != nil, nextPage != nil]
        if pages == publishedPages, messages.elementsEqual(visible, by: {
            $0.id == $1.id && $0.stableVersion == $1.stableVersion && $0.stableId == $1.stableId
        }) { return }
        publishedPages = pages
        cancelImages()
        messages = visible
        caption = messages.isEmpty ? .empty : (order == .random ? .shuffle : .queue)
        table.reloadData()
        if !anchored, let row = messages.firstIndex(where: { $0.id == anchor }) {
            anchored = true
            let path = IndexPath(row: row, section: 1)
            table.scrollToRow(at: path, at: .top, animated: false)
            if let context = interrupted, context.version == version, context.anchor.id == anchor {
                let top = -table.adjustedContentInset.top
                let bottom = max(top, table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height)
                let offset = table.rectForRow(at: path).minY + context.delta
                table.setContentOffset(CGPoint(x: 0, y: min(bottom, max(top, offset))), animated: false)
                interrupted = nil
            }
        }
        if reveal < 1 { for cell in table.visibleCells { revealCell(cell) } }
    }

    func numberOfSections(in tableView: UITableView) -> Int { 3 }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return previousPage == nil ? 0 : 1
        case 1: return messages.count
        default: return nextPage == nil ? 0 : 1
        }
    }

    func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        if path.section != 1 {
            let cell = tableView.dequeueReusableCell(withIdentifier: "page") ?? UITableViewCell(style: .default, reuseIdentifier: "page")
            cell.backgroundColor = .clear
            cell.textLabel?.font = Font.jerkgram(ofSize: 15, weight: .medium)
            cell.imageView?.tintColor = .secondaryLabel
            cell.imageView?.image = UIImage(systemName: path.section == 0 ? "chevron.up" : "chevron.down")
            cell.textLabel?.numberOfLines = 2
            cell.textLabel?.adjustsFontSizeToFitWidth = true
            cell.textLabel?.minimumScaleFactor = 0.75
            cell.textLabel?.text = pageTitle(path)
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "track", for: path) as! TideSongCell
        let song = messages[path.row]
        cell.bind(MessageMediaPlaylistItem(message: song, isSavedMusic: session.isProfileMusic), current: song.id == selected, session: session)
        return cell
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt path: IndexPath) {
        revealCell(cell)
        if !isHidden, !coversPaused, version == session.version, let cell = cell as? TideSongCell {
            loadCover(cell)
        }
    }

    private func loadCover(_ cell: TideSongCell) {
        cell.load(session) { [weak self] in
            guard let self, self.source.isHidden else { return }
            self.source.isHidden = false
            self.setNeedsLayout()
        }
    }

    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt path: IndexPath) {
        (cell as? TideSongCell)?.cancel()
    }

    func tableView(_ tableView: UITableView, shouldHighlightRowAt path: IndexPath) -> Bool {
        guard session.version == version, session.mayReadLyrics else { return false }
        if path.section == 1 {
            guard messages.indices.contains(path.row) else { return false }
            touched = (generation, messages[path.row].id)
        }
        feedback.prepare()
        return true
    }

    func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: false)
        guard session.version == version, session.mayReadLyrics else { return }
        if path.section == 0 { feedback.selectionChanged(); previousPage?(); return }
        if path.section == 2 { feedback.selectionChanged(); nextPage?(); return }
        guard messages.indices.contains(path.row) else { return }
        let message = messages[path.row]
        if let touched, touched.0 != generation || touched.1 != message.id { self.touched = nil; return }
        touched = nil
        feedback.selectionChanged()
        session.select(message, version: version)
    }

    deinit { stream.dispose(); policy.dispose() }
}

@MainActor
private final class TideSongCell: UITableViewCell {
    private let coverView = UIImageView()
    private let marker = UIImageView()
    private let name = UILabel()
    private let artist = UILabel()
    private let length = UILabel()
    private let tile = UIView()
    private let emphasis = CAGradientLayer()
    private let pressed = UIView()
    private let artwork = MetaDisposable()
    private var epoch = 0
    private var seconds: Double?
    private var item: MessageMediaPlaylistItem?
    private static let pauseGlyph = UIImage(systemName: "pause.fill")
    private var isPlayingItem = false

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        isAccessibilityElement = true
        selectionStyle = .none
        contentView.addSubview(tile)
        tile.layer.addSublayer(emphasis)
        emphasis.startPoint = CGPoint(x: 0, y: 0.35)
        emphasis.endPoint = CGPoint(x: 1, y: 0.65)
        emphasis.cornerCurve = .continuous
        emphasis.cornerRadius = 17
        updateColors()
        pressed.backgroundColor = UIColor.label.withAlphaComponent(0.12)
        pressed.layer.cornerCurve = .continuous
        pressed.layer.cornerRadius = 17
        pressed.alpha = 0
        coverView.clipsToBounds = true
        coverView.layer.cornerRadius = 11
        coverView.layer.cornerCurve = .continuous
        coverView.backgroundColor = UIColor.label.withAlphaComponent(0.11)
        coverView.tintColor = .secondaryLabel
        marker.tintColor = .white
        marker.contentMode = .center
        marker.backgroundColor = UIColor.black.withAlphaComponent(0.37)
        marker.layer.cornerRadius = 11
        marker.layer.cornerCurve = .continuous
        name.font = Font.jerkgram(ofSize: 16.5, weight: .semibold)
        artist.font = Font.jerkgram(ofSize: 14)
        artist.textColor = UIColor.label.withAlphaComponent(0.72)
        length.font = Font.with(size: 13, weight: .medium, traits: .monospacedNumbers)
        length.adjustsFontSizeToFitWidth = true
        length.minimumScaleFactor = 0.8
        length.textAlignment = .right
        length.textColor = UIColor.label.withAlphaComponent(0.69)
        for item in [pressed, coverView, marker, name, artist, length] { tile.addSubview(item) }
    }

    required init?(coder: NSCoder) { fatalError() }

    // A small fixed glyph denotes playback. It is never driven by a fake beat.
    private static let playingGlyph = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in
        let heights: [CGFloat] = [8, 16, 23, 12, 17]
        UIColor.white.setFill()
        for (index, h) in heights.enumerated() {
            let frame = CGRect(x: 1.75 + CGFloat(index) * 4.5, y: 12 - h / 2, width: 2.5, height: h)
            UIBezierPath(roundedRect: frame, cornerRadius: 1.25).fill()
        }
    }

    private func updateColors() {
        let ink = UIColor.label.resolvedColor(with: traitCollection)
        emphasis.colors = [ink.withAlphaComponent(0.16).cgColor, ink.withAlphaComponent(0.055).cgColor]
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) { updateColors() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let box = contentView.bounds
        tile.bounds = box
        tile.center = CGPoint(x: box.midX, y: box.midY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        emphasis.frame = box.insetBy(dx: 0, dy: 2)
        CATransaction.commit()
        pressed.frame = box.insetBy(dx: 0, dy: 2)
        let layout = TideStage.QueueRow(box: box, durationWidth: length.intrinsicContentSize.width)
        coverView.frame = layout.artwork
        marker.frame = coverView.frame
        length.frame = layout.duration
        name.frame = layout.title
        artist.frame = layout.artist
    }

    override func setHighlighted(_ highlighted: Bool, animated: Bool) {
        super.setHighlighted(highlighted, animated: animated)
        let reduced = UIAccessibility.isReduceMotionEnabled
        let target: CGFloat = highlighted && !reduced ? 0.975 : 1
        UIView.animate(withDuration: reduced ? 0 : (highlighted ? 0.10 : 0.21), delay: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut]) {
            self.tile.transform = CGAffineTransform(scaleX: target, y: target)
            self.pressed.alpha = highlighted ? 1 : 0
        }
    }

    private var localCover: Task<Void, Never>?

    var needsCover: Bool { !isPlayingItem && coverView.contentMode == .center }

    func stopLoading() {
        localCover?.cancel()
        localCover = nil
        epoch &+= 1
        artwork.set(nil)
    }

    func cancel() {
        stopLoading()
        coverView.layer.removeAllAnimations()
        coverView.image = UIImage(systemName: "music.note")
        coverView.contentMode = .center
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        item = nil
        tile.layer.removeAllAnimations()
        pressed.layer.removeAllAnimations()
        tile.transform = .identity
        pressed.alpha = 0
        contentView.alpha = 1
        contentView.transform = .identity
        cancel()
    }

    func refreshFont() {
        length.font = Font.with(size: 13, weight: .medium, traits: .monospacedNumbers)
        name.font = Font.jerkgram(ofSize: 16.5, weight: .semibold)
        artist.font = Font.jerkgram(ofSize: 14)
        setNeedsLayout()
    }

    func bind(_ item: MessageMediaPlaylistItem, current: Bool, session: TelegramSession) {
        cancel()
        refreshFont()
        self.item = item
        isPlayingItem = current
        emphasis.isHidden = !current
        marker.isHidden = !current
        accessibilityTraits = current ? [.button, .selected] : .button
        let file = session.fileForQueue(item)
        seconds = nil
        let strings = session.context.sharedContext.currentPresentationData.with { $0.strings }
        var label = strings.MediaPlayer_UnknownTrack
        var byline = strings.MediaPlayer_UnknownArtist
        for attribute in file?.media.attributes ?? [] {
            if case let .Audio(false, duration, title, performer, _) = attribute {
                let fields = session.musicalFields(title, performer)
                if !fields.title.isEmpty { label = fields.title }
                if !fields.artist.isEmpty { byline = fields.artist }
                seconds = Double(duration)
                break
            }
        }
        if !current && (label == strings.MediaPlayer_UnknownTrack || byline == strings.MediaPlayer_UnknownArtist) {
            let hints = TideSearchHints(filename: file?.media.fileName)
            let fields = hints.resolve(title: label == strings.MediaPlayer_UnknownTrack ? nil : label,
                                       artist: byline == strings.MediaPlayer_UnknownArtist ? nil : byline)
            label = fields.title ?? label
            byline = fields.artist ?? byline
        }
        name.text = current ? session.displayTitle : label
        artist.text = current ? session.displayArtist : byline
        accessibilityLabel = [name.text, artist.text].compactMap { $0 }.joined(separator: ", ")
        updatePlayback(session)
    }

    func updatePlayback(_ session: TelegramSession) {
        if isPlayingItem {
            if name.text != session.displayTitle || artist.text != session.displayArtist {
                name.text = session.displayTitle
                artist.text = session.displayArtist
                accessibilityLabel = [name.text, artist.text].compactMap { $0 }.joined(separator: ", ")
                setNeedsLayout()
            }
            let glyph = session.showsPause ? Self.playingGlyph : Self.pauseGlyph
            if marker.image !== glyph { marker.image = glyph }
            if let cover = session.image { display(cover) }
            else if coverView.contentMode != .center { cancel() }
        }
        let text = tideDuration(seconds, live: isPlayingItem ? session.clock.duration : nil)
        if length.text != text { length.text = text; setNeedsLayout() }
        accessibilityValue = text
    }

    private func display(_ cover: UIImage) {
        guard coverView.image !== cover else { return }
        if coverView.window != nil, !UIAccessibility.isReduceMotionEnabled {
            let blend = CATransition()
            blend.type = .fade
            blend.duration = 0.21
            coverView.layer.add(blend, forKey: "tide.cover")
        }
        coverView.contentMode = .scaleAspectFill
        coverView.image = cover
    }

    func load(_ session: TelegramSession, redCredit: @escaping () -> Void) {
        guard session.mayReadLyrics, let item, let file = session.fileForQueue(item) else { return }
        // The current song already has a single subscription in its session.
        if isPlayingItem { updatePlayback(session); return }
        let stamp = epoch, version = session.version
        let key = TideCoverKey(namespace: file.media.fileId.namespace, id: file.media.fileId.id)
        let store = session.coverStore
        localCover?.cancel()
        localCover = Task { [weak self, weak session] in
            if !Task.isCancelled, let entry = try? await store.read(key), entry.origin != .original,
               let thumb = try? await TideCoverPixels.shared.decode(entry.data, thumbnail: true) {
                guard let self, self.epoch == stamp, let session, session.version == version, session.mayReadLyrics,
                      !Task.isCancelled, !self.isPlayingItem || session.image == nil else { return }
                if TideCoverStore.redImage(entry.data) { redCredit() }
                self.display(thumb.image)
                return
            }
            guard let self, self.epoch == stamp, !Task.isCancelled, let session, session.version == version,
                  session.mayReadLyrics, let item = self.item, let file = session.fileForQueue(item) else { return }
            let signal = TideArtwork.images(engine: session.context.engine, item: item, file: file, thumbnail: true)
            self.artwork.set((signal |> deliverOnMainQueue).startStrict(next: { [weak self, weak session] result in
                guard let self, self.epoch == stamp, let session, session.version == version, session.mayReadLyrics,
                      let cover = result, !self.isPlayingItem || session.image == nil else { return }
                self.display(cover)
            }))
        }
    }

    deinit { localCover?.cancel(); artwork.dispose() }
}
