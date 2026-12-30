import Display
import UIKit
import UniformTypeIdentifiers

/// The sheet holds a single, revocable search. No catalog request starts
/// from opening the player, loading a file or granting lyric permission.
@MainActor
final class TideCoverPicker: UITableViewController, UIDocumentPickerDelegate {
    private let session: TelegramSession
    private let key: TideCoverKey
    private let labels: TideLanguage
    private let version: Int
    private let revision: UUID?
    private let original: Bool
    private let catalog = TideCoverCatalog()
    private var items: [TideCoverCandidate] = []
    private var previews: [String: UIImage] = [:]
    private var redBytes: [String: Data] = [:]
    private var trial: (data: Data, picture: TideCoverPixels.Prepared, label: String)?
    private var status: String?
    private var operation: Task<Void, Never>?
    private var thumbnails: [Task<Void, Never>] = []
    private var saving = false
    private var valid = true
    private var finished: (() -> Void)?
    private var usable: Bool {
        valid && session.version == version && session.coverKey == key && session.metadata.canEditCover &&
        session.metadata.coverRevision == revision && UIApplication.shared.applicationState == .active
    }

    init(session: TelegramSession, key: TideCoverKey, finished: @escaping () -> Void) {
        self.session = session
        self.labels = session.language
        self.key = key
        self.version = session.version
        self.revision = session.metadata.coverRevision
        self.original = session.metadata.coverOrigin == .original
        self.finished = finished
        super.init(style: .insetGrouped)
        title = labels.artwork
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: labels("Сохранить", "Save"), style: .done, target: self, action: #selector(save))
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: labels.cancel, style: .plain, target: self, action: #selector(close))
        navigationItem.rightBarButtonItem?.isEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 62
        navigationController?.sheetPresentationController?.prefersGrabberVisible = true
        navigationController?.sheetPresentationController?.preferredCornerRadius = 28
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: Font.jerkgramDidChange, object: nil)
    }

    func invalidate() {
        valid = false
        operation?.cancel()
        thumbnails.forEach { $0.cancel() }
        trial = nil
        previews.removeAll()
        redBytes.removeAll()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true || navigationController?.presentingViewController == nil {
            invalidate()
            finished?()
            finished = nil
        }
    }

    @objc private func close() {
        guard !saving else { return }
        invalidate()
        dismiss(animated: true)
    }

    @objc private func reload() {
        guard valid else { return }
        navigationItem.rightBarButtonItem?.isEnabled = trial != nil && operation == nil
        navigationItem.leftBarButtonItem?.isEnabled = !saving
        navigationController?.isModalInPresentation = saving
        tableView.reloadData()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { items.isEmpty ? 2 : 3 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 1
        case 1: return revision == nil ? 3 : 4
        default: return items.count
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        if section == 0 { return trial == nil ? session.displayTitle : labels("Сейчас   /   Выбранная обложка", "Current   /   Selected Cover Art") }
        guard section == 2 else { return nil }
        return items.first?.fromRed == true ? labels("Издания · LRC.RED", "Releases · LRC.RED") : labels("Издания · MusicBrainz и Cover Art Archive", "Releases · MusicBrainz and Cover Art Archive")
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0:
            var message = [status].compactMap { $0 }
            if let trial {
                message.append("\(trial.label) · \(trial.picture.width) × \(trial.picture.height) px")
                message.append(labels(
                    "Проверьте оформление издания. Сохраняйте только изображения, которые вправе использовать.",
                    "Check that the cover matches the release. Only save images you have permission to use."
                ))
            }
            return message.isEmpty ? nil : message.joined(separator: "\n")
        case 1:
            return labels(
                "Выбор сохранится только на этом устройстве для текущего аккаунта. Исходный аудиофайл и мини-плеер Telegram не изменятся.",
                "Your choice is saved only on this device for the current account. The audio file and Telegram mini player stay unchanged."
            )
        default:
            return labels("У некоторых изданий нет доступной лицевой стороны. Перед сохранением откройте нужный вариант.", "Some releases have no front cover. Open the version you want before saving.")
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        if path.section == 0 {
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            cell.selectionStyle = .none
            cell.backgroundColor = .clear
            let stack = UIStackView()
            stack.axis = .horizontal
            stack.distribution = .fillEqually
            stack.spacing = 12
            stack.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(stack)
            let side: CGFloat = trial == nil ? min(208, max(80, tableView.bounds.width - 64)) : min(200, max(80, (tableView.bounds.width - 80) / 2))
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 4),
                stack.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -4),
                stack.centerXAnchor.constraint(equalTo: cell.contentView.centerXAnchor),
                stack.heightAnchor.constraint(equalToConstant: side),
                stack.widthAnchor.constraint(equalToConstant: trial == nil ? side : side * 2 + 12)
            ])
            func show(_ image: UIImage?, _ title: String) {
                let tile = UIImageView(image: image ?? UIImage(systemName: "music.note"))
                tile.contentMode = image == nil ? .center : .scaleAspectFill
                tile.tintColor = .secondaryLabel
                tile.layer.cornerCurve = .continuous
                tile.layer.cornerRadius = 14
                tile.clipsToBounds = true
                tile.backgroundColor = .tertiarySystemFill
                tile.isAccessibilityElement = true
                tile.accessibilityLabel = image == nil ? labels("Без обложки", "No cover art") : title
                stack.addArrangedSubview(tile)
            }
            show(session.image, labels("Текущая обложка", "Current cover art"))
            if let trial { show(trial.picture.image, labels("Предпросмотр. ", "Preview. ") + trial.label) }
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "entry") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "entry")
        cell.accessoryView = nil
        var label = cell.defaultContentConfiguration()
        label.textProperties.font = Font.jerkgram(ofSize: 16, weight: .medium)
        label.textProperties.numberOfLines = 0
        label.secondaryTextProperties.font = Font.jerkgram(ofSize: 13)
        label.secondaryTextProperties.numberOfLines = 0
        label.secondaryTextProperties.color = .secondaryLabel
        if path.section == 1 {
            let actions = [(labels("Выбрать из файлов", "Choose from Files"), "folder"), (labels("Искать в MusicBrainz…", "Search MusicBrainz…"), "magnifyingglass"),
                           (labels("Искать в LRC.RED…", "Search LRC.RED…"), "music.note.list"),
                           (original ? labels("Снять запрет на автоподбор", "Allow Automatic Cover Art") : labels("Вернуть исходную обложку", "Restore Original Cover Art"), "arrow.uturn.backward")]
            let action = actions[path.row]
            label.text = action.0
            label.image = UIImage(systemName: action.1)
            label.textProperties.color = path.row == 3 ? .systemRed : view.tintColor
            if path.row == 2 {
                let info = UIButton(type: .infoLight)
                info.accessibilityLabel = labels("Открыть LRC.RED", "Open LRC.RED")
                info.addAction(UIAction { [weak self] _ in
                    guard self?.usable == true else { return }
                    UIApplication.shared.open(LyricProvider.red.credit)
                }, for: .touchUpInside)
                info.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
                cell.accessoryView = info
            } else { cell.accessoryView = nil }
            label.imageProperties.tintColor = label.textProperties.color
        } else {
            let item = items[path.row]
            label.text = item.album
            label.secondaryText = [item.artist, item.title, item.year].filter { !$0.isEmpty }.joined(separator: " · ")
            label.image = previews[item.id] ?? UIImage(systemName: "opticaldisc")
            label.imageProperties.maximumSize = CGSize(width: 56, height: 56)
            label.imageProperties.cornerRadius = 7
        }
        cell.contentConfiguration = label
        cell.contentView.alpha = operation == nil ? 1 : 0.55
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: false)
        guard usable, operation == nil, presentedViewController == nil, path.section != 0 else { return }
        if path.section == 2 {
            guard items.indices.contains(path.row) else { return }
            let candidate = items[path.row]
            let bytes = redBytes[candidate.id]
            let name = candidate.fromRed ? "LRC.RED · " + candidate.album : candidate.album
            prepare(name) { [catalog] in
                if let bytes { return bytes }
                return try await candidate.fetch(catalog, large: true)
            }
        } else if path.row == 0 {
            thumbnails.forEach { $0.cancel() }
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.jpeg, .png], asCopy: false)
            picker.delegate = self
            present(picker, animated: true)
        } else if path.row == 1 || path.row == 2 {
            authorize(red: path.row == 2)
        } else {
            let message = original
                ? labels("Автоподбор этой записи снова будет зависеть от настройки аккаунта.", "Automatic cover art for this track will follow your account settings again.")
                : labels(
                    "Сохранённая картинка удалится. Автоподбор для этой записи будет приостановлен. Его можно вернуть здесь же.",
                    "This removes the saved image and pauses automatic cover art for this track. You can turn it back on here."
                )
            let alert = UIAlertController(title: original ? labels("Снять запрет на автоподбор?", "Allow Automatic Cover Art?") : labels("Вернуть исходную обложку?", "Restore Original Cover Art?"),
                                          message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: labels.cancel, style: .cancel))
            alert.addAction(UIAlertAction(title: original ? labels("Снять запрет", "Allow") : labels("Вернуть", "Restore"), style: .destructive) { [weak self] _ in self?.commit(nil) })
            present(alert, animated: true)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard usable, let first = urls.first, operation == nil else { return }
        prepare(labels("Из файла", "From a file")) { try await TideCoverPixels.selectedFile(first) }
    }

    private func authorize(red: Bool) {
        let labels = self.labels
        thumbnails.forEach { $0.cancel() }
        let suggested = session.desk.suggestedQuery
        let hit = session.desk.selection?.saved.hit
        let code = session.desk.suggestedISRC ?? TideEmbeddedTags.canonicalISRC(hit?.isrc)
        let duration = session.clock.duration
        var message = labels(
            "Разовый поиск. " +
                "MusicBrainz получит указанные название и исполнителя. " +
                "Для просмотра обложек Cover Art Archive и Internet Archive получат код издания. " +
                "Сервисам будет виден ваш IP-адрес. " +
                "На устройстве сохранится только выбранное изображение.",
            "For this search, MusicBrainz receives the title and artist you enter. " +
                "To show covers, Cover Art Archive and Internet Archive receive the release ID. " +
                "These services can see your IP address. " +
                "Only the image you choose is saved on this device."
        )
        if red {
            message = labels(
                "Разовый поиск. LRC.RED увидит название, исполнителя и ваш IP-адрес. Обложка может относиться к другому изданию. Сохранится только выбранное изображение.",
                "For this search, LRC.RED can see the title, artist and your IP address. The cover may belong to a different release. Only the image you choose is saved."
            )
        }
        if let code {
            message += red ? labels("\n\nПри поиске по коду вместо полей будет передан ISRC \(code).", "\n\n“By ISRC” sends the code \(code) in place of the title and artist.") :
                labels("\n\nПри поиске по коду MusicBrainz также получит ISRC \(code).", "\n\nIf you choose “By ISRC”, MusicBrainz also receives the code \(code).")
        }
        let alert = UIAlertController(title: labels("Найти обложку", "Find Cover Art"), message: message, preferredStyle: .alert)
        alert.addTextField { [session] field in
            field.placeholder = labels.title
            field.text = hit?.title ?? suggested?.title ?? session.title
            field.autocorrectionType = .no
        }
        alert.addTextField { [session] field in
            field.placeholder = labels.artist
            field.text = hit?.artist ?? suggested?.artist ?? session.artist
            field.autocorrectionType = .no
        }
        func route(_ title: String, isrc: String?) {
            alert.addAction(UIAlertAction(title: title, style: .default) { [weak self, weak alert] _ in
                guard let self, self.usable, let fields = alert?.textFields, fields.count == 2 else { return }
                let pair = (title: fields[0].text, artist: fields[1].text)
                guard let query = TrackQuery.manual(pair.title, pair.artist, duration) else {
                    self.status = labels(
                        "Уточните название и длительность. Локальный файл можно выбрать и без этих полей.",
                        "Check the title and track length. You can choose a local file without entering these details."
                    )
                    self.reload()
                    return
                }
                self.search(query, isrc: isrc, red: red)
            })
        }
        alert.addAction(UIAlertAction(title: labels.cancel, style: .cancel))
        route(labels("Найти", "Search"), isrc: nil)
        if let code { route(labels.searchByCode, isrc: code) }
        present(alert, animated: true)
    }

    private func search(_ query: TrackQuery, isrc: String?, red: Bool) {
        let labels = self.labels
        guard operation == nil, usable else { return }
        thumbnails.forEach { $0.cancel() }
        previews.removeAll()
        redBytes.removeAll()
        items.removeAll()
        trial = nil
        status = labels("Ищем издания…", "Searching for releases…")
        operation = Task { [weak self, catalog] in
            do {
                guard self?.usable == true, !Task.isCancelled else { return }
                let rows: [TideCoverCandidate]
                if red {
                    rows = try await TideRedCovers().search(query, code: isrc)
                } else {
                    rows = try await catalog.search(query, isrc: isrc)
                }
                guard let self, self.usable, !Task.isCancelled else { return }
                self.items = rows
                self.status = rows.isEmpty ? labels("Подходящих изданий нет. Уточните данные или выберите файл.", "No matching releases. Check the details or choose a file.") : labels("Выберите издание для сравнения.", "Choose a release to compare covers.")
                self.operation = nil
                self.reload()
                self.loadPreviews(rows)
            } catch LookupFailure.limited(let seconds) {
                self?.failed(labels("Каталог временно ограничил запросы. Повторите через \(max(1, seconds)) с.", "The catalog has temporarily limited requests. Try again in \(max(1, seconds)) s."))
            } catch {
                self?.failed(labels("Каталог недоступен. Повторите позже или выберите файл.", "The catalog is unavailable. Try again later or choose a file."))
            }
        }
        reload()
    }

    private func loadPreviews(_ rows: [TideCoverCandidate]) {
        // Each transfer goes through the shared pacing and concurrency
        // limits. A slow archive replica must not block all other releases.
        thumbnails = rows.enumerated().map { index, item in
            Task { [weak self, catalog] in
                guard self?.usable == true, !Task.isCancelled else { return }
                do {
                    let bytes = try await item.fetch(catalog, large: false)
                    let picture = try await TideCoverPixels.shared.decode(bytes, thumbnail: true)
                    guard let self, self.usable, !Task.isCancelled else { return }
                    if item.fromRed { self.redBytes[item.id] = bytes }
                    self.previews[item.id] = picture.image
                    self.tableView.reloadRows(at: [IndexPath(row: index, section: 2)], with: .none)
                } catch { return }
            }
        }
    }

    private func prepare(_ label: String, load: @escaping () async throws -> Data) {
        let labels = self.labels
        thumbnails.forEach { $0.cancel() }
        status = labels("Открываем изображение…", "Opening image…")
        trial = nil
        operation = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let data = try await load()
                let picture = try await TideCoverPixels.shared.decode(data)
                guard let self, self.usable, !Task.isCancelled else { return }
                self.trial = (data, picture, label)
                self.status = nil
                self.operation = nil
                self.reload()
                self.tableView.scrollToRow(at: IndexPath(row: 0, section: 0), at: .top, animated: !UIAccessibility.isReduceMotionEnabled)
            } catch {
                self?.failed(labels("Не удалось открыть обложку. Выберите другой вариант или файл JPEG или PNG до 8 МиБ.", "Couldn’t open the cover. Choose another version or a JPEG or PNG file up to 8 MiB."))
            }
        }
        reload()
    }

    private func failed(_ message: String) {
        guard valid, !Task.isCancelled else { return }
        saving = false
        operation = nil
        status = message
        reload()
        tableView.scrollToRow(at: IndexPath(row: 0, section: 0), at: .top, animated: false)
    }

    @objc private func save() {
        guard let data = trial?.data else { return }
        commit(data)
    }

    private func commit(_ data: Data?) {
        let labels = self.labels
        guard usable, operation == nil else { return }
        thumbnails.forEach { $0.cancel() }
        saving = true
        status = labels("Сохраняем…", "Saving…")
        let store = session.coverStore
        operation = Task { [weak self, key, revision] in
            do {
                guard self?.usable == true else { return }
                if data == nil && self?.original == false {
                    _ = try await store.replace(key, expected: revision, with: Data(), origin: .original)
                } else {
                    _ = try await store.replace(key, expected: revision, with: data)
                }
                guard let self, self.usable, !Task.isCancelled else { return }
                self.saving = false
                self.operation = nil
                self.session.reloadCover(self.version)
                self.close()
            } catch TideCoverFailure.full {
                self?.failed(labels("Достигнут лимит обложек. Освободите место, вернув прежнее оформление другой записи.", "You’ve reached the cover art limit. Restore another track’s original cover to make room."))
            } catch TideCoverFailure.conflict {
                guard let self, self.usable else { return }
                self.session.reloadCover(self.version)
                self.invalidate()
                self.dismiss(animated: true)
            } catch {
                self?.failed(labels("Не удалось изменить обложку. Проверьте доступность хранилища.", "Couldn’t change the cover art. Check device storage."))
            }
        }
        reload()
    }

    deinit {
        thumbnails.forEach { $0.cancel() }
        operation?.cancel()
    }
}
