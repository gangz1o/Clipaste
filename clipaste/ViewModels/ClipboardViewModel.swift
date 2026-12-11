import AppKit
import Combine
import Observation
import SwiftUI

extension Notification.Name {
    static let selectNextGroup = Notification.Name("selectNextGroup")
    static let selectPreviousGroup = Notification.Name("selectPreviousGroup")
    static let focusSearchFieldIntent = Notification.Name("focusSearchFieldIntent")
    static let focusListIntent = Notification.Name("focusListIntent")
    static let toggleFavoriteSelectionIntent = Notification.Name("toggleFavoriteSelectionIntent")
}

/// 统一分组标识：将智能分类和用户分组抹平为同一类型，供游标引擎使用。
/// UI 层绝不感知此枚举，仅 ViewModel 内部消费。
enum UnifiedGroupSlot: Equatable {
    case all
    case smartFilter(ClipboardContentType)
    case builtIn(ClipboardBuiltInGroup)
    case userGroup(String)
}

@MainActor
@Observable
final class ClipboardViewModel {
    enum DataLoadMode {
        case visibleFirst
        case fullRefresh
    }

    static let initialVisibleItemBatchSize = 80
    static let backgroundPageBatchSize = 160
    /// 后台加载窗口上限：超过此值后停止后台分页，依赖搜索路径走 SQL 直查。
    /// 避免菜单栏应用把全部历史（数万条）常驻 in-memory items 数组。
    static let backgroundLoadMaxItems = 2000
    /// 数据库搜索分页大小。
    static let databaseSearchPageSize = 200
    /// 分组 / 收藏 / 类型筛选直查数据库时单次取回的上限。
    static let scopedFetchLimit = 1000

    struct ScopeSupplementKey: Equatable {
        let groupId: String?
        let typeRawValue: String?
        let favoritesOnly: Bool
    }

    struct QuickLookImagePreviewState {
        let image: NSImage
        let targetSize: CGSize
    }

