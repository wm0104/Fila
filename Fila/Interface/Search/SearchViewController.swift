import FilaBackendUI
import FilaProtocol
import SnapKit
import Then
import UIKit

final class SearchViewController: TabContentViewController {
    enum Scope {
        case folder
        case entireSystem
    }

    private let root: String
    private let session = FileSession.shared
    private let initialQuery: String?
    private var scope: Scope
    private var searchID = UUID()
    private var renderedQuery: String?
    private var renderedScope: Scope?
    private var renderedCompactLayout = AppPreferences.shared.usesCompactLayout
    private var hits: [FileSearchResult] = []
    private var walk: Task<Void, Never>?
    private var interruptedQuery: String?
    private var query = ""
    private var isSearching = false
    private var summary = FileSearch.Summary()
    private var changes = FileSearchChanges()
    private var refreshTask: Task<Void, Never>?
    private var borrowedLeftItems: [UIBarButtonItem]?
    private lazy var moreButton = Self.actionsItem(menu: nil)

    private var searchRoot: String {
        scope == .folder ? root : session.local.rootPath
    }
    private var currentDirectory = ""
    private var lastProgressDraw = Date.distantPast
    private var lastHitsDraw = Date.distantPast
    private var hasFooterLayout = false
    private var hasActivatedSearch = false
    private var hasOfferedKeyboard = false
    private var isSuppressingDismissPop = false
    private var shouldPopOnDismiss = false

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, FileSearchResult>!
    private let spinner = UIActivityIndicatorView(style: .medium).then { $0.isAccessibilityElement = false }
    private var magnifier: UIView?

    init(root: String, query: String? = nil, scope: Scope = .folder) {
        self.root = root
        initialQuery = query
        self.scope = scope
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Search")
        trailingNavigationItems = [moreButton]
        updateScopeMenu()
        decorationSource = LocalPathDecoration(
            directory: root,
            screen: PathBarView.Crumb(title: title ?? "", icon: UIImage(systemName: "magnifyingglass")),
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("not supported") }

    deinit {
        walk?.cancel()
        refreshTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        definesPresentationContext = true

        let search = UISearchController(searchResultsController: nil).then {
            $0.delegate = self
            $0.searchBar.delegate = self
            $0.searchBar.placeholder = String(localized: "Search file names")
            $0.searchBar.searchTextField.do {
                $0.autocapitalizationType = .none
                $0.autocorrectionType = .no
                $0.spellCheckingType = .no
                $0.smartQuotesType = .no
                $0.smartDashesType = .no
                $0.smartInsertDeleteType = .no
            }
            $0.obscuresBackgroundDuringPresentation = false
            $0.hidesNavigationBarDuringPresentation = false
        }
        installSearch(search)
        magnifier = search.searchBar.searchTextField.leftView

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: makeLayout()).then {
            $0.delegate = self
            $0.alwaysBounceVertical = true
            $0.keyboardDismissMode = .onDrag
            $0.allowsMultipleSelectionDuringEditing = true
        }
        view.addSubview(collectionView)
        collectionView.snp.makeConstraints {
            $0.top.bottom.equalToSuperview()
            $0.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }
        if #available(iOS 26.0, *) {
            collectionView.topEdgeEffect.style = .soft
            collectionView.bottomEdgeEffect.style = .soft
        }

