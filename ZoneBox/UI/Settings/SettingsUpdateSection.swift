import AppKit
import ZoneBoxCore

@MainActor
final class SettingsUpdateSection: NSObject {
    private let updates: UpdateCenter
    private let currentFrequency: () -> UpdateCheckFrequency
    private let setFrequency: (UpdateCheckFrequency) -> Void
    private var localizedButtons: [(NSButton, L10nKey)] = []
    private var updateCheckFrequencyPopup: NSPopUpButton?
    private var updateCheckFrequencyDetailLabel: NSTextField?
    private var updateCurrentLabel: NSTextField?
    private var updateLatestButton: NSButton?
    private var updateArrowView: NSImageView?
    private var updateStatusLabel: NSTextField?
    private var updateProgress: NSProgressIndicator?
    private var updateCheckButton: NSButton?
    private var updateDownloadButton: NSButton?
    private var updateCancelButton: NSButton?
    private var updateRetryButton: NSButton?
    private var updateRevealButton: NSButton?
    private var updateOpenButton: NSButton?
    private var updateInstallButton: NSButton?

    init(updates: UpdateCenter, currentFrequency: @escaping () -> UpdateCheckFrequency,
         setFrequency: @escaping (UpdateCheckFrequency) -> Void) {
        self.updates = updates
        self.currentFrequency = currentFrequency
        self.setFrequency = setFrequency
    }

    func makeFrequencyPopup() -> NSPopUpButton {
        let frequency = NSPopUpButton(frame: .zero, pullsDown: false)
        frequency.target = self
        frequency.action = #selector(updateCheckFrequencyChanged(_:))
        frequency.controlSize = .regular
        frequency.translatesAutoresizingMaskIntoConstraints = false
        frequency.widthAnchor.constraint(equalToConstant: 168).isActive = true
        updateCheckFrequencyPopup = frequency
        reloadUpdateCheckFrequencyPopup()
        return frequency
    }

    func bindFrequencyDetail(_ label: NSTextField) {
        updateCheckFrequencyDetailLabel = label
        applyUpdateCheckFrequencyDetail()
    }

    func applyLanguage() {
        for (button, key) in localizedButtons { button.title = L10n.text(key) }
        refreshUpdateStatus()
    }

    private func localizedButton(_ key: L10nKey, action: Selector) -> NSButton {
        let button = NSButton(title: L10n.text(key), target: self, action: action)
        localizedButtons.append((button, key))
        return button
    }

    private func reloadUpdateCheckFrequencyPopup() {
        guard let popup = updateCheckFrequencyPopup else { return }
        let selected = currentFrequency()
        popup.removeAllItems()
        for frequency in UpdateCheckFrequency.allCases {
            popup.addItem(withTitle: L10n.text(Self.updateCheckFrequencyTitleKey(frequency)))
            popup.lastItem?.representedObject = frequency.rawValue
        }
        if let index = UpdateCheckFrequency.allCases.firstIndex(of: selected) {
            popup.selectItem(at: index)
        }
        popup.setAccessibilityLabel(L10n.text(.settingsAutomaticUpdates))
        applyUpdateCheckFrequencyDetail()
    }

    private func applyUpdateCheckFrequencyDetail() {
        let key = Self.updateCheckFrequencyDetailKey(currentFrequency())
        updateCheckFrequencyDetailLabel?.stringValue = L10n.text(key)
    }

    private static func updateCheckFrequencyTitleKey(_ frequency: UpdateCheckFrequency) -> L10nKey {
        switch frequency {
        case .onLaunch: .settingsUpdateCheckOnLaunch
        case .daily: .settingsUpdateCheckDaily
        case .weekly: .settingsUpdateCheckWeekly
        case .manual: .settingsUpdateCheckManual
        }
    }

    private static func updateCheckFrequencyDetailKey(_ frequency: UpdateCheckFrequency) -> L10nKey {
        switch frequency {
        case .onLaunch: .settingsUpdateCheckOnLaunchDetail
        case .daily: .settingsUpdateCheckDailyDetail
        case .weekly: .settingsUpdateCheckWeeklyDetail
        case .manual: .settingsUpdateCheckManualDetail
        }
    }

