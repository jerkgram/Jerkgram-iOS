import Display
import UIKit

@MainActor
final class TideResults: UITableViewController {
    private let options: [LyricHit]
    private let query: TrackQuery
    private let labels: TideLanguage
    private let choose: (Int) -> Void
    var didClose: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true || view.window == nil {
            didClose?()
            didClose = nil
        }
    }

    init(options: [LyricHit], query: TrackQuery, labels: TideLanguage, choose: @escaping (Int) -> Void) {
        self.options = options
        self.query = query
        self.labels = labels
        self.choose = choose
        super.init(style: .insetGrouped)
        title = labels("Выберите запись", "Choose a Recording")
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: labels.cancel, style: .plain, target: self, action: #selector(close))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(fontChanged), name: Font.jerkgramDidChange, object: nil)
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 88
        tableView.showsVerticalScrollIndicator = false
        tableView.separatorColor = UIColor.label.withAlphaComponent(0.09)
        tableView.separatorInset = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        navigationItem.largeTitleDisplayMode = .never
        if let sheet = navigationController?.sheetPresentationController {
            sheet.prefersGrabberVisible = true
            sheet.preferredCornerRadius = 28
            if options.count <= 3 && !traitCollection.preferredContentSizeCategory.isAccessibilityCategory {
                sheet.detents = [.medium(), .large()]
            }
        }
    }

    @objc private func fontChanged() { tableView.reloadData() }

    @objc private func close() { dismiss(animated: true) }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { options.count }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        labels("Ваша запись · \(minuteText(query.duration))", "Your track · \(minuteText(query.duration))")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let hit = options[path.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "hit") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "hit")
        let format: String
        switch (hit.source, hit.preferredQuality) {
        case (.red, _): format = "TTML"
        case (.lib, 0): format = labels("Инструментал", "Instrumental")
        case (.lib, 2): format = labels("С синхронизацией", "Synced")
        case (.lib, 3): format = labels("По словам", "Word by word")
        default: format = labels.lyrics
        }
        let conflict = hit.conflictingDuration(query)
        let length = tideDuration(conflict ?? hit.alternateDuration ?? hit.duration) ?? "–:––"
        let different = conflict != nil
        var content = cell.defaultContentConfiguration()
        content.text = hit.title
        content.textProperties.font = Font.jerkgram(ofSize: UIFont.preferredFont(forTextStyle: .headline).pointSize, weight: .semibold)
        content.textProperties.numberOfLines = 0
        content.secondaryText = hit.artist + "\n" + length + "  ·  " + format
            + (different ? labels("  ·  Другая длительность", "  ·  Different duration") : "")
        content.secondaryTextProperties.font = Font.jerkgram(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize)
        content.secondaryTextProperties.numberOfLines = 0
        content.secondaryTextProperties.color = different ? .systemOrange : .secondaryLabel
        content.textToSecondaryTextVerticalPadding = 4
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 13, leading: 16, bottom: 13, trailing: 8)
        cell.contentConfiguration = content

        // The attribution is a separate touch target from the lyric selection.
        let credit = (cell.accessoryView as? UIButton) ?? UIButton(type: .system)
        credit.setTitle(hit.source.rawValue + "  ⓘ", for: .normal)
        credit.titleLabel?.font = Font.jerkgram(ofSize: 13, weight: .semibold)
        credit.tintColor = .label
        credit.accessibilityLabel = labels("Источник текста, \(hit.source.rawValue)", "Lyrics from \(hit.source.rawValue)")
        credit.accessibilityHint = labels.sourceHint
        credit.frame = CGRect(x: 0, y: 0, width: 84, height: 44)
        credit.showsMenuAsPrimaryAction = true
        credit.menu = tideSourceMenu(hit.source, labels: labels) { [weak self] in self?.viewIfLoaded?.window != nil && self?.viewIfLoaded?.isHidden == false }
        cell.accessoryView = credit
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: false)
        let hit = options[path.row]
        let apply: () -> Void = { [weak self] in
            guard let self else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            let choose = self.choose
            self.dismiss(animated: true) { choose(path.row) }
        }
        guard let conflict = hit.conflictingDuration(query) else { apply(); return }
        let alert = UIAlertController(title: labels("Длительность отличается", "Different duration"),
            message: labels(
                "Подсветка может не совпадать с голосом.\n\nВаша запись — \(minuteText(query.duration))\nНайденная версия — \(tideDuration(conflict) ?? "–:––")",
                "Highlighting may be out of sync with the vocals.\n\nYour track — \(minuteText(query.duration))\nSearch result — \(tideDuration(conflict) ?? "–:––")"
            ),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: labels.cancel, style: .cancel))
        alert.addAction(UIAlertAction(title: labels("Выбрать", "Select"), style: .default) { _ in apply() })
        present(alert, animated: true)
    }
}

/// Both results and the reading screen keep a visible provider link. A tap
/// opens an in-app menu. Only the explicitly named action opens the website.
@MainActor
func tideSourceMenu(_ provider: LyricProvider, labels: TideLanguage, cover: Bool = false, redArtwork: Bool = false, allowed: @escaping () -> Bool) -> UIMenu {
    let link = UIAction(title: labels("Открыть \(provider.host) в браузере", "Open \(provider.host) in Browser"), image: UIImage(systemName: "safari")) { _ in
        guard allowed(), UIApplication.shared.applicationState == .active else { return }
        UIApplication.shared.open(provider.credit)
    }
    if redArtwork {
        if provider == .red {
            return UIMenu(title: labels("Текст и обложка · LRC.RED", "Lyrics and cover art · LRC.RED"), children: [link])
        }
        let jacket = UIAction(title: labels("Обложка · LRC.RED", "Cover art · LRC.RED"), image: UIImage(systemName: "photo")) { _ in
            guard allowed(), UIApplication.shared.applicationState == .active else { return }
            UIApplication.shared.open(LyricProvider.red.credit)
        }
        return UIMenu(title: labels.lyrics + " · " + provider.rawValue, children: [link, jacket])
    }
    return UIMenu(title: (cover ? labels("Источник обложки · ", "Cover art source · ") : labels("Источник текста · ", "Lyrics source · ")) + provider.rawValue, children: [link])
}
