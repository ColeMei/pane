import AppKit
import PaneKit

/// The About tab — what you are running, and whether it is the latest.
///
/// Not in the design record: frames 2c and 3a–3c draw four tabs and this is a fifth. It is here
/// because the app had no route to its own version at all, which for an unsigned build distributed
/// as a zip and a cask is a real gap: "which one am I on" had no answer inside the app.
///
/// **This button is one of the two callers of Pane's only network call.** Decision 7 says no server,
/// no account, no protocol, and telemetry is on the not-doing list; a version check is none of
/// those, and nothing is sent but the request itself. Decision 9 is untouched: an outgoing HTTPS
/// request needs no entitlement and no privacy permission, so `Info.plist` gains nothing.
///
/// **Amended: "only when this button is pressed" is no longer true.** The same request is made on
/// summon, about once a day, so that somebody on an old build finds out — see decision 136 and
/// `UpdateChecker`. Nothing fires on *launch* and nothing is on a *timer*, which is the half of 94
/// that survives: both callers are a press or a keypress, so the request only happens with a person
/// at the keyboard. This button remains the way to ask on purpose, and it works with the setting
/// switched off, because pressing it is asking.
///
/// It does not download, install, or open anything on the press that checks. Once it has found a
/// newer version it becomes "Update to X…", the same install as the menu bar item's (`AppUpdater`)
/// — a second, separate press.
@MainActor
final class AboutSettingsViewController: NSViewController {

    private static let releasesPage = UpdateChecker.releasesPage
    private static let repository = URL(string: "https://github.com/ColeMei/pane")!

    /// Hands each answer to the same place the summon check's goes, so the menu bar item and the
    /// icon's dot light from a press here too.
    var onStatus: ((ReleaseCheck.Status) -> Void)?

    /// "Update to X…", the same press as the menu bar item's — for whoever has the icon switched off,
    /// for whom this tab is the only place it can be.
    var onInstall: ((String) -> Void)?
    var onShowWelcome: (() -> Void)?

    private var status: NSTextField!
    private var checkButton: NSButton!

    /// Set once a check here has found a newer version: the button then installs it.
    private var newer: String?

    /// `CFBundleShortVersionString`, which `build-app.sh` writes from the tag.
    private var version: String { UpdateChecker.runningVersion }

    init() {
        super.init(nibName: nil, bundle: nil)
        title = "About"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 72).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 72).isActive = true

        let name = NSTextField(labelWithString: BuildProfile.appName)
        name.font = .systemFont(ofSize: 15, weight: .semibold)

        // The version and nothing else. A build number is ours rather than the reader's — it says
        // nothing they can act on, and the release it belongs to is the thing they would quote.
        let versionLabel = NSTextField(labelWithString: "Version \(version)")
        versionLabel.font = .systemFont(ofSize: 12)
        versionLabel.textColor = .secondaryLabelColor

        checkButton = SettingsForm.push(
            "Check for Updates", target: self, action: #selector(checkForUpdates)
        )

        // Empty until the button is pressed, and it takes no height while it is — decision 76's
        // rule met by a layout: a line that is not saying anything should not be reserving space
        // for the moment it might.
        status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.alignment = .center

        let links = NSStackView(views: [
            plain("Show Welcome Note", #selector(showWelcome)),
            link("GitHub", to: Self.repository),
            link("Releases", to: Self.releasesPage),
        ])
        links.orientation = .horizontal
        links.spacing = 18

        let stack = NSStackView(views: [icon, name, versionLabel, checkButton, status, links])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.setCustomSpacing(4, after: name)
        stack.setCustomSpacing(18, after: versionLabel)
        stack.setCustomSpacing(20, after: status)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 28),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -24),
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            // Every tab is the same width, or `NSTabViewController` resizes the *window* on the way
            // in and out of this one. It was 380 and did exactly that.
            container.widthAnchor.constraint(equalToConstant: SettingsForm.contentWidth),
        ])
        // Same rule as every other tab: pin to the top and hug vertically, or `NSTabViewController`
        // stretches this one to the tallest tab and the stack scatters.
        container.setContentHuggingPriority(.required, for: .vertical)
        view = container
    }

    func settingsChanged(_ new: Settings) {}

    private func link(_ title: String, to url: URL) -> NSButton {
        let button = plain(title, #selector(openLink(_:)))
        button.identifier = NSUserInterfaceItemIdentifier(url.absoluteString)
        return button
    }

    private func plain(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.isBordered = false
        button.bezelStyle = .inline
        button.contentTintColor = .linkColor
        button.font = .systemFont(ofSize: 12)
        return button
    }

    @objc private func showWelcome() { onShowWelcome?() }

    @objc private func openLink(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func checkForUpdates() {
        if let newer, let onInstall {
            onInstall(newer)
            return
        }
        checkButton.isEnabled = false
        status.stringValue = "Checking…"

        UpdateChecker.fetchStatus { [weak self] result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.checkButton.isEnabled = true
                    self.onStatus?(result)

                    switch result {
                    case .behind(let latest):
                        // Named, and nothing more. Pressing "check" is a request to be told, not a
                        // request to open a browser — the Releases link below is right there, and
                        // launching one unasked is the app doing something you did not press.
                        self.status.stringValue = "\(latest) is available"
                        // The question is answered; the press that follows is the install.
                        if self.onInstall != nil {
                            self.newer = latest
                            self.checkButton.title = "Update to \(latest)…"
                        }
                    case .current:
                        self.status.stringValue = "Pane is up to date"
                    case .unknown:
                        // Named as what happened, not explained (decision 76). "Could not check" is
                        // the fact; whether it was DNS, a rate limit or a captive portal is not
                        // something the reader can act on differently.
                        self.status.stringValue = "Could not check for updates"
                    }
                }
            }
        }
    }
}