    func makeStatusFooter() -> NSView {
        localizedButtons.removeAll()
        let current = NSTextField(labelWithString: "")
        current.font = .systemFont(ofSize: 12)
        current.textColor = .secondaryLabelColor
        current.alignment = .left
        current.maximumNumberOfLines = 1
        current.lineBreakMode = .byTruncatingTail
        current.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        updateCurrentLabel = current

        let latest = NSButton(title: "", target: self, action: #selector(downloadUpdate))
        latest.isBordered = false
        latest.bezelStyle = .inline
        latest.font = .systemFont(ofSize: 13, weight: .semibold)
        latest.contentTintColor = .controlAccentColor
        latest.alignment = .left
        latest.lineBreakMode = .byTruncatingTail
        latest.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        latest.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        updateLatestButton = latest

        let status = NSTextField(wrappingLabelWithString: "")
        status.font = .systemFont(ofSize: 12)
        status.textColor = .labelColor
        status.alignment = .left
        updateStatusLabel = status

        let arrow = NSImageView()
        arrow.image = NSImage(
            systemSymbolName: settingsSymbolName("arrow.right", fallback: "chevron.right"),
            accessibilityDescription: nil
        )
        arrow.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        arrow.contentTintColor = .tertiaryLabelColor
        arrow.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            arrow.widthAnchor.constraint(equalToConstant: 12),
            arrow.heightAnchor.constraint(equalToConstant: 12),
        ])
        arrow.setContentHuggingPriority(.required, for: .horizontal)
        arrow.setContentCompressionResistancePriority(.required, for: .horizontal)
        arrow.setAccessibilityElement(false)
        updateArrowView = arrow

        let comparison = NSStackView(views: [current, arrow, latest])
        comparison.orientation = .horizontal
        comparison.alignment = .centerY
        comparison.spacing = 6
        comparison.setContentHuggingPriority(.defaultLow, for: .horizontal)
        comparison.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let progress = NSProgressIndicator()
        progress.style = .bar
        progress.minValue = 0
        progress.maxValue = 1
        progress.isIndeterminate = false
        progress.isDisplayedWhenStopped = false
        progress.controlSize = .small
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.heightAnchor.constraint(equalToConstant: 12).isActive = true
        updateProgress = progress

