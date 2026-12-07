import AppKit

/// The sidebar controls are owned by each window, outside the shared NSToolbar.
@MainActor final class SidebarTitlebarAccessory: NSTitlebarAccessoryViewController {
    private static let buttonSize: CGFloat = 36
    private static let spacing: CGFloat = 8
    private static let controlsWidth = 2 * buttonSize + spacing

    private let folderButton = NSButton()
    private let sidebarButton = NSButton()
    private let store: RepositoryStore
    private var expandedWidth: CGFloat = 280
    private var sidebarIsVisible = true
    var toggleSidebar: (() -> Void)?

    init(store: RepositoryStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .leading
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: Self.controlsWidth, height: Self.buttonSize))
        configure(folderButton, id: "repository.menu", icon: "folder",
                  label: String(localized: "Repositories"), action: #selector(openRepositories))
        folderButton.toolTip = String(localized: "Choose a repository in the current tab")
        configure(sidebarButton, id: "repository.toggleSidebar", icon: "sidebar.left",
                  label: String(localized: "Toggle Sidebar"), action: #selector(toggle))
        sidebarButton.toolTip = String(localized: "Toggle Sidebar")

        let controls = NSStackView(views: [folderButton, sidebarButton])
        controls.orientation = .horizontal
        controls.spacing = Self.spacing
        controls.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controls)
        NSLayoutConstraint.activate([
            controls.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controls.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        updateAvailability()
    }

    func updateAvailability() {
        folderButton.isEnabled = !store.isBusy && !store.isOpeningRepository
    }

    func updateSidebarWidth(_ width: CGFloat) {
        guard width >= Self.controlsWidth else { return }
        expandedWidth = width
        updateWidth()
    }

    func updateSidebarVisibility(_ isVisible: Bool) {
        sidebarIsVisible = isVisible
        updateWidth()
    }

    func updateWidth() {
        guard isViewLoaded, let window = view.window, let content = window.contentView else { return }
        let frame = view.convert(view.bounds, to: nil)
        let leading = view.userInterfaceLayoutDirection == .rightToLeft ? content.bounds.width - frame.maxX : frame.minX
        let width = sidebarIsVisible ? max(Self.controlsWidth, expandedWidth - leading - Self.spacing) : Self.controlsWidth
        if abs(view.frame.width - width) > 0.5 {
            view.setFrameSize(NSSize(width: width, height: view.frame.height))
        }
    }

    private func configure(_ button: NSButton, id: String, icon: String, label: String, action: Selector) {
        button.identifier = NSUserInterfaceItemIdentifier(id)
        button.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        button.imagePosition = .imageOnly
        button.bezelStyle = .circular
        button.contentTintColor = .labelColor
        button.target = self
        button.action = action
        button.setAccessibilityLabel(label)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: Self.buttonSize),
            button.heightAnchor.constraint(equalToConstant: Self.buttonSize)
        ])
    }

    @objc private func openRepositories() { store.showRepositories() }
    @objc private func toggle() { toggleSidebar?() }
}