        let cell = UICollectionView.CellRegistration<IconRowCell, FileSearchResult> { [weak self] cell, _, hit in
            cell.configure(
                name: hit.node.name,
                detail: FilePresentation.visibleName(hit.directory),
                image: FilePresentation.image(for: hit.node),
                highlight: self?.query,
                showsDisclosure: hit.node.isNavigable,
                allowsMultiselect: true,
                density: AppPreferences.shared.usesCompactLayout ? .compact : .regular
            )
            cell.showThumbnail(for: hit.path, node: hit.node, session: .shared)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collection, indexPath, hit in
            collection.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: hit)
        }
        let footer = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter,
        ) { [weak self] cell, _, _ in
            var content = UIListContentConfiguration.plainFooter()
            content.text = self?.footerText
            cell.contentConfiguration = content
        }
        dataSource.supplementaryViewProvider = { collection, _, indexPath in
            collection.dequeueConfiguredReusableSupplementary(using: footer, for: indexPath)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(preferencesChanged),
            name: .filaPreferencesChanged,
            object: nil
        )
        search.searchBar.text = initialQuery
        start(initialQuery ?? "")
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateSelectionChrome()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let query = interruptedQuery {
            start(query)
        } else if walk != nil {
            interruptOtherWalks()
        }
        guard !hasActivatedSearch else { return }
        hasActivatedSearch = true
        if (initialQuery ?? "").isEmpty {
            navigationItem.searchController?.isActive = true
            navigationItem.searchController?.searchBar.becomeFirstResponder()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent || navigationController?.topViewController !== self
            || isBeingDismissed || navigationController?.isBeingDismissed == true
        {
            isSuppressingDismissPop = true
            navigationItem.searchController?.isActive = false
            isSuppressingDismissPop = false
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if navigationController?.viewControllers.contains(where: { $0 === self }) != true {
            stopSearch()
            refreshTask?.cancel()
            refreshTask = nil
        }
    }

    private func updateScopeMenu() {
        let options: [(Scope, String, String)] = [
            (.folder, String(localized: "Current Directory"), "folder"),
            (.entireSystem, String(localized: "Entire System"), "square.stack.3d.up"),
        ]
        let actions = options.map { option, title, symbol in
            UIAction(title: title, image: UIImage(systemName: symbol), state: scope == option ? .on : .off) { [weak self] _ in
                self?.selectScope(option)
            }
        }
        let select = UIDeferredMenuElement.uncached { [weak self] done in
            guard let self else { done([]); return }
            done([UIAction(
                title: String(localized: "Select"),
                image: UIImage(systemName: "checkmark.circle"),
                attributes: hits.isEmpty ? [.disabled] : [],
            ) { [weak self] _ in self?.setEditing(true, animated: true) }])
        }
        moreButton.menu = UIMenu(children: [
            UIMenu(options: .displayInline, children: [select]),
            FilaMenu.selection(title: String(localized: "Search In"), actions: actions),
            settingsMenuElement,
        ])
    }

    private func selectScope(_ scope: Scope) {
        guard self.scope != scope else { return }
        self.scope = scope
        updateScopeMenu()
        start("")
    }

    private func start(_ needle: String) {
        if isEditing { setEditing(false, animated: true) }
        refreshTask?.cancel()
        refreshTask = nil
        walk?.cancel()
        walk = nil
        let searchID = UUID()
        self.searchID = searchID
        interruptedQuery = nil
        hits = []
        query = needle
        summary = FileSearch.Summary()
        let searchRoot = self.searchRoot
        currentDirectory = searchRoot
        isSearching = !needle.isEmpty
        apply()
        guard isSearching else { return }
        interruptOtherWalks()
        walk = Task { [weak self] in
            guard let self, !Task.isCancelled, self.searchID == searchID else { return }
            await FileSearch.run(
                root: searchRoot,
                needle: needle,
                session: session,
                onSummary: { summary in
                    guard self.searchID == searchID else { return }
                    self.summary = summary
                },
            ) { directory in
                guard !Task.isCancelled, self.searchID == searchID else { return }
                self.currentDirectory = directory
                guard Date().timeIntervalSince(self.lastProgressDraw) > 0.2 else { return }
                self.lastProgressDraw = Date()
                self.updateStatus()
            } onHit: { hit in
                await self.receive(hit, searchID: searchID)
            }
            guard !Task.isCancelled, self.searchID == searchID else { return }
            walk = nil
            isSearching = false
            apply()
        }
    }

    @objc private func preferencesChanged() {
        guard isViewLoaded else { return }
        let compact = AppPreferences.shared.usesCompactLayout
        guard renderedCompactLayout != compact else { return }
        renderedCompactLayout = compact
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: false, completion: nil)
        collectionView.setCollectionViewLayout(makeLayout(), animated: false)
    }

    private func apply() {
        guard isViewLoaded else { return }
        var snapshot = NSDiffableDataSourceSnapshot<Int, FileSearchResult>()
        snapshot.appendSections([0])
        snapshot.appendItems(hits)
        let compact = AppPreferences.shared.usesCompactLayout
        if renderedQuery != query || renderedScope != scope || renderedCompactLayout != compact {
            let existing = Set(dataSource.snapshot().itemIdentifiers)
            snapshot.reconfigureItems(hits.filter(existing.contains))
        }
        renderedQuery = query
        renderedScope = scope
        renderedCompactLayout = compact
        dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
            self?.updateSelectionChrome()
        }
        let showsFooter = footerText != nil
        if showsFooter != hasFooterLayout {
            hasFooterLayout = showsFooter
            collectionView.setCollectionViewLayout(makeLayout(), animated: false)
        } else if showsFooter {
            collectionView.collectionViewLayout.invalidateLayout()
        }
        updateStatus()
    }

    // MARK: - Selection

    override func setEditing(_ editing: Bool, animated: Bool) {
        let changed = editing != isEditing
        super.setEditing(editing, animated: animated)
        guard isViewLoaded else { return }
        collectionView.isEditing = editing
        if changed {
            collectionView.indexPathsForSelectedItems?.forEach {
                collectionView.deselectItem(at: $0, animated: false)
            }
        }
        if editing {
            navigationItem.searchController?.searchBar.resignFirstResponder()
            if borrowedLeftItems == nil { borrowedLeftItems = navigationItem.leftBarButtonItems ?? [] }
        }
        updateSelectionChrome(animated: animated && changed)
    }

    private var selectedHits: [FileSearchResult] {
        (collectionView.indexPathsForSelectedItems ?? []).compactMap { dataSource.itemIdentifier(for: $0) }
    }

    private func updateSelectionChrome(animated: Bool = false) {
        guard isViewLoaded, navigationController?.topViewController === self else { return }
        navigationItem.setHidesBackButton(isEditing, animated: animated)
        guard isEditing else {
            navigationItem.title = String(localized: "Search")
            if let borrowed = borrowedLeftItems {
                navigationItem.leftBarButtonItems = borrowed.isEmpty ? nil : borrowed
                borrowedLeftItems = nil
                shell?.configureSidebarButton(for: self)
            }
            trailingNavigationItems = [moreButton]
            setToolbarOverride(nil, animated: animated)
            return
        }
        let selection = selectedHits
        navigationItem.title = selection.isEmpty
            ? String(localized: "Select Items") : String(localized: "\(selection.count) Selected")
        navigationItem.leftBarButtonItems = [
            UIBarButtonItem.icon(systemName: "xmark", title: String(localized: "Cancel")) { [weak self] in
                self?.setEditing(false, animated: true)
            },
        ]
        trailingNavigationItems = []
        let items = selectionToolbar
        let count = dataSource.snapshot().numberOfItems
        let allSelected = selection.count == count && count > 0
        items.selectAll.image = UIImage(systemName: allSelected ? "checkmark.circle.fill" : "checkmark.circle")
        items.selectAll.accessibilityLabel = allSelected ? String(localized: "Deselect All") : String(localized: "Select All")
        items.selectAll.title = items.selectAll.accessibilityLabel
        items.selectAll.isEnabled = count > 0
        let allInTrash = !selection.isEmpty && selection.allSatisfy { FileActions.isTrashDestination($0.directory) }
        items.delete.accessibilityLabel = allInTrash ? String(localized: "Delete Permanently") : FileActions.deleteTitle
        items.delete.title = items.delete.accessibilityLabel
        items.delete.isEnabled = !selection.isEmpty
        guard toolbarOverride?.first !== items.selectAll else { return }
        if #available(iOS 26.0, *) {
            setToolbarOverride([items.selectAll, .flexibleSpace(), items.delete], animated: animated)
        } else {
            setToolbarOverride([items.selectAll, .flexibleSpace(), items.delete], animated: false)
        }
    }

    private lazy var selectionToolbar: (selectAll: UIBarButtonItem, delete: UIBarButtonItem) = {
        let selectAll = UIBarButtonItem.icon(systemName: "checkmark.circle", title: String(localized: "Select All")) { [weak self] in
            self?.toggleSelectAll()
        }
        let delete = UIBarButtonItem.icon(systemName: "trash", title: FileActions.deleteTitle) { [weak self] in
            self?.deleteSelection()
        }.then { $0.tintColor = .systemRed }
        if #available(iOS 26.0, *) {
            selectAll.sharesBackground = false
            delete.sharesBackground = false
            selectAll.identifier = "selectAll"
            delete.identifier = "delete"
        }
        return (selectAll, delete)
    }()

    private func toggleSelectAll() {
        let deselect = !selectedHits.isEmpty && selectedHits.count == dataSource.snapshot().numberOfItems
        for hit in dataSource.snapshot().itemIdentifiers {
            guard let index = dataSource.indexPath(for: hit) else { continue }
            if deselect {
                collectionView.deselectItem(at: index, animated: false)
            } else {
                collectionView.selectItem(at: index, animated: false, scrollPosition: [])
            }
        }
        updateSelectionChrome()
    }

    private func deleteSelection() {
        let selection = selectedHits
        guard !selection.isEmpty else { return }
        let trashed = selection.filter { FileActions.isTrashDestination($0.directory) }.count
        if FileActions.movesToTrash, trashed > 0, trashed < selection.count {
            presentMessage(
                String(localized: "Select Items"),
                message: String(localized: "Select items inside and outside the trash separately."),
            )
            return
        }
        FileActions(presenter: self, directory: root, removals: self)
            .delete(selection.map(\.path), permanently: trashed == selection.count)
    }

    // MARK: - Change Reconciliation

    private func stillExists(_ path: String) async -> Bool {
        do {
            _ = try await session.perform(retryOnDisconnect: true) { try await $0.details(of: path) }
            return true
        } catch let failure as FilaFailure where failure.code == .notFound || failure.systemError == ENOENT {
            return false
        } catch {
            return true
        }
    }

    private func receive(_ hit: FileSearchResult, searchID: UUID) async {
        while !Task.isCancelled, self.searchID == searchID {
            let revision = changes.revision
            let exists: Bool
            if changes.contains(hit.path) {
                exists = await stillExists(hit.path)
            } else {
                exists = true
            }
            guard !Task.isCancelled, self.searchID == searchID else { return }
            if revision != changes.revision { continue }
            guard exists else { return }
            hits.append(hit)
            if hits.count == 1 || Date().timeIntervalSince(lastHitsDraw) > 0.25 {
                lastHitsDraw = Date()
                apply()
            }
            return
        }
    }

    private var scopeNotes: String? {
        var lines: [String] = []
        if scope == .entireSystem {
            lines.append(
                String(localized: "Searches only locations accessible to the current backend, starting at “\(searchRoot)”. No additional privileges are requested."),
            )
        }
        if summary.isTruncated {
            lines.append(
                String(localized: "Showing the first \(FileSearch.resultLimit) matches. Try a more specific name."),
            )
        }
        if summary.unreadableDirectories > 0 {
            lines.append(
                String(localized: "Could not fully read \(summary.unreadableDirectories) directories. Results may be incomplete."),
            )
        }
        if summary.skippedLinks > 0 {
            lines.append(
                String(localized: "Skipped \(summary.skippedLinks) symbolic links; their targets were not searched."),
            )
        }
        if summary.wasCancelled {
            lines.append(String(localized: "Search was cancelled. Results may be incomplete."))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private var footerText: String? {
        hits.isEmpty ? nil : scopeNotes
    }

    private func makeLayout() -> UICollectionViewLayout {
        var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
        configuration.backgroundColor = .clear
        let footer = hasFooterLayout
        return UICollectionViewCompositionalLayout { _, environment in
            let section = NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
            if footer { section.boundarySupplementaryItems = [FileBrowserViewController.footerItem()] }
            return section
        }
    }

    private func updateStatus() {
        collectionView.showStatus(status, followsKeyboard: true)
        let field = navigationItem.searchController?.searchBar.searchTextField
        if isSearching || refreshTask != nil, !hits.isEmpty {
            spinner.startAnimating()
            field?.leftView = spinner
        } else {
            spinner.stopAnimating()
            field?.leftView = magnifier
        }
    }

    private func stopSearch() {
        if isSearching { summary.wasCancelled = true }
        walk?.cancel()
        walk = nil
        searchID = UUID()
        isSearching = false
        apply()
    }

    private func popAfterClosingSearch() {
        stopSearch()
        guard let navigation = navigationController,
              navigation.topViewController === self,
              navigation.viewControllers.count > 1,
              !isMovingFromParent,
              !isBeingDismissed else { return }
        navigation.popViewController(animated: true)
    }

    private func interruptOtherWalks() {
        for case let other as SearchViewController in navigationController?.viewControllers ?? []
            where other !== self && other.walk != nil
        {
            other.stopSearch()
            other.interruptedQuery = other.query
        }
    }

    private var status: StatusView.Content? {
        guard hits.isEmpty else { return nil }
        if isSearching || refreshTask != nil {
            let detail = [currentDirectory, scopeNotes].compactMap { $0 }.joined(separator: "\n")
            return .loading(String(localized: "Searching…"), detail: detail)
        }
        guard !query.isEmpty else {
            let prompt = String(localized: "Enter a name, then tap Search to include all subfolders.")
            let detail = [prompt, scopeNotes].compactMap { $0 }.joined(separator: "\n")
            return .message(
                symbol: "magnifyingglass",
                title: scope == .folder
                    ? String(localized: "Search Current Directory")
                    : String(localized: "Search Entire System"),
                detail: detail,
            )
        }
        let message = String(localized: "No matching names were found in the searched locations.")
        let detail = [message, scopeNotes].compactMap { $0 }.joined(separator: "\n")
        return .message(symbol: "magnifyingglass", title: String(localized: "No Matches"), detail: detail)
    }
}

extension SearchViewController: UISearchControllerDelegate {
    /// Defer focus one turn: becomeFirstResponder() is ignored mid-presentation.
    func didPresentSearchController(_ searchController: UISearchController) {
        guard !hasOfferedKeyboard else { return }
        hasOfferedKeyboard = true
        DispatchQueue.main.async { searchController.searchBar.becomeFirstResponder() }
    }

    func willDismissSearchController(_: UISearchController) {
        shouldPopOnDismiss = !isSuppressingDismissPop
    }

    func didDismissSearchController(_: UISearchController) {
        guard shouldPopOnDismiss else { return }
        shouldPopOnDismiss = false
        popAfterClosingSearch()
    }
}

extension SearchViewController: UISearchBarDelegate {
    func searchBar(_: UISearchBar, textDidChange _: String) {
        start("")
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
        start(searchBar.text ?? "")
    }

    func searchBarCancelButtonClicked(_: UISearchBar) {
        stopSearch()
        if navigationItem.searchController?.isActive != true {
            popAfterClosingSearch()
        }
    }
}

extension SearchViewController: UICollectionViewDelegate {
    func collectionView(_: UICollectionView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
        dataSource.itemIdentifier(for: indexPath) != nil
    }

    func collectionView(_: UICollectionView, didBeginMultipleSelectionInteractionAt _: IndexPath) {
        setEditing(true, animated: true)
    }

    func collectionView(_: UICollectionView, didDeselectItemAt _: IndexPath) {
        if isEditing { updateSelectionChrome() }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        if isEditing { updateSelectionChrome(); return }
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let hit = dataSource.itemIdentifier(for: indexPath) else { return }
        open(hit)
    }

    private func open(_ hit: FileSearchResult) {
        if hit.node.isNavigable {
            navigationController?.pushViewController(FileBrowserViewController(directory: hit.path), animated: true)
        } else {
            Task { await openFile(at: hit.path, session: session) }
        }
    }

    func collectionView(_: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard !isEditing, let hit = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            var additional: [UIMenuElement] = [
                UIAction(title: String(localized: "Reveal in Folder"), image: UIImage(systemName: "folder")) { [weak self] _ in
                    self?.shell?.follow(.reveal(hit.path))
                },
            ]
            if hit.node.isNavigable {
                additional.append(UIAction(title: String(localized: "Open in New Tab"), image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                    self?.shell?.openInNewTab(hit.path)
                })
            }
            let actions = FileActions(presenter: self, directory: hit.directory, removals: self) { [weak self] in
                self?.removalDidEnd([hit.path])
            }
            return UIMenu(
                title: hit.node.name,
                children: actions.menuElements(for: hit.path, node: hit.node, additional: additional) { [weak self] in self?.open(hit) },
            )
        }
    }
}

extension SearchViewController: RemovalTracking {
    func removalWillStart(_ paths: [String]) {
        changes.record(paths)
    }

    func removalDidEnd(_ paths: [String]) {
        changes.record(paths)
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            let candidates = hits.filter { changes.contains($0.path) }
            for hit in candidates {
                let exists = await stillExists(hit.path)
                guard !Task.isCancelled else { return }
                if !exists { hits.removeAll { $0.path == hit.path } }
            }
            guard !Task.isCancelled else { return }
            refreshTask = nil
            apply()
        }
        updateStatus()
    }
}