        let check = localizedButton(.settingsCheckForUpdates, action: #selector(checkForUpdatesNow))
        let download = localizedButton(.settingsDownloadUpdate, action: #selector(downloadUpdate))
        let cancel = localizedButton(.settingsCancelUpdate, action: #selector(cancelUpdateDownload))
        let retry = localizedButton(.settingsRetryUpdate, action: #selector(retryUpdate))
        let reveal = localizedButton(.settingsShowInstaller, action: #selector(revealDownloadedUpdate))
        let open = localizedButton(.settingsOpenInstaller, action: #selector(openDownloadedUpdate))
        let install = localizedButton(.settingsInstallAndRestart, action: #selector(installDownloadedUpdate))
        for button in [check, download, cancel, retry, reveal, open, install] {
            button.bezelStyle = .rounded
            button.controlSize = .small
        }
        updateCheckButton = check
        updateDownloadButton = download
        updateCancelButton = cancel
        updateRetryButton = retry
        updateRevealButton = reveal
        updateOpenButton = open
        updateInstallButton = install

        let actions = NSStackView(views: [check, download, cancel, retry, install, reveal, open])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8

        let footer = NSStackView(views: [comparison, status, progress, actions])
        footer.orientation = .vertical
        footer.alignment = .leading
        footer.spacing = 6
        refreshUpdateStatus()
        return footer
    }

    func refreshUpdateStatus() {
        reloadUpdateCheckFrequencyPopup()
        let locale = LanguageCenter.language.locale
        let current = updates.currentVersionText
        updateCurrentLabel?.stringValue = String(format: L10n.text(.settingsUpdateCurrent), locale: locale, current)
        var latestVersion = updates.record.lastKnownLatestVersion
        if latestVersion?.isEmpty == true {
            latestVersion = nil
        }
        var status = ""
        var checking = false
        var downloading = false
        var available = false
        var downloaded = false
        var failed = false
        var fraction = 0.0
        var offerVersion: String?
        var installing = false
        let inPlace = updates.canInstallInPlace
        switch updates.phase {
        case .idle:
            break
        case .checking:
            checking = true
            status = L10n.text(.settingsUpdateChecking)
        case .upToDate(_, let value):
            latestVersion = value
            status = L10n.text(.settingsUpdateUpToDate)
        case .available(let offer):
            available = true
            offerVersion = offer.latestVersion.description
            latestVersion = offer.latestVersion.description
            status = String(
                format: L10n.text(inPlace ? .settingsUpdateAvailableInstall : .settingsUpdateAvailable),
                locale: locale,
                offer.latestVersion.description
            )
        case .downloading(let offer, let received, let expected):
            downloading = true
            latestVersion = offer.latestVersion.description
            let total = expected > 0 ? expected : Int64(offer.asset.size)
            fraction = total > 0 ? Double(received) / Double(total) : 0
            let percent = Int((fraction * 100).rounded())
            status = String(format: L10n.text(.settingsUpdateDownloading), locale: locale, percent)
        case .downloaded(let offer, _):
            downloaded = true
            latestVersion = offer.latestVersion.description
            status = L10n.text(Self.downloadedStatusKey(updates.installEligibility))
        case .installing(let offer, _):
            installing = true
            latestVersion = offer.latestVersion.description
            status = L10n.text(.settingsUpdateInstalling)
        case .failed(let message, _):
            failed = true
            status = message
        }
        let showComparison = latestVersion.map { isNewerUpdate($0, than: current) } ?? false
        if showComparison, let latestVersion {
            updateLatestButton?.title = String(format: L10n.text(.settingsUpdateLatest), locale: locale, latestVersion)
            updateLatestButton?.isHidden = false
            updateArrowView?.isHidden = false
        } else {
            updateLatestButton?.isHidden = true
            updateArrowView?.isHidden = true
            if status.isEmpty,
               let latestVersion,
               AppVersion.parse(latestVersion) != nil,
               !isNewerUpdate(latestVersion, than: current) {
                status = L10n.text(.settingsUpdateUpToDate)
            }
        }
        if status.isEmpty, !showComparison, !available, !downloaded, !checking, !downloading, !installing, !failed {
            status = L10n.text(.settingsUpdateNotChecked)
        }
        updateStatusLabel?.stringValue = status
        updateStatusLabel?.isHidden = status.isEmpty
        updateProgress?.doubleValue = fraction
        if downloading || installing {
            updateProgress?.startAnimation(nil)
        } else {
            updateProgress?.stopAnimation(nil)
        }
        updateProgress?.isHidden = !(downloading || installing)
        updateProgress?.isIndeterminate = installing
        updateCheckButton?.isEnabled = !checking && !downloading && !installing
        updateCheckButton?.isHidden = downloading || installing
        updateDownloadButton?.isHidden = !available
        if available, let offerVersion {
            updateDownloadButton?.title = String(
                format: L10n.text(inPlace ? .settingsDownloadAndInstallVersion : .settingsDownloadUpdateVersion),
                locale: locale,
                offerVersion
            )
        } else {
            updateDownloadButton?.title = L10n.text(inPlace ? .settingsDownloadAndInstall : .settingsDownloadUpdate)
        }
        updateLatestButton?.isEnabled = !checking && !downloading && !installing
        updateLatestButton?.setAccessibilityLabel(updateLatestButton?.title ?? "")
        updateCancelButton?.isHidden = !downloading
        updateRetryButton?.isHidden = !failed
        updateRevealButton?.isHidden = !downloaded
        updateOpenButton?.isHidden = !(downloaded && !inPlace)
        updateInstallButton?.isHidden = !(downloaded && inPlace)
        if downloaded, let latestVersion, inPlace {
            updateInstallButton?.title = String(
                format: L10n.text(.settingsInstallAndRestartVersion),
                locale: locale,
                latestVersion
            )
        } else {
            updateInstallButton?.title = L10n.text(.settingsInstallAndRestart)
        }
    }

    private func isNewerUpdate(_ latest: String, than current: String) -> Bool {
        guard let latestVersion = AppVersion.parse(latest),
              let currentVersion = AppVersion.parse(current)
        else { return false }
        return currentVersion < latestVersion
    }

    private static func downloadedStatusKey(_ eligibility: UpdateInstallEligibility) -> L10nKey {
        switch eligibility {
        case .ready:
            return .settingsUpdateDownloadedReady
        case .unsupported(.debugBuild):
            return .settingsUpdateDownloadedDebug
        case .unsupported(.translocated):
            return .settingsUpdateDownloadedTranslocated
        case .unsupported(.unwritable):
            return .settingsUpdateDownloadedUnwritable
        case .unsupported(.unexpectedBundleID), .unsupported(.unsignedOrAdHocCurrent), .unsupported(.teamMismatch):
            return .settingsUpdateDownloadedBlocked
        case .unsupported(.invalidSignature):
            return .settingsUpdateDownloadedBlocked
        }
    }

    @objc private func updateCheckFrequencyChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let frequency = UpdateCheckFrequency(rawValue: raw)
        else { return }
        setFrequency(frequency)
        applyUpdateCheckFrequencyDetail()
    }

    @objc private func checkForUpdatesNow() {
        Task { await updates.checkNow() }
    }

    @objc private func downloadUpdate() {
        updates.startUserRequestedUpdate()
    }

    @objc private func cancelUpdateDownload() {
        updates.cancelDownload()
    }

    @objc private func retryUpdate() {
        updates.retry()
    }

    @objc private func revealDownloadedUpdate() {
        updates.revealInstaller()
    }

    @objc private func openDownloadedUpdate() {
        updates.openInstaller()
    }

    @objc private func installDownloadedUpdate() {
        updates.startUserRequestedUpdate()
    }
}