    var items: [ClipboardItem] = [] {
        didSet { refreshFilterForDataOrScopeChange() }
    }
    var displayedItemIDs: [UUID] = []
    var searchInput: String = "" {
        didSet { scheduleFilterForSearchInput() }
    }
    var activeSearchQuery: String = ""
    var currentFilter: ClipboardContentType? = nil {
        didSet { refreshFilterForDataOrScopeChange() }
    }
    var selectedBuiltInGroup: ClipboardBuiltInGroup? = nil {
        didSet { refreshFilterForDataOrScopeChange() }
    }
    var selectedItemIDs: Set<UUID> = []
    var listScrollRequest: ClipboardListScrollRequest? = nil
    var isInitialHistoryLoading = false
    var isLoadingMoreHistory = false
    var lastSelectedID: UUID? = nil
    var quickLookItem: ClipboardItem? = nil
    var operationNotice: String? = nil
    var highResImage: NSImage? = nil
    var previewTargetSize: CGSize = .zero
    var sharingItem: ClipboardItem? = nil
    var draggedItemId: UUID? = nil
    /// Items carried by a multi-item drag; group drop targets apply to all of them.
    @ObservationIgnored var draggedItemIDs: [UUID] = []
    /// The item under the mouse, used to tell whether a drag starts on the current selection.
    @ObservationIgnored var hoveredItemID: UUID? = nil
    /// A plain click on an item inside a multi-selection narrows the selection only after the
    /// double-click interval, so a double-click can still paste everything that was selected.
    @ObservationIgnored var pendingSelectionCollapseTask: Task<Void, Never>? = nil
    var groups: [ClipboardGroup] = []
    var selectedGroupID: UUID? = nil
    var customGroups: [ClipboardGroupItem] = []
    var selectedGroupId: String? = nil {
        didSet { refreshFilterForDataOrScopeChange() }
    }
    var draggedGroup: ClipboardGroupItem? = nil
    var titleEditorItem: ClipboardItem? = nil
    var newGroupTargetItem: ClipboardItem? = nil
    var quickPasteModifier: ModifierKey = ModifierKey.quickPastePreference()
    var plainTextModifier: ModifierKey = ModifierKey.plainTextPreference()
    var isQuickPasteModifierHeld: Bool = false
    var isPlainTextModifierHeld: Bool = false
    var isSmartGroupsEnabled: Bool = UserDefaults.standard.enable_smart_groups
    var pasteTextFormat: PasteTextFormat {
        get {
            guard let rawValue = UserDefaults.standard.string(forKey: "pasteTextFormat") else {
                return .original
            }
            return PasteTextFormat(rawValue: rawValue) ?? .original
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "pasteTextFormat")
        }
    }
    var panelFocusField: ClipboardPanelFocusField? = nil

    // Shared implementation state for the split partial ViewModel files.
    var cancellables: Set<AnyCancellable> = []
    var filterGeneration: UInt = 0
    @ObservationIgnored nonisolated(unsafe) var filterTask: Task<Void, Never>? = nil
    @ObservationIgnored nonisolated(unsafe) var searchDebounceTask: Task<Void, Never>? = nil
    var listScrollGeneration: UInt = 0
    @ObservationIgnored nonisolated(unsafe) var quickLookLoadTask: Task<Void, Never>? = nil
    var quickLookLoadGeneration: UInt = 0
    var quickLookRequestedItemID: UUID? = nil
    @ObservationIgnored nonisolated(unsafe) var autoPreviewTask: Task<Void, Never>? = nil
    var autoPreviewPendingItemID: UUID? = nil
    var autoPreviewPresentedItemID: UUID? = nil
    var shouldAutoSelectFirstItemAfterNextRefresh = false
    @ObservationIgnored nonisolated(unsafe) var keyDownMonitor: Any?
    @ObservationIgnored nonisolated(unsafe) var flagsChangedMonitor: Any?
    var currentModifierFlags: NSEvent.ModifierFlags = []
    @ObservationIgnored var quickPasteTargetsByNumber: [UUID] = []
    var shouldResetSelectionToFirstDisplayedItem = false
    var hasPreparedPanelData = false
    var isPanelPresentationActive = false
    var needsReloadOnNextPresentation = false
    var dataLoadGeneration: UInt = 0
    @ObservationIgnored var groupLoadGeneration: UInt = 0
    var loadedHistoryCount = 0
    var hasLoadedFullHistory = false
    /// 已按范围直查补齐过的筛选范围。items 每次变化都会重新过滤，
    /// 记住它可以避免同一范围下反复查库；items 被整体替换时清空。
    @ObservationIgnored var completedScopeSupplementKey: ScopeSupplementKey? = nil
    /// 连续载入的历史前缀中排序最靠后的一条；nil 表示 items 即完整历史。
    @ObservationIgnored var historyWindowBoundary: ClipboardItem? = nil
    @ObservationIgnored nonisolated(unsafe) var historyLoadTask: Task<Void, Never>? = nil
    /// 首屏整页查询进行中时收到的增量变更。整页结果可能读自这些变更入库之前，
    /// 落地前需要先合并，否则刚插入的新记录会被旧快照覆盖掉。
    @ObservationIgnored var isInitialHistoryPageLoadInFlight = false
    @ObservationIgnored var storeUpsertsDuringHistoryLoad: [String: ClipboardItem] = [:]
    @ObservationIgnored var storeDeletesDuringHistoryLoad: Set<String> = []
    /// 面板隐藏期间暂存的变更，见 ClipboardViewModel+HiddenSync。全部不参与观察。
    @ObservationIgnored var hiddenStagedUpserts: [String: ClipboardItem] = [:]
    @ObservationIgnored var hiddenStagedDeletes: Set<String> = []
    @ObservationIgnored var hiddenChangeSequence: UInt = 0
    @ObservationIgnored var hiddenChangeSequenceByHash: [String: UInt] = [:]
    @ObservationIgnored var hiddenPrefetchedFirstPage: [ClipboardItem]? = nil
    @ObservationIgnored var hiddenFirstPagePrefetchPhase: HiddenFirstPagePrefetchPhase = .idle
    @ObservationIgnored var needsGroupReloadOnNextPresentation = false
    @ObservationIgnored nonisolated(unsafe) var hiddenFirstPagePrefetchTask: Task<Void, Never>? = nil
    var itemIndexByID: [UUID: Int] = [:]
    var itemIndexByHash: [String: Int] = [:]
    @ObservationIgnored nonisolated(unsafe) var operationNoticeHideTask: Task<Void, Never>? = nil
    var suppressedPasteItemIDs: Set<UUID> = []
    let settingsViewModel: SettingsViewModel
    let aiSettingsViewModel: AISettingsViewModel

    init(
        clipboardMonitor _: ClipboardMonitor? = nil,
        settingsViewModel: SettingsViewModel? = nil,
        aiSettingsViewModel: AISettingsViewModel? = nil
    ) {
        self.settingsViewModel = settingsViewModel ?? SettingsViewModel.shared
        self.aiSettingsViewModel = aiSettingsViewModel ?? AISettingsViewModel.shared
        ModifierKey.migrateStoredPreferences()

        self.groups = [
            ClipboardGroup(id: UUID(), name: "链接", iconName: "link")
        ]

        setupDataSubscriptions()
        setupRecordChangeSubscriptions()
        setupPanelWillPresentSubscription()
        setupWarmCacheSubscription()
        setupFilterPipeline()
        setupGroupSwitchSubscriptions()
        setupKeyboardIntentSubscriptions()
        setupSmartGroupsGuard()
        setupModifierPreferenceSync()
        hydrateFromWarmCacheIfAvailable()
    }

    deinit {
        operationNoticeHideTask?.cancel()
        filterTask?.cancel()
        searchDebounceTask?.cancel()
        autoPreviewTask?.cancel()
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
        }
        if let flagsChangedMonitor {
            NSEvent.removeMonitor(flagsChangedMonitor)
        }
        historyLoadTask?.cancel()
        hiddenFirstPagePrefetchTask?.cancel()
    }
}
